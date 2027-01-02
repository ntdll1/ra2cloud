import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(Network)
import Network
#endif

/// Parses manual join inputs entered in the LAN Lobby (`IP` + `Port`, `IP:Port`, `[IPv6]:Port`,
/// or pasted root `http(s)://...` URLs) without requiring `NSAllowsArbitraryLoads`.
enum RA2BridgeLobbyEndpointHelper {
    static func parseJoinEndpoint(
        rawAddress: String,
        rawPort: String,
        defaultUseHTTPS: Bool = false
    ) -> Result<RA2BridgeEndpointParser.ResolvedEndpoint, RA2LobbyError> {
        let trimmedAddr = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddr.isEmpty else {
            return .failure(.invalidEndpoint("Enter a room IP address or a root http(s):// bridge URL."))
        }

        if trimmedAddr.contains("://") {
            let parsed = RA2BridgeEndpointParser.parsePastedURL(trimmedAddr)
            if let ep = parsed.endpoint {
                return .success(ep)
            }
            return .failure(.invalidEndpoint(parsed.error ?? "Invalid room or bridge URL."))
        }

        // Accept `[ipv6]:port` typed directly into the Join address field.
        if trimmedAddr.hasPrefix("["),
           let closeRange = trimmedAddr.range(of: "]:")
        {
            let hostPart = String(trimmedAddr[...closeRange.lowerBound])
            let portPart = String(trimmedAddr[closeRange.upperBound...])
            let resolved = RA2BridgeEndpointParser.resolve(
                rawHost: hostPart,
                rawPort: portPart,
                selectedHTTPS: defaultUseHTTPS
            )
            if let ep = resolved.endpoint {
                return .success(ep)
            }
            return .failure(.invalidEndpoint(resolved.error ?? "Invalid IPv6 address or port."))
        }

        // Accept `host:port` shorthand typed directly into the Join address field.
        let colonCount = trimmedAddr.filter { $0 == ":" }.count
        if colonCount == 1 {
            let parts = trimmedAddr.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let hostPart = String(parts[0])
            let portPart = String(parts[1])
            let resolved = RA2BridgeEndpointParser.resolve(
                rawHost: hostPart,
                rawPort: portPart,
                selectedHTTPS: defaultUseHTTPS
            )
            if let ep = resolved.endpoint {
                return .success(ep)
            }
            return .failure(.invalidEndpoint(resolved.error ?? "Invalid hostname or port."))
        }

        let effectivePort = rawPort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "16080"
            : rawPort
        let resolved = RA2BridgeEndpointParser.resolve(
            rawHost: trimmedAddr,
            rawPort: effectivePort,
            selectedHTTPS: defaultUseHTTPS
        )
        if let ep = resolved.endpoint {
            return .success(ep)
        }
        return .failure(.invalidEndpoint(resolved.error ?? "Invalid room address or port."))
    }
}

/// Lightweight POSIX TCP HTTP/1.1 client for plain `http://` room and bridge requests (`useHTTPS == false`).
/// Using POSIX sockets instead of `URLSession` for plain HTTP guarantees zero ATS regression
/// across LAN (`192.168.x`, `10.x`), loopback, and Tailscale CGNAT (`100.64.0.0/10`) without
/// enabling `NSAllowsArbitraryLoads` in `Info.plist`.
enum RA2POSIXHTTPClient {
    struct Response {
        let statusCode: Int
        let body: Data
    }

    static func request(
        host: String,
        port: Int32,
        method: String,
        pathAndQuery: String,
        token: String = "",
        body: Data? = nil,
        timeoutSec: Int = 15
    ) -> Result<Response, RA2LobbyError> {
        let cleanHost: String
        if host.hasPrefix("[") && host.hasSuffix("]") {
            cleanHost = String(host.dropFirst().dropLast())
        } else {
            cleanHost = host
        }
        guard !cleanHost.isEmpty, port >= 1 && port <= 65535 else {
            return .failure(.invalidEndpoint("Invalid host or port."))
        }
        guard RA2BridgeWireContract.isValidHeaderToken(token) else {
            return .failure(.invalidEndpoint("Token contains invalid control characters."))
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var resPtr: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let gaiRC = cleanHost.withCString { hPtr in
            portStr.withCString { pPtr in
                getaddrinfo(hPtr, pPtr, &hints, &resPtr)
            }
        }
        guard gaiRC == 0, let head = resPtr else {
            return .failure(.networkError("Could not resolve server address \(host):\(port)."))
        }
        defer { freeaddrinfo(head) }

        var sockFD: Int32 = -1
        var cur: UnsafeMutablePointer<addrinfo>? = head
        while let ai = cur {
            let info = ai.pointee
            cur = info.ai_next
            let fd = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            if fd < 0 { continue }

            #if canImport(Darwin)
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let clampedTimeout = max(2, timeoutSec)
            var tv = timeval(tv_sec: clampedTimeout, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            if connect(fd, info.ai_addr, info.ai_addrlen) == 0 {
                sockFD = fd
                break
            }
            close(fd)
        }

        guard sockFD >= 0 else {
            return .failure(.networkError("Could not connect to http://\(host):\(port)."))
        }
        defer { close(sockFD) }

        let path = pathAndQuery.hasPrefix("/") ? pathAndQuery : "/" + pathAndQuery
        let hostHeader = (port == 80)
            ? RA2BridgeEndpointParser.formatAuthorityHost(cleanHost)
            : "\(RA2BridgeEndpointParser.formatAuthorityHost(cleanHost)):\(port)"
        let payload = body ?? Data()

        var lines: [String] = [
            "\(method) \(path) HTTP/1.1",
            "Host: \(hostHeader)",
            "Accept: application/json",
            "Accept-Encoding: identity",
            "User-Agent: RA2iPad/2.0",
            "Connection: close"
        ]
        if !token.isEmpty {
            lines.append("Authorization: Bearer \(token)")
        }
        if body != nil || method == "POST" {
            lines.append("Content-Type: application/json")
            lines.append("Content-Length: \(payload.count)")
        }
        let headerData = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        guard sendAll(fd: sockFD, data: headerData) else {
            return .failure(.networkError("Failed to send HTTP request headers."))
        }
        if !payload.isEmpty {
            guard sendAll(fd: sockFD, data: payload) else {
                return .failure(.networkError("Failed to send HTTP request body."))
            }
        }

        var rawResp = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        let maxResponseBytes = 32 * 1024 * 1024
        while true {
            let n = recv(sockFD, &buf, buf.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return .failure(.networkError("Connection timed out or closed while reading server response."))
            }
            if n == 0 { break }
            rawResp.append(buf, count: n)
            if rawResp.count > maxResponseBytes {
                return .failure(.networkError("Server response exceeded the 32 MB safety limit."))
            }
        }

        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let sepRange = rawResp.range(of: sep),
              let headerText = String(data: rawResp.subdata(in: 0..<sepRange.lowerBound), encoding: .isoLatin1)
        else {
            return .failure(.networkError("Received malformed HTTP response headers."))
        }

        let headerLines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = headerLines.first else {
            return .failure(.networkError("Missing HTTP status line."))
        }
        let statusParts = statusLine.split(separator: " ", omittingEmptySubsequences: true)
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            return .failure(.networkError("Failed to parse HTTP status code."))
        }

        var isChunked = false
        var expectedLength: Int?
        for line in headerLines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
            if k == "transfer-encoding" && v.contains("chunked") {
                isChunked = true
            } else if k == "content-length", let cl = Int(v), cl >= 0 {
                expectedLength = cl
            }
        }

        let rawBody = Data(rawResp[sepRange.upperBound...])
        let finalBody: Data
        if isChunked {
            guard let decoded = decodeChunked(rawBody) else {
                return .failure(.networkError("Failed to decode chunked HTTP response body."))
            }
            finalBody = decoded
        } else if let cl = expectedLength {
            guard rawBody.count >= cl else {
                return .failure(.networkError("HTTP response body was truncated."))
            }
            finalBody = (rawBody.count == cl) ? rawBody : rawBody.subdata(in: 0..<cl)
        } else {
            finalBody = rawBody
        }

        return .success(Response(statusCode: statusCode, body: finalBody))
    }

