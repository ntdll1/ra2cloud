import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if !RA2_LOBBY_TEST_COMPILED
// Self-bootstrapping entry so `swift targets/ipad/tests/test_ipad_lobby.swift`
// stages this file as `main.swift` (satisfying Xcode 16.4 multi-file `swiftc` rules)
// and compiles all pure-Foundation Bridge & Lobby modules into a single test binary.
func bootstrapAndRunLobbyTests() -> Never {
    let testFileURL = URL(fileURLWithPath: #filePath).standardizedFileURL
    let ipadDirURL = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    let sourceRelPaths = [
        "app/Sources/Bridge/RA2BridgeCore.swift",
        "app/Sources/Bridge/RA2BridgeSession.swift",
        "app/Sources/Lobby/RA2LobbyModels.swift",
        "app/Sources/Lobby/RA2LobbyAdapter.swift",
        "app/Sources/Lobby/RA2SpawnIniBuilder.swift",
        "app/Sources/Lobby/RA2UDPTunnelRelay.swift",
        "app/Sources/Lobby/RA2EmbeddedBridgeServer.swift",
        "app/Sources/Lobby/RA2BridgeLobbyAdapter.swift"
    ]
    let fm = FileManager.default
    var sourceURLs: [URL] = []
    for rel in sourceRelPaths {
        let url = ipadDirURL.appendingPathComponent(rel)
        guard fm.fileExists(atPath: url.path) else {
            FileHandle.standardError.write(Data("missing source file: \(url.path)\n".utf8))
            exit(2)
        }
        sourceURLs.append(url)
    }

    let tempDir = fm.temporaryDirectory.appendingPathComponent(
        "ra2-ipad-lobby-test-\(UUID().uuidString)",
        isDirectory: true
    )
    do {
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    } catch {
        FileHandle.standardError.write(Data("failed to create temp dir: \(error)\n".utf8))
        exit(2)
    }
    defer {
        try? fm.removeItem(at: tempDir)
    }

    let mainSwiftURL = tempDir.appendingPathComponent("main.swift")
    let binURL = tempDir.appendingPathComponent("test_ipad_lobby_bin")
    do {
        try fm.copyItem(at: testFileURL, to: mainSwiftURL)
    } catch {
        FileHandle.standardError.write(Data("failed to stage main.swift: \(error)\n".utf8))
        exit(2)
    }

    let compilerArgs = [
        "-swift-version", "5",
        "-DRA2_LOBBY_TEST_COMPILED"
    ] + sourceURLs.map { $0.path } + [
        mainSwiftURL.path,
        "-o", binURL.path
    ]

    let compileProc = Process()
    if fm.isExecutableFile(atPath: "/usr/bin/xcrun") {
        compileProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compileProc.arguments = ["swiftc"] + compilerArgs
    } else {
        compileProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        compileProc.arguments = ["swiftc"] + compilerArgs
    }
    do {
        try compileProc.run()
        compileProc.waitUntilExit()
    } catch {
        FileHandle.standardError.write(Data("failed to invoke swiftc: \(error)\n".utf8))
        exit(2)
    }
    if compileProc.terminationStatus != 0 {
        exit(compileProc.terminationStatus)
    }

    let runProc = Process()
    runProc.executableURL = binURL
    do {
        try runProc.run()
        runProc.waitUntilExit()
    } catch {
        FileHandle.standardError.write(Data("failed to run test binary: \(error)\n".utf8))
        exit(2)
    }
    try? fm.removeItem(at: tempDir)
    exit(runProc.terminationStatus)
}

bootstrapAndRunLobbyTests()

#else

private var passCount = 0
private var failureLabels: [String] = []

private func check(_ condition: Bool, _ label: String) {
    if condition {
        passCount += 1
        print("PASS: \(label)")
    } else {
        failureLabels.append(label)
        print("FAIL: \(label)")
    }
    fflush(stdout)
}

private func pumpMainRunLoop(for duration: TimeInterval) {
    let deadline = Date().addingTimeInterval(duration)
    while Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }
}

private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !predicate() && Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    return predicate()
}

