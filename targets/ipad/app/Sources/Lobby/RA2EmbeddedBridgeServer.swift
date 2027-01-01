import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(Network)
import Network
#endif

/// Embedded multithreaded POSIX HTTP room server + UDP `16081` discovery responder +
/// Bonjour `_ra2bridge._tcp.` advertiser + `RA2UDPTunnelRelay` used when an iPad hosts a LAN room.
final class RA2EmbeddedBridgeServer: NSObject {
    struct Config {
        var roomName: String
        var hostClientId: String
        var hostNickname: String
        var bindAddress: String = "0.0.0.0"
        var preferredHTTPPort: Int32 = 16080
        var allowHTTPPortFallback: Bool = true
        var preferredUDPPort: Int32 = 50000
        var allowUDPPortFallback: Bool = true
        var discoveryPort: Int32 = 16081
        var allowDiscoveryPortFallback: Bool = false
        var enableBonjour: Bool = true
        var token: String = ""
        var preferredLanIP: String? = nil
        var assetDirectories: [URL]
        var userDirectory: URL
        var mixCatalog: RA2MixCatalog = .shared
        var logger: (String) -> Void = { _ in }
    }

    struct QueuedLaunchJob {
        let jobId: String
        let cmdBase64: String
        let decodedCmd: String
        let rawFiles: [String: Data]
        let wireFilesBase64: [String: String]

        func toWireJSON() -> [String: Any] {
            return [
                "job_id": jobId,
                "cmd": cmdBase64,
                "files": wireFilesBase64
            ]
        }
    }

    struct MatchResultRecord: Equatable {
        let jobId: String
        let rc: Int32
        let statsBytesCount: Int
        let ok: Bool
    }

    private struct ClientRecord {
        var clientId: String
        var playerId: String
        var name: String
        var platform: String
        var ip: String
        var interactive: Bool
        var autoReady: Bool
        var tunnelIPFormat: String
        var lastSeen: TimeInterval
    }

    private struct HTTPRequest {
        let method: String
        let rawTarget: String
        let path: String
        let queryItems: [String: String]
        let headers: [String: String]
        let body: Data
        let clientIP: String

        func header(_ name: String) -> String? {
            let low = name.lowercased()
            for (k, v) in headers where k.lowercased() == low {
                return v
            }
            return nil
        }
    }