    private static func sendAll(fd: Int32, data: Data) -> Bool {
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

    private static func decodeChunked(_ data: Data) -> Data? {
        let crlf = Data([0x0D, 0x0A])
        var cursor = data.startIndex
        var out = Data()
        while cursor < data.endIndex {
            guard let lineEnd = data.range(of: crlf, options: [], in: cursor..<data.endIndex),
                  let lineStr = String(data: data.subdata(in: cursor..<lineEnd.lowerBound), encoding: .ascii)
            else {
                return nil
            }
            let hexPart = lineStr.split(separator: ";").first.map(String.init) ?? ""
            guard let chunkSize = Int(hexPart.trimmingCharacters(in: .whitespaces), radix: 16),
                  chunkSize >= 0
            else {
                return nil
            }
            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                return out
            }
            guard data.distance(from: cursor, to: data.endIndex) >= chunkSize + 2 else {
                return nil
            }
            let chunkEnd = data.index(cursor, offsetBy: chunkSize)
            out.append(data.subdata(in: cursor..<chunkEnd))
            guard data[chunkEnd] == 0x0D && data[data.index(after: chunkEnd)] == 0x0A else {
                return nil
            }
            cursor = data.index(chunkEnd, offsetBy: 2)
        }
        return nil
    }
}

/// Primary `RA2LobbyProtocolAdapter` (`id: "bridge"`) supporting:
///   - Bonjour `_ra2bridge._tcp.` + UDP `16081` broadcast & `/24` subnet unicast LAN discovery
///   - iPad Host mode via `RA2EmbeddedBridgeServer` + `RA2UDPTunnelRelay`
///   - iPad Room Guest mode against another iPad Host or Python `lobby/lan_lobby.py` (HTTP or HTTPS)
///   - Direct Bridge Guest Mode (`POST /api/room/join -> 404` -> `GET /api/health -> 200`) for
///     Launch-Only HTTP/HTTPS Cloud Bridges (`docker/http_bridge.py`, Cloudflare Tunnel, etc.)
final class RA2BridgeLobbyAdapter: NSObject, RA2LobbyProtocolAdapter, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Configuration {
        var clientId: String
        var assetDirectoriesProvider: () -> [URL]
        var userDirectoryProvider: () -> URL
        var discoveryPort: Int32 = 16081
        var allowDiscoveryPortFallback: Bool = false
        var enableSubnetUnicastSweep: Bool = true
        var enableBonjourDiscovery: Bool = true
        var enableBonjourAdvertising: Bool = true
        var urlProtocolClasses: [AnyClass]? = nil
        var reportDoneRetryBackoff: [TimeInterval] = [1.0, 2.0, 4.0]
        var directBridgePollTimeoutSec: Int = 12
        var logger: (String) -> Void = { _ in }
    }

    private struct GuestConnection {
        var host: String
        var port: Int32
        var useHTTPS: Bool
        var token: String
        var nickname: String
        var isDirectBridge: Bool = false
        var directBridgeReady: Bool = false
        var requiresToken: Bool = false
    }

    let descriptor = RA2LobbyAdapterDescriptor(
        id: "bridge",
        displayName: "RA2Cloud Bridge",
        subtitle: "LAN Rooms, Windows PowerShell Client, and HTTP/HTTPS Cloud Bridges",
        isAvailable: true,
        supportsHosting: true,
        supportsDiscovery: true,
        supportsDirectJoin: true
    )

    let clientId: String
    private let config: Configuration
    private let stateLock = NSLock()
    private let ioQueue = DispatchQueue(
        label: "com.ra2ipad.lobby.bridge-io",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let previewQueue = DispatchQueue(label: "com.ra2ipad.lobby.map-preview", qos: .userInitiated)
    private let discoveryQueue = DispatchQueue(label: "com.ra2ipad.lobby.discovery", qos: .utility)
    private let urlSession: URLSession

    private var embeddedServer: RA2EmbeddedBridgeServer?
    private var guestConnection: GuestConnection?
    private var guestPollGeneration: UInt64 = 0
    private var guestLastRev: Int = 0
    private var guestClaimingLaunch = false
    private var activeDirectPollTask: URLSessionDataTask?
    private var directPollReportedError = false
    private var matchInProgress = false
    private var latestSnapshot: RA2RoomStateSnapshot?
    private var localRoomChatMessages: [RA2RoomChatMessage] = []
    private var localRoomChatSeq: UInt64 = 1
    private var decodedPreviewCache: [String: RA2DecodedMapPreview] = [:]
    private var decodedPreviewOrder: [String] = []
    private var pendingRemotePreviewCallbacks: [String: [(RA2DecodedMapPreview?) -> Void]] = [:]

    // Discovery state
    private var isDiscovering = false
    private var discoveryGeneration: UInt64 = 0
    private var discoveredByKey: [String: RA2DiscoveredRoom] = [:]
    private var bonjourBrowser: NetServiceBrowser?
    private var resolvingServices: [NetService] = []

    var onDiscoveredRoomsChanged: (([RA2DiscoveredRoom]) -> Void)?
    var onRoomStateChanged: ((RA2RoomStateSnapshot?) -> Void)?
    var onRoomError: ((String) -> Void)?
    var onMatchLaunch: ((RA2LobbyLaunchContext) -> Void)?

    init(configuration: Configuration) {
        self.clientId = configuration.clientId
        self.config = configuration

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.urlCache = nil
        sessionCfg.httpCookieStorage = nil
        sessionCfg.httpShouldSetCookies = false
        sessionCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let classes = configuration.urlProtocolClasses {
            sessionCfg.protocolClasses = classes
        }
        self.urlSession = URLSession(configuration: sessionCfg)
        super.init()
    }

    deinit {
        stopDiscovery()
        activeDirectPollTask?.cancel()
        embeddedServer?.stop()
        urlSession.invalidateAndCancel()
    }

    var isHosting: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return embeddedServer != nil
    }

    var isInRoom: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return embeddedServer != nil || guestConnection != nil
    }

    var currentRoomSnapshot: RA2RoomStateSnapshot? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return latestSnapshot
    }

    var activeEmbeddedServer: RA2EmbeddedBridgeServer? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return embeddedServer
    }

    // MARK: - LAN Discovery (UDP 16081 + Bonjour `_ra2bridge._tcp.`)

    func startDiscovery() {
        stateLock.lock()
        let already = isDiscovering
        isDiscovering = true
        discoveryGeneration &+= 1
        let gen = discoveryGeneration
        stateLock.unlock()

        if !already && config.enableBonjourDiscovery {
            DispatchQueue.main.async { [weak self] in
                self?.startBonjourBrowserOnMain()
            }
        }
        scheduleUDPDiscoveryCycle(generation: gen, immediate: true)
    }

    func refreshDiscovery() {
        stateLock.lock()
        if !isDiscovering {
            stateLock.unlock()
            startDiscovery()
            return
        }
        let gen = discoveryGeneration
        stateLock.unlock()

        discoveryQueue.async { [weak self] in
            self?.performUDPDiscoveryProbeOnce(generation: gen)
        }
        if config.enableBonjourDiscovery {
            DispatchQueue.main.async { [weak self] in
                self?.restartBonjourBrowserOnMain()
            }
        }
    }

    func stopDiscovery() {
        stateLock.lock()
        isDiscovering = false
        discoveryGeneration &+= 1
        let browser = bonjourBrowser
        bonjourBrowser = nil
        let services = resolvingServices
        resolvingServices.removeAll()
        stateLock.unlock()

        guard browser != nil || !services.isEmpty else { return }
        let cleanup = {
            browser?.stop()
            browser?.delegate = nil
            for svc in services {
                svc.stop()
                svc.delegate = nil
            }
        }
        if Thread.isMainThread {
            cleanup()
        } else {
            DispatchQueue.main.async(execute: cleanup)
        }
    }

    private func scheduleUDPDiscoveryCycle(generation: UInt64, immediate: Bool) {
        let delay: TimeInterval = immediate ? 0.0 : 3.5
        discoveryQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let active = self.isDiscovering && (self.discoveryGeneration == generation)
            self.stateLock.unlock()
            guard active else { return }

            self.performUDPDiscoveryProbeOnce(generation: generation)
            self.scheduleUDPDiscoveryCycle(generation: generation, immediate: false)
        }
    }

    private func performUDPDiscoveryProbeOnce(generation: UInt64) {
        let discPort = config.discoveryPort
        guard discPort >= 1 && discPort <= 65535 else { return }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { close(fd) }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 120_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let probeJSON: [String: Any] = [
            "magic": "RA2BRIDGE_DISCOVER_V1",
            "client_id": clientId
        ]
        guard let probeData = try? JSONSerialization.data(withJSONObject: probeJSON, options: []) else {
            return
        }

        var broadcastTargets: [String] = ["255.255.255.255", "127.0.0.1"]
        let ifaces = RA2LANInterfaceEnumerator.enumerateIPv4Interfaces()
        for iface in ifaces {
            if let bcast = iface.broadcast, !bcast.isEmpty, !broadcastTargets.contains(bcast) {
                broadcastTargets.append(bcast)
            }
            if !broadcastTargets.contains(iface.ip) {
                broadcastTargets.append(iface.ip)
            }
        }

        for ip in broadcastTargets {
            sendUDPDatagram(fd: fd, payload: probeData, ip: ip, port: discPort)
        }

        if config.enableSubnetUnicastSweep {
            let subnetPeers = RA2LANInterfaceEnumerator.privateSubnetUnicastTargets(maxSubnets: 1)
            for (idx, peerIP) in subnetPeers.enumerated() {
                sendUDPDatagram(fd: fd, payload: probeData, ip: peerIP, port: discPort)
                if idx % 48 == 47 {
                    drainDiscoveryResponses(fd: fd)
                }
            }
        }

        let listenDeadline = Date().addingTimeInterval(0.36)
        while Date() < listenDeadline {
            stateLock.lock()
            let stillActive = isDiscovering && (discoveryGeneration == generation)
            stateLock.unlock()
            if !stillActive { break }
            if !drainDiscoveryResponses(fd: fd) {
                break
            }
        }

        pruneStaleDiscoveredRooms()
    }

    private func sendUDPDatagram(fd: Int32, payload: Data, ip: String, port: Int32) {
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        guard ip.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return
        }
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    @discardableResult
    private func drainDiscoveryResponses(fd: Int32) -> Bool {
        var buf = [UInt8](repeating: 0, count: 2048)
        var sender = sockaddr_in()
        var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = buf.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(fd, base, raw.count, 0, sa, &senderLen)
                }
            }
        }
        if n <= 0 {
            return false
        }

        var addrCopy = sender.sin_addr
        var ipChars = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addrCopy, &ipChars, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return true
        }
        let senderIP = String(cString: ipChars)
        let payload = Data(bytes: buf, count: n)
        if let dict = (try? JSONSerialization.jsonObject(with: payload, options: [])) as? [String: Any],
           (dict["magic"] as? String) == "RA2BRIDGE_ROOM_V1"
        {
            recordDiscoveredRoom(from: dict, hostAddress: senderIP, source: "UDP")
        }
        return true
    }

    private func recordDiscoveredRoom(from dict: [String: Any], hostAddress: String, source: String) {
        let roomId = (dict["room_id"] as? String) ?? ""
        guard !roomId.isEmpty else { return }
        let httpPort = Int32((dict["http_port"] as? NSNumber)?.intValue ?? 16080)
        guard httpPort >= 1 && httpPort <= 65535 else { return }

        let roomName = (dict["room_name"] as? String) ?? "RA2 Room"
        let hostName = (dict["host_name"] as? String) ?? "Host"
        let useHTTPS = (dict["use_https"] as? Bool) ?? false
        let requiresToken = (dict["requires_token"] as? Bool) ?? false
        let mapName = (dict["map_name"] as? String) ?? "mp.dat"
        let humanCount = (dict["human_count"] as? NSNumber)?.intValue ?? 1
        let aiCount = (dict["ai_count"] as? NSNumber)?.intValue ?? 0
        let maxSlots = (dict["max_slots"] as? NSNumber)?.intValue ?? 8
        let statusRaw = ((dict["status"] as? String) ?? "waiting").lowercased()
        let status = RA2LobbyRoomStatus(rawValue: statusRaw) ?? .waiting
        let rev = (dict["rev"] as? NSNumber)?.intValue ?? 0

        let key = "bridge:\(roomId):\(httpPort)"

        stateLock.lock()
        var resolvedAddress = hostAddress
        var resolvedSource = source
        if let prev = discoveredByKey[key] {
            if hostAddress == "127.0.0.1" && prev.hostAddress != "127.0.0.1" {
                resolvedAddress = prev.hostAddress
            }
            if prev.discoverySource != source && !prev.discoverySource.contains(source) {
                resolvedSource = "\(prev.discoverySource)+\(source)"
            } else {
                resolvedSource = prev.discoverySource
            }
        }
        discoveredByKey[key] = RA2DiscoveredRoom(
            uniqueKey: key,
            adapterId: "bridge",
            roomId: roomId,
            roomName: roomName,
            hostName: hostName,
            hostAddress: resolvedAddress,
            httpPort: httpPort,
            useHTTPS: useHTTPS,
            requiresToken: requiresToken,
            mapName: mapName,
            humanCount: humanCount,
            aiCount: aiCount,
            maxSlots: maxSlots,
            status: status,
            rev: rev,
            discoverySource: resolvedSource,
            lastSeen: Date()
        )
        let sorted = sortedDiscoveredRoomsLocked()
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.onDiscoveredRoomsChanged?(sorted)
        }
    }

    private func pruneStaleDiscoveredRooms() {
        let now = Date()
        stateLock.lock()
        let before = discoveredByKey.count
        discoveredByKey = discoveredByKey.filter { now.timeIntervalSince($0.value.lastSeen) <= 15.0 }
        let changed = (discoveredByKey.count != before)
        let sorted = sortedDiscoveredRoomsLocked()
        stateLock.unlock()

        if changed {
            DispatchQueue.main.async { [weak self] in
                self?.onDiscoveredRoomsChanged?(sorted)
            }
        }
    }

    private func sortedDiscoveredRoomsLocked() -> [RA2DiscoveredRoom] {
        return discoveredByKey.values.sorted {
            if $0.status != $1.status { return $0.status == .waiting }
            if $0.roomName != $1.roomName { return $0.roomName < $1.roomName }
            return $0.uniqueKey < $1.uniqueKey
        }
    }

    // MARK: - Bonjour Browser (`_ra2bridge._tcp.`)

    private func startBonjourBrowserOnMain() {
        stateLock.lock()
        guard isDiscovering, bonjourBrowser == nil else {
            stateLock.unlock()
            return
        }
        let browser = NetServiceBrowser()
        bonjourBrowser = browser
        stateLock.unlock()

        browser.delegate = self
        browser.searchForServices(ofType: "_ra2bridge._tcp.", inDomain: "local.")
    }

    private func restartBonjourBrowserOnMain() {
        stateLock.lock()
        let active = isDiscovering
        let oldBrowser = bonjourBrowser
        bonjourBrowser = nil
        let oldServices = resolvingServices
        resolvingServices.removeAll()
        stateLock.unlock()

        oldBrowser?.stop()
        oldBrowser?.delegate = nil
        for svc in oldServices {
            svc.stop()
            svc.delegate = nil
        }
        if active {
            startBonjourBrowserOnMain()
        }
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        stateLock.lock()
        guard isDiscovering, bonjourBrowser === browser else {
            stateLock.unlock()
            return
        }
        resolvingServices.append(service)
        stateLock.unlock()

        service.delegate = self
        service.resolve(withTimeout: 4.0)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let port = Int32(sender.port)
        var foundIPv4: String?
        for addrData in sender.addresses ?? [] {
            addrData.withUnsafeBytes { raw in
                guard raw.count >= MemoryLayout<sockaddr_in>.size,
                      let sa = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self),
                      Int32(sa.pointee.sa_family) == AF_INET
                else {
                    return
                }
                sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sinPtr in
                    var addr = sinPtr.pointee.sin_addr
                    var chars = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &chars, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let ip = String(cString: chars)
                        if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                            foundIPv4 = ip
                        } else if foundIPv4 == nil {
                            foundIPv4 = ip
                        }
                    }
                }
            }
            if let ip = foundIPv4, !ip.hasPrefix("127.") { break }
        }

        stateLock.lock()
        resolvingServices.removeAll(where: { $0 === sender })
        stateLock.unlock()
        guard let ip = foundIPv4, port >= 1 && port <= 65535 else { return }

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let res = RA2POSIXHTTPClient.request(
                host: ip,
                port: port,
                method: "GET",
                pathAndQuery: "/api/room/info",
                timeoutSec: 3
            )
            if case .success(let resp) = res,
               resp.statusCode == 200,
               let dict = (try? JSONSerialization.jsonObject(with: resp.body, options: [])) as? [String: Any]
            {
                self.recordDiscoveredRoom(from: dict, hostAddress: ip, source: "Bonjour")
            }
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        stateLock.lock()
        resolvingServices.removeAll(where: { $0 === sender })
        stateLock.unlock()
    }

    // MARK: - Host & Guest Room Lifecycle

    func createRoom(
        _ params: RA2LobbyCreateRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        leaveOrCloseRoom { [weak self] in
            guard let self = self else { return }
            self.ioQueue.async {
                let srvCfg = RA2EmbeddedBridgeServer.Config(
                    roomName: params.roomName,
                    hostClientId: self.clientId,
                    hostNickname: params.hostNickname,
                    preferredHTTPPort: params.httpPort,
                    allowHTTPPortFallback: true,
                    preferredUDPPort: params.udpRelayPort,
                    allowUDPPortFallback: true,
                    discoveryPort: params.discoveryPort,
                    allowDiscoveryPortFallback: self.config.allowDiscoveryPortFallback,
                    enableBonjour: self.config.enableBonjourAdvertising,
                    token: params.token,
                    preferredLanIP: params.preferredLanIP,
                    assetDirectories: self.config.assetDirectoriesProvider(),
                    userDirectory: self.config.userDirectoryProvider(),
                    logger: self.config.logger
                )
                let server = RA2EmbeddedBridgeServer(config: srvCfg)
                server.onStateChanged = { [weak self] snap in
                    guard let self = self else { return }
                    var enriched = snap
                    self.stateLock.lock()
                    let stillHost = (self.embeddedServer === server)
                    if stillHost {
                        enriched = self.attachingLocalChatLocked(to: snap)
                        self.latestSnapshot = enriched
                    }
                    self.stateLock.unlock()
                    if stillHost {
                        DispatchQueue.main.async {
                            self.onRoomStateChanged?(enriched)
                        }
                    }
                }

                do {
                    let initialSnap = try server.start()
                    self.stateLock.lock()
                    self.embeddedServer = server
                    self.guestConnection = nil
                    self.matchInProgress = false
                    self.localRoomChatMessages.removeAll()
                    self.latestSnapshot = initialSnap
                    self.stateLock.unlock()

                    DispatchQueue.main.async {
                        self.onRoomStateChanged?(initialSnap)
                        completion(.success(initialSnap))
                    }
                } catch let err as RA2LobbyError {
                    DispatchQueue.main.async {
                        completion(.failure(err))
                    }
                } catch {
                    DispatchQueue.main.async {
                        completion(.failure(.networkError(error.localizedDescription)))
                    }
                }
            }
        }
    }

    func joinRoom(
        _ params: RA2LobbyJoinRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        leaveOrCloseRoom { [weak self] in
            guard let self = self else { return }
            let trimmedNick = params.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            let conn = GuestConnection(
                host: params.host,
                port: params.port,
                useHTTPS: params.useHTTPS,
                token: params.token,
                nickname: trimmedNick.isEmpty ? "Commander" : trimmedNick,
                isDirectBridge: false,
                directBridgeReady: false,
                requiresToken: !params.token.isEmpty
            )
            let joinBody: [String: Any] = [
                "client_id": self.clientId,
                "name": conn.nickname,
                "platform": "ipad"
            ]
            self.sendJSONRequest(
                connection: conn,
                method: "POST",
                pathAndQuery: "/api/room/join",
                jsonBody: joinBody,
                timeoutSec: 10
            ) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .failure(let err):
                    DispatchQueue.main.async {
                        completion(.failure(err))
                    }
                case .success(let (statusCode, data)):
                    if statusCode == 401 {
                        DispatchQueue.main.async { completion(.failure(.unauthorized)) }
                        return
                    }
                    if statusCode == 409 {
                        DispatchQueue.main.async { completion(.failure(.roomFull)) }
                        return
                    }
                    // HTTP 404 indicates a Launch-Only legacy/cloud Bridge (e.g. Docker `http_bridge.py`
                    // or Cloudflare HTTPS tunnel) supporting `/api/health`, `/api/launch`, `/api/done`.
                    if statusCode == 404 {
                        self.probeDirectBridgeHealthAndEnter(connection: conn, completion: completion)
                        return
                    }

                    let dict = ((try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]) ?? [:]
                    guard statusCode == 200,
                          let snap = RA2RoomStateSnapshot.fromJSON(
                              dict,
                              serverHostAddress: conn.host,
                              fallbackPort: conn.port,
                              useHTTPS: conn.useHTTPS
                          )
                    else {
                        let errMsg = (dict["detail"] as? String)
                            ?? (dict["error"] as? String)
                            ?? "Failed to join room (HTTP \(statusCode)). Verify that the server is running RA2Cloud Bridge."
                        DispatchQueue.main.async {
                            completion(.failure(.networkError(errMsg)))
                        }
                        return
                    }

                    var activeConn = conn
                    activeConn.requiresToken = snap.requiresToken || !conn.token.isEmpty

                    self.stateLock.lock()
                    self.embeddedServer = nil
                    self.guestConnection = activeConn
                    self.guestPollGeneration &+= 1
                    let gen = self.guestPollGeneration
                    self.guestLastRev = snap.rev
                    self.guestClaimingLaunch = false
                    self.matchInProgress = false
                    self.localRoomChatMessages.removeAll()
                    self.latestSnapshot = snap
                    self.stateLock.unlock()

                    DispatchQueue.main.async {
                        self.onRoomStateChanged?(snap)
                        completion(.success(snap))
                    }

                    if snap.pendingLaunchForClient {
                        self.claimGuestLaunchIfNeeded(connection: activeConn, generation: gen, roomId: snap.roomId)
                    }
                    self.guestStatePollStep(connection: activeConn, generation: gen)
                }
            }
        }
    }

    private func probeDirectBridgeHealthAndEnter(
        connection: GuestConnection,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        _ = sendRawRequest(
            connection: connection,
            method: "GET",
            pathAndQuery: "/api/health",
            body: nil,
            timeoutSec: 10
        ) { [weak self] healthResult in
            guard let self = self else { return }
            switch healthResult {
            case .failure(let err):
                DispatchQueue.main.async {
                    completion(.failure(err))
                }
            case .success(let (healthCode, healthData)):
                if healthCode == 401 {
                    DispatchQueue.main.async {
                        completion(.failure(.unauthorized))
                    }
                    return
                }
                let healthDict = ((try? JSONSerialization.jsonObject(with: healthData, options: [])) as? [String: Any]) ?? [:]
                let serverRequiresAuth = ((healthDict["auth"] as? Bool) == true)
                    || ((healthDict["requires_token"] as? Bool) == true)
                if serverRequiresAuth && connection.token.isEmpty {
                    DispatchQueue.main.async {
                        completion(.failure(.unauthorized))
                    }
                    return
                }
                let okFlag = (healthDict["ok"] as? Bool) ?? true
                guard healthCode == 200 && okFlag else {
                    let detail = (healthDict["error"] as? String)
                        ?? "The server does not expose a healthy RA2Cloud Room or Launch Bridge (HTTP \(healthCode))."
                    DispatchQueue.main.async {
                        completion(.failure(.networkError(detail)))
                    }
                    return
                }

                var directConn = connection
                directConn.isDirectBridge = true
                directConn.directBridgeReady = false
                directConn.requiresToken = serverRequiresAuth || !connection.token.isEmpty

                let snap = RA2RoomStateSnapshot.makeDirectBridgeSnapshot(
                    rev: 1,
                    clientId: self.clientId,
                    nickname: directConn.nickname,
                    host: directConn.host,
                    port: directConn.port,
                    useHTTPS: directConn.useHTTPS,
                    requiresToken: directConn.requiresToken,
                    ready: false,
                    status: .waiting
                )

                self.stateLock.lock()
                self.embeddedServer = nil
                self.guestConnection = directConn
                self.guestPollGeneration &+= 1
                self.guestLastRev = 1
                self.guestClaimingLaunch = false
                self.activeDirectPollTask?.cancel()
                self.activeDirectPollTask = nil
                self.directPollReportedError = false
                self.matchInProgress = false
                self.localRoomChatMessages.removeAll()
                self.latestSnapshot = snap
                self.stateLock.unlock()

                DispatchQueue.main.async {
                    self.onRoomStateChanged?(snap)
                    completion(.success(snap))
                }
            }
        }
    }

    func updateRoom(
        _ mutation: RA2LobbyRoomUpdateMutation,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        stateLock.lock()
        let hostServer = embeddedServer
        let guestConn = guestConnection
        stateLock.unlock()

        if let server = hostServer {
            let rawSnap = server.updateRoomLocal(mutation)
            stateLock.lock()
            let snap = attachingLocalChatLocked(to: rawSnap)
            latestSnapshot = snap
            stateLock.unlock()
            DispatchQueue.main.async {
                completion(.success(snap))
            }
            return
        }

        guard let conn = guestConn else {
            DispatchQueue.main.async {
                completion(.failure(.invalidConfiguration("Not currently connected to a room.")))
            }
            return
        }
        if conn.isDirectBridge {
            DispatchQueue.main.async {
                completion(.failure(.invalidConfiguration("Match settings are controlled by the remote bridge.")))
            }
            return
        }

        var payload: [String: Any] = [:]
        if let rn = mutation.roomName { payload["room_name"] = rn }
        if let nm = mutation.networkMode { payload["network_mode"] = nm.rawValue }
        if let tip = mutation.tunnelIP { payload["tunnel_ip"] = tip }
        if let st = mutation.settings { payload["settings"] = st.toJSON() }
        if let sl = mutation.slots { payload["slots"] = sl.map { $0.toJSON() } }

        sendJSONRequest(
            connection: conn,
            method: "POST",
            pathAndQuery: "/api/room/update",
            jsonBody: payload,
            timeoutSec: 10
        ) { [weak self] res in
            guard let self = self else { return }
            switch res {
            case .failure(let err):
                DispatchQueue.main.async { completion(.failure(err)) }
            case .success(let (code, data)):
                if code == 401 {
                    DispatchQueue.main.async { completion(.failure(.unauthorized)) }
                    return
                }
                let dict = ((try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]) ?? [:]
                guard code == 200,
                      let snap = RA2RoomStateSnapshot.fromJSON(
                          dict,
                          serverHostAddress: conn.host,
                          fallbackPort: conn.port,
                          useHTTPS: conn.useHTTPS
                      )
                else {
                    DispatchQueue.main.async {
                        completion(.failure(.networkError("Failed to update room settings (HTTP \(code)).")))
                    }
                    return
                }
                self.stateLock.lock()
                let enriched = self.attachingLocalChatLocked(to: snap)
                self.latestSnapshot = enriched
                self.guestLastRev = max(self.guestLastRev, enriched.rev)
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    self.onRoomStateChanged?(enriched)
                    completion(.success(enriched))
                }
            }
        }
    }

    func setReady(
        _ ready: Bool,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        stateLock.lock()
        let hostServer = embeddedServer
        let guestConn = guestConnection
        let inMatch = matchInProgress
        stateLock.unlock()

        if let server = hostServer {
            let snap = server.snapshot(forClientId: clientId)
            DispatchQueue.main.async { completion(.success(snap)) }
            return
        }

        guard var conn = guestConn else {
            DispatchQueue.main.async {
                completion(.failure(.invalidConfiguration("Not currently connected to a room.")))
            }
            return
        }

        if conn.isDirectBridge {
            if inMatch {
                DispatchQueue.main.async {
                    completion(.failure(.invalidConfiguration("A match is already running.")))
                }
                return
            }

            stateLock.lock()
            let oldTask = activeDirectPollTask
            activeDirectPollTask = nil
            conn.directBridgeReady = ready
            guestConnection = conn
            guestPollGeneration &+= 1
            let gen = guestPollGeneration
            guestLastRev += 1
            let nextRev = guestLastRev
            directPollReportedError = false
            let snap = attachingLocalChatLocked(
                to: RA2RoomStateSnapshot.makeDirectBridgeSnapshot(
                    rev: nextRev,
                    clientId: clientId,
                    nickname: conn.nickname,
                    host: conn.host,
                    port: conn.port,
                    useHTTPS: conn.useHTTPS,
                    requiresToken: conn.requiresToken,
                    ready: ready,
                    status: .waiting
                )
            )
            latestSnapshot = snap
            stateLock.unlock()

            oldTask?.cancel()

            DispatchQueue.main.async {
                self.onRoomStateChanged?(snap)
                completion(.success(snap))
            }
            if ready {
                directBridgeLaunchPollStep(connection: conn, generation: gen)
            }
            return
        }

        sendJSONRequest(
            connection: conn,
            method: "POST",
            pathAndQuery: "/api/room/ready",
            jsonBody: ["client_id": clientId, "ready": ready],
            timeoutSec: 10
        ) { [weak self] res in
            guard let self = self else { return }
            switch res {
            case .failure(let err):
                DispatchQueue.main.async { completion(.failure(err)) }
            case .success(let (code, data)):
                if code == 401 {
                    DispatchQueue.main.async { completion(.failure(.unauthorized)) }
                    return
                }
                let dict = ((try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]) ?? [:]
                guard code == 200,
                      let snap = RA2RoomStateSnapshot.fromJSON(
                          dict,
                          serverHostAddress: conn.host,
                          fallbackPort: conn.port,
                          useHTTPS: conn.useHTTPS
                      )
                else {
                    DispatchQueue.main.async {
                        completion(.failure(.networkError("Failed to update ready state (HTTP \(code)).")))
                    }
                    return
                }
                self.stateLock.lock()
                let enriched = self.attachingLocalChatLocked(to: snap)
                self.latestSnapshot = enriched
                self.guestLastRev = max(self.guestLastRev, enriched.rev)
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    self.onRoomStateChanged?(enriched)
                    completion(.success(enriched))
                }
            }
        }
    }

    func startMatch(completion: @escaping (Result<Void, RA2LobbyError>) -> Void) {
        stateLock.lock()
        guard let server = embeddedServer else {
            stateLock.unlock()
            DispatchQueue.main.async {
                completion(.failure(.invalidConfiguration("Only the room host can start the match.")))
            }
            return
        }
        if matchInProgress {
            stateLock.unlock()
            DispatchQueue.main.async {
                completion(.failure(.invalidConfiguration("A match is already in progress.")))
            }
            return
        }
        stateLock.unlock()

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                try server.startMatchLocal()
                guard let hostJob = server.claimLaunchJobLocal(forClientId: self.clientId) else {
                    DispatchQueue.main.async {
                        completion(.failure(.invalidConfiguration("No player slot is assigned to the room host.")))
                    }
                    return
                }

                let userDir = self.config.userDirectoryProvider().path
                guard RA2BridgeWireContract.commitLaunchFiles(hostJob.rawFiles, userDir: userDir) else {
                    DispatchQueue.main.async {
                        completion(.failure(.assetsUnavailable("Failed to write spawn.ini, mp.dat, and spawner.xdp to the user directory.")))
                    }
                    return
                }

                let snap = attachingLocalChatLocked(to: server.snapshot(forClientId: self.clientId))
                let launchCtx = RA2LobbyLaunchContext(
                    job: RA2BridgeSession.LaunchJob(
                        jobId: hostJob.jobId,
                        commandLine: hostJob.decodedCmd,
                        filesWritten: Int32(hostJob.rawFiles.count)
                    ),
                    adapterId: self.descriptor.id,
                    isHost: true,
                    roomId: snap.roomId
                )

                self.stateLock.lock()
                self.matchInProgress = true
                self.latestSnapshot = snap
                self.stateLock.unlock()

                DispatchQueue.main.async {
                    completion(.success(()))
                    self.onMatchLaunch?(launchCtx)
                }
            } catch let err as RA2LobbyError {
                DispatchQueue.main.async { completion(.failure(err)) }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(.networkError(error.localizedDescription)))
                }
            }
        }
    }

    func reportMatchDone(
        jobId: String,
        exitCode: Int32,
        completion: @escaping (Bool) -> Void
    ) {
        stateLock.lock()
        let hostServer = embeddedServer
        let guestConn = guestConnection
        stateLock.unlock()

        let userDir = config.userDirectoryProvider().path

        if let server = hostServer {
            ioQueue.async { [weak self] in
                guard let self = self else { return }
                server.recordHostMatchDoneLocal(jobId: jobId, exitCode: exitCode, userDir: userDir)
                let rawSnap = server.snapshot(forClientId: self.clientId)
                self.stateLock.lock()
                let snap = self.attachingLocalChatLocked(to: rawSnap)
                self.matchInProgress = false
                self.latestSnapshot = snap
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    self.onRoomStateChanged?(snap)
                    completion(true)
                }
            }
            return
        }

        guard let conn = guestConn else {
            stateLock.lock()
            matchInProgress = false
            stateLock.unlock()
            DispatchQueue.main.async { completion(false) }
            return
        }

        let (bodyData, _) = RA2BridgeWireContract.buildDoneRequestBody(exitCode: exitCode, userDir: userDir)
        postGuestDoneAttempt(
            connection: conn,
            jobId: jobId,
            bodyData: bodyData,
            attempt: 0,
            completion: completion
        )
    }

    func loadMapPreview(
        mapName: String,
        allowRemoteFallback: Bool,
        completion: @escaping (RA2DecodedMapPreview?) -> Void
    ) {
        let trimmed = mapName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        stateLock.lock()
        let hostServer = embeddedServer
        let guestConn = guestConnection
        let snap = latestSnapshot
        stateLock.unlock()

        if guestConn?.isDirectBridge == true && allowRemoteFallback {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        previewQueue.async { [weak self] in
            guard let self = self else { return }
            let assetDirs = self.config.assetDirectoriesProvider()

            // 1. Host mode: resolve directly through embedded server (supports loose custom maps, MIX maps, and mp.dat fallback)
            if let server = hostServer {
                let cacheKey = self.buildLocalPreviewCacheKey(mapName: trimmed, assetDirs: assetDirs, hostRoomId: snap?.roomId)
                if let hit = self.lookupCachedPreview(forKey: cacheKey) {
                    DispatchQueue.main.async { completion(hit) }
                    return
                }
                let decoded = server.decodeLocalMapPreview(named: trimmed)
                if let decoded = decoded {
                    self.storeCachedPreview(decoded, forKey: cacheKey)
                }
                DispatchQueue.main.async { completion(decoded) }
                return
            }

            // 2. Guest or local map browsing: resolve non-`mp.dat` maps locally from Documents/RA2 or MIX catalog first
            if trimmed.lowercased() != "mp.dat" {
                let localKey = self.buildLocalPreviewCacheKey(mapName: trimmed, assetDirs: assetDirs, hostRoomId: nil)
                if let hit = self.lookupCachedPreview(forKey: localKey) {
                    DispatchQueue.main.async { completion(hit) }
                    return
                }
                if let localData = self.loadLocalMapBytesForPreview(named: trimmed, assetDirs: assetDirs),
                   let decoded = RA2MapPreviewExtractor.decodePreview(fromMapData: localData)
                {
                    self.storeCachedPreview(decoded, forKey: localKey)
                    DispatchQueue.main.async { completion(decoded) }
                    return
                }
            }

            // 3. Guest remote fallback: `GET /api/room/map-preview?map=<name>` when Host uses a custom non-local map or `mp.dat`
            guard allowRemoteFallback,
                  let conn = guestConn,
                  !conn.isDirectBridge
            else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            let scheme = conn.useHTTPS ? "https" : "http"
            let remoteKey = "remote|\(scheme)://\(conn.host):\(conn.port)|\(snap?.roomId ?? "")|\(trimmed.lowercased())"

            self.stateLock.lock()
            if let hit = self.decodedPreviewCache[remoteKey] {
                self.stateLock.unlock()
                DispatchQueue.main.async { completion(hit) }
                return
            }
            if self.pendingRemotePreviewCallbacks[remoteKey] != nil {
                self.pendingRemotePreviewCallbacks[remoteKey]?.append(completion)
                self.stateLock.unlock()
                return
            }
            self.pendingRemotePreviewCallbacks[remoteKey] = [completion]
            self.stateLock.unlock()

            var queryAllowed = CharacterSet.urlQueryAllowed
            queryAllowed.remove(charactersIn: "&=+#?")
            let encMap = trimmed.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? trimmed

            _ = self.sendRawRequest(
                connection: conn,
                method: "GET",
                pathAndQuery: "/api/room/map-preview?map=\(encMap)",
                body: nil,
                timeoutSec: 8
            ) { [weak self] result in
                guard let self = self else { return }
                self.previewQueue.async {
                    var decoded: RA2DecodedMapPreview?
                    if case .success(let (code, body)) = result,
                       code == 200,
                       let obj = (try? JSONSerialization.jsonObject(with: body, options: [])) as? [String: Any],
                       (obj["ok"] as? Bool) == true,
                       let previewINI = obj["preview_ini"] as? String
                    {
                        decoded = RA2MapPreviewExtractor.decodePreview(fromINI: previewINI)
                    }

                    self.stateLock.lock()
                    if let valid = decoded {
                        self.storeCachedPreviewLocked(valid, forKey: remoteKey)
                    }
                    let callbacks = self.pendingRemotePreviewCallbacks.removeValue(forKey: remoteKey) ?? []
                    self.stateLock.unlock()

                    DispatchQueue.main.async {
                        for cb in callbacks {
                            cb(decoded)
                        }
                    }
                }
            }
        }
    }

    private func lookupCachedPreview(forKey key: String) -> RA2DecodedMapPreview? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return decodedPreviewCache[key]
    }

    private func storeCachedPreview(_ preview: RA2DecodedMapPreview, forKey key: String) {
        stateLock.lock()
        storeCachedPreviewLocked(preview, forKey: key)
        stateLock.unlock()
    }

    private func storeCachedPreviewLocked(_ preview: RA2DecodedMapPreview, forKey key: String) {
        if decodedPreviewCache[key] == nil {
            decodedPreviewOrder.append(key)
            while decodedPreviewOrder.count > 340 {
                let evicted = decodedPreviewOrder.removeFirst()
                decodedPreviewCache.removeValue(forKey: evicted)
            }
        }
        decodedPreviewCache[key] = preview
    }

    private func buildLocalPreviewCacheKey(mapName: String, assetDirs: [URL], hostRoomId: String?) -> String {
        let fm = FileManager.default
        for base in assetDirs {
            for dir in [base, base.appendingPathComponent("Maps"), base.appendingPathComponent("maps")] {
                guard let entries = try? fm.contentsOfDirectory(atPath: dir.path),
                      let match = entries.first(where: { $0.caseInsensitiveCompare(mapName) == .orderedSame })
                else {
                    continue
                }
                let url = dir.appendingPathComponent(match)
                if let attrs = try? fm.attributesOfItem(atPath: url.path),
                   (attrs[.type] as? FileAttributeType) == .typeRegular
                {
                    let sz = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                    let mt = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
                    return "local-file|\(url.path)|\(sz)|\(mt)"
                }
            }
        }
        let dirSig = assetDirs.map { $0.standardizedFileURL.path }.joined(separator: ";")
        return "local-mix|\(hostRoomId ?? "")|\(dirSig)|\(mapName.lowercased())"
    }

    private func loadLocalMapBytesForPreview(named mapName: String, assetDirs: [URL]) -> Data? {
        let fm = FileManager.default
        for base in assetDirs {
            for dir in [base, base.appendingPathComponent("Maps"), base.appendingPathComponent("maps")] {
                guard let entries = try? fm.contentsOfDirectory(atPath: dir.path),
                      let match = entries.first(where: { $0.caseInsensitiveCompare(mapName) == .orderedSame })
                else {
                    continue
                }
                let url = dir.appendingPathComponent(match)
                if let data = try? Data(contentsOf: url), !data.isEmpty {
                    return data
                }
            }
        }
        return RA2MixCatalog.shared.extractMapData(named: mapName, in: assetDirs)
    }

    private func attachingLocalChatLocked(to snap: RA2RoomStateSnapshot) -> RA2RoomStateSnapshot {
        guard !localRoomChatMessages.isEmpty else { return snap }
        var copy = snap
        copy.roomChatMessages = localRoomChatMessages
        return copy
    }

    func sendRoomChatMessage(
        _ text: String,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        let cleaned = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            DispatchQueue.main.async {
                completion(.failure(.invalidConfiguration("Message cannot be empty.")))
            }
            return
        }

        stateLock.lock()
        guard (embeddedServer != nil || guestConnection != nil),
              var snap = latestSnapshot
        else {
            stateLock.unlock()
            DispatchQueue.main.async {
                completion(.failure(.notReady("Not currently connected to a room.")))
            }
            return
        }

        let slotSender = snap.slots.first(where: {
            $0.kind == .human && $0.clientId == self.clientId
        })?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let guestNick = guestConnection?.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSender: String
        if let s = slotSender, !s.isEmpty {
            resolvedSender = s
        } else if let g = guestNick, !g.isEmpty {
            resolvedSender = g
        } else if !snap.hostName.isEmpty {
            resolvedSender = snap.hostName
        } else {
            resolvedSender = "Commander"
        }

        let msg = RA2RoomChatMessage(
            id: "bridge-chat-\(localRoomChatSeq)",
            senderName: resolvedSender,
            text: String(cleaned.prefix(120)),
            sentAt: Date(),
            isSystem: false
        )
        localRoomChatSeq &+= 1
        localRoomChatMessages.append(msg)
        if localRoomChatMessages.count > 200 {
            localRoomChatMessages.removeFirst(localRoomChatMessages.count - 200)
        }
        snap.rev += 1
        snap.roomChatMessages = localRoomChatMessages
        latestSnapshot = snap
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.onRoomStateChanged?(snap)
            completion(.success(()))
        }
    }

    func leaveOrCloseRoom(completion: (() -> Void)?) {
        stateLock.lock()
        let oldServer = embeddedServer
        embeddedServer = nil
        let oldGuest = guestConnection
        guestConnection = nil
        let oldTask = activeDirectPollTask
        activeDirectPollTask = nil
        directPollReportedError = false
        guestPollGeneration &+= 1
        guestLastRev = 0
        guestClaimingLaunch = false
        matchInProgress = false
        localRoomChatMessages.removeAll()
        latestSnapshot = nil
        let orphanPreviewCallbacks = pendingRemotePreviewCallbacks
        pendingRemotePreviewCallbacks.removeAll()
        stateLock.unlock()

        oldTask?.cancel()
        if !orphanPreviewCallbacks.isEmpty {
            DispatchQueue.main.async {
                for list in orphanPreviewCallbacks.values {
                    for cb in list { cb(nil) }
                }
            }
        }
        let stateCallback = onRoomStateChanged

        if let srv = oldServer {
            ioQueue.async {
                srv.stop()
                DispatchQueue.main.async {
                    stateCallback?(nil)
                    completion?()
                }
            }
            return
        }

        if let conn = oldGuest {
            if conn.isDirectBridge {
                DispatchQueue.main.async {
                    stateCallback?(nil)
                    completion?()
                }
                return
            }
            let cid = clientId
            sendJSONRequest(
                connection: conn,
                method: "POST",
                pathAndQuery: "/api/room/leave",
                jsonBody: ["client_id": cid],
                timeoutSec: 4
            ) { _ in
                DispatchQueue.main.async {
                    stateCallback?(nil)
                    completion?()
                }
            }
            return
        }

        DispatchQueue.main.async {
            completion?()
        }
    }

    // MARK: - Direct Bridge Guest Mode Long-Polling (`GET /api/launch`)

    private func directBridgeLaunchPollStep(connection: GuestConnection, generation: UInt64) {
        stateLock.lock()
        let active = (guestConnection?.isDirectBridge == true)
            && (guestConnection?.directBridgeReady == true)
            && (guestPollGeneration == generation)
            && !matchInProgress
        stateLock.unlock()
        guard active else { return }

        let pollTimeout = min(max(config.directBridgePollTimeoutSec, 1), 50)
        let encCid = clientId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? clientId
        let encName = connection.nickname.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Commander"
        let path = "/api/launch?timeout=\(pollTimeout)&target=\(encCid)&client_id=\(encCid)&name=\(encName)&platform=ipad"

        let task = sendRawRequest(
            connection: connection,
            method: "GET",
            pathAndQuery: path,
            body: nil,
            timeoutSec: pollTimeout + 8
        ) { [weak self] result in
            guard let self = self else { return }

            self.stateLock.lock()
            self.activeDirectPollTask = nil
            guard let liveConn = self.guestConnection,
                  liveConn.isDirectBridge,
                  liveConn.directBridgeReady,
                  self.guestPollGeneration == generation,
                  !self.matchInProgress
            else {
                self.stateLock.unlock()
                return
            }
            self.stateLock.unlock()

            switch result {
            case .failure(let err):
                self.stateLock.lock()
                let shouldAlert = !self.directPollReportedError
                self.directPollReportedError = true
                self.stateLock.unlock()

                if shouldAlert {
                    DispatchQueue.main.async {
                        self.onRoomError?(err.localizedDescription)
                    }
                }
                self.ioQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.directBridgeLaunchPollStep(connection: connection, generation: generation)
                }

            case .success(let (code, data)):
                if code == 204 {
                    self.stateLock.lock()
                    self.directPollReportedError = false
                    self.stateLock.unlock()
                    self.ioQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        self?.directBridgeLaunchPollStep(connection: connection, generation: generation)
                    }
                    return
                }

                if code == 401 {
                    self.resetDirectBridgeReadyOnFailure(
                        message: "Authentication failed while polling /api/launch (HTTP 401). Check your Bearer token."
                    )
                    return
                }

                if code == 200 {
                    guard let payload = RA2BridgeWireContract.parseLaunchResponseJSON(data) else {
                        self.resetDirectBridgeReadyOnFailure(
                            message: "Received an invalid launch payload from the remote bridge."
                        )
                        return
                    }
                    let userDir = self.config.userDirectoryProvider().path
                    guard RA2BridgeWireContract.commitLaunchFiles(payload.files, userDir: userDir) else {
                        self.resetDirectBridgeReadyOnFailure(
                            message: "Failed to write spawn.ini, mp.dat, and spawner.xdp to the user directory."
                        )
                        return
                    }

                    self.stateLock.lock()
                    guard var curConn = self.guestConnection,
                          curConn.isDirectBridge,
                          !self.matchInProgress
                    else {
                        self.stateLock.unlock()
                        return
                    }
                    curConn.directBridgeReady = false
                    self.guestConnection = curConn
                    self.matchInProgress = true
                    self.directPollReportedError = false
                    self.guestLastRev += 1
                    let inGameSnap = self.attachingLocalChatLocked(
                        to: RA2RoomStateSnapshot.makeDirectBridgeSnapshot(
                            rev: self.guestLastRev,
                            clientId: self.clientId,
                            nickname: curConn.nickname,
                            host: curConn.host,
                            port: curConn.port,
                            useHTTPS: curConn.useHTTPS,
                            requiresToken: curConn.requiresToken,
                            ready: false,
                            status: .inGame
                        )
                    )
                    self.latestSnapshot = inGameSnap
                    self.stateLock.unlock()

                    let ctx = RA2LobbyLaunchContext(
                        job: RA2BridgeSession.LaunchJob(
                            jobId: payload.jobId,
                            commandLine: payload.commandLine,
                            filesWritten: Int32(payload.files.count)
                        ),
                        adapterId: self.descriptor.id,
                        isHost: false,
                        roomId: inGameSnap.roomId
                    )
                    DispatchQueue.main.async {
                        self.onRoomStateChanged?(inGameSnap)
                        self.onMatchLaunch?(ctx)
                    }
                    return
                }

                self.stateLock.lock()
                let shouldAlert = !self.directPollReportedError
                self.directPollReportedError = true
                let _ = liveConn
                self.stateLock.unlock()

                if shouldAlert {
                    DispatchQueue.main.async {
                        self.onRoomError?("Remote bridge returned HTTP \(code) while polling /api/launch.")
                    }
                }
                self.ioQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.directBridgeLaunchPollStep(connection: connection, generation: generation)
                }
            }
        }

        if let task = task {
            stateLock.lock()
            if guestConnection?.isDirectBridge == true,
               guestConnection?.directBridgeReady == true,
               guestPollGeneration == generation
            {
                activeDirectPollTask = task
            } else {
                task.cancel()
            }
            stateLock.unlock()
        }
    }

    private func resetDirectBridgeReadyOnFailure(message: String) {
        stateLock.lock()
        guard var conn = guestConnection, conn.isDirectBridge else {
            stateLock.unlock()
            return
        }
        conn.directBridgeReady = false
        guestConnection = conn
        guestPollGeneration &+= 1
        guestLastRev += 1
        let snap = attachingLocalChatLocked(
            to: RA2RoomStateSnapshot.makeDirectBridgeSnapshot(
                rev: guestLastRev,
                clientId: clientId,
                nickname: conn.nickname,
                host: conn.host,
                port: conn.port,
                useHTTPS: conn.useHTTPS,
                requiresToken: conn.requiresToken,
                ready: false,
                status: .waiting
            )
        )
        latestSnapshot = snap
        stateLock.unlock()

        DispatchQueue.main.async {
            self.onRoomStateChanged?(snap)
            self.onRoomError?(message)
        }
    }

    // MARK: - Room Guest Background Long-Poll & Launch Claim

    private func guestStatePollStep(connection: GuestConnection, generation: UInt64) {
        stateLock.lock()
        let active = (guestConnection != nil)
            && (guestConnection?.isDirectBridge == false)
            && (guestPollGeneration == generation)
        let sinceRev = guestLastRev
        let inMatch = matchInProgress
        stateLock.unlock()
        guard active else { return }

        if inMatch {
            ioQueue.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                self?.guestStatePollStep(connection: connection, generation: generation)
            }
            return
        }

        let encodedCid = clientId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? clientId
        let path = "/api/room/state?client_id=\(encodedCid)&since_rev=\(sinceRev)&timeout=10"

        _ = sendRawRequest(
            connection: connection,
            method: "GET",
            pathAndQuery: path,
            body: nil,
            timeoutSec: 18
        ) { [weak self] result in
            guard let self = self else { return }
            self.stateLock.lock()
            let stillActive = (self.guestConnection != nil)
                && (self.guestConnection?.isDirectBridge == false)
                && (self.guestPollGeneration == generation)
            self.stateLock.unlock()
            guard stillActive else { return }

            switch result {
            case .failure(let err):
                DispatchQueue.main.async {
                    self.onRoomError?(err.localizedDescription)
                }
                self.ioQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.guestStatePollStep(connection: connection, generation: generation)
                }
            case .success(let (code, data)):
                if code == 401 {
                    DispatchQueue.main.async {
                        self.onRoomError?("Room authentication failed (token mismatch).")
                    }
                    self.ioQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                        self?.guestStatePollStep(connection: connection, generation: generation)
                    }
                    return
                }
                if code == 200,
                   let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any],
                   let snap = RA2RoomStateSnapshot.fromJSON(
                       dict,
                       serverHostAddress: connection.host,
                       fallbackPort: connection.port,
                       useHTTPS: connection.useHTTPS
                   )
                {
                    self.stateLock.lock()
                    let enriched = self.attachingLocalChatLocked(to: snap)
                    let changed = (self.latestSnapshot != enriched)
                    self.latestSnapshot = enriched
                    self.guestLastRev = enriched.rev
                    self.stateLock.unlock()

                    if changed {
                        DispatchQueue.main.async {
                            self.onRoomStateChanged?(enriched)
                        }
                    }
                    if snap.pendingLaunchForClient {
                        self.claimGuestLaunchIfNeeded(
                            connection: connection,
                            generation: generation,
                            roomId: snap.roomId
                        )
                    }
                    self.guestStatePollStep(connection: connection, generation: generation)
                } else {
                    self.ioQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        self?.guestStatePollStep(connection: connection, generation: generation)
                    }
                }
            }
        }
    }

    private func claimGuestLaunchIfNeeded(connection: GuestConnection, generation: UInt64, roomId: String) {
        stateLock.lock()
        guard guestConnection != nil,
              guestConnection?.isDirectBridge == false,
              guestPollGeneration == generation,
              !guestClaimingLaunch,
              !matchInProgress
        else {
            stateLock.unlock()
            return
        }
        guestClaimingLaunch = true
        stateLock.unlock()

        let encCid = clientId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? clientId
        let encName = connection.nickname.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Player"
        let path = "/api/launch?timeout=8&client_id=\(encCid)&name=\(encName)&platform=ipad"

        _ = sendRawRequest(
            connection: connection,
            method: "GET",
            pathAndQuery: path,
            body: nil,
            timeoutSec: 18
        ) { [weak self] result in
            guard let self = self else { return }
            self.stateLock.lock()
            self.guestClaimingLaunch = false
            let stillActive = (self.guestConnection != nil) && (self.guestPollGeneration == generation)
            self.stateLock.unlock()
            guard stillActive else { return }

            guard case .success(let (code, data)) = result,
                  code == 200,
                  let payload = RA2BridgeWireContract.parseLaunchResponseJSON(data)
            else {
                return
            }

            let userDir = self.config.userDirectoryProvider().path
            guard RA2BridgeWireContract.commitLaunchFiles(payload.files, userDir: userDir) else {
                DispatchQueue.main.async {
                    self.onRoomError?("Failed to write launch files to the user directory.")
                }
                return
            }

            self.stateLock.lock()
            self.matchInProgress = true
            self.stateLock.unlock()

            let ctx = RA2LobbyLaunchContext(
                job: RA2BridgeSession.LaunchJob(
                    jobId: payload.jobId,
                    commandLine: payload.commandLine,
                    filesWritten: Int32(payload.files.count)
                ),
                adapterId: self.descriptor.id,
                isHost: false,
                roomId: roomId
            )
            DispatchQueue.main.async {
                self.onMatchLaunch?(ctx)
            }
        }
    }

    private func postGuestDoneAttempt(
        connection: GuestConnection,
        jobId: String,
        bodyData: Data,
        attempt: Int,
        completion: @escaping (Bool) -> Void
    ) {
        _ = sendRawRequest(
            connection: connection,
            method: "POST",
            pathAndQuery: "/api/done/\(jobId)",
            body: bodyData,
            timeoutSec: 20
        ) { [weak self] result in
            guard let self = self else { return }
            if case .success(let (code, _)) = result, code == 200 {
                self.finishGuestMatchCycle(connection: connection, succeeded: true, completion: completion)
                return
            }

            let backoffs = self.config.reportDoneRetryBackoff
            if attempt < backoffs.count {
                let delay = backoffs[attempt]
                self.ioQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.postGuestDoneAttempt(
                        connection: connection,
                        jobId: jobId,
                        bodyData: bodyData,
                        attempt: attempt + 1,
                        completion: completion
                    )
                }
                return
            }

            self.finishGuestMatchCycle(connection: connection, succeeded: false, completion: completion)
        }
    }

    private func finishGuestMatchCycle(
        connection: GuestConnection,
        succeeded: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        stateLock.lock()
        matchInProgress = false
        if var liveConn = guestConnection, liveConn.isDirectBridge {
            liveConn.directBridgeReady = false
            guestConnection = liveConn
            guestPollGeneration &+= 1
            guestLastRev += 1
            let resetSnap = attachingLocalChatLocked(
                to: RA2RoomStateSnapshot.makeDirectBridgeSnapshot(
                    rev: guestLastRev,
                    clientId: clientId,
                    nickname: liveConn.nickname,
                    host: liveConn.host,
                    port: liveConn.port,
                    useHTTPS: liveConn.useHTTPS,
                    requiresToken: liveConn.requiresToken,
                    ready: false,
                    status: .waiting
                )
            )
            latestSnapshot = resetSnap
            stateLock.unlock()

            DispatchQueue.main.async {
                self.onRoomStateChanged?(resetSnap)
                completion(succeeded)
            }
            return
        }

        guestLastRev = 0
        let gen = guestPollGeneration
        let active = (guestConnection != nil)
        stateLock.unlock()

        if active {
            guestStatePollStep(connection: connection, generation: gen)
        }
        DispatchQueue.main.async {
            completion(succeeded)
        }
    }

    // MARK: - Transport Dispatch (POSIX Plain HTTP vs Foundation URLSession HTTPS)

    private func sendJSONRequest(
        connection: GuestConnection,
        method: String,
        pathAndQuery: String,
        jsonBody: [String: Any],
        timeoutSec: Int,
        completion: @escaping (Result<(Int, Data), RA2LobbyError>) -> Void
    ) {
        let data = try? JSONSerialization.data(withJSONObject: jsonBody, options: [])
        _ = sendRawRequest(
            connection: connection,
            method: method,
            pathAndQuery: pathAndQuery,
            body: data,
            timeoutSec: timeoutSec,
            completion: completion
        )
    }

    @discardableResult
    private func sendRawRequest(
        connection: GuestConnection,
        method: String,
        pathAndQuery: String,
        body: Data?,
        timeoutSec: Int,
        completion: @escaping (Result<(Int, Data), RA2LobbyError>) -> Void
    ) -> URLSessionDataTask? {
        if connection.useHTTPS {
            guard RA2BridgeWireContract.isValidHeaderToken(connection.token),
                  let url = RA2BridgeEndpointParser.buildHTTPSURL(
                      host: connection.host,
                      port: connection.port,
                      pathAndQuery: pathAndQuery
                  )
            else {
                completion(.failure(.invalidEndpoint("Invalid HTTPS server URL.")))
                return nil
            }
            var req = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: Double(max(5, timeoutSec))
            )
            req.httpMethod = method
            if !connection.token.isEmpty {
                req.setValue("Bearer \(connection.token)", forHTTPHeaderField: "Authorization")
            }
            if let body = body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = body
            }
            let task = urlSession.dataTask(with: req) { data, resp, err in
                if let err = err {
                    let nsErr = err as NSError
                    if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                        return
                    }
                    completion(.failure(.networkError(err.localizedDescription)))
                    return
                }
                guard let http = resp as? HTTPURLResponse else {
                    completion(.failure(.networkError("Invalid HTTPS response.")))
                    return
                }
                completion(.success((http.statusCode, data ?? Data())))
            }
            task.resume()
            return task
        } else {
            ioQueue.async {
                let res = RA2POSIXHTTPClient.request(
                    host: connection.host,
                    port: connection.port,
                    method: method,
                    pathAndQuery: pathAndQuery,
                    token: connection.token,
                    body: body,
                    timeoutSec: timeoutSec
                )
                switch res {
                case .failure(let err):
                    completion(.failure(err))
                case .success(let resp):
                    completion(.success((resp.statusCode, resp.body)))
                }
            }
            return nil
        }
    }
}