private func makeTempDir(_ prefix: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - 1. Multi-Adapter Registry & Endpoint Parsing

private func testMultiAdapterRegistryAndJoinParser() {
    let tempDir = makeTempDir("ra2-reg")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let bridge = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-regtest",
        assetDirectoriesProvider: { [tempDir] },
        userDirectoryProvider: { tempDir },
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false
    ))
    let registry = RA2LobbyAdapterRegistry(primaryBridgeAdapter: bridge)
    let ids = registry.descriptors.map { $0.id }

    check(
        ids == ["bridge", "cncnet", "hongtu", "lanbowan", "battlenet", "ipx_udp"],
        "registry registers bridge primary adapter + 5 reserved platform stubs in order"
    )
    check(
        registry.activeAdapterId == "bridge" && registry.activeAdapter.descriptor.isAvailable,
        "bridge adapter is active and available by default"
    )

    for reservedId in ["cncnet", "hongtu", "lanbowan", "battlenet", "ipx_udp"] {
        let sel = registry.selectAdapter(id: reservedId)
        var rejected = false
        if case .failure(.adapterUnavailable) = sel {
            rejected = true
        }
        check(
            rejected && registry.activeAdapterId == "bridge",
            "selecting reserved adapter '\(reservedId)' fails gracefully without displacing active bridge"
        )
    }

    var stubCreateFailed = false
    registry.adapter(forId: "cncnet")?.createRoom(
        .init(roomName: "Test", hostNickname: "Cmdr")
    ) { res in
        if case .failure(.adapterUnavailable) = res {
            stubCreateFailed = true
        }
    }
    check(stubCreateFailed, "reserved stub createRoom returns .adapterUnavailable")

    // Manual join endpoint helper tests
    let shorthand = RA2BridgeLobbyEndpointHelper.parseJoinEndpoint(
        rawAddress: "192.168.1.25:16080",
        rawPort: "18080"
    )
    check(
        shorthand == .success(.init(host: "192.168.1.25", port: 16080, useHTTPS: false)),
        "shorthand IP:Port in Join address field overrides separate Port field"
    )

    let tailscale = RA2BridgeLobbyEndpointHelper.parseJoinEndpoint(
        rawAddress: "100.92.14.8",
        rawPort: "16080"
    )
    check(
        tailscale == .success(.init(host: "100.92.14.8", port: 16080, useHTTPS: false)),
        "bare Tailscale 100.x IP + port parses cleanly for plain HTTP"
    )

    let httpsURL = RA2BridgeLobbyEndpointHelper.parseJoinEndpoint(
        rawAddress: "https://lobby.example.com:8443/",
        rawPort: "16080"
    )
    check(
        httpsURL == .success(.init(host: "lobby.example.com", port: 8443, useHTTPS: true)),
        "full https:// URL switches join endpoint to HTTPS + 8443"
    )

    let badVNC = RA2BridgeLobbyEndpointHelper.parseJoinEndpoint(
        rawAddress: "https://lobby.example.com/vnc.html?autoconnect=1",
        rawPort: "443"
    )
    var rejectedVNC = false
    if case .failure(.invalidEndpoint(let msg)) = badVNC {
        rejectedVNC = (msg == RA2BridgeEndpointParser.rootURLPathError)
    }
    check(rejectedVNC, "pasting /vnc.html into LAN Hall Join field returns exact root URL error")
}

// MARK: - 2. RA2SpawnIniBuilder Parity (13 Rules, Alliances, Positions, Win uint32 Tunnel IP, Direct Mode)