    private let condition = NSCondition()
    private let connQueue = DispatchQueue(
        label: "com.ra2ipad.embedded-bridge.conn",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let udpRelay = RA2UDPTunnelRelay()
    private var config: Config

    private var httpListenFD: Int32 = -1
    private var discoveryFD: Int32 = -1
    private var httpAcceptThread: Thread?
    private var discoveryThread: Thread?
    private var netService: NetService?

    private var running = false
    private(set) var httpPort: Int32 = 0
    private(set) var udpPort: Int32 = 0
    private(set) var boundDiscoveryPort: Int32 = 0

    // Authoritative room state protected by `condition`
    private var rev: Int = 1
    private let roomId: String
    private var roomName: String
    private var hostName: String
    private let hostClientId: String
    private var status: RA2LobbyRoomStatus = .waiting
    private var networkMode: RA2LobbyNetworkMode = .tunnel
    private var detectedLanIP: String = ""
    private var tunnelIP: String = ""
    private var settings = RA2RoomMatchSettings()
    private var slots: [RA2RoomSlot]
    private var slotManuallyEdited: [Bool] = Array(repeating: false, count: 8)
    private var clients: [String: ClientRecord] = [:]
    private var nextPlayerNumber: Int = 1
    private var targetedJobs: [String: [QueuedLaunchJob]] = [:]
    private var untargetedJobs: [QueuedLaunchJob] = []
    private var completedResults: [String: MatchResultRecord] = [:]
    private let previewCacheLock = NSLock()
    private var cachedPreviewINIByKey: [String: String] = [:]

    var onStateChanged: ((RA2RoomStateSnapshot) -> Void)?

    init(config: Config) {
        self.config = config
        let shortHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8)
        self.roomId = "room-\(shortHex)"
        let cleanRoom = config.roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = config.hostNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        self.hostName = cleanHost.isEmpty ? "Player1" : String(cleanHost.prefix(24))
        self.roomName = cleanRoom.isEmpty ? "\(self.hostName)'s Room" : String(cleanRoom.prefix(40))
        self.hostClientId = config.hostClientId

        var initialSlots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
        initialSlots[0] = RA2RoomSlot(
            slot: 1,
            kind: .human,
            clientId: config.hostClientId,
            playerId: "P1",
            name: self.hostName,
            platform: "ipad",
            isHost: true,
            ready: true,
            autoReady: false,
            online: true,
            difficulty: nil,
            side: 1,
            color: 1,
            pos: "",
            team: 0,
            lanIP: nil,
            tunnelIPFormat: "dotted"
        )
        // Slot 8 defaults to Easy AI (matching lan_lobby.py SLOT_DEFAULTS) and remains unedited
        // so an incoming 8th human guest can automatically replace it unless Host locked it.
        initialSlots[7] = RA2RoomSlot.aiSlot(number: 8, difficulty: 2, side: 7, color: 7)
        self.slots = initialSlots
        super.init()

        let lanIP = RA2LANInterfaceEnumerator.primaryLANIPv4()
        self.detectedLanIP = lanIP
        let prefIP = (config.preferredLanIP ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.tunnelIP = prefIP.isEmpty ? (lanIP.isEmpty ? "127.0.0.1" : lanIP) : prefIP
        self.slots[0].lanIP = self.tunnelIP

        self.clients[config.hostClientId] = ClientRecord(
            clientId: config.hostClientId,
            playerId: "P1",
            name: self.hostName,
            platform: "ipad",
            ip: self.tunnelIP,
            interactive: true,
            autoReady: false,
            tunnelIPFormat: "dotted",
            lastSeen: Date().timeIntervalSince1970
        )
        self.nextPlayerNumber = 2

        let initialMaps = discoverLocalMaps()
        if !initialMaps.contains(where: { $0.id.caseInsensitiveCompare(self.settings.mapName) == .orderedSame }),
           let firstAvailable = initialMaps.first
        {
            self.settings.mapName = firstAvailable.id
        }
    }

    deinit {
        stop()
    }

    @discardableResult
    func start() throws -> RA2RoomStateSnapshot {
        stop()

        let relayPort = try udpRelay.start(
            bindAddress: config.bindAddress,
            preferredPort: config.preferredUDPPort,
            allowPortFallback: config.allowUDPPortFallback
        )

        let (listenFD, actualHTTPPort) = try Self.bindTCPListener(
            bindAddress: config.bindAddress,
            preferredPort: config.preferredHTTPPort,
            allowFallback: config.allowHTTPPortFallback
        )

        var discFD: Int32 = -1
        var actualDiscPort: Int32 = 0
        if config.discoveryPort > 0 {
            if let bound = Self.bindUDPDiscoverySocket(
                bindAddress: config.bindAddress,
                preferredPort: config.discoveryPort,
                allowFallback: config.allowDiscoveryPortFallback
            ) {
                discFD = bound.fd
                actualDiscPort = bound.port
            } else {
                config.logger("[lobby] warning: UDP discovery port \(config.discoveryPort) unavailable; continuing without UDP responder")
            }
        }

        condition.lock()
        self.httpListenFD = listenFD
        self.httpPort = actualHTTPPort
        self.udpPort = relayPort
        self.discoveryFD = discFD
        self.boundDiscoveryPort = actualDiscPort
        self.running = true
        self.rev += 1
        let snap = buildSnapshotLocked(forClientId: hostClientId)
        condition.unlock()

        let acceptThread = Thread { [weak self] in
            self?.acceptLoop(listenFD: listenFD)
        }
        acceptThread.name = "RA2-Embedded-HTTP-Accept"
        acceptThread.qualityOfService = .userInitiated
        self.httpAcceptThread = acceptThread
        acceptThread.start()

        if discFD >= 0 {
            let discThread = Thread { [weak self] in
                self?.discoveryLoop(fd: discFD)
            }
            discThread.name = "RA2-UDP-Discovery-Responder"
            discThread.qualityOfService = .utility
            self.discoveryThread = discThread
            discThread.start()
        }

        if config.enableBonjour {
            publishBonjourService(port: actualHTTPPort)
        }

        config.logger("[lobby] embedded bridge listening on http://0.0.0.0:\(actualHTTPPort) (udp_relay=\(relayPort), discovery=\(actualDiscPort))")
        return snap
    }

    func stop() {
        condition.lock()
        let wasRunning = running
        running = false
        let lfd = httpListenFD
        httpListenFD = -1
        let dfd = discoveryFD
        discoveryFD = -1
        httpPort = 0
        udpPort = 0
        boundDiscoveryPort = 0
        targetedJobs.removeAll()
        untargetedJobs.removeAll()
        condition.broadcast()
        condition.unlock()

        previewCacheLock.lock()
        cachedPreviewINIByKey.removeAll()
        previewCacheLock.unlock()

        if lfd >= 0 {
            close(lfd)
        }
        if dfd >= 0 {
            close(dfd)
        }
        if wasRunning {
            httpAcceptThread?.cancel()
            discoveryThread?.cancel()
        }
        httpAcceptThread = nil
        discoveryThread = nil
        udpRelay.stop()
        stopBonjourService()
    }

    func snapshot(forClientId cid: String? = nil) -> RA2RoomStateSnapshot {
        condition.lock()
        defer { condition.unlock() }
        return buildSnapshotLocked(forClientId: cid ?? hostClientId)
    }

    func relayStats() -> RA2UDPTunnelRelay.Stats {
        udpRelay.stats()
    }

    func resultsSnapshot() -> [String: MatchResultRecord] {
        condition.lock()
        defer { condition.unlock() }
        return completedResults
    }

    // MARK: - Local Host Operations

    func updateRoomLocal(_ mutation: RA2LobbyRoomUpdateMutation) -> RA2RoomStateSnapshot {
        condition.lock()
        applyRoomMutationLocked(mutation)
        rev += 1
        let snap = buildSnapshotLocked(forClientId: hostClientId)
        condition.broadcast()
        condition.unlock()
        notifyStateChanged(snap)
        return snap
    }

    func startMatchLocal() throws {
        let mapData: Data
        let spawnerData: Data

        condition.lock()
        if status == .inGame {
            condition.unlock()
            throw RA2LobbyError.invalidConfiguration("A match is already in progress.")
        }

        let currentSlots = slots
        let currentSettings = settings
        let currentMode = networkMode
        let currentTunnelIP = tunnelIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentUDPPort = udpPort

        let unready = currentSlots.compactMap { s -> String? in
            guard s.kind == .human, !s.isHost, !s.ready else { return nil }
            return s.name ?? s.clientId ?? "Slot \(s.slot)"
        }
        if !unready.isEmpty {
            condition.unlock()
            throw RA2LobbyError.notReady("Waiting for players to mark Ready: \(unready.joined(separator: ", ")).")
        }

        var preparedSlots: [RA2RoomSlot] = []
        preparedSlots.reserveCapacity(currentSlots.count)
        for var s in currentSlots {
            if s.kind == .human {
                let cid = s.clientId ?? ""
                if let rec = clients[cid] {
                    if (s.lanIP ?? "").isEmpty && !rec.ip.isEmpty {
                        s.lanIP = rec.ip
                    }
                    if (s.tunnelIPFormat ?? "").isEmpty {
                        s.tunnelIPFormat = rec.tunnelIPFormat
                    }
                    s.platform = rec.platform
                }
                if s.isHost && (s.lanIP ?? "").isEmpty {
                    s.lanIP = currentTunnelIP.isEmpty ? "127.0.0.1" : currentTunnelIP
                }
            }
            preparedSlots.append(s)
        }
        condition.unlock()

        // Extract selected map + assemble/load spawner.xdp outside lock
        mapData = try loadMapData(named: currentSettings.mapName)
        spawnerData = try loadSpawnerData()

        let resolvedTunnelIP = currentTunnelIP.isEmpty
            ? (detectedLanIP.isEmpty ? "127.0.0.1" : detectedLanIP)
            : currentTunnelIP

        let buildResult = try RA2SpawnIniBuilder.buildRoomSpawnInis(.init(
            slots: preparedSlots,
            settings: currentSettings,
            networkMode: currentMode,
            tunnelIP: resolvedTunnelIP,
            tunnelPort: currentUDPPort
        ))

        if buildResult.humanCount >= 2 && currentMode == .tunnel {
            udpRelay.clearSessions()
        }

        let cmdPlain = "gamemd-spawn.exe -SPAWN"
        let cmdB64 = Data(cmdPlain.utf8).base64EncodedString()
        let mpB64 = mapData.base64EncodedString()
        let xdpB64 = spawnerData.base64EncodedString()

        var generatedJobs: [(String, QueuedLaunchJob)] = []
        generatedJobs.reserveCapacity(buildResult.entries.count)
        for entry in buildResult.entries {
            let spawnData = Data(entry.spawnIni.utf8)
            let shortHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(10)
            let jobId = "match-\(shortHex)"
            let rawFiles: [String: Data] = [
                "spawn.ini": spawnData,
                "mp.dat": mapData,
                "spawner.xdp": spawnerData
            ]
            let wireFiles: [String: String] = [
                "spawn.ini": spawnData.base64EncodedString(),
                "mp.dat": mpB64,
                "spawner.xdp": xdpB64
            ]
            let job = QueuedLaunchJob(
                jobId: jobId,
                cmdBase64: cmdB64,
                decodedCmd: cmdPlain,
                rawFiles: rawFiles,
                wireFilesBase64: wireFiles
            )
            generatedJobs.append((entry.clientId, job))
        }

        condition.lock()
        targetedJobs.removeAll()
        untargetedJobs.removeAll()
        for (cid, job) in generatedJobs {
            if cid.isEmpty || cid == "__default__" {
                untargetedJobs.append(job)
            } else {
                targetedJobs[cid, default: []].append(job)
            }
        }
        status = .inGame
        rev += 1
        let snap = buildSnapshotLocked(forClientId: hostClientId)
        condition.broadcast()
        condition.unlock()

        updateBonjourTXTRecord(from: snap)
        notifyStateChanged(snap)
    }

    func claimLaunchJobLocal(forClientId cid: String) -> QueuedLaunchJob? {
        condition.lock()
        var claimed: QueuedLaunchJob?
        if var list = targetedJobs[cid], !list.isEmpty {
            claimed = list.removeFirst()
            if list.isEmpty {
                targetedJobs.removeValue(forKey: cid)
            } else {
                targetedJobs[cid] = list
            }
            rev += 1
            condition.broadcast()
        }
        let snap = buildSnapshotLocked(forClientId: hostClientId)
        condition.unlock()
        if claimed != nil {
            notifyStateChanged(snap)
        }
        return claimed
    }

    func recordHostMatchDoneLocal(jobId: String, exitCode: Int32, userDir: String) {
        let (_, hasStats) = RA2BridgeWireContract.buildDoneRequestBody(exitCode: exitCode, userDir: userDir)
        let statsURL = URL(fileURLWithPath: userDir, isDirectory: true).appendingPathComponent("stats.dmp")
        let statsSize = (try? Data(contentsOf: statsURL).count) ?? 0
        recordDoneInternal(jobId: jobId, rc: exitCode, statsLen: hasStats ? statsSize : 0)
    }

    // MARK: - HTTP Request Routing

    private func handleHTTPRequest(_ req: HTTPRequest) -> (statusCode: Int, body: [String: Any], noContent: Bool) {
        if req.method == "GET" && req.path == "/api/health" {
            let rStats = udpRelay.stats()
            condition.lock()
            let curStatus = status.rawValue
            let curRev = rev
            let curRoomId = roomId
            let doneCount = completedResults.count
            condition.unlock()
            return (200, [
                "ok": true,
                "transport": "http",
                "protocol_version": 1,
                "room_id": curRoomId,
                "status": curStatus,
                "rev": curRev,
                "completed_jobs": doneCount,
                "udp_tunnel_port": Int(rStats.boundPort),
                "udp_packets_received": rStats.packetsReceived,
                "udp_packets_forwarded": rStats.packetsForwarded,
                "udp_packets_queued_initially": rStats.packetsQueuedInitially,
                "udp_packets_dropped": rStats.packetsDropped
            ], false)
        }

        if req.method == "GET" && req.path == "/api/room/info" {
            condition.lock()
            var info = buildDiscoveryBeaconLocked()
            condition.unlock()
            info["ok"] = true
            return (200, info, false)
        }

        if !isAuthorized(req) {
            return (401, ["ok": false, "error": "unauthorized"], false)
        }

        switch (req.method, req.path) {
        case ("POST", "/api/room/join"):
            return handleRoomJoin(req)
        case ("POST", "/api/room/ready"):
            return handleRoomReady(req)
        case ("POST", "/api/room/leave"):
            return handleRoomLeave(req)
        case ("GET", "/api/room/state"):
            return handleRoomState(req)
        case ("GET", "/api/room/map-preview"):
            return handleRoomMapPreview(req)
        case ("POST", "/api/room/update"):
            return handleRoomUpdate(req)
        case ("POST", "/api/room/start"):
            return handleRoomStart(req)
        case ("GET", "/api/launch"):
            return handleLaunchPoll(req)
        default:
            if req.method == "POST" && req.path.hasPrefix("/api/done/") {
                let jobId = String(req.path.dropFirst("/api/done/".count))
                return handlePostDone(jobId: jobId, req: req)
            }
            return (404, ["ok": false, "error": "not_found"], false)
        }
    }

    private func isAuthorized(_ req: HTTPRequest) -> Bool {
        let tok = config.token
        if tok.isEmpty { return true }
        if let auth = req.header("Authorization"), auth == "Bearer \(tok)" {
            return true
        }
        if let xtok = req.header("X-Token"), xtok == tok {
            return true
        }
        return false
    }

    private func handleRoomJoin(_ req: HTTPRequest) -> (Int, [String: Any], Bool) {
        guard let json = parseJSONObject(req.body) else {
            return (400, ["ok": false, "error": "bad_json"], false)
        }
        let rawClientId = ((json["client_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawClientId.isEmpty else {
            return (400, ["ok": false, "error": "missing_client_id"], false)
        }
        let rawName = ((json["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPlat = ((json["platform"] as? String) ?? "ipad")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let platform = rawPlat.isEmpty ? "ipad" : rawPlat
        let isWin = (platform == "win" || platform == "windows")
        let cleanIP = normalizeClientIP(req.clientIP)
        let now = Date().timeIntervalSince1970

        condition.lock()
        var rec = clients[rawClientId]
        let playerId = rec?.playerId ?? "P\(nextPlayerNumber)"
        if rec == nil {
            nextPlayerNumber += 1
        }
        let displayName = rawName.isEmpty ? (rec?.name ?? playerId) : String(rawName.prefix(24))
        rec = ClientRecord(
            clientId: rawClientId,
            playerId: playerId,
            name: displayName,
            platform: platform,
            ip: cleanIP.isEmpty ? (rec?.ip ?? "") : cleanIP,
            interactive: true,
            autoReady: false,
            tunnelIPFormat: isWin ? "uint32" : "dotted",
            lastSeen: now
        )
        clients[rawClientId] = rec

        let isHostClient = (rawClientId == hostClientId)
        if let existingIdx = slots.firstIndex(where: { $0.kind == .human && $0.clientId == rawClientId }) {
            slots[existingIdx].name = displayName
            slots[existingIdx].platform = platform
            slots[existingIdx].online = true
            slots[existingIdx].lanIP = rec?.ip
            slots[existingIdx].tunnelIPFormat = rec?.tunnelIPFormat
            if isHostClient {
                slots[existingIdx].isHost = true
                slots[existingIdx].ready = true
            }
        } else {
            guard let seatIdx = findAvailableSeatIndexLocked() else {
                condition.unlock()
                return (409, ["ok": false, "error": "room_full"], false)
            }
            let baseSide = RA2LobbyCatalog.defaultSlotSides[seatIdx]
            let assignedColor = chooseAvailableColorLocked(forSeatIndex: seatIdx)
            slots[seatIdx] = RA2RoomSlot(
                slot: seatIdx + 1,
                kind: .human,
                clientId: rawClientId,
                playerId: playerId,
                name: displayName,
                platform: platform,
                isHost: isHostClient,
                ready: isHostClient,
                autoReady: false,
                online: true,
                difficulty: nil,
                side: baseSide,
                color: assignedColor,
                pos: "",
                team: 0,
                lanIP: rec?.ip,
                tunnelIPFormat: rec?.tunnelIPFormat
            )
            slotManuallyEdited[seatIdx] = false
        }

        rev += 1
        let guestSnap = buildSnapshotLocked(forClientId: rawClientId)
        let hostSnap = buildSnapshotLocked(forClientId: hostClientId)
        condition.broadcast()
        condition.unlock()

        updateBonjourTXTRecord(from: hostSnap)
        notifyStateChanged(hostSnap)
        return (200, guestSnap.toJSON(), false)
    }

    private func handleRoomReady(_ req: HTTPRequest) -> (Int, [String: Any], Bool) {
        guard let json = parseJSONObject(req.body) else {
            return (400, ["ok": false, "error": "bad_json"], false)
        }
        let cid = ((json["client_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else {
            return (400, ["ok": false, "error": "missing_client_id"], false)
        }
        let readyFlag = (json["ready"] as? Bool) ?? false

        condition.lock()
        guard let seatIdx = slots.firstIndex(where: { $0.kind == .human && $0.clientId == cid }) else {
            condition.unlock()
            return (404, ["ok": false, "error": "client_not_in_room"], false)
        }
        if var rec = clients[cid] {
            rec.lastSeen = Date().timeIntervalSince1970
            let ip = normalizeClientIP(req.clientIP)
            if !ip.isEmpty { rec.ip = ip }
            clients[cid] = rec
            slots[seatIdx].lanIP = rec.ip
        }
        slots[seatIdx].ready = slots[seatIdx].isHost ? true : readyFlag
        slots[seatIdx].online = true
        rev += 1
        let guestSnap = buildSnapshotLocked(forClientId: cid)
        let hostSnap = buildSnapshotLocked(forClientId: hostClientId)
        condition.broadcast()
        condition.unlock()

        notifyStateChanged(hostSnap)
        return (200, guestSnap.toJSON(), false)
    }

    private func handleRoomLeave(_ req: HTTPRequest) -> (Int, [String: Any], Bool) {
        guard let json = parseJSONObject(req.body) else {
            return (400, ["ok": false, "error": "bad_json"], false)
        }
        let cid = ((json["client_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else {
            return (400, ["ok": false, "error": "missing_client_id"], false)
        }

        condition.lock()
        var changed = false
        for idx in 0..<slots.count {
            if slots[idx].kind == .human && slots[idx].clientId == cid && !slots[idx].isHost {
                slots[idx] = RA2RoomSlot.emptySlot(number: idx + 1)
                slotManuallyEdited[idx] = false
                changed = true
            }
        }
        if targetedJobs.removeValue(forKey: cid) != nil {
            changed = true
        }
        if clients.removeValue(forKey: cid) != nil {
            changed = true
        }
        if changed {
            rev += 1
            condition.broadcast()
        }
        let hostSnap = buildSnapshotLocked(forClientId: hostClientId)
        condition.unlock()

        if changed {
            updateBonjourTXTRecord(from: hostSnap)
            notifyStateChanged(hostSnap)
        }
        return (200, ["ok": true], false)
    }

    private func handleRoomState(_ req: HTTPRequest) -> (Int, [String: Any], Bool) {
        let cid = (req.queryItems["client_id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sinceRev = req.queryItems["since_rev"].flatMap { Int($0) }
        let rawTimeout = req.queryItems["timeout"].flatMap { Double($0) } ?? 0.0
        let clampedTimeout = min(max(rawTimeout, 0.0), 15.0)
        let cleanIP = normalizeClientIP(req.clientIP)

        condition.lock()
        if !cid.isEmpty, var rec = clients[cid] {
            rec.lastSeen = Date().timeIntervalSince1970
            if !cleanIP.isEmpty { rec.ip = cleanIP }
            clients[cid] = rec
            if let idx = slots.firstIndex(where: { $0.kind == .human && $0.clientId == cid }) {
                slots[idx].online = true
                if !cleanIP.isEmpty { slots[idx].lanIP = cleanIP }
            }
        }

        if let targetRev = sinceRev, clampedTimeout > 0, rev == targetRev {
            let deadline = Date().addingTimeInterval(clampedTimeout)
            while running && rev == targetRev {
                if !condition.wait(until: deadline) {
                    break
                }
            }
        }

        let snap = buildSnapshotLocked(forClientId: cid.isEmpty ? hostClientId : cid)
        condition.unlock()
        return (200, snap.toJSON(), false)
    }

    private func handleRoomMapPreview(_ req: HTTPRequest) -> (Int, [String: Any], Bool) {
        let queryMap = (req.queryItems["map"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let targetMap: String
        if !queryMap.isEmpty {
            targetMap = queryMap
        } else {
            condition.lock()
            targetMap = settings.mapName
            condition.unlock()
        }

        let trimmed = targetMap.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..")
        else {
            return (404, ["ok": false, "error": "preview_unavailable"], false)
        }

        guard let previewINI = extractLocalMapPreviewINI(named: trimmed) else {
            return (404, ["ok": false, "error": "preview_unavailable"], false)
        }
        return (200, [
            "ok": true,
            "map_name": trimmed,
            "preview_ini": previewINI
        ], false)
    }

    private func handleRoomUpdate(_ req: HTTPRequest) -> (Int, [String: Any], Bool) {
        guard let json = parseJSONObject(req.body) else {
            return (400, ["ok": false, "error": "bad_json"], false)
        }

        var mutation = RA2LobbyRoomUpdateMutation()
        if let rn = json["room_name"] as? String {
            mutation.roomName = rn
        }
        if let nmRaw = (json["network_mode"] as? String)?.lowercased(),
           let nm = RA2LobbyNetworkMode(rawValue: nmRaw)
        {
            mutation.networkMode = nm
        }
        if let tip = json["tunnel_ip"] as? String {
            mutation.tunnelIP = tip
        }
        if let settingsObj = json["settings"] as? [String: Any] {
            mutation.settings = RA2RoomMatchSettings.fromJSON(settingsObj)
        }
        if let rawSlots = json["slots"] as? [[String: Any]] {
            var parsedSlots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
            for (idx, item) in rawSlots.enumerated() {
                let s = RA2RoomSlot.fromJSON(item, fallbackSlot: idx + 1)
                if s.slot >= 1 && s.slot <= 8 {
                    parsedSlots[s.slot - 1] = s
                }
            }
            mutation.slots = parsedSlots
        }

        let snap = updateRoomLocal(mutation)
        updateBonjourTXTRecord(from: snap)
        return (200, snap.toJSON(), false)
    }

    private func handleRoomStart(_ req: HTTPRequest) -> (Int, [String: Any], Bool) {
        _ = req
        do {
            try startMatchLocal()
            let snap = snapshot(forClientId: hostClientId)
            return (200, [
                "ok": true,
                "room_id": snap.roomId,
                "status": snap.status.rawValue,
                "rev": snap.rev,
                "human_count": snap.humanCount,
                "ai_count": snap.aiCount
            ], false)
        } catch RA2LobbyError.notReady(let msg) {
            return (409, ["ok": false, "error": "not_ready", "detail": msg], false)
        } catch let err as RA2LobbyError {
            return (400, ["ok": false, "error": "invalid_room_start", "detail": err.localizedDescription], false)
        } catch {
            return (500, ["ok": false, "error": "start_failed", "detail": error.localizedDescription], false)
        }
    }

    private func handleLaunchPoll(_ req: HTTPRequest) -> (Int, [String: Any], Bool) {
        let rawTimeout = req.queryItems["timeout"].flatMap { Double($0) } ?? 25.0
        let timeout = min(max(rawTimeout, 0.1), 55.0)
        let rawTarget = (req.queryItems["target"] ?? req.queryItems["client_id"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = (req.queryItems["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPlat = (req.queryItems["platform"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawBink = (req.queryItems["binkw64"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ua = (req.header("User-Agent") ?? "").lowercased()
        let cleanIP = normalizeClientIP(req.clientIP)

        let isWin = ua.contains("powershell")
            || rawPlat == "win"
            || rawPlat == "windows"
            || rawBink == "1"
            || rawBink == "true"
            || rawBink == "yes"
            || rawTarget.lowercased().hasPrefix("win")

        let resolvedPlat = isWin ? "win" : (rawPlat.isEmpty ? "client" : rawPlat)
        let resolvedClientId = rawTarget.isEmpty
            ? "\(resolvedPlat)@\(cleanIP.isEmpty ? "local" : cleanIP)"
            : rawTarget

        var didMutateRoom = false
        var hostSnapForNotify: RA2RoomStateSnapshot?

        condition.lock()
        let now = Date().timeIntervalSince1970
        var rec = clients[resolvedClientId]
        let isAlreadyInteractive = rec?.interactive ?? false

        if var existing = rec {
            if !rawName.isEmpty { existing.name = String(rawName.prefix(24)) }
            if !cleanIP.isEmpty { existing.ip = cleanIP }
            if isWin {
                existing.platform = "win"
                existing.tunnelIPFormat = "uint32"
            }
            existing.lastSeen = now
            clients[resolvedClientId] = existing
            rec = existing
        } else {
            let pid = "P\(nextPlayerNumber)"
            nextPlayerNumber += 1
            let displayName = rawName.isEmpty ? resolvedClientId : String(rawName.prefix(24))
            let created = ClientRecord(
                clientId: resolvedClientId,
                playerId: pid,
                name: displayName,
                platform: resolvedPlat,
                ip: cleanIP,
                interactive: false,
                autoReady: true,
                tunnelIPFormat: isWin ? "uint32" : "dotted",
                lastSeen: now
            )
            clients[resolvedClientId] = created
            rec = created
        }

        // Headless pollers (such as Windows `ra2ol_win_client.ps1` polling `/api/launch?platform=win`)
        // that never called `/api/room/join` are auto-seated with `ready = true` (`autoReady = true`).
        if !isAlreadyInteractive,
           let clientRec = rec,
           !slots.contains(where: { $0.kind == .human && $0.clientId == resolvedClientId })
        {
            if let seatIdx = findAvailableSeatIndexLocked() {
                let assignedColor = chooseAvailableColorLocked(forSeatIndex: seatIdx)
                slots[seatIdx] = RA2RoomSlot(
                    slot: seatIdx + 1,
                    kind: .human,
                    clientId: resolvedClientId,
                    playerId: clientRec.playerId,
                    name: clientRec.name,
                    platform: clientRec.platform,
                    isHost: false,
                    ready: true,
                    autoReady: true,
                    online: true,
                    difficulty: nil,
                    side: RA2LobbyCatalog.defaultSlotSides[seatIdx],
                    color: assignedColor,
                    pos: "",
                    team: 0,
                    lanIP: clientRec.ip,
                    tunnelIPFormat: clientRec.tunnelIPFormat
                )
                slotManuallyEdited[seatIdx] = false
                rev += 1
                didMutateRoom = true
                hostSnapForNotify = buildSnapshotLocked(forClientId: hostClientId)
                condition.broadcast()
            }
        }
        condition.unlock()

        if didMutateRoom, let snap = hostSnapForNotify {
            updateBonjourTXTRecord(from: snap)
            notifyStateChanged(snap)
        }

        let deadline = Date().addingTimeInterval(timeout)
        var claimedJob: QueuedLaunchJob?
        var postClaimSnap: RA2RoomStateSnapshot?

        condition.lock()
        while running {
            if var list = targetedJobs[resolvedClientId], !list.isEmpty {
                claimedJob = list.removeFirst()
                if list.isEmpty {
                    targetedJobs.removeValue(forKey: resolvedClientId)
                } else {
                    targetedJobs[resolvedClientId] = list
                }
                break
            } else if rawTarget.isEmpty, !untargetedJobs.isEmpty {
                claimedJob = untargetedJobs.removeFirst()
                break
            }
            if !condition.wait(until: deadline) {
                break
            }
        }

        if claimedJob != nil {
            rev += 1
            postClaimSnap = buildSnapshotLocked(forClientId: hostClientId)
            condition.broadcast()
        }
        condition.unlock()

        if let snap = postClaimSnap {
            updateBonjourTXTRecord(from: snap)
            notifyStateChanged(snap)
        }

        if let job = claimedJob {
            return (200, job.toWireJSON(), false)
        }
        return (204, [:], true)
    }

    private func handlePostDone(jobId: String, req: HTTPRequest) -> (Int, [String: Any], Bool) {
        guard RA2BridgeWireContract.isValidJobId(jobId, maxLength: 128),
              let json = parseJSONObject(req.body)
        else {
            return (400, ["ok": false, "error": "bad_done_payload"], false)
        }
        let rc = Int32((json["rc"] as? NSNumber)?.intValue ?? 0)
        let statsB64 = (json["stats_dmp"] as? String) ?? (json["stats.dmp"] as? String) ?? ""
        let statsLen = statsB64.isEmpty ? 0 : (RA2BridgeWireContract.decodeStrictBase64(statsB64)?.count ?? 0)

        recordDoneInternal(jobId: jobId, rc: rc, statsLen: statsLen)
        return (200, [
            "ok": true,
            "job_id": jobId,
            "rc": Int(rc),
            "stats_len": statsLen
        ], false)
    }

    private func recordDoneInternal(jobId: String, rc: Int32, statsLen: Int) {
        condition.lock()
        completedResults[jobId] = MatchResultRecord(
            jobId: jobId,
            rc: rc,
            statsBytesCount: statsLen,
            ok: (rc == 0 && statsLen > 0)
        )
        status = .waiting
        for idx in 0..<slots.count where slots[idx].kind == .human {
            if slots[idx].isHost || slots[idx].autoReady {
                slots[idx].ready = true
            } else {
                slots[idx].ready = false
            }
        }
        rev += 1
        let snap = buildSnapshotLocked(forClientId: hostClientId)
        condition.broadcast()
        condition.unlock()

        updateBonjourTXTRecord(from: snap)
        notifyStateChanged(snap)
    }

    // MARK: - Room State Helpers (Locked)

    private func findAvailableSeatIndexLocked() -> Int? {
        if let emptyIdx = slots.firstIndex(where: { $0.kind == .empty }) {
            return emptyIdx
        }
        for idx in stride(from: slots.count - 1, through: 0, by: -1) {
            if slots[idx].kind == .ai && !slotManuallyEdited[idx] {
                return idx
            }
        }
        return nil
    }

    private func chooseAvailableColorLocked(forSeatIndex seatIdx: Int) -> Int {
        let baseColor = RA2LobbyCatalog.defaultSlotColors[seatIdx]
        var usedColors: Set<Int> = []
        for (idx, s) in slots.enumerated() where idx != seatIdx && (s.kind == .human || s.kind == .ai) {
            usedColors.insert(min(max(s.color, 0), 7))
        }
        if !usedColors.contains(baseColor) {
            return baseColor
        }
        return (0..<8).first(where: { !usedColors.contains($0) }) ?? baseColor
    }

    private func applyRoomMutationLocked(_ mutation: RA2LobbyRoomUpdateMutation) {
        if let rn = mutation.roomName {
            let trimmed = rn.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                roomName = String(trimmed.prefix(40))
            }
        }
        if let nm = mutation.networkMode {
            networkMode = nm
        }
        if let tip = mutation.tunnelIP {
            let trimmed = tip.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                tunnelIP = trimmed
                if let hostIdx = slots.firstIndex(where: { $0.kind == .human && $0.isHost }) {
                    slots[hostIdx].lanIP = trimmed
                }
            }
        }
        if let newSettings = mutation.settings {
            settings = newSettings
        }
        if let incomingSlots = mutation.slots, incomingSlots.count == 8 {
            var updatedSlots = slots
            for idx in 0..<8 {
                let inc = incomingSlots[idx]
                let prev = slots[idx]
                switch inc.kind {
                case .empty:
                    if prev.kind == .human && prev.isHost {
                        updatedSlots[idx].side = min(max(inc.side, 0), 10)
                        updatedSlots[idx].color = min(max(inc.color, 0), 7)
                        updatedSlots[idx].pos = RA2RoomSlot.normalizePos(inc.pos)
                        updatedSlots[idx].team = min(max(inc.team, 0), 4)
                    } else {
                        var empty = RA2RoomSlot.emptySlot(number: idx + 1)
                        empty.side = min(max(inc.side, 0), 10)
                        empty.color = min(max(inc.color, 0), 7)
                        empty.pos = RA2RoomSlot.normalizePos(inc.pos)
                        empty.team = min(max(inc.team, 0), 4)
                        updatedSlots[idx] = empty
                        slotManuallyEdited[idx] = true
                    }
                case .closed:
                    if prev.kind == .human && prev.isHost {
                        continue
                    }
                    if prev.kind == .human, let kickedCid = prev.clientId, !kickedCid.isEmpty {
                        targetedJobs.removeValue(forKey: kickedCid)
                        clients.removeValue(forKey: kickedCid)
                    }
                    var closed = RA2RoomSlot.closedSlot(number: idx + 1)
                    closed.side = min(max(inc.side, 0), 10)
                    closed.color = min(max(inc.color, 0), 7)
                    closed.pos = RA2RoomSlot.normalizePos(inc.pos)
                    closed.team = min(max(inc.team, 0), 4)
                    updatedSlots[idx] = closed
                    slotManuallyEdited[idx] = true
                case .ai:
                    if prev.kind == .human && prev.isHost {
                        continue
                    }
                    let diff = min(max(inc.difficulty ?? 2, 0), 2)
                    var ai = RA2RoomSlot.aiSlot(
                        number: idx + 1,
                        difficulty: diff,
                        side: min(max(inc.side, 0), 10),
                        color: min(max(inc.color, 0), 7)
                    )
                    ai.pos = RA2RoomSlot.normalizePos(inc.pos)
                    ai.team = min(max(inc.team, 0), 4)
                    if prev.kind != .ai || prev.difficulty != ai.difficulty {
                        slotManuallyEdited[idx] = true
                    }
                    updatedSlots[idx] = ai
                case .human:
                    let cid = inc.clientId ?? prev.clientId ?? ""
                    let rec = clients[cid]
                    let isHostSlot = (cid == hostClientId) || prev.isHost
                    let autoReady = rec?.autoReady ?? prev.autoReady
                    let ready = isHostSlot ? true : (prev.clientId == cid ? prev.ready : autoReady)
                    updatedSlots[idx] = RA2RoomSlot(
                        slot: idx + 1,
                        kind: .human,
                        clientId: cid,
                        playerId: rec?.playerId ?? prev.playerId ?? "P\(idx + 1)",
                        name: rec?.name ?? inc.name ?? prev.name ?? "Player\(idx + 1)",
                        platform: rec?.platform ?? inc.platform ?? prev.platform ?? "ipad",
                        isHost: isHostSlot,
                        ready: ready,
                        autoReady: autoReady,
                        online: true,
                        difficulty: nil,
                        side: min(max(inc.side, 0), 10),
                        color: min(max(inc.color, 0), 7),
                        pos: RA2RoomSlot.normalizePos(inc.pos),
                        team: min(max(inc.team, 0), 4),
                        lanIP: rec?.ip ?? prev.lanIP,
                        tunnelIPFormat: rec?.tunnelIPFormat ?? prev.tunnelIPFormat
                    )
                }
            }
            slots = updatedSlots
        }
    }

    private func buildDiscoveryBeaconLocked() -> [String: Any] {
        let humans = slots.filter { $0.kind == .human }.count
        let ais = slots.filter { $0.kind == .ai }.count
        let closedCount = slots.filter { $0.kind == .closed }.count
        let maps = discoverLocalMaps()
        let mapTitle = maps.first(where: { $0.id.caseInsensitiveCompare(settings.mapName) == .orderedSame })?.label
            ?? settings.mapName
        return [
            "magic": "RA2BRIDGE_ROOM_V1",
            "protocol_version": 1,
            "adapter": "bridge",
            "room_id": roomId,
            "room_name": roomName,
            "host_name": hostName,
            "http_port": Int(httpPort),
            "use_https": false,
            "requires_token": !config.token.isEmpty,
            "map_name": mapTitle,
            "human_count": humans,
            "ai_count": ais,
            "max_slots": max(1, 8 - closedCount),
            "status": status.rawValue,
            "rev": rev
        ]
    }

    private func buildSnapshotLocked(forClientId cid: String) -> RA2RoomStateSnapshot {
        let maps = discoverLocalMaps()
        if !maps.contains(where: { $0.id.caseInsensitiveCompare(settings.mapName) == .orderedSame }),
           let firstMap = maps.first
        {
            settings.mapName = firstMap.id
        }
        let pending = !(targetedJobs[cid]?.isEmpty ?? true)
        let ifaces = RA2LANInterfaceEnumerator.enumerateIPv4Interfaces()
        let primaryIP = ifaces.first?.ip ?? detectedLanIP
        if !primaryIP.isEmpty {
            detectedLanIP = primaryIP
        }
        return RA2RoomStateSnapshot(
            rev: rev,
            roomId: roomId,
            roomName: roomName,
            hostName: hostName,
            hostClientId: hostClientId,
            status: status,
            networkMode: networkMode,
            detectedLanIP: detectedLanIP,
            availableLanIPs: ifaces,
            tunnelIP: tunnelIP,
            httpPort: httpPort,
            udpPort: udpPort,
            useHTTPS: false,
            requiresToken: !config.token.isEmpty,
            maps: maps,
            settings: settings,
            slots: slots,
            pendingLaunchForClient: pending,
            serverHostAddress: tunnelIP
        )
    }

    private func notifyStateChanged(_ snapshot: RA2RoomStateSnapshot) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(snapshot)
        }
    }

    // MARK: - Asset & MIX Discovery (Maps & spawner.xdp)

    /// Returns the game asset directories (and any `Maps/` or `maps/` subfolders) while
    /// intentionally excluding `config.userDirectory` when separate so runtime match files
    /// (`userDirectory/mp.dat` and `userDirectory/spawner.xdp`) never self-pollute future matches.
    private func assetSearchDirectories() -> [URL] {
        var dirs: [URL] = []
        var seen: Set<String> = []
        func appendIfDirectory(_ url: URL) {
            let std = url.standardizedFileURL.path
            guard !seen.contains(std) else { return }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: std, isDirectory: &isDir), isDir.boolValue {
                seen.insert(std)
                dirs.append(URL(fileURLWithPath: std, isDirectory: true))
            }
        }

        let baseDirs = config.assetDirectories.isEmpty ? [config.userDirectory] : config.assetDirectories
        for dir in baseDirs {
            appendIfDirectory(dir)
            appendIfDirectory(dir.appendingPathComponent("Maps", isDirectory: true))
            appendIfDirectory(dir.appendingPathComponent("maps", isDirectory: true))
        }
        return dirs
    }

    func discoverLocalMaps() -> [RA2LobbyMapItem] {
        let fm = FileManager.default
        var looseMaps: [RA2LobbyMapItem] = []
        var seenIds: Set<String> = []

        for dir in assetSearchDirectories() {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in entries.sorted() {
                let low = name.lowercased()
                guard low == "mp.dat" || low.hasSuffix(".map") || low.hasSuffix(".yrm") else {
                    continue
                }
                let fileURL = dir.appendingPathComponent(name)
                guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                      (attrs[.type] as? FileAttributeType) == .typeRegular,
                      let size = (attrs[.size] as? NSNumber)?.intValue,
                      size > 0
                else {
                    continue
                }
                let canonicalId = (low == "mp.dat") ? "mp.dat" : name
                let dedupKey = canonicalId.lowercased()
                guard !seenIds.contains(dedupKey) else { continue }
                seenIds.insert(dedupKey)
                looseMaps.append(RA2MixCatalog.inspectLooseMapFile(at: fileURL, canonicalId: canonicalId))
            }
        }

        looseMaps.sort { a, b in
            if a.id.lowercased() == "mp.dat" { return true }
            if b.id.lowercased() == "mp.dat" { return false }
            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }

        let mixMaps = config.mixCatalog.officialMaps(in: config.assetDirectories)
        var combined = looseMaps
        for item in mixMaps {
            let dedupKey = item.id.lowercased()
            if !seenIds.contains(dedupKey) {
                seenIds.insert(dedupKey)
                combined.append(item)
            }
        }

        if combined.isEmpty {
            combined.append(RA2LobbyMapItem(
                id: "mp.dat",
                label: "Default Map (mp.dat)",
                filePath: nil
            ))
        }
        return combined
    }

    func decodeLocalMapPreview(named mapName: String) -> RA2DecodedMapPreview? {
        guard let raw = try? loadMapData(named: mapName), !raw.isEmpty else {
            return nil
        }
        return RA2MapPreviewExtractor.decodePreview(fromMapData: raw)
    }

    func extractLocalMapPreviewINI(named mapName: String) -> String? {
        let cacheSig = localMapSignature(named: mapName)
        previewCacheLock.lock()
        if let hit = cachedPreviewINIByKey[cacheSig] {
            previewCacheLock.unlock()
            return hit
        }
        previewCacheLock.unlock()

        guard let raw = try? loadMapData(named: mapName),
              let ini = RA2MapPreviewExtractor.extractPreviewINI(fromMapData: raw)
        else {
            return nil
        }

        previewCacheLock.lock()
        if cachedPreviewINIByKey.count >= 64 {
            cachedPreviewINIByKey.removeAll()
        }
        cachedPreviewINIByKey[cacheSig] = ini
        previewCacheLock.unlock()
        return ini
    }

    private func localMapSignature(named mapName: String) -> String {
        let clean = mapName.trimmingCharacters(in: .whitespacesAndNewlines)
        for dir in assetSearchDirectories() {
            if let url = locateCaseInsensitive(clean, in: dir),
               let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            {
                let sz = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let mt = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
                return "loose|\(url.path)|\(sz)|\(mt)"
            }
        }
        return "mix|\(clean.lowercased())"
    }

    private func loadMapData(named mapName: String) throws -> Data {
        let wanted = mapName.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetName = wanted.isEmpty ? "mp.dat" : wanted

        // 1. Direct path check if full path was supplied
        if targetName.contains("/"),
           FileManager.default.isReadableFile(atPath: targetName),
           let raw = try? Data(contentsOf: URL(fileURLWithPath: targetName)),
           !raw.isEmpty
        {
            return raw
        }

        // 2. Loose custom map file in Documents/RA2/ (or Maps/)
        for dir in assetSearchDirectories() {
            if let fileURL = locateCaseInsensitive(targetName, in: dir),
               let raw = try? Data(contentsOf: fileURL),
               !raw.isEmpty
            {
                return raw
            }
        }

        // 3. Official map inside multimd.mix / expand*.mix / multi.mix
        if let mixData = config.mixCatalog.extractMapData(named: targetName, in: config.assetDirectories),
           !mixData.isEmpty
        {
            return mixData
        }

        // 4. Default "mp.dat" fallback -> pick first available map from loose files or MIX catalog
        if targetName.lowercased() == "mp.dat" {
            for item in discoverLocalMaps() where item.id.lowercased() != "mp.dat" {
                if let path = item.filePath,
                   let raw = try? Data(contentsOf: URL(fileURLWithPath: path)),
                   !raw.isEmpty
                {
                    return raw
                }
                if let mixData = config.mixCatalog.extractMapData(named: item.id, in: config.assetDirectories),
                   !mixData.isEmpty
                {
                    return mixData
                }
            }
            throw RA2LobbyError.assetsUnavailable(
                "No multiplayer maps were found in Documents/RA2. Import multimd.mix, multi.mix, and langmd.mix (or place a custom .map / .yrm file in Documents/RA2)."
            )
        }

        throw RA2LobbyError.assetsUnavailable(
            "Selected map '\(targetName)' could not be found in Documents/RA2 or in multimd.mix / multi.mix."
        )
    }

    private func loadSpawnerData() throws -> Data {
        let searchDirs = assetSearchDirectories()

        // 1. User override: explicit loose `spawner.xdp` placed in Documents/RA2/
        for dir in searchDirs {
            if let fileURL = locateCaseInsensitive("spawner.xdp", in: dir),
               let raw = try? Data(contentsOf: fileURL),
               !raw.isEmpty
            {
                return raw
            }
        }

        // 2. Deterministic YR 1.001 assembly from Documents/RA2/ra2md.mix -> localmd.mix -> rulesmd.ini
        if let assembled = config.mixCatalog.assembledSpawnerXDP(in: config.assetDirectories),
           !assembled.isEmpty
        {
            return assembled
        }

        // 3. Loose `rulesmd.ini` fallback if someone unpacked archives without `ra2md.mix`
        for dir in searchDirs {
            if let rulesURL = locateCaseInsensitive("rulesmd.ini", in: dir),
               let rawRules = try? Data(contentsOf: rulesURL),
               let assembled = RA2SpawnerXDPAssembler.assembleYR1001SpawnerXDP(fromRulesMD: rawRules),
               !assembled.isEmpty
            {
                return assembled
            }
        }

        // 4. Lightweight test-fixture fallback (`spawner2.xdp`) ONLY when `ra2md.mix` is absent
        let hasRA2MDMix = searchDirs.contains { locateCaseInsensitive("ra2md.mix", in: $0) != nil }
        if !hasRA2MDMix {
            for dir in searchDirs {
                if let fileURL = locateCaseInsensitive("spawner2.xdp", in: dir),
                   let raw = try? Data(contentsOf: fileURL),
                   !raw.isEmpty
                {
                    return raw
                }
            }
        }

        throw RA2LobbyError.assetsUnavailable(
            "Could not load spawner.xdp or assemble it from ra2md.mix. Verify that ra2md.mix is imported into Documents/RA2."
        )
    }

    private func locateCaseInsensitive(_ fileName: String, in dir: URL) -> URL? {
        let fm = FileManager.default
        let exact = dir.appendingPathComponent(fileName)
        if let attrs = try? fm.attributesOfItem(atPath: exact.path),
           (attrs[.type] as? FileAttributeType) == .typeRegular,
           ((attrs[.size] as? NSNumber)?.intValue ?? 0) > 0
        {
            return exact
        }
        guard let entries = try? fm.contentsOfDirectory(atPath: dir.path),
              let match = entries.first(where: { $0.caseInsensitiveCompare(fileName) == .orderedSame })
        else {
            return nil
        }
        let url = dir.appendingPathComponent(match)
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              ((attrs[.size] as? NSNumber)?.intValue ?? 0) > 0
        else {
            return nil
        }
        return url
    }

    // MARK: - POSIX TCP Server & UDP Discovery Loops

    private static func bindTCPListener(
        bindAddress: String,
        preferredPort: Int32,
        allowFallback: Bool
    ) throws -> (fd: Int32, port: Int32) {
        guard preferredPort >= 0 && preferredPort <= 65535 else {
            throw RA2LobbyError.invalidConfiguration("HTTP port is out of range: \(preferredPort).")
        }
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw RA2LobbyError.networkError("Failed to create HTTP listening socket (errno=\(errno)).")
        }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        #if canImport(Darwin)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif

        func tryBind(_ port: Int32) -> Bool {
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            if bindAddress == "0.0.0.0" || bindAddress.isEmpty {
                addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            } else {
                var parsed = in_addr()
                if bindAddress.withCString({ inet_pton(AF_INET, $0, &parsed) }) == 1 {
                    addr.sin_addr = parsed
                } else {
                    addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
                }
            }
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }

        if !tryBind(preferredPort) {
            if allowFallback && preferredPort != 0 && tryBind(0) {
                // Ephemeral fallback succeeded
            } else {
                let err = errno
                close(fd)
                throw RA2LobbyError.networkError("Failed to bind room HTTP port \(preferredPort) (errno=\(err)).")
            }
        }

        guard listen(fd, 64) == 0 else {
            let err = errno
            close(fd)
            throw RA2LobbyError.networkError("HTTP listen failed (errno=\(err)).")
        }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gsRC = withUnsafeMutablePointer(to: &actualAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &actualLen)
            }
        }
        guard gsRC == 0 else {
            close(fd)
            throw RA2LobbyError.networkError("Failed to inspect bound HTTP listening port.")
        }
        return (fd, Int32(UInt16(bigEndian: actualAddr.sin_port)))
    }

    private static func bindUDPDiscoverySocket(
        bindAddress: String,
        preferredPort: Int32,
        allowFallback: Bool
    ) -> (fd: Int32, port: Int32)? {
        guard preferredPort >= 0 && preferredPort <= 65535 else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        func tryBind(_ port: Int32) -> Bool {
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            if bindAddress == "0.0.0.0" || bindAddress.isEmpty {
                addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            } else {
                var parsed = in_addr()
                if bindAddress.withCString({ inet_pton(AF_INET, $0, &parsed) }) == 1 {
                    addr.sin_addr = parsed
                } else {
                    addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
                }
            }
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }

        if !tryBind(preferredPort) {
            if !(allowFallback && preferredPort != 0 && tryBind(0)) {
                close(fd)
                return nil
            }
        }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gsRC = withUnsafeMutablePointer(to: &actualAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &actualLen)
            }
        }
        guard gsRC == 0 else {
            close(fd)
            return nil
        }
        return (fd, Int32(UInt16(bigEndian: actualAddr.sin_port)))
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            condition.lock()
            let active = running && (httpListenFD == listenFD)
            condition.unlock()
            if !active { break }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(listenFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                break
            }

            var addrCopy = clientAddr.sin_addr
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let clientIP: String
            if inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                clientIP = String(cString: ipBuf)
            } else {
                clientIP = "127.0.0.1"
            }

            connQueue.async { [weak self] in
                self?.serveConnection(fd: clientFD, clientIP: clientIP)
            }
        }
    }

    private func serveConnection(fd: Int32, clientIP: String) {
        defer { close(fd) }

        #if canImport(Darwin)
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var rtv = timeval(tv_sec: 15, tv_usec: 0)
        var wtv = timeval(tv_sec: 30, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wtv, socklen_t(MemoryLayout<timeval>.size))

        guard let request = readHTTPRequest(fd: fd, clientIP: clientIP) else {
            return
        }

        let (statusCode, jsonObj, noContent) = handleHTTPRequest(request)
        sendHTTPResponse(fd: fd, statusCode: statusCode, jsonObject: jsonObj, noContent: noContent)
    }

    private func readHTTPRequest(fd: Int32, clientIP: String) -> HTTPRequest? {
        let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        var headerEndRange: Range<Data.Index>?

        while headerEndRange == nil {
            if buffer.count > 32 * 1024 {
                return nil
            }
            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 {
                return nil
            }
            buffer.append(chunk, count: n)
            headerEndRange = buffer.range(of: headerTerminator)
        }

        guard let sepRange = headerEndRange else { return nil }
        let headerData = buffer.subdata(in: 0..<sepRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .isoLatin1) else {
            return nil
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            if let colonIdx = line.firstIndex(of: ":") {
                let name = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                headers[name] = val
            }
        }

        var contentLength = 0
        for (k, v) in headers where k.lowercased() == "content-length" {
            contentLength = max(0, Int(v) ?? 0)
        }
        if contentLength > 24 * 1024 * 1024 {
            return nil
        }

        var bodyData = Data(buffer[sepRange.upperBound...])
        while bodyData.count < contentLength {
            let need = min(chunk.count, contentLength - bodyData.count)
            let n = recv(fd, &chunk, need, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 {
                return nil
            }
            bodyData.append(chunk, count: n)
        }
        if bodyData.count > contentLength {
            bodyData = bodyData.subdata(in: 0..<contentLength)
        }

        let (path, queryItems) = Self.splitPathAndQuery(rawTarget)
        return HTTPRequest(
            method: method,
            rawTarget: rawTarget,
            path: path,
            queryItems: queryItems,
            headers: headers,
            body: bodyData,
            clientIP: clientIP
        )
    }

    private func sendHTTPResponse(fd: Int32, statusCode: Int, jsonObject: [String: Any], noContent: Bool) {
        let statusPhrase: String
        switch statusCode {
        case 200: statusPhrase = "OK"
        case 204: statusPhrase = "No Content"
        case 400: statusPhrase = "Bad Request"
        case 401: statusPhrase = "Unauthorized"
        case 404: statusPhrase = "Not Found"
        case 409: statusPhrase = "Conflict"
        case 503: statusPhrase = "Service Unavailable"
        default: statusPhrase = "HTTP Response"
        }

        let bodyData: Data
        if noContent || statusCode == 204 {
            bodyData = Data()
        } else {
            bodyData = (try? JSONSerialization.data(withJSONObject: jsonObject, options: [])) ?? Data("{}".utf8)
        }

        var headerLines = [
            "HTTP/1.1 \(statusCode) \(statusPhrase)",
            "Cache-Control: no-store",
            "Connection: close"
        ]
        if !noContent && statusCode != 204 {
            headerLines.append("Content-Type: application/json; charset=utf-8")
            headerLines.append("Content-Length: \(bodyData.count)")
        } else {
            headerLines.append("Content-Length: 0")
        }
        let headerBytes = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        _ = sendAll(fd: fd, data: headerBytes)
        if !bodyData.isEmpty {
            _ = sendAll(fd: fd, data: bodyData)
        }
    }

    private func sendAll(fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return true
            }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private func discoveryLoop(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            condition.lock()
            let active = running && (discoveryFD == fd)
            condition.unlock()
            if !active { break }

            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &senderAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(fd, base, raw.count, 0, sa, &senderLen)
                    }
                }
            }
            if n < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                break
            }
            guard n > 0 && n <= 1024 else { continue }
            let probeData = Data(bytes: buffer, count: n)
            guard let probeObj = (try? JSONSerialization.jsonObject(with: probeData, options: [])) as? [String: Any],
                  (probeObj["magic"] as? String) == "RA2BRIDGE_DISCOVER_V1"
            else {
                continue
            }

            condition.lock()
            let beaconObj = buildDiscoveryBeaconLocked()
            condition.unlock()

            guard let replyData = try? JSONSerialization.data(withJSONObject: beaconObj, options: []),
                  replyData.count <= 1400
            else {
                continue
            }

            replyData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = withUnsafePointer(to: &senderAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    // MARK: - Bonjour `_ra2bridge._tcp.` Advertising

    private func publishBonjourService(port: Int32) {
        condition.lock()
        let snap = buildSnapshotLocked(forClientId: hostClientId)
        let serviceName = "\(roomName) (\(roomId.suffix(4)))"
        condition.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.condition.lock()
            guard self.running else {
                self.condition.unlock()
                return
            }
            let oldSvc = self.netService
            let svc = NetService(
                domain: "local.",
                type: "_ra2bridge._tcp.",
                name: serviceName,
                port: port
            )
            self.netService = svc
            self.condition.unlock()

            oldSvc?.stop()
            Self.applyTXTRecord(to: svc, snapshot: snap)
            svc.publish(options: [])
        }
    }

    private func updateBonjourTXTRecord(from snapshot: RA2RoomStateSnapshot) {
        guard config.enableBonjour else { return }
        condition.lock()
        let svc = netService
        condition.unlock()
        guard let svc = svc else { return }
        DispatchQueue.main.async {
            Self.applyTXTRecord(to: svc, snapshot: snapshot)
        }
    }

    private static func applyTXTRecord(to svc: NetService, snapshot: RA2RoomStateSnapshot) {
        let txtDict: [String: Data] = [
            "room_id": Data(snapshot.roomId.utf8),
            "room_name": Data(String(snapshot.roomName.prefix(32)).utf8),
            "host_name": Data(String(snapshot.hostName.prefix(24)).utf8),
            "http_port": Data(String(snapshot.httpPort).utf8),
            "status": Data(snapshot.status.rawValue.utf8)
        ]
        _ = svc.setTXTRecord(NetService.data(fromTXTRecord: txtDict))
    }

    private func stopBonjourService() {
        condition.lock()
        let svc = netService
        netService = nil
        condition.unlock()

        guard let svc = svc else { return }
        let cleanup = {
            svc.stop()
        }
        if Thread.isMainThread {
            cleanup()
        } else {
            DispatchQueue.main.async(execute: cleanup)
        }
    }

    // MARK: - Utilities

    private func parseJSONObject(_ data: Data) -> [String: Any]? {
        if data.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]
    }

    private func normalizeClientIP(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("::ffff:") {
            return String(trimmed.dropFirst("::ffff:".count))
        }
        return trimmed
    }

    private static func splitPathAndQuery(_ rawTarget: String) -> (String, [String: String]) {
        guard let qIdx = rawTarget.firstIndex(of: "?") else {
            return (rawTarget, [:])
        }
        let path = String(rawTarget[..<qIdx])
        let query = String(rawTarget[rawTarget.index(after: qIdx)...])
        var out: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawK = String(kv[0]).replacingOccurrences(of: "+", with: " ")
            let rawV = (kv.count > 1 ? String(kv[1]) : "").replacingOccurrences(of: "+", with: " ")
            let k = rawK.removingPercentEncoding ?? rawK
            let v = rawV.removingPercentEncoding ?? rawV
            if !k.isEmpty {
                out[k] = v
            }
        }
        return (path, out)
    }
}