private func testSpawnIniBuilderParity() {
    check(
        RA2SpawnIniBuilder.dottedIPv4ToUInt32Decimal("192.168.1.190") == "3232235966" &&
        RA2SpawnIniBuilder.dottedIPv4ToUInt32Decimal("192.168.1.50") == "3232235826",
        "dottedIPv4ToUInt32Decimal matches Python ipaddress.IPv4Address int conversion"
    )
    check(
        RA2SpawnIniBuilder.sanitizePlayerName("Cmdr 火线!@#_01-LongNameExceeding16", fallback: "P1") == "Cmdr_01-LongName",
        "sanitizePlayerName strips non-ASCII/symbols and truncates to 16 chars"
    )

    var slots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
    slots[0] = RA2RoomSlot(
        slot: 1, kind: .human, clientId: "ipad-host", playerId: "P1", name: "HostPad",
        platform: "ipad", isHost: true, ready: true, autoReady: false, online: true,
        difficulty: nil, side: 1, color: 1, pos: "0", team: 1, lanIP: "192.168.1.10", tunnelIPFormat: "dotted"
    )
    slots[1] = RA2RoomSlot(
        slot: 2, kind: .human, clientId: "ipad-guest", playerId: "P2", name: "GuestPad",
        platform: "ipad", isHost: false, ready: true, autoReady: false, online: true,
        difficulty: nil, side: 8, color: 2, pos: "", team: 2, lanIP: "192.168.1.11", tunnelIPFormat: "dotted"
    )
    slots[2] = RA2RoomSlot(
        slot: 3, kind: .human, clientId: "win-guest", playerId: "P3", name: "WinPlayer",
        platform: "win", isHost: false, ready: true, autoReady: true, online: true,
        difficulty: nil, side: 10, color: 6, pos: "5", team: 2, lanIP: "192.168.1.12", tunnelIPFormat: nil
    )
    var aiSlot = RA2RoomSlot.aiSlot(number: 8, difficulty: 0, side: 7, color: 4)
    aiSlot.pos = "7"
    aiSlot.team = 1
    slots[7] = aiSlot

    var settings = RA2RoomMatchSettings(
        mapName: "mp.dat",
        unitCount: 8,
        credits: 25000,
        gameSpeed: 2,
        superweapons: false,
        crates: true
    )
    settings.rules.fogOfWar = true
    settings.rules.bases = false
    settings.rules.attackNeutralUnits = false
    settings.rules.multiEngineer = true
    settings.rules.shortGame = false
    settings.rules.ra2Mode = true
    settings.rules.disableChat = true

    do {
        let built = try RA2SpawnIniBuilder.buildRoomSpawnInis(.init(
            slots: slots,
            settings: settings,
            networkMode: .tunnel,
            tunnelIP: "192.168.1.190",
            tunnelPort: 50000,
            seed: 123456,
            gameId: 87654321
        ))
        check(
            built.entries.count == 3 && built.humanCount == 3 && built.aiCount == 1,
            "buildRoomSpawnInis produces 3 human entries + 1 AI count"
        )

        let hostIni = built.entries[0].spawnIni
        let winIni = built.entries[2].spawnIni

        // Verify CRLF line endings
        check(
            hostIni.contains("\r\n") && !hostIni.replacingOccurrences(of: "\r\n", with: "").contains("\n"),
            "spawn.ini uses strict CRLF line endings"
        )

        // Verify Host settings, Yes/No vs True/False rules, Other1/Other2, AI Multi4, Alliances, SpawnLocations, and dotted Tunnel IP
        check(
            hostIni.contains("Name=HostPad\r\n") &&
            hostIni.contains("PlayerCount=3\r\n") &&
            hostIni.contains("AIPlayers=1\r\n") &&
            hostIni.contains("Port=28581\r\n") &&
            hostIni.contains("Superweapons=False\r\n") &&
            hostIni.contains("Crates=True\r\n") &&
            hostIni.contains("ShortGame=False\r\n") &&
            hostIni.contains("MultiEngineer=True\r\n") &&
            hostIni.contains("Ra2Mode=True\r\n") &&
            hostIni.contains("DisableChat=True\r\n") &&
            hostIni.contains("FogOfWar=Yes\r\n") &&
            hostIni.contains("Bases=No\r\n") &&
            hostIni.contains("AttackNeutralUnits=No\r\n") &&
            hostIni.contains("SidebarHack=Yes\r\n"),
            "all 13 boolean rules serialize with exact True/False vs Yes/No casing"
        )

        // For Host: ordered_houses = [Host(team 1, idx 0), GuestPad(team 2, idx 1), WinPlayer(team 2, idx 2), AI(team 1, idx 3)]
        check(
            hostIni.contains("[HouseHandicaps]\r\nMulti4=0\r\n") &&
            hostIni.contains("[HouseCountries]\r\nMulti4=7\r\n") &&
            hostIni.contains("[HouseColors]\r\nMulti4=4\r\n") &&
            hostIni.contains("[Multi1_Alliances]\r\nHouseAllyOne=3\r\n") &&
            hostIni.contains("[Multi2_Alliances]\r\nHouseAllyOne=2\r\n") &&
            hostIni.contains("[Multi3_Alliances]\r\nHouseAllyOne=1\r\n") &&
            hostIni.contains("[Multi4_Alliances]\r\nHouseAllyOne=0\r\n") &&
            hostIni.contains("[SpawnLocations]\r\nMulti1=0\r\nMulti2=\r\nMulti3=5\r\nMulti4=7\r\n"),
            "AI Multi4, 0-based [MultiX_Alliances], and 0-based [SpawnLocations] match lan_lobby.py"
        )

        check(
            hostIni.contains("[Tunnel]\r\nIp=192.168.1.190\r\nPort=50000\r\n") &&
            hostIni.contains("Ip=0.0.0.0\r\nPort=28582\r\n") &&
            hostIni.contains("Ip=0.0.0.0\r\nPort=28583\r\n"),
            "iPad Host spawn.ini uses dotted [Tunnel] Ip and 0.0.0.0 peer IPs"
        )

        // For WinPlayer: ordered_houses = [WinPlayer(team 2, idx 0, pos 5), Host(team 1, idx 1, pos 0), GuestPad(team 2, idx 2, pos ""), AI(team 1, idx 3, pos 7)]
        check(
            winIni.contains("Name=WinPlayer\r\n") &&
            winIni.contains("Port=28583\r\n") &&
            winIni.contains("[Multi1_Alliances]\r\nHouseAllyOne=2\r\n") &&
            winIni.contains("[SpawnLocations]\r\nMulti1=5\r\nMulti2=0\r\nMulti3=\r\nMulti4=7\r\n") &&
            winIni.contains("[Tunnel]\r\nIp=3232235966\r\nPort=50000\r\n"),
            "Windows platform=win spawn.ini rotates ordered_houses and writes uint32 [Tunnel] Ip=3232235966"
        )

        // Direct mode check
        let directBuilt = try RA2SpawnIniBuilder.buildRoomSpawnInis(.init(
            slots: slots,
            settings: settings,
            networkMode: .direct,
            tunnelIP: "192.168.1.190",
            tunnelPort: 50000,
            seed: 123456,
            gameId: 87654321
        ))
        let directHostIni = directBuilt.entries[0].spawnIni
        check(
            !directHostIni.contains("[Tunnel]") &&
            directHostIni.contains("Ip=192.168.1.11\r\nPort=28582\r\n") &&
            directHostIni.contains("Ip=192.168.1.12\r\nPort=28583\r\n"),
            "direct mode omits [Tunnel] and writes peer LAN IPs into [Other1]/[Other2]"
        )
    } catch {
        check(false, "buildRoomSpawnInis threw unexpected error: \(error)")
    }
}

// MARK: - 3. RA2UDPTunnelRelay Forwarding, 15s Queue, Port Fallback & Session Reset

private func makeBoundUDPSocket() -> (fd: Int32, port: Int32) {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    var tv = timeval(tv_sec: 1, tv_usec: 500_000)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_in()
    #if canImport(Darwin)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
    _ = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    var actual = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            getsockname(fd, sa, &len)
        }
    }
    return (fd, Int32(UInt16(bigEndian: actual.sin_port)))
}

private func sendTunnelPacket(from fd: Int32, toPort relayPort: Int32, srcId: UInt16, dstId: UInt16, text: String) {
    var pkt = Data([
        UInt8((srcId >> 8) & 0xFF), UInt8(srcId & 0xFF),
        UInt8((dstId >> 8) & 0xFF), UInt8(dstId & 0xFF)
    ])
    pkt.append(Data(text.utf8))

    var dst = sockaddr_in()
    #if canImport(Darwin)
    dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    dst.sin_family = sa_family_t(AF_INET)
    dst.sin_port = UInt16(relayPort).bigEndian
    _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &dst.sin_addr) }

    pkt.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        _ = withUnsafePointer(to: &dst) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(fd, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}

private func recvTunnelPacket(on fd: Int32) -> Data? {
    var buf = [UInt8](repeating: 0, count: 2048)
    let n = recv(fd, &buf, buf.count, 0)
    guard n > 0 else { return nil }
    return Data(bytes: buf, count: n)
}

private func testUDPTunnelRelayForwardingAndQueue() {
    let (occupiedFD, occupiedPort) = makeBoundUDPSocket()
    defer { close(occupiedFD) }

    let relay = RA2UDPTunnelRelay()
    defer { relay.stop() }

    do {
        let relayPort = try relay.start(
            bindAddress: "127.0.0.1",
            preferredPort: occupiedPort,
            allowPortFallback: true
        )
        check(
            relayPort > 0 && relayPort != occupiedPort,
            "RA2UDPTunnelRelay automatically falls back to a free port when preferredPort is occupied"
        )

        let (sockA, _) = makeBoundUDPSocket()
        let (sockB, _) = makeBoundUDPSocket()
        defer {
            close(sockA)
            close(sockB)
        }

        // 1. Client A (28581) sends packet to unregistered Client B (28582) -> should queue!
        sendTunnelPacket(from: sockA, toPort: relayPort, srcId: 28581, dstId: 28582, text: "HELLO_FROM_A")
        let queuedOK = waitUntil(timeout: 2.0) {
            relay.stats().packetsQueuedInitially == 1 && relay.stats().pendingPackets == 1
        }
        check(queuedOK, "packet to unregistered dst_id=28582 is buffered in 15s pending queue")

        // 2. Client B (28582) sends keepalive (dst=0) -> registers B and flushes queued packet!
        sendTunnelPacket(from: sockB, toPort: relayPort, srcId: 28582, dstId: 0, text: "KEEPALIVE")
        let gotQueuedAtB = recvTunnelPacket(on: sockB)
        let gotTextB = gotQueuedAtB.flatMap { String(data: $0.dropFirst(4), encoding: .utf8) }
        check(
            gotTextB == "HELLO_FROM_A",
            "Client B receives buffered packet from A immediately upon registering with relay"
        )

        // 3. Client B replies directly to registered Client A (28581)
        sendTunnelPacket(from: sockB, toPort: relayPort, srcId: 28582, dstId: 28581, text: "REPLY_FROM_B")
        let gotReplyAtA = recvTunnelPacket(on: sockA)
        let gotTextA = gotReplyAtA.flatMap { String(data: $0.dropFirst(4), encoding: .utf8) }
        check(
            gotTextA == "REPLY_FROM_B" && relay.stats().packetsForwarded == 2,
            "registered bidirectional UDP tunnel forwarding succeeds"
        )

        // 4. Session clear resets mappings
        relay.clearSessions()
        let st = relay.stats()
        check(
            st.registeredClientIds.isEmpty && st.pendingPackets == 0,
            "clearSessions() clears registered endpoints and pending buffers"
        )
    } catch {
        check(false, "RA2UDPTunnelRelay threw error: \(error)")
    }
}

// MARK: - 4. Full End-to-End Loopback Flow (Discovery -> Join -> Ready Gate -> since_rev -> Win Auto-Seat -> 3-Way Launch -> /api/done Reset)

private func testEndToEndLobbyRoomLifecycle() {
    let hostAssetsDir = makeTempDir("ra2-host-assets")
    let hostUserDir = makeTempDir("ra2-host-user")
    let guestAssetsDir = makeTempDir("ra2-guest-assets")
    let guestUserDir = makeTempDir("ra2-guest-user")
    defer {
        for d in [hostAssetsDir, hostUserDir, guestAssetsDir, guestUserDir] {
            try? FileManager.default.removeItem(at: d)
        }
    }

    // Populate Maps/ subdirectory + spawner2.xdp fallback (no spawner.xdp!) to test asset scanning
    let mapsSubdir = hostAssetsDir.appendingPathComponent("Maps", isDirectory: true)
    try! FileManager.default.createDirectory(at: mapsSubdir, withIntermediateDirectories: true)
    let customMapBytes = Data("; Custom YR Arena Map\r\n[Basic]\r\nName=Snow Arena\r\n".utf8)
    let spawner2Bytes = Data("; Spawner2 Fallback Rules\r\n[General]\r\n".utf8)
    try! customMapBytes.write(to: mapsSubdir.appendingPathComponent("snow_arena.yrm"))
    try! spawner2Bytes.write(to: hostAssetsDir.appendingPathComponent("spawner2.xdp"))

    // Reserve and release an ephemeral UDP port for deterministic local discovery test
    let (probeFD, candidateDiscPort) = makeBoundUDPSocket()
    close(probeFD)

    let hostAdapter = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-host-01",
        assetDirectoriesProvider: { [hostAssetsDir] },
        userDirectoryProvider: { hostUserDir },
        discoveryPort: candidateDiscPort,
        allowDiscoveryPortFallback: true,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false,
        reportDoneRetryBackoff: [0.05]
    ))

    // 1. Host creates room
    var createdSnap: RA2RoomStateSnapshot?
    hostAdapter.createRoom(.init(
        roomName: "Red Alert LAN Room",
        hostNickname: "HostCmdr",
        httpPort: 0, // ephemeral free HTTP port
        udpRelayPort: 0, // ephemeral free UDP relay port
        discoveryPort: candidateDiscPort,
        token: "",
        preferredLanIP: "192.168.1.50"
    )) { res in
        if case .success(let snap) = res {
            createdSnap = snap
        }
    }

    let hostStarted = waitUntil { createdSnap != nil }
    guard hostStarted,
          let initialHostSnap = createdSnap,
          let embeddedServer = hostAdapter.activeEmbeddedServer
    else {
        check(false, "Host createRoom failed")
        return
    }

    let actualHTTPPort = embeddedServer.httpPort
    let actualDiscPort = embeddedServer.boundDiscoveryPort
    check(
        actualHTTPPort > 0 &&
        actualDiscPort > 0 &&
        initialHostSnap.maps.contains(where: { $0.id == "snow_arena.yrm" }) &&
        initialHostSnap.slots[0].kind == .human &&
        initialHostSnap.slots[0].isHost &&
        initialHostSnap.slots[7].kind == .ai,
        "Host starts embedded HTTP + UDP discovery responder and scans Maps/snow_arena.yrm"
    )

    // 2. Guest discovers Host room via UDP discovery
    let guestAdapter = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-guest-02",
        assetDirectoriesProvider: { [guestAssetsDir] },
        userDirectoryProvider: { guestUserDir },
        discoveryPort: actualDiscPort,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false,
        reportDoneRetryBackoff: [0.05]
    ))
    defer {
        guestAdapter.stopDiscovery()
        guestAdapter.leaveOrCloseRoom(completion: nil)
        hostAdapter.leaveOrCloseRoom(completion: nil)
        pumpMainRunLoop(for: 0.05)
    }

    var discoveredRooms: [RA2DiscoveredRoom] = []
    guestAdapter.onDiscoveredRoomsChanged = { rooms in
        discoveredRooms = rooms
    }
    guestAdapter.startDiscovery()

    let foundViaUDP = waitUntil(timeout: 4.0) {
        discoveredRooms.contains(where: { $0.roomId == initialHostSnap.roomId && $0.httpPort == actualHTTPPort })
    }
    guestAdapter.stopDiscovery()
    check(foundViaUDP, "Guest discovers Host room via UDP RA2BRIDGE_DISCOVER_V1 -> RA2BRIDGE_ROOM_V1")

    // 3. Guest joins room -> seated in Slot 2 with ready == false
    var guestLatestSnap: RA2RoomStateSnapshot?
    var hostLatestSnap: RA2RoomStateSnapshot = initialHostSnap
    hostAdapter.onRoomStateChanged = { snap in
        if let s = snap { hostLatestSnap = s }
    }
    guestAdapter.onRoomStateChanged = { snap in
        guestLatestSnap = snap
    }

    var joinOK = false
    guestAdapter.joinRoom(.init(
        host: "127.0.0.1",
        port: actualHTTPPort,
        useHTTPS: false,
        token: "",
        nickname: "GuestPad"
    )) { res in
        if case .success(let snap) = res {
            guestLatestSnap = snap
            joinOK = true
        }
    }
    let joined = waitUntil { joinOK && hostLatestSnap.humanCount == 2 }
    check(
        joined &&
        guestLatestSnap?.slots[1].clientId == "ipad-guest-02" &&
        guestLatestSnap?.slots[1].ready == false,
        "iPad Guest joins Slot 2 with ready=false and syncs to Host"
    )

    // 4. Unready guest blocks Host match start!
    var blockedByUnready = false
    hostAdapter.startMatch { res in
        if case .failure(.notReady) = res {
            blockedByUnready = true
        }
    }
    let checkedBlock = waitUntil { blockedByUnready }
    check(checkedBlock, "Host startMatch is blocked with .notReady while iPad Guest is unready")

    // 5. Host updates settings -> Guest wakes via `/api/room/state?since_rev=...` long-poll
    var newSettings = hostLatestSnap.settings
    newSettings.mapName = "snow_arena.yrm"
    newSettings.credits = 35000
    newSettings.unitCount = 6
    newSettings.rules.fogOfWar = true
    hostAdapter.updateRoom(.init(
        networkMode: .tunnel,
        tunnelIP: "192.168.1.50",
        settings: newSettings
    )) { _ in }

    let guestSyncedSettings = waitUntil(timeout: 4.0) {
        guestLatestSnap?.settings.mapName == "snow_arena.yrm" &&
        guestLatestSnap?.settings.credits == 35000 &&
        guestLatestSnap?.settings.unitCount == 6 &&
        guestLatestSnap?.settings.rules.fogOfWar == true
    }
    check(guestSyncedSettings, "Host room update immediately wakes Guest since_rev long-poll")

    // 6. Headless Windows `ra2ol_win_client.ps1` (`platform=win`) starts polling `/api/launch`
    let winLock = NSLock()
    var winLaunchResponseData: Data?
    var winLaunchHTTPCode: Int = 0
    let winThread = Thread {
        let res = RA2POSIXHTTPClient.request(
            host: "127.0.0.1",
            port: actualHTTPPort,
            method: "GET",
            pathAndQuery: "/api/launch?timeout=12&target=win-pc-03&name=WinDesktop&platform=win",
            timeoutSec: 16
        )
        winLock.lock()
        if case .success(let resp) = res {
            winLaunchHTTPCode = resp.statusCode
            winLaunchResponseData = resp.body
        }
        winLock.unlock()
    }
    winThread.start()

    // Wait for Windows poller to auto-seat into Slot 3 with ready == true (`autoReady == true`)
    let winAutoSeated = waitUntil(timeout: 4.0) {
        hostLatestSnap.slots[2].kind == .human &&
        hostLatestSnap.slots[2].clientId == "win-pc-03" &&
        hostLatestSnap.slots[2].platform == "win" &&
        hostLatestSnap.slots[2].ready == true &&
        guestLatestSnap?.slots[2].clientId == "win-pc-03"
    }
    check(
        winAutoSeated,
        "headless Windows platform=win poller auto-seats into Slot 3 with ready=true on Host & Guest"
    )

    // 7. iPad Guest toggles ready = true -> Host starts match -> all 3 endpoints receive their jobs!
    var hostLaunchCtx: RA2LobbyLaunchContext?
    var guestLaunchCtx: RA2LobbyLaunchContext?
    hostAdapter.onMatchLaunch = { ctx in hostLaunchCtx = ctx }
    guestAdapter.onMatchLaunch = { ctx in guestLaunchCtx = ctx }

    var guestReadied = false
    guestAdapter.setReady(true) { res in
        if case .success(let s) = res {
            guestReadied = s.slots[1].ready
        }
    }
    _ = waitUntil { guestReadied && hostLatestSnap.allGuestsReady }

    var startMatchSucceeded = false
    hostAdapter.startMatch { res in
        if case .success = res {
            startMatchSucceeded = true
        }
    }

    let allThreeLaunched = waitUntil(timeout: 5.0) {
        winLock.lock()
        let winGot200 = (winLaunchHTTPCode == 200 && winLaunchResponseData != nil)
        winLock.unlock()
        return startMatchSucceeded && hostLaunchCtx != nil && guestLaunchCtx != nil && winGot200
    }
    check(allThreeLaunched, "Host iPad, Guest iPad, and Windows poller all receive match launch jobs")

    // Verify Host files on disk
    let hostSpawnText = (try? String(contentsOf: hostUserDir.appendingPathComponent("spawn.ini"), encoding: .utf8)) ?? ""
    let hostMapDisk = try? Data(contentsOf: hostUserDir.appendingPathComponent("mp.dat"))
    let hostXdpDisk = try? Data(contentsOf: hostUserDir.appendingPathComponent("spawner.xdp"))
    check(
        hostSpawnText.contains("Name=HostCmdr\r\n") &&
        hostSpawnText.contains("PlayerCount=3\r\n") &&
        hostSpawnText.contains("Credits=35000\r\n") &&
        hostSpawnText.contains("FogOfWar=Yes\r\n") &&
        hostSpawnText.contains("Port=28581\r\n") &&
        hostSpawnText.contains("[Tunnel]\r\nIp=192.168.1.50\r\n") &&
        hostMapDisk == customMapBytes &&
        hostXdpDisk == spawner2Bytes,
        "Host iPad commits spawn.ini (dotted Tunnel IP), Maps/snow_arena.yrm as mp.dat, and spawner2.xdp fallback"
    )

    // Verify Guest iPad files on disk
    let guestSpawnText = (try? String(contentsOf: guestUserDir.appendingPathComponent("spawn.ini"), encoding: .utf8)) ?? ""
    let guestMapDisk = try? Data(contentsOf: guestUserDir.appendingPathComponent("mp.dat"))
    check(
        guestSpawnText.contains("Name=GuestPad\r\n") &&
        guestSpawnText.contains("Port=28582\r\n") &&
        guestSpawnText.contains("[Tunnel]\r\nIp=192.168.1.50\r\n") &&
        guestMapDisk == customMapBytes,
        "Guest iPad wakes via pending_launch_for_client and commits dotted Tunnel IP spawn.ini + mp.dat"
    )

    // Verify Windows `platform=win` payload received uint32 `[Tunnel] Ip=3232235826`!
    winLock.lock()
    let winData = winLaunchResponseData ?? Data()
    winLock.unlock()
    if let winPayload = RA2BridgeWireContract.parseLaunchResponseJSON(winData),
       let winSpawnData = winPayload.files["spawn.ini"],
       let winSpawnText = String(data: winSpawnData, encoding: .utf8)
    {
        check(
            winPayload.commandLine == "gamemd-spawn.exe -SPAWN" &&
            winSpawnText.contains("Name=WinDesktop\r\n") &&
            winSpawnText.contains("Port=28583\r\n") &&
            winSpawnText.contains("[Tunnel]\r\nIp=3232235826\r\n"),
            "Windows platform=win client receives big-endian decimal uint32 [Tunnel] Ip=3232235826"
        )
    } else {
        check(false, "Windows launch JSON parse failed")
    }

    // 8. Post-match `/api/done/<job_id>` report resets room to `waiting` and interactive guest `ready=false`
    try! Data("FAKE_STATS_DMP_1660B".utf8).write(to: guestUserDir.appendingPathComponent("stats.dmp"))
    try! Data("HOST_STATS_DMP_1660B".utf8).write(to: hostUserDir.appendingPathComponent("stats.dmp"))

    var guestReported = false
    var hostReported = false
    if let gJobId = guestLaunchCtx?.job.jobId {
        guestAdapter.reportMatchDone(jobId: gJobId, exitCode: 0) { ok in
            guestReported = ok
        }
    }
    if let hJobId = hostLaunchCtx?.job.jobId {
        hostAdapter.reportMatchDone(jobId: hJobId, exitCode: 0) { ok in
            hostReported = ok
        }
    }

    let postMatchReset = waitUntil(timeout: 4.0) {
        guestReported &&
        hostReported &&
        hostLatestSnap.status == .waiting &&
        hostLatestSnap.slots[1].ready == false &&
        hostLatestSnap.slots[2].ready == true && // headless Win stays autoReady
        guestLatestSnap?.status == .waiting &&
        guestLatestSnap?.slots[1].ready == false
    }
    check(
        postMatchReset && embeddedServer.resultsSnapshot().count == 2,
        "POST /api/done resets room to waiting, resets interactive iPad Guest ready=false, and keeps Win autoReady=true"
    )

    // 9. Guest leaves room -> Slot 2 returns to empty
    var guestLeft = false
    guestAdapter.leaveOrCloseRoom { guestLeft = true }
    let slotCleared = waitUntil(timeout: 3.0) {
        guestLeft && hostLatestSnap.slots[1].kind == .empty
    }
    check(slotCleared, "POST /api/room/leave clears Guest slot back to empty")
}

// MARK: - 5. Token Auth & 8-Human Room Full (Default AI Replacement + 409)

private func testTokenAuthAndEightHumanCapacity() {
    let tmp = makeTempDir("ra2-cap")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let server = RA2EmbeddedBridgeServer(config: .init(
        roomName: "Protected Room",
        hostClientId: "host-p1",
        hostNickname: "Host1",
        preferredHTTPPort: 0,
        preferredUDPPort: 0,
        discoveryPort: 0,
        enableBonjour: false,
        token: "room-secret-123",
        assetDirectories: [tmp],
        userDirectory: tmp
    ))
    defer { server.stop() }

    guard let _ = try? server.start() else {
        check(false, "Protected server failed to start")
        return
    }
    let port = server.httpPort

    // Public endpoints work without token
    let infoRes = RA2POSIXHTTPClient.request(host: "127.0.0.1", port: port, method: "GET", pathAndQuery: "/api/room/info")
    var publicInfoOK = false
    if case .success(let resp) = infoRes,
       resp.statusCode == 200,
       let obj = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any]
    {
        publicInfoOK = ((obj["requires_token"] as? Bool) == true)
    }
    check(publicInfoOK, "/api/room/info is public without token and reports requires_token=true")

    // Protected join without token -> 401
    let unauthJoin = RA2POSIXHTTPClient.request(
        host: "127.0.0.1",
        port: port,
        method: "POST",
        pathAndQuery: "/api/room/join",
        token: "",
        body: Data("{\"client_id\":\"g2\",\"name\":\"G2\"}".utf8)
    )
    var saw401 = false
    if case .success(let resp) = unauthJoin { saw401 = (resp.statusCode == 401) }
    check(saw401, "/api/room/join without Bearer token returns 401 Unauthorized")

    // Fill slots 2..8 (7 guests -> 8th human automatically replaces unedited Slot 8 default Easy AI!)
    var allSevenJoined = true
    for n in 2...8 {
        let body = Data("{\"client_id\":\"guest-\(n)\",\"name\":\"Player\(n)\",\"platform\":\"ipad\"}".utf8)
        let res = RA2POSIXHTTPClient.request(
            host: "127.0.0.1",
            port: port,
            method: "POST",
            pathAndQuery: "/api/room/join",
            token: "room-secret-123",
            body: body
        )
        if case .success(let resp) = res, resp.statusCode == 200 {
            continue
        } else {
            allSevenJoined = false
        }
    }
    check(
        allSevenJoined && server.snapshot().humanCount == 8 && server.snapshot().aiCount == 0,
        "7 guests join slots 2..8 (8th human replaces unedited default Slot 8 AI)"
    )

    // 9th human -> 409 Conflict room_full
    let ninthRes = RA2POSIXHTTPClient.request(
        host: "127.0.0.1",
        port: port,
        method: "POST",
        pathAndQuery: "/api/room/join",
        token: "room-secret-123",
        body: Data("{\"client_id\":\"guest-9\",\"name\":\"Overflow\"}".utf8)
    )
    var saw409 = false
    if case .success(let resp) = ninthRes { saw409 = (resp.statusCode == 409) }
    check(saw409, "9th human joining an 8-human room receives 409 room_full")
}

func runAllIPadLobbyTests() -> Int32 {
    testMultiAdapterRegistryAndJoinParser()
    testSpawnIniBuilderParity()
    testUDPTunnelRelayForwardingAndQueue()
    testEndToEndLobbyRoomLifecycle()
    testTokenAuthAndEightHumanCapacity()

    if failureLabels.isEmpty {
        print("ALL \(passCount) IPAD NATIVE LOBBY TESTS PASSED")
        return 0
    } else {
        print("FAILED \(failureLabels.count) TEST(S): \(failureLabels)")
        return 1
    }
}

exit(runAllIPadLobbyTests())
#endif
