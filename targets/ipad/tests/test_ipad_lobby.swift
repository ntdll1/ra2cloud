import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if !RA2_LOBBY_TEST_COMPILED
// Self-bootstrapping entry so `swift targets/ipad/tests/test_ipad_lobby.swift`
// compiles `RA2MixArchive.c` via `clang -std=c11`, stages this file as `main.swift`
// (satisfying Xcode 16.4 multi-file `swiftc` rules), and links all pure-Foundation
// Bridge & Lobby modules into a single test binary.
func bootstrapAndRunLobbyTests() -> Never {
    let testFileURL = URL(fileURLWithPath: #filePath).standardizedFileURL
    let ipadDirURL = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    let mixHeaderURL = ipadDirURL.appendingPathComponent("app/Sources/Lobby/RA2MixArchive.h")
    let mixCSourceURL = ipadDirURL.appendingPathComponent("app/Sources/Lobby/RA2MixArchive.c")
    let sourceRelPaths = [
        "app/Sources/App/RA2GameViewportLayout.swift",
        "app/Sources/Bridge/RA2BridgeCore.swift",
        "app/Sources/Bridge/RA2BridgeSession.swift",
        "app/Sources/Lobby/RA2LobbyModels.swift",
        "app/Sources/Lobby/RA2LobbyAdapter.swift",
        "app/Sources/Lobby/HTPlatform/RA2HTPlatformModels.swift",
        "app/Sources/Lobby/HTPlatform/RA2HTPlatformWireCodec.swift",
        "app/Sources/Lobby/HTPlatform/RA2HTPlatformLobbyAdapter.swift",
        "app/Sources/Lobby/RA2HTPlatformViewModel.swift",
        "app/Sources/Lobby/RA2HTPlatformViewControllers.swift",
        "app/Sources/Lobby/RA2SpawnIniBuilder.swift",
        "app/Sources/Lobby/RA2UDPTunnelRelay.swift",
        "app/Sources/Lobby/RA2MapPreview.swift",
        "app/Sources/Lobby/RA2MixCatalog.swift",
        "app/Sources/Lobby/RA2EmbeddedBridgeServer.swift",
        "app/Sources/Lobby/RA2BridgeLobbyAdapter.swift"
    ]
    let fm = FileManager.default
    for requiredCFile in [mixHeaderURL, mixCSourceURL] {
        guard fm.fileExists(atPath: requiredCFile.path) else {
            FileHandle.standardError.write(Data("missing C source file: \(requiredCFile.path)\n".utf8))
            exit(2)
        }
    }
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

    let mixObjURL = tempDir.appendingPathComponent("RA2MixArchive.o")
    let cCompileProc = Process()
    let cArgs = [
        "-std=c11",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-O2",
        "-c", mixCSourceURL.path,
        "-o", mixObjURL.path
    ]
    if fm.isExecutableFile(atPath: "/usr/bin/xcrun") {
        cCompileProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        cCompileProc.arguments = ["clang"] + cArgs
    } else {
        cCompileProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        cCompileProc.arguments = ["clang"] + cArgs
    }
    do {
        try cCompileProc.run()
        cCompileProc.waitUntilExit()
    } catch {
        FileHandle.standardError.write(Data("failed to invoke clang: \(error)\n".utf8))
        exit(2)
    }
    if cCompileProc.terminationStatus != 0 {
        exit(cCompileProc.terminationStatus)
    }

    let mainSwiftURL = tempDir.appendingPathComponent("main.swift")
    let binURL = tempDir.appendingPathComponent("test_ipad_lobby_bin")
    do {
        try fm.copyItem(at: testFileURL, to: mainSwiftURL)
    } catch {
        FileHandle.standardError.write(Data("failed to stage main.swift: \(error)\n".utf8))
        exit(2)
    }

    #if os(Linux)
    let platformLinkerFlags = ["-use-ld=lld"]
    var compiledSourcePaths: [String] = []
    for (idx, srcURL) in sourceURLs.enumerated() {
        let stagedURL = tempDir.appendingPathComponent("\(idx)_\(srcURL.lastPathComponent)")
        do {
            var srcText = try String(contentsOf: srcURL, encoding: .utf8)
            if !srcText.contains("FoundationNetworking") {
                srcText = "#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n" + srcText
            }
            try srcText.write(to: stagedURL, atomically: true, encoding: .utf8)
            compiledSourcePaths.append(stagedURL.path)
        } catch {
            FileHandle.standardError.write(Data("failed to stage source \(srcURL.path): \(error)\n".utf8))
            exit(2)
        }
    }
    #else
    let platformLinkerFlags: [String] = []
    let compiledSourcePaths = sourceURLs.map { $0.path }
    #endif
    let compilerArgs = [
        "-swift-version", "5",
        "-DRA2_LOBBY_TEST_COMPILED",
        "-import-objc-header", mixHeaderURL.path
    ] + platformLinkerFlags + compiledSourcePaths + [
        mixObjURL.path,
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
    runProc.environment = ProcessInfo.processInfo.environment.merging([
        "RA2_IPAD_DIR_PATH": ipadDirURL.path
    ]) { _, new in new }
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

#if os(Linux)
let SOCK_STREAM: Int32 = Int32(Glibc.SOCK_STREAM.rawValue)
let SOCK_DGRAM: Int32 = Int32(Glibc.SOCK_DGRAM.rawValue)
let IPPROTO_TCP: Int32 = Int32(Glibc.IPPROTO_TCP)
let IPPROTO_UDP: Int32 = Int32(Glibc.IPPROTO_UDP)
let IFF_UP: Int32 = Int32(Glibc.IFF_UP)
let IFF_LOOPBACK: Int32 = Int32(Glibc.IFF_LOOPBACK)
let IFF_BROADCAST: Int32 = Int32(Glibc.IFF_BROADCAST)
extension Int32 {
    var rawValue: Int32 { self }
}
extension ifaddrs {
    var ifa_dstaddr: UnsafeMutablePointer<sockaddr>? {
        return ifa_ifu.ifu_dstaddr
    }
}

protocol NetServiceDelegate: AnyObject {}
protocol NetServiceBrowserDelegate: AnyObject {}

final class NetService: NSObject {
    struct Options: OptionSet {
        let rawValue: UInt
        init(rawValue: UInt) { self.rawValue = rawValue }
    }
    weak var delegate: NetServiceDelegate?
    let domain: String
    let type: String
    let name: String
    let port: Int
    var addresses: [Data]? { nil }
    init(domain: String, type: String, name: String, port: Int32) {
        self.domain = domain
        self.type = type
        self.name = name
        self.port = Int(port)
        super.init()
    }
    func publish(options: Options = []) {}
    func resolve(withTimeout timeout: TimeInterval) {}
    func stop() {}
    func setTXTRecord(_ recordData: Data?) -> Bool { true }
    static func data(fromTXTRecord txtDictionary: [String: Data]) -> Data { Data() }
}

final class NetServiceBrowser: NSObject {
    weak var delegate: NetServiceBrowserDelegate?
    func searchForServices(ofType type: String, inDomain domainString: String) {}
    func stop() {}
}
#endif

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

private func containsCJKOrFullwidth(_ text: String) -> Bool {
    for scalar in text.unicodeScalars {
        let v = scalar.value
        if (v >= 0x2E80 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0x3000 && v <= 0x303F)
            || (v >= 0xFF00 && v <= 0xFFEF)
            || (v >= 0x20000 && v <= 0x2FA1F)
        {
            return true
        }
    }
    return false
}

// MARK: - 1. Source Tree Audit (0 CJK across Sources/**, 0 cornerRadius/borderWidth in Sources/Lobby/**, Unified Single UI)

private func testSourceTreeEnglishOnlyAndNativeGroupedTableRules() {
    guard let ipadDirPath = ProcessInfo.processInfo.environment["RA2_IPAD_DIR_PATH"] else {
        check(false, "RA2_IPAD_DIR_PATH environment variable set by test bootstrapper")
        return
    }
    let sourcesRoot = URL(fileURLWithPath: ipadDirPath, isDirectory: true)
        .appendingPathComponent("app/Sources", isDirectory: true)
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil) else {
        check(false, "enumerated targets/ipad/app/Sources")
        return
    }

    let forbiddenCornerProp = "corner" + "Radius"
    let forbiddenBorderProp = "border" + "Width"

    var scannedFileCount = 0
    var cjkViolations: [String] = []
    var lobbyStyleViolations: [String] = []

    for case let fileURL as URL in enumerator {
        let ext = fileURL.pathExtension.lowercased()
        guard ext == "swift" || ext == "c" || ext == "h" else { continue }
        scannedFileCount += 1
        let relPath = fileURL.path.replacingOccurrences(of: sourcesRoot.path + "/", with: "")
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            check(false, "UTF-8 readable source file \(relPath)")
            continue
        }

        if containsCJKOrFullwidth(content) {
            cjkViolations.append(relPath)
        }
        if relPath.hasPrefix("Lobby/") {
            if content.contains(forbiddenCornerProp) || content.contains(forbiddenBorderProp) {
                lobbyStyleViolations.append(relPath)
            }
        }
    }

    check(
        scannedFileCount >= 18 && cjkViolations.isEmpty,
        "all \(scannedFileCount) files under targets/ipad/app/Sources/** contain 0 CJK characters (violations: \(cjkViolations))"
    )
    check(
        lobbyStyleViolations.isEmpty,
        "all files under targets/ipad/app/Sources/Lobby/** contain 0 occurrences of custom corner/border layer properties (violations: \(lobbyStyleViolations))"
    )

    let deletedSettingsVC = sourcesRoot.appendingPathComponent("Bridge/RA2BridgeSettingsViewController.swift")
    let mapPickerVC = sourcesRoot.appendingPathComponent("Lobby/RA2MapPickerViewController.swift")
    check(
        !fm.fileExists(atPath: deletedSettingsVC.path) && fm.fileExists(atPath: mapPickerVC.path),
        "RA2BridgeSettingsViewController.swift is removed and RA2MapPickerViewController.swift is present"
    )

    let gameVCURL = sourcesRoot.appendingPathComponent("App/RA2GameViewController.swift")
    if let gameVCSource = try? String(contentsOf: gameVCURL, encoding: .utf8) {
        check(
            !gameVCSource.contains("(\"Lobby\"") &&
            !gameVCSource.contains("(\"Bridge\"") &&
            gameVCSource.contains("overrideUserInterfaceStyle = .light") &&
            gameVCSource.contains("setNavigationBarHidden(false"),
            "RA2GameViewController keeps 3-button tactical HUD only and forces light native UINavigationBar"
        )
    } else {
        check(false, "read RA2GameViewController.swift")
    }
}

// MARK: - 2. Multi-Adapter Registry & Endpoint Parsing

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
    let names = registry.descriptors.map { $0.displayName }

    check(
        ids == ["bridge", "htplatform"] && names == ["RA2Cloud Bridge", "HTPlatform"],
        "registry registers exclusively RA2Cloud Bridge and HTPlatform with all Coming Soon stubs removed"
    )
    check(
        registry.htPlatformService is RA2HTPlatformLobbyAdapter,
        "RA2LobbyAdapterRegistry defaults htplatform slot to live RA2HTPlatformLobbyAdapter"
    )
    check(
        registry.activeAdapterId == "bridge" &&
        registry.descriptors.allSatisfy({ $0.isAvailable && !($0.subtitle.lowercased().contains("coming soon")) }),
        "both registered protocols are active/available and contain zero Coming Soon subtitles"
    )

    for removedId in ["cncnet", "hongtu", "lanbowan", "battlenet", "ipx_udp"] {
        let sel = registry.selectAdapter(id: removedId)
        var rejected = false
        if case .failure(.adapterUnavailable) = sel {
            rejected = true
        }
        check(
            rejected && registry.adapter(forId: removedId) == nil && registry.activeAdapterId == "bridge",
            "removed legacy placeholder '\(removedId)' is absent from RA2LobbyAdapterRegistry"
        )
    }

    let switchToHT = registry.selectAdapter(id: "htplatform")
    var switchedHT = false
    if case .success(let selected) = switchToHT {
        switchedHT = (selected.descriptor.id == "htplatform") && (registry.activeHTPlatformService != nil)
    }
    let switchBackBridge = registry.selectAdapter(id: "bridge")
    var switchedBack = false
    if case .success(let selected) = switchBackBridge {
        switchedBack = (selected.descriptor.id == "bridge") && (registry.activeHTPlatformService == nil)
    }
    check(
        switchedHT && switchedBack && registry.activeAdapterId == "bridge",
        "switching between RA2Cloud Bridge and HTPlatform updates activeAdapter and activeHTPlatformService cleanly"
    )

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
    check(rejectedVNC, "pasting /vnc.html into LAN Lobby Join field returns exact root URL error")
}

// MARK: - 3. RA2SpawnIniBuilder Parity (13 Rules, Alliances, Positions, Win uint32 Tunnel IP, Direct Mode)

private func testSpawnIniBuilderParity() {
    check(
        RA2SpawnIniBuilder.dottedIPv4ToUInt32Decimal("192.168.1.190") == "3232235966" &&
        RA2SpawnIniBuilder.dottedIPv4ToUInt32Decimal("192.168.1.50") == "3232235826",
        "dottedIPv4ToUInt32Decimal matches Python ipaddress.IPv4Address int conversion"
    )
    let nonASCIIName = "Cmdr \u{706B}\u{7EBF}!@#_01-LongNameExceeding16"
    check(
        RA2SpawnIniBuilder.sanitizePlayerName(nonASCIIName, fallback: "P1") == "Cmdr_01-LongName",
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
        let guestIni = built.entries[1].spawnIni
        let winIni = built.entries[2].spawnIni

        func sharedHouseSectionsSlice(_ ini: String) -> String {
            guard let startRange = ini.range(of: "[HouseHandicaps]\r\n") else { return "" }
            if let tunnelRange = ini.range(of: "\r\n\r\n[Tunnel]\r\n") {
                return String(ini[startRange.lowerBound..<tunnelRange.lowerBound])
            }
            return String(ini[startRange.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        check(
            hostIni.contains("\r\n") && !hostIni.replacingOccurrences(of: "\r\n", with: "").contains("\n"),
            "spawn.ini uses strict CRLF line endings"
        )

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

        check(
            hostIni.contains("[HouseHandicaps]\r\nMulti4=0\r\n") &&
            hostIni.contains("[HouseCountries]\r\nMulti4=7\r\n") &&
            hostIni.contains("[HouseColors]\r\nMulti4=4\r\n") &&
            hostIni.contains("[Multi1_Alliances]\r\nHouseAllyOne=3\r\n") &&
            hostIni.contains("[Multi2_Alliances]\r\nHouseAllyOne=2\r\n") &&
            hostIni.contains("[Multi3_Alliances]\r\nHouseAllyOne=1\r\n") &&
            hostIni.contains("[Multi4_Alliances]\r\nHouseAllyOne=0\r\n") &&
            hostIni.contains("[SpawnLocations]\r\nMulti1=0\r\nMulti3=5\r\nMulti4=7\r\n") &&
            !hostIni.contains("Multi2=\r\n") &&
            !hostIni.contains("=-1\r\n"),
            "AI Multi4, 0-based [MultiX_Alliances], and [SpawnLocations] omit random Multi2 without empty or -1 values"
        )

        check(
            hostIni.contains("[Tunnel]\r\nIp=192.168.1.190\r\nPort=50000\r\n") &&
            hostIni.contains("Ip=0.0.0.0\r\nPort=28582\r\n") &&
            hostIni.contains("Ip=0.0.0.0\r\nPort=28583\r\n"),
            "iPad Host spawn.ini uses dotted [Tunnel] Ip and 0.0.0.0 peer IPs"
        )

        let hostSharedSlice = sharedHouseSectionsSlice(hostIni)
        check(
            !hostSharedSlice.isEmpty &&
            hostSharedSlice == sharedHouseSectionsSlice(guestIni) &&
            hostSharedSlice == sharedHouseSectionsSlice(winIni) &&
            winIni.contains("Name=WinPlayer\r\n") &&
            winIni.contains("Port=28583\r\n") &&
            winIni.contains("[Multi1_Alliances]\r\nHouseAllyOne=3\r\n") &&
            winIni.contains("[SpawnLocations]\r\nMulti1=0\r\nMulti3=5\r\nMulti4=7\r\n") &&
            winIni.contains("[Tunnel]\r\nIp=3232235966\r\nPort=50000\r\n"),
            "Host, Guest, and Windows platform=win share identical global Multi1..Multi4 sections while Windows keeps uint32 [Tunnel] Ip"
        )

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

        // Non-ascending human Color order + interleaved AI slot + mixed explicit/random spawn positions:
        // Slot 1 Host (Color=5, pos="3", team=1), Slot 2 AI (Color=3, pos="", team=2),
        // Slot 3 Guest (Color=1, pos="", team=1), Slot 4 WinGuest (Color=0, pos="6", team=2).
        // Engine Houses[] order must be:
        //   Multi1 = WinGuest (Color=0 -> Multi1=6, team=2 -> ally 3)
        //   Multi2 = Guest    (Color=1 -> omitted,  team=1 -> ally 2)
        //   Multi3 = Host     (Color=5 -> Multi3=3, team=1 -> ally 1)
        //   Multi4 = AI       (Color=3 -> omitted,  team=2 -> ally 0, HouseHandicaps Multi4=1)
        var reverseColorSlots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
        reverseColorSlots[0] = RA2RoomSlot(
            slot: 1, kind: .human, clientId: "host-hi-color", playerId: "P1", name: "HostHi",
            platform: "ipad", isHost: true, ready: true, autoReady: false, online: true,
            difficulty: nil, side: 1, color: 5, pos: "3", team: 1, lanIP: "192.168.1.10", tunnelIPFormat: "dotted"
        )
        var interleavedAI = RA2RoomSlot.aiSlot(number: 2, difficulty: 1, side: 9, color: 3)
        interleavedAI.pos = ""
        interleavedAI.team = 2
        reverseColorSlots[1] = interleavedAI
        reverseColorSlots[2] = RA2RoomSlot(
            slot: 3, kind: .human, clientId: "guest-mid-color", playerId: "P2", name: "GuestMid",
            platform: "ipad", isHost: false, ready: true, autoReady: false, online: true,
            difficulty: nil, side: 5, color: 1, pos: "", team: 1, lanIP: "192.168.1.11", tunnelIPFormat: "dotted"
        )
        reverseColorSlots[3] = RA2RoomSlot(
            slot: 4, kind: .human, clientId: "win-low-color", playerId: "P3", name: "WinLow",
            platform: "win", isHost: false, ready: true, autoReady: true, online: true,
            difficulty: nil, side: 8, color: 0, pos: "6", team: 2, lanIP: "192.168.1.12", tunnelIPFormat: "uint32"
        )
        let reverseBuilt = try RA2SpawnIniBuilder.buildRoomSpawnInis(.init(
            slots: reverseColorSlots,
            settings: settings,
            networkMode: .tunnel,
            tunnelIP: "192.168.1.190",
            tunnelPort: 50000,
            seed: 654321,
            gameId: 12345678
        ))
        let revHostIni = reverseBuilt.entries[0].spawnIni
        let revGuestIni = reverseBuilt.entries[1].spawnIni
        let revWinIni = reverseBuilt.entries[2].spawnIni
        let revShared = sharedHouseSectionsSlice(revHostIni)
        check(
            !revShared.isEmpty &&
            revShared == sharedHouseSectionsSlice(revGuestIni) &&
            revShared == sharedHouseSectionsSlice(revWinIni) &&
            revHostIni.contains("[HouseHandicaps]\r\nMulti4=1\r\n") &&
            revHostIni.contains("[HouseCountries]\r\nMulti4=9\r\n") &&
            revHostIni.contains("[HouseColors]\r\nMulti4=3\r\n") &&
            revHostIni.contains("[Multi1_Alliances]\r\nHouseAllyOne=3\r\n") &&
            revHostIni.contains("[Multi2_Alliances]\r\nHouseAllyOne=2\r\n") &&
            revHostIni.contains("[Multi3_Alliances]\r\nHouseAllyOne=1\r\n") &&
            revHostIni.contains("[Multi4_Alliances]\r\nHouseAllyOne=0\r\n") &&
            revHostIni.contains("[SpawnLocations]\r\nMulti1=6\r\nMulti3=3\r\n\r\n[Tunnel]") &&
            !revHostIni.contains("Multi2=") &&
            !revHostIni.contains("Multi4=\r\n"),
            "non-ascending human Color order and interleaved AI map to global Color-sorted Multi1..Multi3 + Multi4 across all peers"
        )

        // All-random starting positions omit [SpawnLocations] entirely.
        var allRandomSlots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
        allRandomSlots[0] = RA2RoomSlot(
            slot: 1, kind: .human, clientId: "h1", playerId: "P1", name: "HostRnd",
            platform: "ipad", isHost: true, ready: true, autoReady: false, online: true,
            difficulty: nil, side: 1, color: 2, pos: "", team: 0, lanIP: "192.168.1.10", tunnelIPFormat: "dotted"
        )
        allRandomSlots[1] = RA2RoomSlot(
            slot: 2, kind: .human, clientId: "g2", playerId: "P2", name: "GuestRnd",
            platform: "ipad", isHost: false, ready: true, autoReady: false, online: true,
            difficulty: nil, side: 2, color: 0, pos: "", team: 0, lanIP: "192.168.1.11", tunnelIPFormat: "dotted"
        )
        let allRandomBuilt = try RA2SpawnIniBuilder.buildRoomSpawnInis(.init(
            slots: allRandomSlots,
            settings: settings,
            networkMode: .tunnel,
            tunnelIP: "192.168.1.190",
            tunnelPort: 50000,
            seed: 111222,
            gameId: 33344455
        ))
        check(
            !allRandomBuilt.entries[0].spawnIni.contains("[SpawnLocations]") &&
            !allRandomBuilt.entries[1].spawnIni.contains("[SpawnLocations]"),
            "all-random starting positions omit [SpawnLocations] section altogether"
        )

        // Duplicate human Color is deterministically deduplicated (avoiding AI colors first) across Settings, Other1, and Multi order.
        var dupColorSlots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
        dupColorSlots[0] = RA2RoomSlot(
            slot: 1, kind: .human, clientId: "dup-h1", playerId: "P1", name: "DupHost",
            platform: "ipad", isHost: true, ready: true, autoReady: false, online: true,
            difficulty: nil, side: 1, color: 4, pos: "2", team: 0, lanIP: "192.168.1.10", tunnelIPFormat: "dotted"
        )
        dupColorSlots[1] = RA2RoomSlot(
            slot: 2, kind: .human, clientId: "dup-g2", playerId: "P2", name: "DupGuest",
            platform: "ipad", isHost: false, ready: true, autoReady: false, online: true,
            difficulty: nil, side: 5, color: 4, pos: "5", team: 0, lanIP: "192.168.1.11", tunnelIPFormat: "dotted"
        )
        dupColorSlots[7] = RA2RoomSlot.aiSlot(number: 8, difficulty: 1, side: 7, color: 0)
        let dupColorBuilt = try RA2SpawnIniBuilder.buildRoomSpawnInis(.init(
            slots: dupColorSlots,
            settings: settings,
            networkMode: .tunnel,
            tunnelIP: "192.168.1.190",
            tunnelPort: 50000,
            seed: 222333,
            gameId: 44455566
        ))
        let dupH1 = dupColorBuilt.entries[0].spawnIni
        let dupG2 = dupColorBuilt.entries[1].spawnIni
        check(
            dupH1.contains("Name=DupHost\r\nScenario=mp.dat\r\nPlayerCount=2\r\nSide=1\r\nIsSpectator=False\r\nColor=4\r\n") &&
            dupH1.contains("[Other1]\r\nName=DupGuest\r\nSide=5\r\nIsSpectator=False\r\nColor=1\r\n") &&
            dupG2.contains("Name=DupGuest\r\nScenario=mp.dat\r\nPlayerCount=2\r\nSide=5\r\nIsSpectator=False\r\nColor=1\r\n") &&
            dupG2.contains("[Other1]\r\nName=DupHost\r\nSide=1\r\nIsSpectator=False\r\nColor=4\r\n") &&
            dupH1.contains("[SpawnLocations]\r\nMulti1=5\r\nMulti2=2\r\n") &&
            dupG2.contains("[SpawnLocations]\r\nMulti1=5\r\nMulti2=2\r\n"),
            "duplicate human Color=4 deduplicates Guest to Color=1 (skipping AI Color=0) and orders Multi1=Guest, Multi2=Host on both peers"
        )

        // Duplicate explicit starting position is rejected before match launch.
        var dupPosSlots = allRandomSlots
        dupPosSlots[0].pos = "1"
        dupPosSlots[1].pos = "1"
        var dupPosRejected = false
        do {
            _ = try RA2SpawnIniBuilder.buildRoomSpawnInis(.init(
                slots: dupPosSlots,
                settings: settings,
                networkMode: .tunnel,
                tunnelIP: "192.168.1.190",
                tunnelPort: 50000,
                seed: 999111,
                gameId: 88877766
            ))
        } catch RA2LobbyError.invalidConfiguration(let msg) {
            dupPosRejected = msg.contains("Duplicate starting position 2")
        }
        check(dupPosRejected, "duplicate explicit starting position throws RA2LobbyError.invalidConfiguration")
    } catch {
        check(false, "buildRoomSpawnInis threw unexpected error: \(error)")
    }
}

// MARK: - 4. RA2UDPTunnelRelay Forwarding, 15s Queue, Port Fallback & Session Reset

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

        sendTunnelPacket(from: sockA, toPort: relayPort, srcId: 28581, dstId: 28582, text: "HELLO_FROM_A")
        let queuedOK = waitUntil(timeout: 2.0) {
            relay.stats().packetsQueuedInitially == 1 && relay.stats().pendingPackets == 1
        }
        check(queuedOK, "packet to unregistered dst_id=28582 is buffered in 15s pending queue")

        sendTunnelPacket(from: sockB, toPort: relayPort, srcId: 28582, dstId: 0, text: "KEEPALIVE")
        let gotQueuedAtB = recvTunnelPacket(on: sockB)
        let gotTextB = gotQueuedAtB.flatMap { String(data: $0.dropFirst(4), encoding: .utf8) }
        check(
            gotTextB == "HELLO_FROM_A",
            "Client B receives buffered packet from A immediately upon registering with relay"
        )

        sendTunnelPacket(from: sockB, toPort: relayPort, srcId: 28582, dstId: 28581, text: "REPLY_FROM_B")
        let gotReplyAtA = recvTunnelPacket(on: sockA)
        let gotTextA = gotReplyAtA.flatMap { String(data: $0.dropFirst(4), encoding: .utf8) }
        check(
            gotTextA == "REPLY_FROM_B" && relay.stats().packetsForwarded == 2,
            "registered bidirectional UDP tunnel forwarding succeeds"
        )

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

// MARK: - 5. Full End-to-End Loopback Flow (Discovery -> Join -> Ready Gate -> since_rev -> Win Auto-Seat -> 3-Way Launch -> /api/done Reset)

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

    let mapsSubdir = hostAssetsDir.appendingPathComponent("Maps", isDirectory: true)
    try! FileManager.default.createDirectory(at: mapsSubdir, withIntermediateDirectories: true)
    let customMapBytes = Data("; Custom YR Arena Map\r\n[Basic]\r\nName=Snow Arena\r\n".utf8)
    let spawner2Bytes = Data("; Spawner2 Fallback Rules\r\n[General]\r\n".utf8)
    try! customMapBytes.write(to: mapsSubdir.appendingPathComponent("snow_arena.yrm"))
    try! spawner2Bytes.write(to: hostAssetsDir.appendingPathComponent("spawner2.xdp"))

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

    var createdSnap: RA2RoomStateSnapshot?
    hostAdapter.createRoom(.init(
        roomName: "Red Alert LAN Room",
        hostNickname: "HostCmdr",
        httpPort: 0,
        udpRelayPort: 0,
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
        initialHostSnap.maps.contains(where: { $0.id == "snow_arena.yrm" && $0.label == "Snow Arena" }) &&
        initialHostSnap.slots[0].kind == .human &&
        initialHostSnap.slots[0].isHost &&
        initialHostSnap.slots[7].kind == .ai,
        "Host starts embedded HTTP + UDP discovery responder and scans Maps/snow_arena.yrm with ASCII [Basic] Name"
    )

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

    var blockedByUnready = false
    hostAdapter.startMatch { res in
        if case .failure(.notReady) = res {
            blockedByUnready = true
        }
    }
    let checkedBlock = waitUntil { blockedByUnready }
    check(checkedBlock, "Host startMatch is blocked with .notReady while iPad Guest is unready")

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
        "Host iPad commits spawn.ini (dotted Tunnel IP), Maps/snow_arena.yrm as mp.dat, and fixture spawner2.xdp"
    )

    let guestSpawnText = (try? String(contentsOf: guestUserDir.appendingPathComponent("spawn.ini"), encoding: .utf8)) ?? ""
    let guestMapDisk = try? Data(contentsOf: guestUserDir.appendingPathComponent("mp.dat"))
    check(
        guestSpawnText.contains("Name=GuestPad\r\n") &&
        guestSpawnText.contains("Port=28582\r\n") &&
        guestSpawnText.contains("[Tunnel]\r\nIp=192.168.1.50\r\n") &&
        guestMapDisk == customMapBytes,
        "Guest iPad wakes via pending_launch_for_client and commits dotted Tunnel IP spawn.ini + mp.dat"
    )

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
        hostLatestSnap.slots[2].ready == true &&
        guestLatestSnap?.status == .waiting &&
        guestLatestSnap?.slots[1].ready == false
    }
    check(
        postMatchReset && embeddedServer.resultsSnapshot().count == 2,
        "POST /api/done resets room to waiting, resets interactive iPad Guest ready=false, and keeps Win autoReady=true"
    )

    var guestLeft = false
    guestAdapter.leaveOrCloseRoom { guestLeft = true }
    let slotCleared = waitUntil(timeout: 3.0) {
        guestLeft && hostLatestSnap.slots[1].kind == .empty
    }
    check(slotCleared, "POST /api/room/leave clears Guest slot back to empty")
}

// MARK: - 6. Token Auth & 8-Human Room Full (Default AI Replacement + 409)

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

    let infoRes = RA2POSIXHTTPClient.request(host: "127.0.0.1", port: port, method: "GET", pathAndQuery: "/api/room/info")
    var publicInfoOK = false
    if case .success(let resp) = infoRes,
       resp.statusCode == 200,
       let obj = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any]
    {
        publicInfoOK = ((obj["requires_token"] as? Bool) == true)
    }
    check(publicInfoOK, "/api/room/info is public without token and reports requires_token=true")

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

// MARK: - 7. Encrypted/Unencrypted MIX Map Extraction, YR 1.001 spawner.xdp Auto-Assembly & Start Match

private func testMixArchiveExtractionAndSpawnerXDPAssembly() {
    let mixAssetsDir = makeTempDir("ra2-mix-assets")
    let mixUserDir = makeTempDir("ra2-mix-user")
    defer {
        try? FileManager.default.removeItem(at: mixAssetsDir)
        try? FileManager.default.removeItem(at: mixUserDir)
    }

    // 1. Build synthetic YR 1.000 `rulesmd.ini` exercising YR 1.001 patch ops + trailing blank-line trim,
    //    pack inside encrypted `localmd.mix` (`0x00030000`), and nest inside encrypted `ra2md.mix` (`0x00030000`).
    let syntheticRulesMD = [
        "[GHOST]",
        "VoiceSpecialAttack=SealSpecialAttack",
        "",
        "[YURIPR]",
        "ImmuneToPsionics=yes",
        "",
        "[CLNT]",
        "UIName=Name:CLNT",
        "Name=Flint Westwood",
        "VoiceSelect=ClintSelect",
        "",
        "[PRES]",
        "Soylent=2000",
        "IFVMode=12",
        "",
        "[GUARDWH]",
        "ProneDamage=50%",
        "",
        "Verses=100%,100%,100%",
        "",
        "[PsiPulse]",
        "PsychicDamage=yes ;gs psychic, but not mind control",
        "13=Hospital",
        "",
        "",
        "",
        ""
    ].joined(separator: "\r\n")
    let localmdMix = RA2MixArchiveBuilder.buildArchive(
        files: [("rulesmd.ini", Data(syntheticRulesMD.utf8))],
        encrypted: true,
        includeSHA1Flag: true
    )
    let ra2mdMix = RA2MixArchiveBuilder.buildArchive(
        files: [("localmd.mix", localmdMix)],
        encrypted: true,
        includeSHA1Flag: true
    )
    try! ra2mdMix.write(to: mixAssetsDir.appendingPathComponent("ra2md.mix"))

    // Also place `spawner2.xdp` alongside `ra2md.mix` (mirroring real `pack_ipad_assets.py` output)
    // to verify `ra2md.mix` YR 1.001 assembly takes precedence over `spawner2.xdp`!
    try! Data("CLASSIC_RA2_SPAWNER2_DO_NOT_USE_FOR_YR".utf8)
        .write(to: mixAssetsDir.appendingPathComponent("spawner2.xdp"))

    // 2. Build `langmd.mix` (`0x00010000`) with `missionsmd.pkt` and encrypted `multimd.mix` (`0x00020000`)
    //    with 3 official `.map` payloads (comment-named, cross-section Megawealth, and static dictionary fallback).
    let syntheticPKT = [
        "[MultiMaps]",
        "1=XMP29U2",
        "2=XMP29MW",
        "3=XMP4CRN",
        "",
        ";The Alamo [XMP29U2]",
        "[XMP29U2]",
        "Description=DESC:MP29U2",
        "CD=0,1",
        "MinPlayers=2",
        "MaxPlayers=2",
        "GameMode=standard, meatgrind",
        "",
        "[XMP29MW]",
        "Description=DESC:MP29U2",
        "CD=0,1",
        "MinPlayers=2",
        "MaxPlayers=2",
        "GameMode=megawealth",
        "",
        "[XMP4CRN]",
        "Description=NAME:4CRNERS",
        "CD=0,1",
        "MinPlayers=2",
        "MaxPlayers=4",
        "GameMode=standard, teamgame",
        ""
    ].joined(separator: "\r\n")
    let langmdMix = RA2MixArchiveBuilder.buildArchive(
        files: [("missionsmd.pkt", Data(syntheticPKT.utf8))],
        encrypted: false,
        includeSHA1Flag: true
    )
    try! langmdMix.write(to: mixAssetsDir.appendingPathComponent("langmd.mix"))

    let alamoMapBytes = Data("; The Alamo Official YR Map Payload\r\n[Map]\r\nSize=0,0,90,90\r\n".utf8)
    let alamoMWBytes = Data("; The Alamo Megawealth Map Payload\r\n[Map]\r\nSize=0,0,90,90\r\n".utf8)
    let fourCornersBytes = Data("; Four Corners Official YR Map Payload\r\n[Map]\r\nSize=0,0,110,110\r\n".utf8)
    let multimdMix = RA2MixArchiveBuilder.buildArchive(
        files: [
            ("XMP29U2.map", alamoMapBytes),
            ("XMP29MW.map", alamoMWBytes),
            ("XMP4CRN.map", fourCornersBytes)
        ],
        encrypted: true,
        includeSHA1Flag: false
    )
    try! multimdMix.write(to: mixAssetsDir.appendingPathComponent("multimd.mix"))

    // 3. Verify MIX-only room creation + Start Match launch callback with 0 loose .map / spawner.xdp files!
    let catalog = RA2MixCatalog()
    let extractedMaps = catalog.officialMaps(in: [mixAssetsDir])
    check(
        extractedMaps.count == 3 &&
        extractedMaps[0].id == "XMP29U2.map" &&
        extractedMaps[0].label == "The Alamo" &&
        extractedMaps[1].id == "XMP29MW.map" &&
        extractedMaps[1].label == "The Alamo (Megawealth)" &&
        extractedMaps[2].id == "XMP4CRN.map" &&
        extractedMaps[2].label == "Four Corners" &&
        extractedMaps.allSatisfy({ !containsCJKOrFullwidth($0.label) && !containsCJKOrFullwidth($0.subtitleText) }),
        "RA2MixCatalog decrypts multimd.mix + missionsmd.pkt and resolves 100% pure-English titles"
    )

    let hostAdapter = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-mix-host",
        assetDirectoriesProvider: { [mixAssetsDir] },
        userDirectoryProvider: { mixUserDir },
        discoveryPort: 0,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false
    ))
    defer {
        hostAdapter.leaveOrCloseRoom(completion: nil)
        pumpMainRunLoop(for: 0.05)
    }

    var roomSnap: RA2RoomStateSnapshot?
    hostAdapter.createRoom(.init(
        roomName: "MIX Only Room",
        hostNickname: "MixHost",
        httpPort: 0,
        udpRelayPort: 0,
        discoveryPort: 0
    )) { res in
        if case .success(let s) = res { roomSnap = s }
    }
    guard waitUntil(timeout: 3.0, { roomSnap != nil }), let initialSnap = roomSnap else {
        check(false, "createRoom on MIX-only asset directory")
        return
    }
    check(
        initialSnap.settings.mapName == "XMP29U2.map" &&
        initialSnap.selectedMapDisplayTitle == "The Alamo",
        "MIX-only room automatically selects first official YR multiplayer map ('The Alamo')"
    )

    var launchedCtx: RA2LobbyLaunchContext?
    hostAdapter.onMatchLaunch = { ctx in launchedCtx = ctx }
    var startResult: Result<Void, RA2LobbyError>?
    hostAdapter.startMatch { res in startResult = res }

    let didLaunch = waitUntil(timeout: 4.0) { startResult != nil && launchedCtx != nil }
    check(didLaunch, "Start Match succeeds on MIX-only directory and fires onMatchLaunch callback")

    let committedMap = try? Data(contentsOf: mixUserDir.appendingPathComponent("mp.dat"))
    let committedXDP = (try? Data(contentsOf: mixUserDir.appendingPathComponent("spawner.xdp"))) ?? Data()
    let committedXDPText = String(data: committedXDP, encoding: .isoLatin1) ?? ""
    check(
        committedMap == alamoMapBytes &&
        committedXDPText.contains("CreateSound=SealCreated\r\n") &&
        committedXDPText.contains("ImmuneToPsionicWeapons=yes ;gs Patch\r\n") &&
        committedXDPText.contains("UIName=Name:Hero1\r\nName=Cowboy\r\nVoiceSelect=GISelect\r\n") &&
        committedXDPText.contains("Soylent=10\r\nIFVMode=0\r\n") &&
        committedXDPText.contains("ProneDamage=50%\r\nCellSpread=.5;gs patch\r\nPercentAtMax=.5;gs patch\r\nVerses=100%,100%,100%\r\n") &&
        committedXDPText.contains("AffectsAllies=no;gs Patch Defaults to yes.\r\n13=Hospital\r\n") &&
        committedXDPText.hasSuffix("13=Hospital\r\n\r\n") &&
        !committedXDPText.hasSuffix("13=Hospital\r\n\r\n\r\n"),
        "Start Match extracts XMP29U2.map from encrypted multimd.mix and assembles YR 1.001 spawner.xdp from encrypted ra2md.mix"
    )

    // Report match done, then verify custom loose `Documents/RA2/spawner.xdp` overrides MIX assembly!
    if let jobId = launchedCtx?.job.jobId {
        var doneOK = false
        hostAdapter.reportMatchDone(jobId: jobId, exitCode: 0) { ok in doneOK = ok }
        _ = waitUntil(timeout: 2.0) { doneOK }
    }

    let customOverrideXDP = Data("; Custom User Override spawner.xdp\r\n[General]\r\n".utf8)
    try! customOverrideXDP.write(to: mixAssetsDir.appendingPathComponent("spawner.xdp"))
    launchedCtx = nil
    startResult = nil
    hostAdapter.startMatch { res in startResult = res }
    _ = waitUntil(timeout: 3.0) { launchedCtx != nil }
    let overriddenXDP = try? Data(contentsOf: mixUserDir.appendingPathComponent("spawner.xdp"))
    check(
        overriddenXDP == customOverrideXDP,
        "custom loose Documents/RA2/spawner.xdp takes priority over ra2md.mix automatic assembly"
    )

    // Optional real-game parity check when `/workspace/HTRA2Game` is mounted locally
    let realGameDir = URL(fileURLWithPath: "/workspace/HTRA2Game", isDirectory: true)
    let realRA2MD = realGameDir.appendingPathComponent("ra2md.mix")
    let realSpawner = realGameDir.appendingPathComponent("spawner.xdp")
    if FileManager.default.fileExists(atPath: realRA2MD.path),
       let expectedSpawner = try? Data(contentsOf: realSpawner)
    {
        let realCatalog = RA2MixCatalog()
        let realMaps = realCatalog.officialMaps(in: [realGameDir])
        let realAssembled = realCatalog.assembledSpawnerXDP(in: [realGameDir])
        let sampleMapData = realMaps.first.flatMap { realCatalog.extractMapData(named: $0.id, in: [realGameDir]) }
        check(
            realMaps.count >= 280 &&
            realMaps.allSatisfy({ !containsCJKOrFullwidth($0.label) }) &&
            (sampleMapData?.count ?? 0) > 1024 &&
            realAssembled?.count == 743_207 &&
            realAssembled == expectedSpawner,
            "real /workspace/HTRA2Game ra2md.mix assembles byte-identical 743,207 B spawner.xdp and 280+ English maps"
        )
    }
}

// MARK: - 8. Direct Legacy/Cloud Bridge Guest Mode (`POST /api/room/join -> 404` -> `GET /api/health` -> `Ready` -> `/api/launch` -> `/api/done`)

private final class MockLaunchOnlyPOSIXBridgeServer {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private(set) var port: Int32 = 0
    private var running = false
    private let requiredToken: String
    private var launchPollCount = 0
    private var queuedPayload: Data?
    private(set) var donePayloads: [String: Data] = [:]

    init(token: String) {
        self.requiredToken = token
    }

    func start() -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        #if canImport(Darwin)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif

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
        _ = listen(fd, 16)

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        self.listenFD = fd
        self.port = Int32(UInt16(bigEndian: actual.sin_port))
        self.running = true

        let thread = Thread { [weak self] in
            self?.acceptLoop(fd: fd)
        }
        thread.start()
        return self.port
    }

    func stop() {
        lock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 { close(fd) }
    }

    func enqueueLaunchJob(_ data: Data) {
        lock.lock()
        queuedPayload = data
        lock.unlock()
    }

    func recordedDoneBody(for jobId: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return donePayloads[jobId]
    }

    private func acceptLoop(fd: Int32) {
        while true {
            lock.lock()
            let active = running && (listenFD == fd)
            lock.unlock()
            if !active { break }

            var caddr = sockaddr_in()
            var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &caddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(fd, sa, &clen)
                }
            }
            if cfd < 0 { break }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(cfd)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }
        #if canImport(Darwin)
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif

        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var sepRange: Range<Data.Index>?
        while sepRange == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return }
            buf.append(chunk, count: n)
            sepRange = buf.range(of: sep)
        }
        guard let sr = sepRange,
              let hdrStr = String(data: buf.subdata(in: 0..<sr.lowerBound), encoding: .isoLatin1)
        else { return }

        let lines = hdrStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?").first.map(String.init) ?? rawTarget

        var authHeader = ""
        var contentLength = 0
        for line in lines.dropFirst() {
            guard let c = line.firstIndex(of: ":") else { continue }
            let k = line[..<c].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
            if k == "authorization" { authHeader = v }
            if k == "content-length" { contentLength = Int(v) ?? 0 }
        }

        var body = Data(buf[sr.upperBound...])
        while body.count < contentLength {
            let n = recv(fd, &chunk, min(chunk.count, contentLength - body.count), 0)
            if n <= 0 { break }
            body.append(chunk, count: n)
        }

        if !requiredToken.isEmpty && authHeader != "Bearer \(requiredToken)" {
            sendResp(fd, code: 401, phrase: "Unauthorized", body: Data("{\"error\":\"unauthorized\"}".utf8))
            return
        }

        // Launch-only bridge: `/api/room/join` returns 404!
        if method == "POST" && path == "/api/room/join" {
            sendResp(fd, code: 404, phrase: "Not Found", body: Data("{\"error\":\"not found\"}".utf8))
            return
        }
        if method == "GET" && path == "/api/health" {
            let health = "{\"ok\":true,\"transport\":\"http\",\"auth\":\(!requiredToken.isEmpty)}"
            sendResp(fd, code: 200, phrase: "OK", body: Data(health.utf8))
            return
        }
        if method == "GET" && path == "/api/launch" {
            lock.lock()
            launchPollCount += 1
            let pollNo = launchPollCount
            let jobData = (pollNo >= 2) ? queuedPayload : nil
            if pollNo >= 2 { queuedPayload = nil }
            lock.unlock()

            if let payload = jobData {
                sendResp(fd, code: 200, phrase: "OK", body: payload)
            } else {
                sendResp(fd, code: 204, phrase: "No Content", body: Data(), noContent: true)
            }
            return
        }
        if method == "POST" && path.hasPrefix("/api/done/") {
            let jobId = String(path.dropFirst("/api/done/".count))
            lock.lock()
            donePayloads[jobId] = body
            lock.unlock()
            sendResp(fd, code: 200, phrase: "OK", body: Data("{\"ok\":true}".utf8))
            return
        }
        sendResp(fd, code: 404, phrase: "Not Found", body: Data("{\"error\":\"not found\"}".utf8))
    }

    private func sendResp(_ fd: Int32, code: Int, phrase: String, body: Data, noContent: Bool = false) {
        var hdr = "HTTP/1.1 \(code) \(phrase)\r\nConnection: close\r\n"
        if noContent {
            hdr += "Content-Length: 0\r\n\r\n"
        } else {
            hdr += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        }
        let packet = Data(hdr.utf8) + (noContent ? Data() : body)
        packet.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, ptr.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

private final class MockHTTPSDirectBridgeURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var queuedLaunchJSON: Data?
    static var launchCalls = 0
    static var doneJobIds: [String] = []

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "cloudbridge.example.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.path
        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""

        if auth != "Bearer https-secret" {
            respond(statusCode: 401, body: Data("{\"error\":\"unauthorized\"}".utf8))
            return
        }
        if request.httpMethod == "POST" && path == "/api/room/join" {
            respond(statusCode: 404, body: Data("{\"error\":\"not found\"}".utf8))
            return
        }
        if request.httpMethod == "GET" && path == "/api/health" {
            respond(statusCode: 200, body: Data("{\"ok\":true,\"transport\":\"http\",\"auth\":true}".utf8))
            return
        }
        if request.httpMethod == "GET" && path == "/api/launch" {
            Self.lock.lock()
            Self.launchCalls += 1
            let job = Self.queuedLaunchJSON
            Self.queuedLaunchJSON = nil
            Self.lock.unlock()
            if let payload = job {
                respond(statusCode: 200, body: payload)
            } else {
                respond(statusCode: 204, body: Data())
            }
            return
        }
        if request.httpMethod == "POST" && path.hasPrefix("/api/done/") {
            let jid = String(path.dropFirst("/api/done/".count))
            Self.lock.lock()
            Self.doneJobIds.append(jid)
            Self.lock.unlock()
            respond(statusCode: 200, body: Data("{\"ok\":true}".utf8))
            return
        }
        respond(statusCode: 404, body: Data("{\"error\":\"not found\"}".utf8))
    }

    override func stopLoading() {}

    private func respond(statusCode: Int, body: Data) {
        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func makeSampleBridgeLaunchJSON(jobId: String) -> Data {
    // Negative int32 -1062731734 == 0xC0A8002A == 192.168.0.42
    let spawnText = "[Settings]\r\nName=CloudGuest\r\nPort=28581\r\n\r\n[Tunnel]\r\nIp=-1062731734\r\nPort=50000\r\n"
    let obj: [String: Any] = [
        "job_id": jobId,
        "cmd": Data("gamemd-spawn.exe -SPAWN".utf8).base64EncodedString(),
        "files": [
            "spawn.ini": Data(spawnText.utf8).base64EncodedString(),
            "mp.dat": Data("CLOUD_MAP_BYTES".utf8).base64EncodedString(),
            "spawner.xdp": Data("CLOUD_XDP_BYTES".utf8).base64EncodedString()
        ]
    ]
    return try! JSONSerialization.data(withJSONObject: obj, options: [])
}

private func testDirectLegacyBridgeFallbackHTTPAndHTTPS() {
    // Part A: POSIX Plain HTTP Launch-Only Bridge (`404 -> /api/health -> Ready -> 204 -> 200 -> /api/done`)
    let userDirHTTP = makeTempDir("ra2-direct-http-user")
    let mockServer = MockLaunchOnlyPOSIXBridgeServer(token: "docker-token-99")
    let port = mockServer.start()
    defer {
        mockServer.stop()
        try? FileManager.default.removeItem(at: userDirHTTP)
    }

    let httpAdapter = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-direct-http",
        assetDirectoriesProvider: { [userDirHTTP] },
        userDirectoryProvider: { userDirHTTP },
        discoveryPort: 0,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false,
        reportDoneRetryBackoff: [0.05],
        directBridgePollTimeoutSec: 2
    ))
    defer {
        httpAdapter.leaveOrCloseRoom(completion: nil)
        pumpMainRunLoop(for: 0.05)
    }

    // 1. Missing token rejected with .unauthorized
    var unauthRejected = false
    httpAdapter.joinRoom(.init(
        host: "127.0.0.1",
        port: port,
        useHTTPS: false,
        token: "",
        nickname: "CloudPad"
    )) { res in
        if case .failure(.unauthorized) = res {
            unauthRejected = true
        }
    }
    check(waitUntil(timeout: 2.0, { unauthRejected }), "Direct Bridge join without required token fails with .unauthorized")

    // 2. Valid token -> POST /api/room/join returns 404 -> GET /api/health returns 200 -> enters Direct Bridge Guest Mode
    var directSnap: RA2RoomStateSnapshot?
    httpAdapter.onRoomStateChanged = { snap in directSnap = snap }
    var joinedDirect = false
    httpAdapter.joinRoom(.init(
        host: "127.0.0.1",
        port: port,
        useHTTPS: false,
        token: "docker-token-99",
        nickname: "CloudPad"
    )) { res in
        if case .success(let s) = res {
            directSnap = s
            joinedDirect = true
        }
    }
    check(
        waitUntil(timeout: 3.0, { joinedDirect }) &&
        directSnap?.isDirectBridgeMode == true &&
        directSnap?.slots.first?.ready == false,
        "POST /api/room/join 404 automatically probes /api/health and enters Direct Bridge Guest Mode (ready=false)"
    )

    // 3. Tapping Ready starts long-polling /api/launch (survives first 204, claims 200 on second poll, normalizes negative Tunnel IP)
    mockServer.enqueueLaunchJob(makeSampleBridgeLaunchJSON(jobId: "cloud_job_01"))
    var directLaunchCtx: RA2LobbyLaunchContext?
    httpAdapter.onMatchLaunch = { ctx in directLaunchCtx = ctx }

    var markedReady = false
    httpAdapter.setReady(true) { res in
        if case .success(let s) = res {
            markedReady = (s.slots.first?.ready == true)
        }
    }

    let launchedFromDirect = waitUntil(timeout: 4.0) {
        markedReady && directLaunchCtx?.job.jobId == "cloud_job_01"
    }
    let normalizedSpawn = (try? String(contentsOf: userDirHTTP.appendingPathComponent("spawn.ini"), encoding: .isoLatin1)) ?? ""
    check(
        launchedFromDirect && normalizedSpawn.contains("Ip=192.168.0.42\r\n"),
        "Direct Bridge Ready polls /api/launch (204 -> 200), normalizes negative int32 [Tunnel] Ip, and fires onMatchLaunch"
    )

    // 4. Post-match /api/done/<job_id> uploads stats.dmp and returns Room snapshot to waiting (ready=false)
    try! Data("CLOUD_STATS_1660B".utf8).write(to: userDirHTTP.appendingPathComponent("stats.dmp"))
    var reportedHTTPDone = false
    httpAdapter.reportMatchDone(jobId: "cloud_job_01", exitCode: 0) { ok in
        reportedHTTPDone = ok
    }
    let resetAfterDirectDone = waitUntil(timeout: 3.0) {
        reportedHTTPDone &&
        directSnap?.status == .waiting &&
        directSnap?.slots.first?.ready == false &&
        mockServer.recordedDoneBody(for: "cloud_job_01") != nil
    }
    check(
        resetAfterDirectDone,
        "Direct Bridge reportMatchDone posts /api/done/cloud_job_01 and resets Room state to waiting (ready=false)"
    )

    // Part B: HTTPS URLSession Direct Cloud Bridge (`https://cloudbridge.example.com`)
    let userDirHTTPS = makeTempDir("ra2-direct-https-user")
    defer { try? FileManager.default.removeItem(at: userDirHTTPS) }

    MockHTTPSDirectBridgeURLProtocol.lock.lock()
    MockHTTPSDirectBridgeURLProtocol.queuedLaunchJSON = makeSampleBridgeLaunchJSON(jobId: "https_cloud_job_02")
    MockHTTPSDirectBridgeURLProtocol.launchCalls = 0
    MockHTTPSDirectBridgeURLProtocol.doneJobIds = []
    MockHTTPSDirectBridgeURLProtocol.lock.unlock()

    let httpsAdapter = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-direct-https",
        assetDirectoriesProvider: { [userDirHTTPS] },
        userDirectoryProvider: { userDirHTTPS },
        discoveryPort: 0,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false,
        urlProtocolClasses: [MockHTTPSDirectBridgeURLProtocol.self],
        reportDoneRetryBackoff: [0.05],
        directBridgePollTimeoutSec: 5
    ))
    defer {
        httpsAdapter.leaveOrCloseRoom(completion: nil)
        pumpMainRunLoop(for: 0.05)
    }

    var httpsJoined = false
    httpsAdapter.joinRoom(.init(
        host: "cloudbridge.example.com",
        port: 443,
        useHTTPS: true,
        token: "https-secret",
        nickname: "HTTPSPad"
    )) { res in
        if case .success(let s) = res {
            httpsJoined = s.isDirectBridgeMode && (s.joinURLString == "https://cloudbridge.example.com")
        }
    }
    check(
        waitUntil(timeout: 2.0, { httpsJoined }),
        "HTTPS Cloud Bridge URL (port 443) enters Direct Bridge Guest Mode with canonical https:// authority"
    )

    var httpsLaunchCtx: RA2LobbyLaunchContext?
    httpsAdapter.onMatchLaunch = { ctx in httpsLaunchCtx = ctx }
    httpsAdapter.setReady(true) { _ in }
    check(
        waitUntil(timeout: 3.0, { httpsLaunchCtx?.job.jobId == "https_cloud_job_02" }),
        "HTTPS Direct Bridge Ready receives launch payload over URLSession"
    )

    var httpsDone = false
    httpsAdapter.reportMatchDone(jobId: "https_cloud_job_02", exitCode: 0) { ok in httpsDone = ok }
    check(
        waitUntil(timeout: 2.0, { httpsDone }) &&
        MockHTTPSDirectBridgeURLProtocol.doneJobIds == ["https_cloud_job_02"],
        "HTTPS Direct Bridge posts /api/done/https_cloud_job_02 over URLSession"
    )
}

// MARK: - 9. Map Preview LZO1X Decoding, `/api/room/map-preview`, and Guest Remote Fallback

private func makeSyntheticPreviewMapINI(
    title: String,
    width: Int,
    height: Int,
    seedByte: UInt8,
    includeHeaderWaypoints: Bool
) -> (mapData: Data, expectedRGB: Data) {
    let pixelCount = width * height
    var rgb = [UInt8](repeating: 0, count: pixelCount * 3)
    for y in 0..<height {
        for x in 0..<width {
            let idx = (y * width + x) * 3
            rgb[idx] = UInt8((Int(seedByte) + x * 3) & 0xFF)
            rgb[idx + 1] = UInt8((Int(seedByte) + y * 5 + 40) & 0xFF)
            rgb[idx + 2] = UInt8((Int(seedByte) ^ (x + y)) & 0xFF)
        }
    }
    let rgbData = Data(rgb)
    let packLines = RA2MapPreviewExtractor.encodePreviewPackLines(rgbBytes: rgbData)

    var sections: [String] = []
    if includeHeaderWaypoints {
        sections.append([
            "[Header]",
            "StartX=200",
            "StartY=40",
            "Width=60",
            "Height=50",
            "NumberStartingPoints=2",
            "Waypoint1=212,50",
            "Waypoint2=248,80",
            "Waypoint3=0,0"
        ].joined(separator: "\r\n"))
    }
    sections.append([
        "[Basic]",
        "Name=\(title)",
        "NewINIFormat=4",
        "MaxPlayer=4"
    ].joined(separator: "\r\n"))
    sections.append([
        "[Map]",
        "Theater=TEMPERATE",
        "Size=0,0,100,100",
        "LocalSize=5,5,90,89"
    ].joined(separator: "\r\n"))
    sections.append([
        "[Waypoints]",
        "0=80135",
        "1=118071",
        "2=76069",
        "3=133125"
    ].joined(separator: "\r\n"))
    sections.append([
        "[IsoMapPack5]",
        "1=HEAVY_TERRAIN_PAYLOAD_SHOULD_NOT_LEAK_INTO_PREVIEW_INI"
    ].joined(separator: "\r\n"))
    sections.append([
        "[Preview]",
        "Size=0,0,\(width),\(height)"
    ].joined(separator: "\r\n"))
    sections.append("[\("PreviewPack")]\r\n" + packLines.joined(separator: "\r\n"))

    let fullINI = sections.joined(separator: "\r\n\r\n") + "\r\n"
    return (Data(fullINI.utf8), rgbData)
}

private func testMapPreviewDecodingAndEndpointFallback() {
    // 1. Multi-chunk (> 8192 B) LZO1X PreviewPack + [Header] spawn point coordinates
    let (yrMapBytes, yrExpectedRGB) = makeSyntheticPreviewMapINI(
        title: "Synthetic Desert Duel",
        width: 90,
        height: 44, // 90 * 44 * 3 = 11,880 B -> 2 LZO1X chunks (8192 + 3688)
        seedByte: 37,
        includeHeaderWaypoints: true
    )
    let decodedYR = RA2MapPreviewExtractor.decodePreview(fromMapData: yrMapBytes)
    check(
        decodedYR?.width == 90 &&
        decodedYR?.height == 44 &&
        decodedYR?.rgbBytes == yrExpectedRGB &&
        decodedYR?.spawnPoints.count == 2 &&
        abs((decodedYR?.spawnPoints.first?.normalizedX ?? 0) - 0.20) < 0.01 &&
        abs((decodedYR?.spawnPoints.last?.normalizedX ?? 0) - 0.80) < 0.01,
        "multi-chunk LZO1X [PreviewPack] decodes exact 90x44 RGB888 bytes and [Header] Waypoint1..2 coordinates"
    )

    // 2. Classic RA2 [Map] + [Waypoints] isometric projection when [Header] is absent
    let (ra2MapBytes, ra2ExpectedRGB) = makeSyntheticPreviewMapINI(
        title: "Classic Four Corners",
        width: 64,
        height: 32,
        seedByte: 91,
        includeHeaderWaypoints: false
    )
    let decodedRA2 = RA2MapPreviewExtractor.decodePreview(fromMapData: ra2MapBytes)
    check(
        decodedRA2?.width == 64 &&
        decodedRA2?.height == 32 &&
        decodedRA2?.rgbBytes == ra2ExpectedRGB &&
        decodedRA2?.spawnPoints.map({ $0.index }) == [1, 2, 3, 4],
        "Classic RA2 map without [Header] projects 4 isometric [Waypoints] onto normalized preview coordinates"
    )

    // 3. FinalAlert2 dummy `yAsAIA==` placeholder and previewless map rejection
    let dummyINI = "[Basic]\r\nName=Dummy\r\n[Preview]\r\nSize=0,0,106,52\r\n[PreviewPack]\r\n1=yAsAIA==\r\n"
    check(
        RA2MapPreviewExtractor.decodePreview(fromINI: dummyINI) == nil &&
        RA2MapPreviewExtractor.extractPreviewINI(fromMapData: Data(dummyINI.utf8)) == nil,
        "FinalAlert2 dummy yAsAIA== placeholder is rejected cleanly as preview_unavailable"
    )

    // 4. `/api/room/map-preview` endpoint + Host <-> Guest custom map remote fallback
    let hostDir = makeTempDir("ra2-prev-host")
    let hostUser = makeTempDir("ra2-prev-host-user")
    let guestDir = makeTempDir("ra2-prev-guest")
    let guestUser = makeTempDir("ra2-prev-guest-user")
    defer {
        for d in [hostDir, hostUser, guestDir, guestUser] {
            try? FileManager.default.removeItem(at: d)
        }
    }

    // Both Host and Guest have `XMP99T2.map` in an encrypted `multimd.mix`
    let pktData = Data("[MultiMaps]\r\n1=XMP99T2\r\n\r\n;Desert Duel [XMP99T2]\r\n[XMP99T2]\r\nDescription=Name:XMP99T2\r\nMinPlayers=2\r\nMaxPlayers=2\r\nGameMode=standard\r\n".utf8)
    let langMix = RA2MixArchiveBuilder.buildArchive(
        files: [("missionsmd.pkt", pktData)],
        encrypted: false
    )
    let multiMDMix = RA2MixArchiveBuilder.buildArchive(
        files: [("XMP99T2.map", yrMapBytes)],
        encrypted: true
    )
    for d in [hostDir, guestDir] {
        try! langMix.write(to: d.appendingPathComponent("langmd.mix"))
        try! multiMDMix.write(to: d.appendingPathComponent("multimd.mix"))
    }

    // Host ALSO has a custom loose `.yrm` (`custom_2p.yrm`) and a previewless `.yrm` (`nopreview.yrm`)
    let (customMapBytes, customExpectedRGB) = makeSyntheticPreviewMapINI(
        title: "Host Only Custom Oasis",
        width: 76,
        height: 38,
        seedByte: 145,
        includeHeaderWaypoints: true
    )
    try! customMapBytes.write(to: hostDir.appendingPathComponent("custom_2p.yrm"))
    try! Data(dummyINI.utf8).write(to: hostDir.appendingPathComponent("nopreview.yrm"))
    RA2MixCatalog.shared.clearCache()

    let hostAdapter = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-prev-host",
        assetDirectoriesProvider: { [hostDir] },
        userDirectoryProvider: { hostUser },
        discoveryPort: 0,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false
    ))
    let guestAdapter = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-prev-guest",
        assetDirectoriesProvider: { [guestDir] },
        userDirectoryProvider: { guestUser },
        discoveryPort: 0,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false
    ))
    defer {
        guestAdapter.leaveOrCloseRoom(completion: nil)
        hostAdapter.leaveOrCloseRoom(completion: nil)
        pumpMainRunLoop(for: 0.05)
    }

    var createdSnap: RA2RoomStateSnapshot?
    hostAdapter.createRoom(.init(
        roomName: "Preview Room",
        hostNickname: "HostPad",
        httpPort: 0,
        udpRelayPort: 0,
        discoveryPort: 0,
        token: "prev-token-77",
        preferredLanIP: "127.0.0.1"
    )) { res in
        if case .success(let s) = res { createdSnap = s }
    }
    guard waitUntil(timeout: 3.0, { createdSnap != nil }), let roomPort = createdSnap?.httpPort else {
        check(false, "Preview Room started on ephemeral HTTP port")
        return
    }

    // Endpoint auth & contract verification
    let unauthResp = RA2POSIXHTTPClient.request(
        host: "127.0.0.1",
        port: roomPort,
        method: "GET",
        pathAndQuery: "/api/room/map-preview",
        token: ""
    )
    var got401 = false
    if case .success(let r) = unauthResp { got401 = (r.statusCode == 401) }
    check(got401, "GET /api/room/map-preview enforces Bearer token auth (401 without token)")

    let missingResp = RA2POSIXHTTPClient.request(
        host: "127.0.0.1",
        port: roomPort,
        method: "GET",
        pathAndQuery: "/api/room/map-preview?map=nopreview.yrm",
        token: "prev-token-77"
    )
    let traversalResp = RA2POSIXHTTPClient.request(
        host: "127.0.0.1",
        port: roomPort,
        method: "GET",
        pathAndQuery: "/api/room/map-preview?map=../secret.ini",
        token: "prev-token-77"
    )
    var got404NoPreview = false
    var got404Traversal = false
    if case .success(let r) = missingResp,
       let obj = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any]
    {
        got404NoPreview = (r.statusCode == 404) && ((obj["error"] as? String) == "preview_unavailable")
    }
    if case .success(let r) = traversalResp {
        got404Traversal = (r.statusCode == 404)
    }
    check(
        got404NoPreview && got404Traversal,
        "GET /api/room/map-preview returns 404 preview_unavailable for previewless maps and rejects path traversal"
    )

    let customEndpointResp = RA2POSIXHTTPClient.request(
        host: "127.0.0.1",
        port: roomPort,
        method: "GET",
        pathAndQuery: "/api/room/map-preview?map=custom_2p.yrm",
        token: "prev-token-77"
    )
    var strippedTerrain = false
    if case .success(let r) = customEndpointResp,
       r.statusCode == 200,
       let obj = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any],
       (obj["ok"] as? Bool) == true,
       (obj["map_name"] as? String) == "custom_2p.yrm",
       let ini = obj["preview_ini"] as? String
    {
        strippedTerrain = ini.contains("[PreviewPack]") && !ini.contains("IsoMapPack5")
    }
    check(
        strippedTerrain,
        "GET /api/room/map-preview returns lightweight preview_ini without [IsoMapPack5] terrain payload"
    )

    // Guest joins room: local MIX hit for XMP99T2.map + remote fallback for custom_2p.yrm!
    var guestJoined = false
    guestAdapter.joinRoom(.init(
        host: "127.0.0.1",
        port: roomPort,
        useHTTPS: false,
        token: "prev-token-77",
        nickname: "GuestPad"
    )) { res in
        if case .success = res { guestJoined = true }
    }
    check(waitUntil(timeout: 3.0, { guestJoined }), "Guest joined Preview Room")

    var localMixPreview: RA2DecodedMapPreview?
    guestAdapter.loadMapPreview(mapName: "XMP99T2.map", allowRemoteFallback: true) { p in
        localMixPreview = p
    }
    check(
        waitUntil(timeout: 3.0, { localMixPreview != nil }) &&
        localMixPreview?.rgbBytes == yrExpectedRGB,
        "Guest resolves official MIX map preview locally from encrypted multimd.mix"
    )

    var remoteCustomPreview: RA2DecodedMapPreview?
    guestAdapter.loadMapPreview(mapName: "custom_2p.yrm", allowRemoteFallback: true) { p in
        remoteCustomPreview = p
    }
    check(
        waitUntil(timeout: 3.0, { remoteCustomPreview != nil }) &&
        remoteCustomPreview?.width == 76 &&
        remoteCustomPreview?.height == 38 &&
        remoteCustomPreview?.rgbBytes == customExpectedRGB,
        "Guest falls back to GET /api/room/map-preview and decodes Host's non-local custom_2p.yrm preview"
    )

    // Optional real-archive sweep across all official maps when `/workspace/HTRA2Game` is mounted locally
    let realGameDir = URL(fileURLWithPath: "/workspace/HTRA2Game", isDirectory: true)
    if FileManager.default.fileExists(atPath: realGameDir.appendingPathComponent("multimd.mix").path) {
        let catalog = RA2MixCatalog()
        let maps = catalog.officialMaps(in: [realGameDir])
        var decodedCount = 0
        for item in maps {
            if let raw = catalog.extractMapData(named: item.id, in: [realGameDir]),
               let prev = RA2MapPreviewExtractor.decodePreview(fromMapData: raw),
               prev.rgbBytes.count == prev.width * prev.height * 3
            {
                decodedCount += 1
            }
        }
        check(
            maps.count >= 280 && decodedCount == maps.count,
            "all \(maps.count)/\(maps.count) official RA2 + YR MIX maps in /workspace/HTRA2Game decode valid RGB888 previews"
        )
    }
}

// MARK: - 10. HTPlatform UI Presentation, Scroll-Freeze Anti-Jitter & Social Contract

private func testHTPlatformUIBoundaryAndAntiJitterContracts() {
    let service = RA2HTPlatformFallbackLobbyService(
        clientId: "ipad-ht-uitest",
        enableOfflineSimulation: true
    )
    let hub = RA2HTPlatformEventHub()
    hub.attach(to: service)

    var listenerAPhases: [RA2HTConnectionPhase] = []
    var listenerBInvites: [RA2HTRoomInvite] = []
    let tokA = hub.addListener(.init(onConnectionPhaseChanged: { listenerAPhases.append($0) }))
    let tokB = hub.addListener(.init(onRoomInviteReceived: { listenerBInvites.append($0) }))
    defer {
        hub.removeListener(tokA)
        hub.removeListener(tokB)
    }

    // 1. Account login -> first-time nickname setup -> validation -> authenticated
    var firstLoginDone = false
    service.login(with: RA2HTCredentials(
        username: "newuser_alpha",
        password: "test-password",
        verificationCode: nil,
        rememberInKeychain: true
    )) { _ in
        firstLoginDone = true
    }
    check(
        waitUntil(timeout: 2.0, { firstLoginDone }) &&
        service.connectionPhase == .nicknameSetupRequired(uid: 90001) &&
        RA2HTPlatformPresentation.accountStatusSummary(for: service.connectionPhase).requiresNicknameSetup,
        "first-time HTPlatform account enters .nicknameSetupRequired and surfaces nickname prompt state"
    )

    if case .success = RA2HTPlatformPresentation.validateInitialNickname("Bad Space") {
        check(false, "validateInitialNickname rejects whitespace")
    } else if case .success = RA2HTPlatformPresentation.validateInitialNickname("admin") {
        check(false, "validateInitialNickname rejects reserved admin keyword")
    } else {
        check(
            RA2HTPlatformPresentation.validateInitialNickname("Cmdr_Eagle") == .success("Cmdr_Eagle"),
            "validateInitialNickname enforces 2-16 char whitespace-free non-reserved rules"
        )
    }

    var nickSavedProfile: RA2HTUserProfile?
    service.submitInitialNickname("Cmdr_Eagle") { res in
        if case .success(let p) = res { nickSavedProfile = p }
    }
    check(
        waitUntil(timeout: 2.0, { nickSavedProfile != nil }) &&
        nickSavedProfile?.nickname == "Cmdr_Eagle" &&
        RA2HTPlatformPresentation.accountStatusSummary(for: service.connectionPhase).isAuthenticated &&
        !listenerAPhases.isEmpty,
        "submitInitialNickname transitions service to .authenticated and broadcasts via RA2HTPlatformEventHub"
    )

    // 2. Multi-server probing, custom TCP proxy validation, and active-room switch guard
    service.probeServerLatencies()
    pumpMainRunLoop(for: 0.03)
    check(
        service.serverNodes.count == 3 &&
        service.serverNodes.allSatisfy({ ($0.latencyMs ?? -1) > 0 }) &&
        RA2HTPlatformPresentation.latencyText(for: 24) == "24 ms" &&
        RA2HTPlatformPresentation.latencyText(for: -1) == "Unreachable",
        "probeServerLatencies populates gateway RTTs and formats English latency labels"
    )

    let customCheck = RA2HTPlatformPresentation.validateCustomServer(
        displayName: "Tokyo Relay",
        host: "203.0.113.15",
        portText: "17411"
    )
    if case .success(let customNode) = customCheck {
        service.upsertCustomServer(customNode)
        pumpMainRunLoop(for: 0.02)
    }
    var switchedCustom = false
    service.switchServer(serverId: "custom-proxy") { res in
        if case .success(let n) = res { switchedCustom = (n.host == "203.0.113.15") }
    }
    check(
        waitUntil(timeout: 2.0, { switchedCustom }) && service.activeServerId == "custom-proxy",
        "custom TCP relay gateway validates, upserts, and activates cleanly"
    )

    // 3. Massive high-frequency room directory, anti-jumping sort, and scroll-freeze controller
    let freezeController = RA2HTPlatformScrollFreezeController(initialSnapshot: service.roomDirectorySnapshot)
    var latestStrategy: RA2HTPlatformScrollFreezeController.SnapshotUpdateStrategy?
    let tokDir = hub.addListener(.init(onRoomDirectoryChanged: { snap in
        latestStrategy = freezeController.receiveSnapshot(snap)
    }))
    defer { hub.removeListener(tokDir) }

    let shard1Initial: [RA2HTRoomSummary] = [
        RA2HTRoomSummary(
            internalRoomId: 90001, displayRoomNumber: 1001, shardId: 1,
            roomName: "In Progress Ranked", mapName: "Arctic Snow",
            variant: .yurisRevenge, category: .pvp,
            currentPlayers: 8, maxPlayers: 8,
            isPasswordProtected: false, isStarted: true, isClassic1006Style: false
        ),
        RA2HTRoomSummary(
            internalRoomId: 90002, displayRoomNumber: 2048, shardId: 1,
            roomName: "Locked Duel", mapName: "Tour of Egypt",
            variant: .yurisRevenge, category: .pvp,
            currentPlayers: 1, maxPlayers: 2,
            isPasswordProtected: true, isStarted: false, isClassic1006Style: true
        ),
        RA2HTRoomSummary(
            internalRoomId: 90003, displayRoomNumber: 2055, shardId: 1,
            roomName: "Coop Survival", mapName: "The Alamo",
            variant: .classicRA2, category: .coop,
            currentPlayers: 2, maxPlayers: 4,
            isPasswordProtected: false, isStarted: false, isClassic1006Style: false
        )
    ]
    service.ingestRoomShardSnapshot(
        shardId: 1,
        dtime: 100,
        rooms: shard1Initial,
        passwordsByInternalId: [90002: "secret77"]
    )
    service.ingestRoomShardSnapshot(
        shardId: 2,
        dtime: 50,
        rooms: [
            RA2HTRoomSummary(
                internalRoomId: 91001, displayRoomNumber: 3099, shardId: 2,
                roomName: "GongHui Arena", mapName: "GH Battle",
                variant: .unsupportedMod, category: .casual,
                currentPlayers: 3, maxPlayers: 8,
                isPasswordProtected: false, isStarted: false, isClassic1006Style: false
            )
        ]
    )
    // Out-of-order older dtime for shard 1 must be discarded
    service.ingestRoomShardSnapshot(shardId: 1, dtime: 99, rooms: [])
    pumpMainRunLoop(for: 0.03)

    check(
        service.roomQuery.onlyWaiting == true &&
        service.roomDirectorySnapshot.totalOnlineRoomsCount == 4 &&
        service.roomDirectorySnapshot.availablePartitions == [1, 2] &&
        service.roomDirectorySnapshot.rooms.map({ $0.displayRoomNumber }) == [2048, 2055, 3099],
        "default Waiting Only filter hides started matches, merges multi-shard rooms, and discards older dtime"
    )

    // Player count mutation (1/2 -> 2/2 and 2/4 -> 3/4) must NOT reorder rows and must classify as in-place update!
    var mutatedShard1 = shard1Initial
    mutatedShard1[2].currentPlayers = 3
    service.ingestRoomShardSnapshot(
        shardId: 1,
        dtime: 101,
        rooms: mutatedShard1,
        passwordsByInternalId: [90002: "secret77"]
    )
    pumpMainRunLoop(for: 0.03)
    var wasInPlace = false
    if case .updateVisibleCellsInPlace(let inPlaceSnap) = latestStrategy {
        wasInPlace = (inPlaceSnap.rooms.map({ $0.displayRoomNumber }) == [2048, 2055, 3099])
    }
    check(
        wasInPlace,
        "volatile currentPlayers change preserves exact room row order and classifies as in-place cell update"
    )

    // Scroll freeze gate: dragging freezes adapter snapshot, buffers live arrivals, then flushes on settle
    freezeController.beginScrolling(service: service)
    pumpMainRunLoop(for: 0.02)
    let shard2Burst: [RA2HTRoomSummary] = [
        RA2HTRoomSummary(
            internalRoomId: 91001, displayRoomNumber: 3099, shardId: 2,
            roomName: "GongHui Arena", mapName: "GH Battle",
            variant: .unsupportedMod, category: .casual,
            currentPlayers: 4, maxPlayers: 8,
            isPasswordProtected: false, isStarted: false, isClassic1006Style: false
        ),
        RA2HTRoomSummary(
            internalRoomId: 91002, displayRoomNumber: 3105, shardId: 2,
            roomName: "New Egypt Skirmish", mapName: "Tour of Egypt",
            variant: .yurisRevenge, category: .pvp,
            currentPlayers: 1, maxPlayers: 4,
            isPasswordProtected: false, isStarted: false, isClassic1006Style: false
        )
    ]
    service.ingestRoomShardSnapshot(shardId: 2, dtime: 60, rooms: shard2Burst)
    pumpMainRunLoop(for: 0.03)

    check(
        service.roomDirectorySnapshot.isFrozen &&
        service.roomDirectorySnapshot.pendingBufferedUpdatesCount == 1 &&
        !service.roomDirectorySnapshot.rooms.contains(where: { $0.displayRoomNumber == 3105 }) &&
        latestStrategy == .deferWhileScrolling,
        "active scroll freeze blocks mid-scroll table reloads and tracks pendingBufferedUpdatesCount"
    )

    let settleStrategy = freezeController.endScrolling(service: service)
    pumpMainRunLoop(for: 0.03)
    check(
        settleStrategy != nil &&
        !service.roomDirectorySnapshot.isFrozen &&
        service.roomDirectorySnapshot.rooms.map({ $0.displayRoomNumber }) == [2048, 2055, 3099, 3105],
        "ending scroll unfreezes directory and atomically flushes buffered room additions"
    )

    // Search freeze: instant 0ms local search against frozen base snapshot
    freezeController.setSearchEditing(true, service: service)
    var searchQ = service.roomQuery
    searchQ.searchText = "Egypt"
    service.updateRoomQuery(searchQ)
    pumpMainRunLoop(for: 0.03)
    check(
        service.roomDirectorySnapshot.isFrozen &&
        service.roomDirectorySnapshot.rooms.map({ $0.displayRoomNumber }) == [2048, 3105],
        "typing in search bar filters frozen base snapshot immediately across room and map names"
    )
    searchQ.searchText = ""
    service.updateRoomQuery(searchQ)
    freezeController.setSearchEditing(false, service: service)
    pumpMainRunLoop(for: 0.02)

    // 4. Direct Room-Number Join (fakeroomid -> internalRoomId), password enforcement, and unsupported mod guard
    var unsupportedRejected = false
    service.joinRoomByNumber(3099, password: nil) { res in
        if case .failure(.invalidConfiguration(let msg)) = res {
            unsupportedRejected = msg.contains("Ares or GongHui")
        }
    }
    var wrongPwdRejected = false
    service.joinRoomByNumber(2048, password: "wrong") { res in
        if case .failure(.invalidConfiguration) = res { wrongPwdRejected = true }
    }
    var joinedSnap: RA2RoomStateSnapshot?
    service.joinRoomByNumber(2048, password: "secret77") { res in
        if case .success(let snap) = res { joinedSnap = snap }
    }
    check(
        waitUntil(timeout: 2.0, { unsupportedRejected && wrongPwdRejected && joinedSnap != nil }) &&
        joinedSnap?.roomId == "2048" &&
        service.isInRoom,
        "joinRoomByNumber guards unsupported mods, validates room password, and resolves fakeroomid 2048"
    )

    // Cannot switch servers while inside a room
    var blockedSwitchInRoom = false
    service.switchServer(serverId: "official-main") { res in
        if case .failure(.invalidConfiguration) = res { blockedSwitchInRoom = true }
    }
    check(waitUntil(timeout: 2.0, { blockedSwitchInRoom }), "switchServer rejects gateway change while inside a room")

    // 5. Friends presence sorting, 1-on-1 private chat unread badges, and room invitations
    service.seedFriendsForSimulation([
        RA2HTFriend(
            uid: 501, nickname: "OfflineVet", remark: "", avatarId: 1,
            presence: .offline, currentRoomId: nil, lastLoginAt: Date().addingTimeInterval(-3600),
            unreadMessageCount: 0
        ),
        RA2HTFriend(
            uid: 502, nickname: "TankAce", remark: "Partner", avatarId: 2,
            presence: .inLobby, currentRoomId: nil, lastLoginAt: nil,
            unreadMessageCount: 0
        ),
        RA2HTFriend(
            uid: 503, nickname: "RoomPeer", remark: "", avatarId: 3,
            presence: .inRoom, currentRoomId: 3105, lastLoginAt: nil,
            unreadMessageCount: 0
        )
    ])
    service.receiveSimulatedPrivateMessage(fromUid: 502, text: "Ready for 2v2 on Egypt?")
    let invite = RA2HTRoomInvite(
        id: "inv-3105",
        senderUid: 503,
        senderNickname: "RoomPeer",
        internalRoomId: 91002,
        displayRoomNumber: 3105,
        mapName: "Tour of Egypt",
        modeSummary: "Yuri's Revenge · PvP",
        receivedAt: Date()
    )
    service.receiveSimulatedRoomInvite(invite)
    pumpMainRunLoop(for: 0.03)

    let partitioned = RA2HTPlatformPresentation.partitionFriends(service.friends)
    let barTitleBeforeRead = RA2HTPlatformPresentation.socialBarButtonTitle(
        baseTitle: "Friends",
        friends: service.friends,
        pendingInvites: service.pendingInvites
    )
    check(
        partitioned.online.map({ $0.uid }) == [502, 503] &&
        partitioned.offline.map({ $0.uid }) == [501] &&
        barTitleBeforeRead == "Friends (2)" &&
        listenerBInvites.count == 1,
        "friends partition online before offline, prioritize unread threads, and aggregate unread + invite badge count"
    )

    var outgoingInviteSent = false
    service.sendRoomInvite(toFriendUid: 502) { res in
        if case .success = res { outgoingInviteSent = true }
    }
    var sentReply: RA2HTChatMessage?
    service.sendPrivateMessage(toFriendUid: 502, text: "Joining right after this match!") { res in
        if case .success(let msg) = res { sentReply = msg }
    }
    service.markChatThreadRead(friendUid: 502)
    pumpMainRunLoop(for: 0.03)

    let barTitleAfterRead = RA2HTPlatformPresentation.socialBarButtonTitle(
        baseTitle: "Friends",
        friends: service.friends,
        pendingInvites: service.pendingInvites
    )
    check(
        outgoingInviteSent &&
        sentReply?.isOutgoing == true &&
        service.chatMessages(forFriendUid: 502).count == 2 &&
        barTitleAfterRead == "Friends (1)",
        "1-on-1 chat send + markChatThreadRead decrements badge count and sendRoomInvite succeeds while in waiting room"
    )

    service.leaveOrCloseRoom(completion: nil)
    var acceptedSnap: RA2RoomStateSnapshot?
    service.acceptRoomInvite(invite, password: nil) { res in
        if case .success(let snap) = res { acceptedSnap = snap }
    }
    check(
        waitUntil(timeout: 2.0, { acceptedSnap != nil }) &&
        acceptedSnap?.roomId == "3105" &&
        service.pendingInvites.isEmpty,
        "acceptRoomInvite joins invited room #3105 and clears pending invitation"
    )

    var loggedOut = false
    service.logout { loggedOut = true }
    check(
        waitUntil(timeout: 2.0, { loggedOut }) &&
        service.connectionPhase == .disconnected(reason: nil) &&
        !service.isInRoom &&
        service.roomDirectorySnapshot.rooms.isEmpty,
        "logout tears down room/session state and clears room directory cleanly"
    )
}

private func testAppVersionInfoAndPlistBaseline() {
    let fallbackInfo = RA2AppVersionInfo.resolve(from: nil)
    let stampedDict: [String: Any] = [
        "CFBundleShortVersionString": "0.3.152",
        "CFBundleVersion": "152"
    ]
    let rerunDict: [String: Any] = [
        "CFBundleShortVersionString": "0.3.152",
        "CFBundleVersion": "152.2"
    ]
    let displayStamped = RA2AppVersionInfo.formattedDisplayVersion(from: stampedDict)
    let footerStamped = RA2AppVersionInfo.formattedTableFooterText(from: stampedDict)
    let displayRerun = RA2AppVersionInfo.formattedDisplayVersion(from: rerunDict)

    check(
        fallbackInfo.shortVersion == "0.3.0" &&
        fallbackInfo.buildVersion == "1" &&
        RA2AppVersionInfo.formattedDisplayVersion(from: [:]) == "v0.3.0 (1)" &&
        displayStamped == "v0.3.152 (152)" &&
        footerStamped == "RA2 iPad v0.3.152 (152)" &&
        displayRerun == "v0.3.152 (152.2)" &&
        !containsCJKOrFullwidth(footerStamped),
        "RA2AppVersionInfo formats native Hall version strings for baseline, CI run_number, and rerun run_attempt"
    )

    if let ipadDirPath = ProcessInfo.processInfo.environment["RA2_IPAD_DIR_PATH"] {
        let infoPlistURL = URL(fileURLWithPath: ipadDirPath, isDirectory: true)
            .appendingPathComponent("app/Info.plist")
        let plistText = (try? String(contentsOf: infoPlistURL, encoding: .utf8)) ?? ""
        check(
            plistText.contains("<key>CFBundleShortVersionString</key>") &&
            plistText.contains("<string>0.3.") &&
            !plistText.contains("<string>0.1.0</string>"),
            "targets/ipad/app/Info.plist bumps CFBundleShortVersionString to 0.3.x series (no legacy 0.1.0)"
        )
    } else {
        check(false, "RA2_IPAD_DIR_PATH available for Info.plist baseline check")
    }
}

private func testUniversalDeviceFamilyAndIPhone13ViewportLayout() {
    guard let ipadDirPath = ProcessInfo.processInfo.environment["RA2_IPAD_DIR_PATH"] else {
        check(false, "RA2_IPAD_DIR_PATH available for Universal project/plist checks")
        return
    }
    let ipadDirURL = URL(fileURLWithPath: ipadDirPath, isDirectory: true)
    let projectYMLURL = ipadDirURL.appendingPathComponent("app/project.yml")
    let infoPlistURL = ipadDirURL.appendingPathComponent("app/Info.plist")
    let workflowURL = ipadDirURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(".github/workflows/ios-build.yml")

    let projectYML = (try? String(contentsOf: projectYMLURL, encoding: .utf8)) ?? ""
    check(
        projectYML.contains("TARGETED_DEVICE_FAMILY: \"1,2\"") &&
        !projectYML.contains("TARGETED_DEVICE_FAMILY: \"2\"") &&
        projectYML.contains("PRODUCT_BUNDLE_IDENTIFIER: com.ra2ipad.client") &&
        projectYML.contains("deploymentTarget: \"16.0\""),
        "project.yml configures Universal TARGETED_DEVICE_FAMILY \"1,2\" while preserving com.ra2ipad.client and iOS 16.0"
    )

    let plistData = (try? Data(contentsOf: infoPlistURL)) ?? Data()
    let plistDict = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any]
    let expectedLandscape = [
        "UIInterfaceOrientationLandscapeLeft",
        "UIInterfaceOrientationLandscapeRight"
    ]
    let baseOrientations = plistDict?["UISupportedInterfaceOrientations"] as? [String]
    let iphoneOrientations = plistDict?["UISupportedInterfaceOrientations~iphone"] as? [String]
    let ipadOrientations = plistDict?["UISupportedInterfaceOrientations~ipad"] as? [String]
    let hasLaunchScreen = (plistDict?["UILaunchScreen"] as? [String: Any]) != nil
    let requiresFullScreen = (plistDict?["UIRequiresFullScreen"] as? Bool) == true
    check(
        baseOrientations == expectedLandscape &&
        iphoneOrientations == expectedLandscape &&
        ipadOrientations == expectedLandscape &&
        hasLaunchScreen &&
        requiresFullScreen,
        "Info.plist locks both iPhone and iPad strictly to LandscapeLeft/LandscapeRight with UILaunchScreen native resolution enabled"
    )

    let workflowText = (try? String(contentsOf: workflowURL, encoding: .utf8)) ?? ""
    check(
        workflowText.contains("UIDeviceFamily") &&
        workflowText.contains("dd-sim-iphone"),
        "ios-build.yml enforces post-package UIDeviceFamily=[1,2] validation and iPhone Simulator stub verification"
    )

    // 1. iPhone 13 Landscape (844x390 pt, symmetric 47pt left/right notch safeAreaInsets + 21pt home bar)
    let iphone13 = RA2GameViewportLayout.resolve(
        containerWidth: 844.0,
        containerHeight: 390.0,
        safeInsets: .init(top: 0.0, left: 47.0, bottom: 21.0, right: 47.0),
        gameWidth: 800,
        gameHeight: 600,
        isPhoneIdiom: true
    )
    check(
        abs(iphone13.canvasFrameInView.x - 47.0) < 1e-6 &&
        abs(iphone13.canvasFrameInView.width - 750.0) < 1e-6 &&
        abs(iphone13.canvasFrameInView.height - 390.0) < 1e-6 &&
        abs(iphone13.fittedGameRectInView.x - 162.0) < 1e-6 &&
        abs(iphone13.fittedGameRectInView.y - 0.0) < 1e-6 &&
        abs(iphone13.fittedGameRectInView.width - 520.0) < 1e-6 &&
        abs(iphone13.fittedGameRectInView.height - 390.0) < 1e-6 &&
        abs(iphone13.fittedGameRectInView.midX - 422.0) < 1e-6,
        "iPhone 13 (844x390, safeArea 47/47) centers exact 520x390 4:3 game viewport outside left/right notch zones"
    )

    check(
        iphone13.hudMetrics.isCompact &&
        iphone13.estimatedHUDStackFrameInView.minX >= 47.0 &&
        iphone13.estimatedHUDStackFrameInView.maxX <= iphone13.fittedGameRectInView.minX &&
        iphone13.estimatedHUDStackFrameInView.minY >= iphone13.perfLabelMaxFrameInView.maxY + 7.9 &&
        iphone13.estimatedHUDStackFrameInView.maxY <= 390.0 - 21.0 - 7.9 &&
        !iphone13.estimatedHUDStackFrameInView.intersects(iphone13.rightBuildSidebarRectInView) &&
        !iphone13.statusLabelMaxFrameInView.intersects(iphone13.rightBuildSidebarRectInView) &&
        !iphone13.perfLabelMaxFrameInView.intersects(iphone13.rightBuildSidebarRectInView),
        "iPhone 13 compact HUD stack and status/perf labels fit cleanly in left safe area with zero overlap on right-side build sidebar"
    )

    // 2. Zero-offset touch coordinate round-trip across symmetric, asymmetric notch, Dynamic Island, iPhone SE, and iPad
    let testCases: [(String, Double, Double, RA2GameViewportLayout.SafeInsets, Int, Int, Bool, Double, Double, Double)] = [
        ("iphone13-sym-800x600", 844, 390, .init(top: 0, left: 47, bottom: 21, right: 47), 800, 600, true, 1.0, 0.0, 0.0),
        ("iphone13-sym-1024x768-zoom", 844, 390, .init(top: 0, left: 47, bottom: 21, right: 47), 1024, 768, true, 1.75, 0.12, -0.08),
        ("iphone13-asym-left-notch", 844, 390, .init(top: 0, left: 47, bottom: 21, right: 0), 800, 600, true, 1.0, 0.0, 0.0),
        ("iphone13-asym-right-notch", 844, 390, .init(top: 0, left: 0, bottom: 21, right: 47), 800, 600, true, 1.0, 0.0, 0.0),
        ("narrow-notch-560x390", 560, 390, .init(top: 0, left: 47, bottom: 21, right: 47), 800, 600, true, 1.0, 0.0, 0.0),
        ("dynamic-island-852x393", 852, 393, .init(top: 0, left: 59, bottom: 21, right: 59), 1024, 768, true, 1.0, 0.0, 0.0),
        ("iphone-se-667x375", 667, 375, .zero, 800, 600, true, 1.0, 0.0, 0.0),
        ("ipad-air-1180x820", 1180, 820, .init(top: 0, left: 0, bottom: 20, right: 0), 1024, 768, false, 1.0, 0.0, 0.0)
    ]

    var allTouchRoundTripsExact = true
    for (name, w, h, insets, gw, gh, isPhone, zoom, panX, panY) in testCases {
        let layout = RA2GameViewportLayout.resolve(
            containerWidth: w,
            containerHeight: h,
            safeInsets: insets,
            gameWidth: gw,
            gameHeight: gh,
            isPhoneIdiom: isPhone
        )
        let aspectRatio = layout.fittedGameRectInView.width / layout.fittedGameRectInView.height
        if abs(aspectRatio - (Double(gw) / Double(gh))) > 1e-5 {
            allTouchRoundTripsExact = false
            print("viewport aspect mismatch on \(name): \(aspectRatio)")
        }
        if layout.fittedGameRectInView.minX < insets.left - 1e-5 ||
           layout.fittedGameRectInView.maxX > (w - insets.right) + 1e-5 {
            allTouchRoundTripsExact = false
            print("notch bleed on \(name): \(layout.fittedGameRectInView)")
        }
        if layout.estimatedHUDStackFrameInView.intersects(layout.rightBuildSidebarRectInView) {
            allTouchRoundTripsExact = false
            print("HUD overlaps right build sidebar on \(name)")
        }

        let probePixels: [(Int, Int)] = [
            (0, 0),
            (gw / 2, gh / 2),
            (gw - 168, gh / 3),
            (gw - 24, gh - 24),
            (gw - 1, gh - 1)
        ]
        for (px, py) in probePixels {
            let viewPt = layout.gamePixelToViewPoint(gameX: px, gameY: py, zoom: zoom, panX: panX, panY: panY)
            let mapped = layout.viewPointToGamePixel(viewX: viewPt.viewX, viewY: viewPt.viewY, zoom: zoom, panX: panX, panY: panY)
            let canvasLocal = layout.viewToCanvasPoint(viewX: viewPt.viewX, viewY: viewPt.viewY)
            let inFit = (
                canvasLocal.x >= layout.fittedGameRectInCanvas.minX &&
                canvasLocal.x <= layout.fittedGameRectInCanvas.maxX &&
                canvasLocal.y >= layout.fittedGameRectInCanvas.minY &&
                canvasLocal.y <= layout.fittedGameRectInCanvas.maxY
            )
            if inFit && (mapped.gameX != px || mapped.gameY != py || !mapped.inside) {
                allTouchRoundTripsExact = false
                print("touch offset on \(name) pixel (\(px),\(py)) -> (\(mapped.gameX),\(mapped.gameY)) inside=\(mapped.inside)")
            }
        }
    }
    check(
        allTouchRoundTripsExact,
        "4:3 viewport safe-area clipping, right-sidebar clearance, and zero-offset touch pixel round-trip hold across all 8 iPhone/iPad profiles"
    )
}

private func testHTPlatformSignInFormStabilityAndResponsiveSheetRules() {
    // 1. Background latency probes & unauthenticated connection phases must NEVER trigger reloadData() in .signIn or .nicknameSetup
    let backgroundSignInPhases: [RA2HTConnectionPhase] = [
        .disconnected(reason: nil),
        .disconnected(reason: "Gateway timeout"),
        .connecting(serverId: "official-main"),
        .connectedUnauthenticated(serverId: "official-main", pingMs: 22),
        .authenticating(serverId: "official-main"),
        .reconnecting(attempt: 1)
    ]
    let zeroReloadDuringSignIn = backgroundSignInPhases.allSatisfy { phase in
        RA2HTAccountViewMode.actionForExternalEvent(
            renderedMode: .signIn,
            latestPhase: phase
        ) == .updateChromeAndFooterOnly
    }
    check(
        zeroReloadDuringSignIn,
        "RA2HTAccountViewController suppresses full-table reloadData() across all background probes/phases while in .signIn"
    )

    let sameUIDNickEvent = RA2HTAccountViewMode.actionForExternalEvent(
        renderedMode: .nicknameSetup(uid: 90001),
        latestPhase: .nicknameSetupRequired(uid: 90001)
    )
    let updatedUIDNickEvent = RA2HTAccountViewMode.actionForExternalEvent(
        renderedMode: .nicknameSetup(uid: 90001),
        latestPhase: .nicknameSetupRequired(uid: 90002)
    )
    let sampleProfile = RA2HTUserProfile(
        uid: 90001,
        nickname: "Cmdr_Eagle",
        experience: 1200,
        vipExpiresAt: nil,
        svipExpiresAt: nil,
        avatarId: 1,
        titleId: 0,
        isMuted: false,
        warningBanner: nil
    )
    let signInToNickTransition = RA2HTAccountViewMode.actionForExternalEvent(
        renderedMode: .signIn,
        latestPhase: .nicknameSetupRequired(uid: 90001)
    )
    let signInToProfileTransition = RA2HTAccountViewMode.actionForExternalEvent(
        renderedMode: .signIn,
        latestPhase: .authenticated(sampleProfile)
    )
    check(
        sameUIDNickEvent == .updateChromeAndFooterOnly &&
        updatedUIDNickEvent == .updateReadOnlyUIDAndFooterOnly(uid: 90002) &&
        signInToNickTransition == .reloadTableForModeTransition(.nicknameSetup(uid: 90001)) &&
        signInToProfileTransition == .reloadTableForModeTransition(.profile(sampleProfile)),
        "RA2HTAccountViewController reloads table exclusively on genuine mode transitions while preserving .nicknameSetup input cell"
    )

    // 2. Visible field harvesting (AutoFill / paste / hardware keyboard without .editingChanged) + Show/Hide password toggle
    var drafts = RA2HTAccountFormDrafts(
        username: "",
        password: "",
        verificationCode: "",
        rememberInKeychain: true,
        nickname: "",
        isPasswordVisible: false
    )
    check(
        drafts.passwordFieldIsSecure &&
        drafts.passwordToggleButtonTitle == "Show",
        "RA2HTAccountFormDrafts starts masked (isSecureTextEntry = true) with native Show toggle title"
    )

    drafts.harvestVisibleFields(
        [
            (tag: RA2HTAccountFormDrafts.usernameFieldTag, text: "boss_account"),
            (tag: RA2HTAccountFormDrafts.passwordFieldTag, text: "S3cure!Pass#2027"),
            (tag: RA2HTAccountFormDrafts.verificationCodeFieldTag, text: "6194"),
            (tag: RA2HTAccountFormDrafts.nicknameFieldTag, text: "IgnoredInSignIn")
        ],
        in: .signIn
    )
    check(
        drafts.username == "boss_account" &&
        drafts.password == "S3cure!Pass#2027" &&
        drafts.verificationCode == "6194" &&
        drafts.nickname.isEmpty,
        "harvestVisibleFields captures live visible Username, Password, and Verification Code values prior to performSignIn"
    )

    let shown = drafts.togglePasswordVisibility(livePasswordFieldText: "S3cure!Pass#2027_fixed")
    let hiddenAgain = drafts.togglePasswordVisibility(livePasswordFieldText: nil)
    check(
        !shown.isSecure &&
        shown.buttonTitle == "Hide" &&
        shown.preservedText == "S3cure!Pass#2027_fixed" &&
        hiddenAgain.isSecure &&
        hiddenAgain.buttonTitle == "Show" &&
        hiddenAgain.preservedText == "S3cure!Pass#2027_fixed" &&
        drafts.password == "S3cure!Pass#2027_fixed",
        "Show/Hide password visibility toggle preserves live typed password text without dropping characters"
    )

    drafts.clearSensitiveFieldsAfterAuthOrLogout()
    drafts.harvestVisibleFields(
        [
            (tag: RA2HTAccountFormDrafts.passwordFieldTag, text: "StaleOffscreenPassword"),
            (tag: RA2HTAccountFormDrafts.nicknameFieldTag, text: "Cmdr_Eagle")
        ],
        in: .nicknameSetup(uid: 90001)
    )
    check(
        drafts.password.isEmpty &&
        drafts.verificationCode.isEmpty &&
        drafts.passwordFieldIsSecure &&
        drafts.passwordToggleButtonTitle == "Show" &&
        drafts.nickname == "Cmdr_Eagle",
        "clearSensitiveFieldsAfterAuthOrLogout wipes password/code and .nicknameSetup ignores stale sign-in cell tags"
    )

    // 3. Responsive layout: iPad .formSheet (~540 pt) must NEVER be misclassified as a compact iPhone
    let ipadAirFormSheet = RA2LobbyResponsiveLayout.resolveUsesCompactPhoneLayout(
        isPhoneIdiom: false,
        isPadModalSheet: true,
        hostWindowHasCompactHorizontalClass: false,
        viewWidth: 540.0,
        hostWindowWidth: 1180.0,
        hostWindowMaxDimension: 1180.0,
        screenMaxDimension: 1180.0
    )
    let ipadMiniFormSheetPreWindow = RA2LobbyResponsiveLayout.resolveUsesCompactPhoneLayout(
        isPhoneIdiom: false,
        isPadModalSheet: true,
        hostWindowHasCompactHorizontalClass: false,
        viewWidth: 540.0,
        hostWindowWidth: 0.0,
        hostWindowMaxDimension: 0.0,
        screenMaxDimension: 1024.0
    )
    let ipadColdLaunchFrame0 = RA2LobbyResponsiveLayout.resolveUsesCompactPhoneLayout(
        isPhoneIdiom: false,
        isPadModalSheet: false,
        hostWindowHasCompactHorizontalClass: false,
        viewWidth: 320.0,
        hostWindowWidth: 820.0,
        hostWindowMaxDimension: 1180.0,
        screenMaxDimension: 1180.0
    )
    let iphone13Landscape = RA2LobbyResponsiveLayout.resolveUsesCompactPhoneLayout(
        isPhoneIdiom: true,
        isPadModalSheet: false,
        hostWindowHasCompactHorizontalClass: true,
        viewWidth: 844.0,
        hostWindowWidth: 844.0,
        hostWindowMaxDimension: 844.0,
        screenMaxDimension: 844.0
    )
    let iphoneProMaxLandscape = RA2LobbyResponsiveLayout.resolveUsesCompactPhoneLayout(
        isPhoneIdiom: true,
        isPadModalSheet: false,
        hostWindowHasCompactHorizontalClass: false,
        viewWidth: 956.0,
        hostWindowWidth: 956.0,
        hostWindowMaxDimension: 956.0,
        screenMaxDimension: 956.0
    )
    let ipadNarrowSplitView = RA2LobbyResponsiveLayout.resolveUsesCompactPhoneLayout(
        isPhoneIdiom: false,
        isPadModalSheet: false,
        hostWindowHasCompactHorizontalClass: true,
        viewWidth: 507.0,
        hostWindowWidth: 507.0,
        hostWindowMaxDimension: 820.0,
        screenMaxDimension: 1180.0
    )
    let ipadSheetVerticalBar = RA2LobbyResponsiveLayout.resolveUsesCompactVerticalBar(
        isPhoneIdiom: false,
        hasCompactVerticalSizeClass: false,
        isPadModalSheet: true,
        viewHeight: 420.0,
        hostWindowHeight: 820.0
    )
    let iphone13VerticalBar = RA2LobbyResponsiveLayout.resolveUsesCompactVerticalBar(
        isPhoneIdiom: true,
        hasCompactVerticalSizeClass: true,
        isPadModalSheet: false,
        viewHeight: 390.0,
        hostWindowHeight: 390.0
    )
    check(
        !ipadAirFormSheet &&
        !ipadMiniFormSheetPreWindow &&
        !ipadColdLaunchFrame0 &&
        !ipadSheetVerticalBar &&
        iphone13Landscape &&
        iphoneProMaxLandscape &&
        ipadNarrowSplitView &&
        iphone13VerticalBar,
        "usesCompactPhoneLayout rejects 540pt iPad .formSheet false-positives while activating on iPhone and narrow iPad Split View"
    )

    // 4. Static UIKit wiring verification on RA2HTPlatformViewControllers.swift
    guard let ipadDirPath = ProcessInfo.processInfo.environment["RA2_IPAD_DIR_PATH"] else {
        check(false, "RA2_IPAD_DIR_PATH set for RA2HTPlatformViewControllers.swift structural check")
        return
    }
    let vcURL = URL(fileURLWithPath: ipadDirPath, isDirectory: true)
        .appendingPathComponent("app/Sources/Lobby/RA2HTPlatformViewControllers.swift")
    guard let vcSource = try? String(contentsOf: vcURL, encoding: .utf8) else {
        check(false, "read RA2HTPlatformViewControllers.swift")
        return
    }

    let hasSeparateSecureReuseIds =
        vcSource.contains("secureFieldCellId = \"RA2HTAccountSecureFieldCell\"") &&
        vcSource.contains("secureFieldCellId = \"RA2CompactFormSecureFieldCell\"") &&
        vcSource.contains("dequeueReusableCell(withIdentifier: Self.secureFieldCellId")

    var secureSetBeforeText = false
    if let fnRange = vcSource.range(of: "func configureAsPasswordField("),
       let endRange = vcSource.range(of: "func applyPasswordVisibilityChange(", range: fnRange.upperBound..<vcSource.endIndex)
    {
        let body = String(vcSource[fnRange.lowerBound..<endRange.lowerBound])
        if let securePos = body.range(of: "textField.isSecureTextEntry = wantSecure"),
           let placeholderPos = body.range(of: "applyStyledPlaceholder(placeholder)"),
           let textPos = body.range(of: "textField.text = text")
        {
            secureSetBeforeText =
                (securePos.lowerBound < placeholderPos.lowerBound) &&
                (placeholderPos.lowerBound < textPos.lowerBound) &&
                body.contains("textField.clearsOnBeginEditing = false") &&
                body.contains("textField.clearsOnInsertion = false") &&
                body.contains("textField.keyboardType = .asciiCapable") &&
                body.contains("textField.smartQuotesType = .no") &&
                body.contains("textField.smartDashesType = .no") &&
                body.contains("isPasswordVisible ? \"Hide\" : \"Show\"")
        }
    }

    var harvestsBeforeEndEditing = false
    if let signInRange = vcSource.range(of: "private func performSignIn()"),
       let nickRange = vcSource.range(of: "private func performSubmitNickname()"),
       let signOutRange = vcSource.range(of: "private func performSignOut()")
    {
        let signInBody = String(vcSource[signInRange.lowerBound..<nickRange.lowerBound])
        let nickBody = String(vcSource[nickRange.lowerBound..<signOutRange.lowerBound])
        if let sHarvest = signInBody.range(of: "syncDraftsFromVisibleTextFields()"),
           let sEnd = signInBody.range(of: "view.endEditing(true)"),
           let nHarvest = nickBody.range(of: "syncDraftsFromVisibleTextFields()"),
           let nEnd = nickBody.range(of: "view.endEditing(true)")
        {
            harvestsBeforeEndEditing =
                (sHarvest.lowerBound < sEnd.lowerBound) &&
                (nHarvest.lowerBound < nEnd.lowerBound) &&
                vcSource.contains("func textFieldDidEndEditing(_ textField: UITextField)")
        }
    }

    check(
        hasSeparateSecureReuseIds && secureSetBeforeText && harvestsBeforeEndEditing,
        "RA2HTAccountViewController wires dedicated secure reuseIdentifier, sets isSecureTextEntry before text, shows Show/Hide, and harvests visible fields before endEditing"
    )
}

private func testClosedSlotsDynamicHostAuthorityAndPrivateRoomContracts() {
    // 1. RA2RoomSlot.Kind.closed factory & JSON round-trip
    var closed4 = RA2RoomSlot.closedSlot(number: 4)
    closed4.pos = "0"
    let closedJSON = closed4.toJSON()
    let parsedClosed = RA2RoomSlot.fromJSON(closedJSON, fallbackSlot: 4)
    check(
        closed4.kind == .closed &&
        closed4.kind.rawValue == "closed" &&
        closed4.statusDisplayText == "-" &&
        (closedJSON["kind"] as? String) == "closed" &&
        parsedClosed.kind == .closed &&
        parsedClosed.slot == 4 &&
        RA2LobbyCatalog.colorItem(for: RA2LobbyCatalog.randomColorId).name == "Random" &&
        RA2LobbyCatalog.colorItem(for: RA2LobbyCatalog.htWireRandomColorId).name == "Random" &&
        RA2LobbyCatalog.colorMenuOptions(includeRandom: false).count == 8 &&
        RA2LobbyCatalog.colorMenuOptions(includeRandom: true).count == 9 &&
        RA2LobbyCatalog.countryName(for: 20) == "Random" &&
        RA2LobbyCatalog.countryName(for: RA2LobbyCatalog.randomAlliesSideId) == "Random Allies" &&
        RA2LobbyCatalog.countryName(for: RA2LobbyCatalog.randomSovietSideId) == "Random Soviet" &&
        RA2LobbyCatalog.countryName(for: RA2LobbyCatalog.spectatorSideId) == "Spectator",
        "RA2RoomSlot.closedSlot(number:) serializes kind='closed' and RA2LobbyCatalog formats Random color/side options"
    )

    // 2. RA2SpawnIniBuilder ignores .closed slots completely (1P vs 1AI on 2P map with slots 3..8 closed)
    var twoPlayerSlots: [RA2RoomSlot] = (1...8).map { idx in
        idx <= 2 ? RA2RoomSlot.emptySlot(number: idx) : RA2RoomSlot.closedSlot(number: idx)
    }
    twoPlayerSlots[0] = RA2RoomSlot(
        slot: 1,
        kind: .human,
        clientId: "ipad-host-1p",
        playerId: "10001",
        name: "HostCmdr",
        platform: "ipad",
        isHost: true,
        ready: true,
        autoReady: false,
        online: true,
        difficulty: nil,
        side: 1,
        color: 1,
        pos: "0",
        team: 0,
        lanIP: "127.0.0.1",
        tunnelIPFormat: "dotted"
    )
    var ai2 = RA2RoomSlot.aiSlot(number: 2, difficulty: 1, side: 8, color: 2)
    ai2.pos = "1"
    twoPlayerSlots[1] = ai2
    // Put conflicting pos/color on closed slots 3..8 to prove RA2SpawnIniBuilder ignores .closed slots completely
    for idx in 2..<8 {
        twoPlayerSlots[idx].pos = "0"
        twoPlayerSlots[idx].color = 1
    }

    let spawn1P1AI = try? RA2SpawnIniBuilder.buildRoomSpawnInis(.init(
        slots: twoPlayerSlots,
        settings: RA2RoomMatchSettings(mapName: "XMP08T2.map"),
        networkMode: .tunnel,
        tunnelIP: "127.0.0.1",
        tunnelPort: 50000,
        seed: 424242,
        gameId: 77777777
    ))
    let ini1P1AI = spawn1P1AI?.entries.first?.spawnIni ?? ""
    check(
        spawn1P1AI?.humanCount == 1 &&
        spawn1P1AI?.aiCount == 1 &&
        spawn1P1AI?.entries.count == 1 &&
        ini1P1AI.contains("PlayerCount=1\r\n") &&
        ini1P1AI.contains("AIPlayers=1\r\n") &&
        !ini1P1AI.contains("[Other1]") &&
        ini1P1AI.contains("[HouseCountries]\r\nMulti2=8\r\n") &&
        !ini1P1AI.contains("Multi3=") &&
        ini1P1AI.contains("[SpawnLocations]\r\nMulti1=0\r\nMulti2=1\r\n"),
        "RA2SpawnIniBuilder ignores .closed slots (3..8) and builds clean 1P vs 1AI spawn.ini"
    )

    // 3. Map maxPlayers resolution + Dynamic host authority refresh across incremental updates & room handoff
    var snap = RA2RoomStateSnapshot(
        rev: 1,
        roomId: "8201",
        roomName: "Alamo Private",
        hostName: "HostCmdr",
        hostClientId: "ht-10001",
        status: .waiting,
        networkMode: .tunnel,
        detectedLanIP: "",
        availableLanIPs: [],
        tunnelIP: "",
        httpPort: 17411,
        udpPort: 50000,
        useHTTPS: false,
        requiresToken: true,
        maps: [
            RA2LobbyMapItem(id: "XMP08T2.map", label: "The Alamo", minPlayers: 2, maxPlayers: 2),
            RA2LobbyMapItem(id: "XMP03T4.map", label: "Tour of Egypt", minPlayers: 2, maxPlayers: 4)
        ],
        settings: RA2RoomMatchSettings(mapName: "XMP08T2.map"),
        slots: twoPlayerSlots,
        pendingLaunchForClient: false,
        serverHostAddress: "127.0.0.1"
    )
    let cap2P = snap.selectedMapMaxPlayers
    snap.settings.mapName = "XMP03T4.map"
    let cap4P = snap.selectedMapMaxPlayers
    snap.settings.mapName = "YMP99T6.yrm"
    let capInferred6P = snap.selectedMapMaxPlayers
    check(
        cap2P == 2 &&
        cap4P == 4 &&
        capInferred6P == 6 &&
        snap.humanCount == 1 &&
        snap.aiCount == 1 &&
        snap.participantCount == 2,
        "RA2RoomStateSnapshot resolves selectedMapMaxPlayers (2P/4P/inferred T6) and excludes .closed slots from participantCount"
    )

    // Host authority check:
    // (a) Incremental 302 update where host slot carries playerId="10001" / clientId="ht-10001" and local clientId="ipad-local"
    snap.slots[0].clientId = "ht-10001"
    let hostPreserved = snap.resolvesHostAuthority(
        localClientId: "ipad-local",
        authenticatedHTUid: 10001,
        adapterIsHosting: true,
        fallbackIsHost: true
    )
    // (b) Guest initially joined as non-host (fallbackIsHost=false), then server promotes guest (uid 20002) to host
    var promotedSnap = snap
    promotedSnap.hostClientId = "ipad-guest"
    promotedSnap.slots[0] = RA2RoomSlot.emptySlot(number: 1)
    promotedSnap.slots[1] = RA2RoomSlot(
        slot: 2,
        kind: .human,
        clientId: "ipad-guest",
        playerId: "20002",
        name: "PromotedGuest",
        platform: "ipad",
        isHost: true,
        ready: true,
        autoReady: false,
        online: true,
        difficulty: nil,
        side: 2,
        color: 2,
        pos: "",
        team: 0,
        lanIP: nil,
        tunnelIPFormat: "dotted"
    )
    let guestPromotedToHost = promotedSnap.resolvesHostAuthority(
        localClientId: "ipad-guest",
        authenticatedHTUid: 20002,
        adapterIsHosting: false,
        fallbackIsHost: false
    )
    // (c) Former host switches into friend's room where friend (uid 30003) is host and adapterIsHosting=false
    var friendRoomSnap = snap
    friendRoomSnap.hostClientId = "ht-30003"
    friendRoomSnap.slots[0].clientId = "ht-30003"
    friendRoomSnap.slots[0].playerId = "30003"
    friendRoomSnap.slots[0].isHost = true
    let demotedOnRoomSwitch = !friendRoomSnap.resolvesHostAuthority(
        localClientId: "ipad-local",
        authenticatedHTUid: 10001,
        adapterIsHosting: false,
        fallbackIsHost: true
    )
    check(
        hostPreserved && guestPromotedToHost && demotedOnRoomSwitch,
        "resolvesHostAuthority dynamically preserves host across 302 updates, promotes guest on host handoff, and demotes on joining friend room"
    )

    // 4. RA2EmbeddedBridgeServer enforces .closed slots (blocks extra joins with roomFull until reopened)
    let hostDir = makeTempDir("ra2-closed-host")
    defer { try? FileManager.default.removeItem(at: hostDir) }
    let hostAdapter = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-closed-host",
        assetDirectoriesProvider: { [hostDir] },
        userDirectoryProvider: { hostDir },
        discoveryPort: 0,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false
    ))
    let guest1 = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-closed-g1",
        assetDirectoriesProvider: { [hostDir] },
        userDirectoryProvider: { hostDir },
        discoveryPort: 0,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false
    ))
    let guest2 = RA2BridgeLobbyAdapter(configuration: .init(
        clientId: "ipad-closed-g2",
        assetDirectoriesProvider: { [hostDir] },
        userDirectoryProvider: { hostDir },
        discoveryPort: 0,
        enableSubnetUnicastSweep: false,
        enableBonjourDiscovery: false,
        enableBonjourAdvertising: false
    ))
    defer {
        guest2.leaveOrCloseRoom(completion: nil)
        guest1.leaveOrCloseRoom(completion: nil)
        hostAdapter.leaveOrCloseRoom(completion: nil)
        pumpMainRunLoop(for: 0.04)
    }

    var created: RA2RoomStateSnapshot?
    hostAdapter.createRoom(.init(
        roomName: "Closed Slot Test",
        hostNickname: "Host",
        httpPort: 0,
        udpRelayPort: 0,
        discoveryPort: 0,
        token: "priv-pass-88",
        preferredLanIP: "127.0.0.1"
    )) { res in
        if case .success(let s) = res { created = s }
    }
    guard waitUntil(timeout: 3.0, { created != nil }), let initial = created else {
        check(false, "created room for .closed slot test")
        return
    }

    // Close slots 3..8, leaving only Slot 1 (Host) and Slot 2 (Open)
    var closedMutationSlots = initial.slots
    closedMutationSlots[1] = RA2RoomSlot.emptySlot(number: 2)
    for idx in 2..<8 {
        closedMutationSlots[idx] = RA2RoomSlot.closedSlot(number: idx + 1)
    }
    var updatedClosedSnap: RA2RoomStateSnapshot?
    hostAdapter.updateRoom(.init(slots: closedMutationSlots)) { res in
        if case .success(let s) = res { updatedClosedSnap = s }
    }
    check(
        waitUntil(timeout: 2.0, { updatedClosedSnap != nil }) &&
        updatedClosedSnap?.requiresToken == true &&
        updatedClosedSnap?.slots[1].kind == .empty &&
        (2..<8).allSatisfy({ updatedClosedSnap?.slots[$0].kind == .closed }),
        "Host closes slots 3..8 in private password-protected room while keeping slot 2 Open"
    )

    var g1JoinedSlot2 = false
    guest1.joinRoom(.init(
        host: "127.0.0.1",
        port: initial.httpPort,
        useHTTPS: false,
        token: "priv-pass-88",
        nickname: "GuestOne"
    )) { res in
        if case .success(let s) = res {
            g1JoinedSlot2 = (s.slots[1].kind == .human && s.slots[1].clientId == "ipad-closed-g1")
        }
    }
    check(waitUntil(timeout: 2.0, { g1JoinedSlot2 }), "GuestOne seats into sole Open slot 2")

    var g2RejectedRoomFull = false
    guest2.joinRoom(.init(
        host: "127.0.0.1",
        port: initial.httpPort,
        useHTTPS: false,
        token: "priv-pass-88",
        nickname: "GuestTwo"
    )) { res in
        if case .failure(.roomFull) = res {
            g2RejectedRoomFull = true
        }
    }
    check(
        waitUntil(timeout: 2.0, { g2RejectedRoomFull }),
        "Closed slots 3..8 block extra guests with .roomFull instead of seating into closed slots"
    )

    // 5. Structural UI audit on RA2RoomViewController.swift, RA2MapPreviewImageRenderer.swift & RA2LANHallViewController.swift
    if let ipadDirPath = ProcessInfo.processInfo.environment["RA2_IPAD_DIR_PATH"] {
        let baseURL = URL(fileURLWithPath: ipadDirPath, isDirectory: true)
        let roomVCSource = (try? String(contentsOf: baseURL.appendingPathComponent("app/Sources/Lobby/RA2RoomViewController.swift"), encoding: .utf8)) ?? ""
        let hallVCSource = (try? String(contentsOf: baseURL.appendingPathComponent("app/Sources/Lobby/RA2LANHallViewController.swift"), encoding: .utf8)) ?? ""
        let previewRendererSource = (try? String(contentsOf: baseURL.appendingPathComponent("app/Sources/Lobby/RA2MapPreviewImageRenderer.swift"), encoding: .utf8)) ?? ""

        let roomClosedUIOK =
            roomVCSource.contains("occupantTitle = \"Closed\"") &&
            roomVCSource.contains("setAttributeColumnsHidden(true)") &&
            roomVCSource.contains("title: \"Closed\"") &&
            roomVCSource.contains("isWithinMapCapacity") &&
            roomVCSource.contains("refreshDynamicHostAuthority()")
        let hallPrivateRoomOK =
            hallVCSource.contains("Create HTPlatform Room") &&
            hallVCSource.contains("Private Room") &&
            hallVCSource.contains("configureAlertSecureTextField")
        let previewIgnoresClosedOK =
            previewRendererSource.contains("slot.kind == .human || slot.kind == .ai")

        check(
            roomClosedUIOK && hallPrivateRoomOK && previewIgnoresClosedOK,
            "RA2RoomViewController renders gray Closed with hidden columns & maxPlayers gate, refreshes host dynamically, and Hall supports private room password"
        )
    } else {
        check(false, "RA2_IPAD_DIR_PATH available for closed-slot UI audit")
    }
}

private func testRoomAnnouncementChatUnreadyAndSavedCredentialPrefill() {
    // 1. Saved credentials auto-prefill, user-edit preservation, and Remember-off clearing
    let saved = RA2HTCredentials(
        username: "  cmdr_saved  ",
        password: "S3cret!Pass#2027",
        verificationCode: nil,
        rememberInKeychain: true
    )
    var prefilled = RA2HTAccountFormDrafts.initialDrafts(
        savedCredentials: saved,
        fallbackUsername: "old_user",
        fallbackRememberInKeychain: false
    )
    check(
        prefilled.username == "cmdr_saved" &&
        prefilled.password == "S3cret!Pass#2027" &&
        prefilled.rememberInKeychain == true &&
        prefilled.passwordFieldIsSecure &&
        prefilled.passwordToggleButtonTitle == "Show",
        "RA2HTAccountFormDrafts.initialDrafts auto-prefills saved username, password, and Remember switch in secure mode"
    )

    // User manually edits password on sign-in screen; subsequent non-forced prefill or background phase ping must NOT clobber edits
    prefilled.applyFieldText(tag: RA2HTAccountFormDrafts.passwordFieldTag, text: "EditedByUser99")
    prefilled.prefillFromSavedCredentialsIfNeeded(saved, forceOverwrite: false)
    let bgPingAction = RA2HTAccountViewMode.actionForExternalEvent(
        renderedMode: .signIn,
        latestPhase: .connectedUnauthenticated(serverId: "direct-cn-2", pingMs: 19)
    )
    check(
        prefilled.password == "EditedByUser99" &&
        bgPingAction == .updateChromeAndFooterOnly,
        "non-forced prefill and background gateway updates never overwrite or clear active sign-in input fields"
    )

    // End-to-end Remember ON vs Remember OFF round-trip on RA2HTPlatformFallbackLobbyService
    let simService = RA2HTPlatformFallbackLobbyService(
        clientId: "ipad-ui-chat-auth-sim",
        enableOfflineSimulation: true
    )
    var loggedInOnce = false
    simService.login(with: RA2HTCredentials(
        username: "maj_guest",
        password: "KeepMeSaved!88",
        verificationCode: nil,
        rememberInKeychain: true
    )) { res in
        if case .success = res { loggedInOnce = true }
    }
    check(
        waitUntil(timeout: 1.0, { loggedInOnce }) &&
        simService.readSavedCredentials()?.username == "maj_guest" &&
        simService.readSavedCredentials()?.password == "KeepMeSaved!88" &&
        simService.readSavedCredentials()?.rememberInKeychain == true,
        "login with rememberInKeychain=true persists credentials readable via readSavedCredentials()"
    )

    // 2. Join room as guest, verify Ready -> Unready -> Ready transitions (including wire ht-<uid> slot matching)
    simService.ingestRoomShardSnapshot(
        shardId: 1,
        dtime: 1001,
        rooms: [
            RA2HTRoomSummary(
                internalRoomId: 9301,
                displayRoomNumber: 9301,
                shardId: 1,
                roomName: "Arctic Duel",
                mapName: "Snow Valley",
                variant: .yurisRevenge,
                category: .pvp,
                currentPlayers: 1,
                maxPlayers: 4,
                isPasswordProtected: false,
                isStarted: false,
                isClassic1006Style: false
            )
        ]
    )

    var joinedSnap: RA2RoomStateSnapshot?
    simService.joinRoomByNumber(9301, password: nil) { res in
        if case .success(let s) = res { joinedSnap = s }
    }
    guard waitUntil(timeout: 1.0, { joinedSnap != nil }), let initialGuestSnap = joinedSnap else {
        check(false, "guest joined simulated HTPlatform room #9301")
        return
    }

    let guestUid: Int32 = 10240
    let initialControl = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: initialGuestSnap,
        localClientId: simService.clientId,
        authenticatedHTUid: guestUid,
        isHost: false,
        isSubmitting: false
    )
    let submittingToReadyControl = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: initialGuestSnap,
        localClientId: simService.clientId,
        authenticatedHTUid: guestUid,
        isHost: false,
        isSubmitting: true
    )
    check(
        initialControl.isLocalGuestInWaitingRoom &&
        !initialControl.isReady &&
        initialControl.nextTargetReady == true &&
        initialControl.navBarTitle == "Set Ready" &&
        initialControl.navBarUsesDoneStyle == true &&
        initialControl.slotStatusTitle == "Not Ready" &&
        initialControl.slotStatusTone == .notReady &&
        initialGuestSnap.slots[1].statusDisplayText == "Not Ready" &&
        initialControl.isEnabled &&
        submittingToReadyControl.navBarTitle == "Updating..." &&
        submittingToReadyControl.navBarUsesDoneStyle == false &&
        submittingToReadyControl.slotStatusTitle == "Updating..." &&
        submittingToReadyControl.slotStatusTone == .updating &&
        !submittingToReadyControl.isEnabled,
        "initial unready guest displays true Not Ready status (.notReady) in PLAYERS (1-8) and Set Ready (.done) in top bar, transitioning to disabled Updating... while submitting"
    )

    var readySnap: RA2RoomStateSnapshot?
    simService.setReady(true) { res in
        if case .success(let s) = res { readySnap = s }
    }
    guard waitUntil(timeout: 1.0, { readySnap?.slots[1].ready == true }), var markedReadySnap = readySnap else {
        check(false, "guest setReady(true) succeeded")
        return
    }
    // Simulate incremental _302 wire update replacing slot clientId with "ht-<uid>"
    markedReadySnap.slots[1].clientId = "ht-\(guestUid)"
    markedReadySnap.slots[1].playerId = "\(guestUid)"
    let readyControl = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: markedReadySnap,
        localClientId: simService.clientId,
        authenticatedHTUid: guestUid,
        isHost: false,
        isSubmitting: false
    )
    let submittingControl = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: markedReadySnap,
        localClientId: simService.clientId,
        authenticatedHTUid: guestUid,
        isHost: false,
        isSubmitting: true
    )
    check(
        readyControl.isReady &&
        readyControl.nextTargetReady == false &&
        readyControl.navBarTitle == "Cancel Ready" &&
        readyControl.navBarUsesDoneStyle == false &&
        readyControl.slotStatusTitle == "Ready" &&
        readyControl.slotStatusTone == .ready &&
        markedReadySnap.slots[1].statusDisplayText == "Ready" &&
        readyControl.isEnabled &&
        submittingControl.navBarTitle == "Updating..." &&
        submittingControl.navBarUsesDoneStyle == false &&
        submittingControl.slotStatusTitle == "Updating..." &&
        submittingControl.slotStatusTone == .updating &&
        !submittingControl.isEnabled,
        "ready guest displays true Ready status (.ready) in PLAYERS (1-8) and Cancel Ready (.plain) in top bar across wire ht-<uid> slot updates"
    )

    var unreadySnap: RA2RoomStateSnapshot?
    simService.setReady(false) { res in
        if case .success(let s) = res { unreadySnap = s }
    }
    guard waitUntil(timeout: 1.0, { unreadySnap?.slots[1].ready == false }), let revertedSnap = unreadySnap else {
        check(false, "guest setReady(false) Cancel Ready toggle succeeded")
        return
    }
    let afterUnreadyControl = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: revertedSnap,
        localClientId: simService.clientId,
        authenticatedHTUid: guestUid,
        isHost: false,
        isSubmitting: false
    )
    var inGameSnap = revertedSnap
    inGameSnap.status = .inGame
    let inGameGuestControl = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: inGameSnap,
        localClientId: simService.clientId,
        authenticatedHTUid: guestUid,
        isHost: false,
        isSubmitting: false
    )
    let hostControl = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: revertedSnap,
        localClientId: simService.clientId,
        authenticatedHTUid: guestUid,
        isHost: true,
        isSubmitting: false
    )
    let directBridgeUnreadySnap = RA2RoomStateSnapshot.makeDirectBridgeSnapshot(
        clientId: "direct-guest",
        nickname: "DirectPad",
        host: "127.0.0.1",
        port: 8080,
        useHTTPS: false,
        requiresToken: false,
        ready: false
    )
    let directBridgeReadySnap = RA2RoomStateSnapshot.makeDirectBridgeSnapshot(
        clientId: "direct-guest",
        nickname: "DirectPad",
        host: "127.0.0.1",
        port: 8080,
        useHTTPS: false,
        requiresToken: false,
        ready: true
    )
    let directUnreadyControl = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: directBridgeUnreadySnap,
        localClientId: "direct-guest",
        authenticatedHTUid: nil,
        isHost: false,
        isSubmitting: false
    )
    let directReadyControl = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: directBridgeReadySnap,
        localClientId: "direct-guest",
        authenticatedHTUid: nil,
        isHost: false,
        isSubmitting: false
    )
    check(
        !afterUnreadyControl.isReady &&
        afterUnreadyControl.nextTargetReady == true &&
        afterUnreadyControl.navBarTitle == "Set Ready" &&
        afterUnreadyControl.navBarUsesDoneStyle == true &&
        afterUnreadyControl.slotStatusTitle == "Not Ready" &&
        afterUnreadyControl.slotStatusTone == .notReady &&
        afterUnreadyControl.isEnabled &&
        !inGameGuestControl.isLocalGuestInWaitingRoom &&
        inGameGuestControl.slotStatusTitle == nil &&
        inGameGuestControl.slotStatusTone == nil &&
        !inGameGuestControl.isEnabled &&
        !hostControl.isLocalGuestInWaitingRoom &&
        hostControl.slotStatusTitle == nil &&
        !hostControl.isEnabled &&
        directUnreadyControl.navBarTitle == "Set Ready" &&
        directUnreadyControl.slotStatusTitle == "Not Ready" &&
        directUnreadyControl.slotStatusTone == .notReady &&
        directReadyControl.navBarTitle == "Cancel Ready" &&
        directReadyControl.slotStatusTitle == "Ready" &&
        directReadyControl.slotStatusTone == .ready,
        "tapping Cancel Ready reverts guest slot to Not Ready / Set Ready, locks non-waiting/host controls, and aligns Direct Bridge mode"
    )

    // 3. UTF-8 Room Announcement & Room Chat presentation + send/receive lifecycle
    let utf8Notice = "  \u{6B22}\u{8FCE}\u{6765}\u{5230}\u{51B0}\u{5929}\u{96EA}\u{5730} 4v4\r\nNo SW / Fair Play  "
    simService.simulateRoomAnnouncement(utf8Notice)
    pumpMainRunLoop(for: 0.02)
    let emptyNoticeDisplay = RA2RoomChatPresentation.displayAnnouncementText("   \r\n ")
    let liveNoticeDisplay = RA2RoomChatPresentation.displayAnnouncementText(simService.currentRoomSnapshot?.roomAnnouncement)
    let compactNoticeLine = RA2RoomChatPresentation.compactAnnouncementSingleLine(simService.currentRoomSnapshot?.roomAnnouncement)
    check(
        emptyNoticeDisplay.isPlaceholder &&
        emptyNoticeDisplay.text == "No room announcement." &&
        !liveNoticeDisplay.isPlaceholder &&
        liveNoticeDisplay.text == "\u{6B22}\u{8FCE}\u{6765}\u{5230}\u{51B0}\u{5929}\u{96EA}\u{5730} 4v4\nNo SW / Fair Play" &&
        compactNoticeLine == "\u{6B22}\u{8FCE}\u{6765}\u{5230}\u{51B0}\u{5929}\u{96EA}\u{5730} 4v4 / No SW / Fair Play",
        "RA2RoomChatPresentation preserves UTF-8 multiline announcements and formats compact single-line summaries"
    )

    var emptySendRejected = false
    simService.sendRoomChatMessage("   \n\t  ") { res in
        if case .failure(.invalidConfiguration) = res { emptySendRejected = true }
    }
    let utf8ChatText = "GLHF! \u{51C6}\u{5907}\u{5F00}\u{5C40} 1v1"
    var chatSendOK = false
    simService.sendRoomChatMessage("  \(utf8ChatText)\r\n") { res in
        if case .success = res { chatSendOK = true }
    }
    let fixedDate = Date(timeIntervalSince1970: 1_798_866_000)
    simService.receiveSimulatedRoomChatMessage(
        senderName: "System",
        text: "Host changed map to Snow Valley",
        isSystem: true,
        sentAt: fixedDate
    )
    pumpMainRunLoop(for: 0.03)

    let roomMsgs = simService.currentRoomSnapshot?.roomChatMessages ?? []
    let utc = TimeZone(secondsFromGMT: 0)!
    let playerHeader = roomMsgs.first.map { RA2RoomChatPresentation.formatChatMessageHeader($0, timeZone: utc) } ?? ""
    let sysHeader = roomMsgs.last.map { RA2RoomChatPresentation.formatChatMessageHeader($0, timeZone: utc) } ?? ""
    check(
        emptySendRejected &&
        chatSendOK &&
        roomMsgs.count == 2 &&
        roomMsgs[0].senderName == "maj_guest" &&
        roomMsgs[0].text == utf8ChatText &&
        !roomMsgs[0].isSystem &&
        roomMsgs[1].isSystem &&
        playerHeader.hasPrefix("maj_guest · ") &&
        sysHeader.hasPrefix("System · ") &&
        RA2RoomChatPresentation.roomChatSectionHeader(messageCount: roomMsgs.count) == "ROOM CHAT (2)" &&
        RA2RoomChatPresentation.compactChatSegmentTitle(totalCount: 2, unreadCount: 0) == "Room Chat (2)" &&
        RA2RoomChatPresentation.compactChatSegmentTitle(totalCount: 2, unreadCount: 1) == "Room Chat (1 New)",
        "Room Chat validates empty input, preserves UTF-8 messages, formats player/system headers, and updates compact tab badges"
    )

    // Verify logout keeps remembered credentials for prefill, while login with rememberInKeychain=false clears them
    var loggedOut = false
    simService.leaveOrCloseRoom {
        simService.logout {
            loggedOut = true
        }
    }
    check(
        waitUntil(timeout: 1.0, { loggedOut }) &&
        simService.readSavedCredentials()?.password == "KeepMeSaved!88",
        "logout preserves remembered credentials so reopening Sign In auto-prefills username and password"
    )

    var loggedInNoRemember = false
    simService.login(with: RA2HTCredentials(
        username: "maj_guest",
        password: "OneTimePassword",
        verificationCode: nil,
        rememberInKeychain: false
    )) { res in
        if case .success = res { loggedInNoRemember = true }
    }
    check(
        waitUntil(timeout: 1.0, { loggedInNoRemember }) &&
        simService.readSavedCredentials() == nil &&
        RA2HTAccountFormDrafts.initialDrafts(
            savedCredentials: simService.readSavedCredentials(),
            fallbackUsername: "maj_guest",
            fallbackRememberInKeychain: false
        ).password.isEmpty,
        "signing in with rememberInKeychain=false purges saved credentials so password is not auto-filled afterward"
    )

    // 4. Structural UIKit wiring audit on RA2RoomViewController.swift & RA2HTPlatformViewControllers.swift
    if let ipadDirPath = ProcessInfo.processInfo.environment["RA2_IPAD_DIR_PATH"] {
        let baseURL = URL(fileURLWithPath: ipadDirPath, isDirectory: true)
        let roomVCSource = (try? String(contentsOf: baseURL.appendingPathComponent("app/Sources/Lobby/RA2RoomViewController.swift"), encoding: .utf8)) ?? ""
        let htVCSource = (try? String(contentsOf: baseURL.appendingPathComponent("app/Sources/Lobby/RA2HTPlatformViewControllers.swift"), encoding: .utf8)) ?? ""

        let roomChatAndNoticeWired =
            roomVCSource.contains("\"ROOM ANNOUNCEMENT\"") &&
            roomVCSource.contains("RA2RoomChatPresentation.roomChatSectionHeader") &&
            roomVCSource.contains("chatComposeContainer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)") &&
            roomVCSource.contains("adapter.sendRoomChatMessage(") &&
            roomVCSource.contains("func textFieldShouldReturn(_ textField: UITextField) -> Bool") &&
            roomVCSource.contains("\"Players (1-8)\", \"Settings & Rules\", \"Room Chat\"")
        let unreadyDualEntryWired =
            roomVCSource.contains("private func toggleGuestReadyState()") &&
            roomVCSource.contains("style: guestControl.navBarUsesDoneStyle ? .done : .plain") &&
            roomVCSource.contains("ownGuestStatusTitle: slotStatusTitle") &&
            roomVCSource.contains("ownGuestStatusTone: slotStatusTone") &&
            roomVCSource.contains("case .notReady:\n                resolvedColor = .systemOrange") &&
            roomVCSource.contains("case .ready:\n                resolvedColor = .systemGreen") &&
            roomVCSource.contains("case .updating:\n                resolvedColor = .secondaryLabel") &&
            roomVCSource.contains("onToggleReady:") &&
            roomVCSource.contains("isLocalGuestSlot(at: indexPath.row)")
        let signInPrefillWired =
            htVCSource.contains("service.readSavedCredentials()") &&
            htVCSource.contains("RA2HTAccountFormDrafts.initialDrafts(savedCredentials:") &&
            htVCSource.contains("hydrateSignInDraftsFromSavedCredentials(")

        check(
            roomChatAndNoticeWired && unreadyDualEntryWired && signInPrefillWired,
            "RA2RoomViewController wires Room Announcement, keyboardLayoutGuide Room Chat, dual-entry Unready toggle, and RA2HTAccountViewController wires readSavedCredentials() auto-prefill"
        )
    } else {
        check(false, "RA2_IPAD_DIR_PATH available for Room Chat / Unready / Sign-In prefill UI audit")
    }
}

private func testFriendInvitePasswordlessJoinRoomVersionFooterAndReadyRollback() {
    // 1. Clean friend invite presentation for private hidden rooms vs directory-matched rooms (zero password or placeholder leakage)
    let privateEmptyInvite = RA2HTRoomInvite(
        id: "inv-priv-1",
        senderUid: 601,
        senderNickname: "HostAlpha",
        internalRoomId: 99101,
        displayRoomNumber: 710800,
        mapName: "",
        modeSummary: "",
        receivedAt: Date()
    )
    let privatePlaceholderInvite = RA2HTRoomInvite(
        id: "inv-priv-2",
        senderUid: 601,
        senderNickname: "HostAlpha",
        internalRoomId: 99101,
        displayRoomNumber: 710800,
        mapName: "Multiplayer Map",
        modeSummary: "Yuri's Revenge",
        receivedAt: Date()
    )
    let privateHexKeyInvite = RA2HTRoomInvite(
        id: "inv-priv-3",
        senderUid: 601,
        senderNickname: "HostAlpha",
        internalRoomId: 99101,
        displayRoomNumber: 0,
        mapName: "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde",
        modeSummary: "Private Room",
        receivedAt: Date()
    )

    let dispEmpty = RA2HTPlatformPresentation.roomInviteDisplay(for: privateEmptyInvite, directoryRooms: [])
    let dispPlaceholder = RA2HTPlatformPresentation.roomInviteDisplay(for: privatePlaceholderInvite, directoryRooms: [])
    let dispHex = RA2HTPlatformPresentation.roomInviteDisplay(for: privateHexKeyInvite, directoryRooms: [])

    check(
        dispEmpty.roomNumber == 710800 &&
        dispEmpty.hallRowTitle == "Invite from HostAlpha · Room #710800" &&
        dispEmpty.friendsSheetRowTitle == "Room #710800 · From HostAlpha" &&
        dispEmpty.detailLine == nil &&
        dispEmpty.alertTitle == "Room Invitation (#710800)" &&
        dispEmpty.alertMessage == "HostAlpha invited you to join Room #710800." &&
        dispEmpty.hallAcceptActionTitle == "Join Room #710800" &&
        dispEmpty.friendsAcceptActionTitle == "Accept & Join" &&
        dispPlaceholder.detailLine == nil &&
        dispPlaceholder.alertMessage == "HostAlpha invited you to join Room #710800." &&
        !dispPlaceholder.alertMessage.contains("Multiplayer Map") &&
        !dispPlaceholder.alertMessage.contains("Yuri's Revenge") &&
        dispHex.roomNumber == 99101 &&
        dispHex.detailLine == nil &&
        !dispHex.alertMessage.contains("e9536a6e") &&
        !dispHex.alertMessage.contains("Private Room"),
        "RA2HTPlatformPresentation.roomInviteDisplay omits map/mode placeholders and raw 40-hex keys when a private room is absent from the public list"
    )

    let publicLockedDirectoryRoom = RA2HTRoomSummary(
        internalRoomId: 99102,
        displayRoomNumber: 6042,
        shardId: 1,
        roomName: "HostAlpha Ice Battle",
        mapName: "Arctic Snow [8]",
        variant: .classicRA2,
        category: .pvp,
        currentPlayers: 1,
        maxPlayers: 8,
        isPasswordProtected: true,
        isStarted: false,
        isClassic1006Style: true
    )
    let rawInviteBeforeBackfill = RA2HTRoomInvite(
        id: "inv-pub-1",
        senderUid: 601,
        senderNickname: "HostAlpha",
        internalRoomId: 99102,
        displayRoomNumber: 99102,
        mapName: "Multiplayer Map",
        modeSummary: "",
        receivedAt: Date()
    )
    let dispBackfilled = RA2HTPlatformPresentation.roomInviteDisplay(
        for: rawInviteBeforeBackfill,
        directoryRooms: [publicLockedDirectoryRoom]
    )
    check(
        dispBackfilled.roomNumber == 6042 &&
        dispBackfilled.hallRowTitle == "Invite from HostAlpha · Room #6042" &&
        dispBackfilled.detailLine == "Map: Arctic Snow [8] · Classic RA2 · PvP" &&
        dispBackfilled.alertMessage == "HostAlpha invited you to join Room #6042.\nMap: Arctic Snow [8] · Classic RA2 · PvP" &&
        !dispBackfilled.alertMessage.contains("SimRoomKeyA"),
        "RA2HTPlatformPresentation.roomInviteDisplay backfills displayRoomNumber, real mapName, and variant/category from public directory without exposing password"
    )

    // 2. One-tap passwordless invite acceptance (private hidden + public locked) and .unauthorized stale-password fallback
    let service = RA2HTPlatformFallbackLobbyService(
        clientId: "ipad-invite-ver-test",
        enableOfflineSimulation: true
    )
    var loggedInProfile: RA2HTUserProfile?
    service.login(with: RA2HTCredentials(
        username: "GuestBravo",
        password: "SimTestPassword!1",
        verificationCode: nil,
        rememberInKeychain: false
    )) { res in
        if case .success(let prof) = res { loggedInProfile = prof }
    }
    guard waitUntil(timeout: 1.0, { loggedInProfile != nil }), let profile = loggedInProfile else {
        check(false, "authenticated GuestBravo on simulation service")
        return
    }

    // (a) Private hidden room with password "SimRoomKeyA" (not in roomDirectorySnapshot.rooms)
    let privateHiddenSummary = RA2HTRoomSummary(
        internalRoomId: 99101,
        displayRoomNumber: 710800,
        shardId: 1,
        roomName: "Hidden Ice Room",
        mapName: "Arctic Snow [8]",
        variant: .classicRA2,
        category: .pvp,
        currentPlayers: 1,
        maxPlayers: 8,
        isPasswordProtected: true,
        isStarted: false,
        isClassic1006Style: true
    )
    service.seedPrivateRoomForSimulation(privateHiddenSummary, password: "SimRoomKeyA")
    service.receiveSimulatedRoomInvite(privateEmptyInvite, passwordHint: "SimRoomKeyA")
    pumpMainRunLoop(for: 0.02)

    var joinedPrivateSnap: RA2RoomStateSnapshot?
    service.acceptRoomInvite(privateEmptyInvite, password: nil) { res in
        if case .success(let s) = res { joinedPrivateSnap = s }
    }
    check(
        waitUntil(timeout: 1.0, { joinedPrivateSnap != nil }) &&
        service.roomDirectorySnapshot.rooms.isEmpty &&
        joinedPrivateSnap?.roomId == "710800" &&
        joinedPrivateSnap?.requiresToken == true &&
        joinedPrivateSnap?.settings.rules.ra2Mode == true &&
        service.pendingInvites.isEmpty,
        "acceptRoomInvite(invite, password: nil) joins passworded private hidden room #710800 in one tap without password prompt"
    )

    service.leaveOrCloseRoom(completion: nil)

    // (b) Public passworded room with password "SimRoomKeyA" + stale password fallback ("SimRoomKeyA" -> host changed to "SimRoomKeyB")
    service.ingestRoomShardSnapshot(
        shardId: 1,
        dtime: 2001,
        rooms: [publicLockedDirectoryRoom],
        passwordsByInternalId: [99102: "SimRoomKeyA"]
    )
    service.receiveSimulatedRoomInvite(rawInviteBeforeBackfill, passwordHint: "SimRoomKeyA")
    var joinedPublicLockedSnap: RA2RoomStateSnapshot?
    service.acceptRoomInvite(rawInviteBeforeBackfill, password: nil) { res in
        if case .success(let s) = res { joinedPublicLockedSnap = s }
    }
    check(
        waitUntil(timeout: 1.0, { joinedPublicLockedSnap != nil }) &&
        joinedPublicLockedSnap?.roomId == "6042" &&
        joinedPublicLockedSnap?.requiresToken == true,
        "acceptRoomInvite(invite, password: nil) joins passworded public room #6042 in one tap using invite credential"
    )

    service.leaveOrCloseRoom(completion: nil)

    // Host rotates password of #6042 to "SimRoomKeyB" while invite still carries old "SimRoomKeyA"
    service.ingestRoomShardSnapshot(
        shardId: 1,
        dtime: 2002,
        rooms: [publicLockedDirectoryRoom],
        passwordsByInternalId: [99102: "SimRoomKeyB"]
    )
    let staleInvite = RA2HTRoomInvite(
        id: "inv-pub-stale",
        senderUid: 601,
        senderNickname: "HostAlpha",
        internalRoomId: 99102,
        displayRoomNumber: 6042,
        mapName: "Arctic Snow [8]",
        modeSummary: "Classic RA2 · PvP",
        receivedAt: Date()
    )
    service.receiveSimulatedRoomInvite(staleInvite, passwordHint: "SimRoomKeyA")

    var staleErr: RA2LobbyError?
    service.acceptRoomInvite(staleInvite, password: nil) { res in
        if case .failure(let e) = res { staleErr = e }
    }
    guard waitUntil(timeout: 1.0, { staleErr != nil }), let firstInviteErr = staleErr else {
        check(false, "stale invite password failed with error")
        return
    }

    let shouldPromptOnStale = RA2HTPlatformPresentation.shouldFallbackToPasswordPromptOnInviteFailure(
        error: firstInviteErr,
        explicitPassword: nil,
        connectionPhase: service.connectionPhase
    )
    let noPromptWhenAlreadyEntered = !RA2HTPlatformPresentation.shouldFallbackToPasswordPromptOnInviteFailure(
        error: .unauthorized,
        explicitPassword: "SimRoomKeyWrong",
        connectionPhase: service.connectionPhase
    )
    let noPromptWhenDisconnected = !RA2HTPlatformPresentation.shouldFallbackToPasswordPromptOnInviteFailure(
        error: .unauthorized,
        explicitPassword: nil,
        connectionPhase: .disconnected(reason: nil)
    )
    let noPromptOnRoomFull = !RA2HTPlatformPresentation.shouldFallbackToPasswordPromptOnInviteFailure(
        error: .roomFull,
        explicitPassword: nil,
        connectionPhase: service.connectionPhase
    )
    let wrongExplicitMsg = RA2HTPlatformPresentation.inviteJoinFailureMessage(
        for: .unauthorized,
        roomNumber: 6042,
        connectionPhase: .authenticated(profile)
    )

    var fallbackJoinedSnap: RA2RoomStateSnapshot?
    service.acceptRoomInvite(staleInvite, password: "SimRoomKeyB") { res in
        if case .success(let s) = res { fallbackJoinedSnap = s }
    }
    check(
        firstInviteErr == .unauthorized &&
        shouldPromptOnStale &&
        noPromptWhenAlreadyEntered &&
        noPromptWhenDisconnected &&
        noPromptOnRoomFull &&
        wrongExplicitMsg == "Incorrect password for Room #6042." &&
        waitUntil(timeout: 1.0, { fallbackJoinedSnap?.roomId == "6042" }),
        "stale invite password returns .unauthorized, triggers password prompt fallback exclusively on initial authenticated .unauthorized, and succeeds on retry"
    )

    // 3. Guest Set Ready / Cancel Ready failure rollback verification (zero stale Updating... or Unready text)
    guard let guestBaseSnap = service.currentRoomSnapshot else {
        check(false, "inside room #6042 for guest ready rollback check")
        return
    }
    var roomErrorCallbacks: [String] = []
    service.onRoomError = { msg in
        roomErrorCallbacks.append(msg)
    }

    service.simulatedNextSetReadyError = .assetsUnavailable("Map extraction failed.")
    var readyFailErr: RA2LobbyError?
    service.setReady(true) { res in
        if case .failure(let e) = res { readyFailErr = e }
    }
    guard waitUntil(timeout: 1.0, { readyFailErr != nil }),
          let snapAfterReadyFail = service.currentRoomSnapshot
    else {
        check(false, "simulated setReady(true) failure returned")
        return
    }
    let rolledBackUnready = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: snapAfterReadyFail,
        localClientId: service.clientId,
        authenticatedHTUid: profile.uid,
        isHost: false,
        isSubmitting: false
    )

    var readyOKSnap: RA2RoomStateSnapshot?
    service.setReady(true) { res in
        if case .success(let s) = res { readyOKSnap = s }
    }
    guard waitUntil(timeout: 1.0, { readyOKSnap?.slots[1].ready == true }) else {
        check(false, "setReady(true) succeeded after rollback")
        return
    }

    service.simulatedNextSetReadyError = .networkError("Timed out waiting for Cancel Ready confirmation.")
    var unreadyFailErr: RA2LobbyError?
    service.setReady(false) { res in
        if case .failure(let e) = res { unreadyFailErr = e }
    }
    guard waitUntil(timeout: 1.0, { unreadyFailErr != nil }),
          let snapAfterCancelFail = service.currentRoomSnapshot
    else {
        check(false, "simulated setReady(false) failure returned")
        return
    }
    let rolledBackReady = RA2RoomChatPresentation.resolveGuestReadyControlState(
        snapshot: snapAfterCancelFail,
        localClientId: service.clientId,
        authenticatedHTUid: profile.uid,
        isHost: false,
        isSubmitting: false
    )

    check(
        guestBaseSnap.slots[1].ready == false &&
        !rolledBackUnready.isReady &&
        rolledBackUnready.navBarTitle == "Set Ready" &&
        rolledBackUnready.navBarUsesDoneStyle &&
        rolledBackUnready.slotStatusTitle == "Not Ready" &&
        rolledBackUnready.slotStatusTone == .notReady &&
        rolledBackUnready.isEnabled &&
        rolledBackReady.isReady &&
        rolledBackReady.navBarTitle == "Cancel Ready" &&
        !rolledBackReady.navBarUsesDoneStyle &&
        rolledBackReady.slotStatusTitle == "Ready" &&
        rolledBackReady.slotStatusTone == .ready &&
        rolledBackReady.isEnabled &&
        roomErrorCallbacks.count == 2,
        "failed Set Ready and Cancel Ready calls cleanly roll back from Updating... to Not Ready / Set Ready and Ready / Cancel Ready"
    )

    // 4. Room NETWORK & STATUS footer explicit version display (RA2LobbyAppVersion.displayString)
    let monotonicVersionDict: [String: Any] = [
        "CFBundleShortVersionString": "0.3.84",
        "CFBundleVersion": "841"
    ]
    let verDisplay = RA2LobbyAppVersion.displayString(from: monotonicVersionDict)
    let htFooter = RA2LobbyAppVersion.networkAndStatusFooterText(
        guidanceText: "Share Room #710800 or tap Invite in the top bar to invite online HTPlatform friends.",
        versionDisplayString: verDisplay
    )
    check(
        verDisplay == "RA2 iPad v0.3.84 (841)" &&
        htFooter == "Share Room #710800 or tap Invite in the top bar to invite online HTPlatform friends.\nRA2 iPad v0.3.84 (841)" &&
        !containsCJKOrFullwidth(htFooter),
        "RA2LobbyAppVersion.displayString formats monotonic build version (e.g. 841) and appends cleanly to Room NETWORK & STATUS footer"
    )

    // 5. Source-level structural audit across RA2HTPlatformViewControllers.swift, RA2LANHallViewController.swift, and RA2RoomViewController.swift
    if let ipadDirPath = ProcessInfo.processInfo.environment["RA2_IPAD_DIR_PATH"] {
        let baseURL = URL(fileURLWithPath: ipadDirPath, isDirectory: true)
        let htVCSource = (try? String(contentsOf: baseURL.appendingPathComponent("app/Sources/Lobby/RA2HTPlatformViewControllers.swift"), encoding: .utf8)) ?? ""
        let hallVCSource = (try? String(contentsOf: baseURL.appendingPathComponent("app/Sources/Lobby/RA2LANHallViewController.swift"), encoding: .utf8)) ?? ""
        let roomVCSource = (try? String(contentsOf: baseURL.appendingPathComponent("app/Sources/Lobby/RA2RoomViewController.swift"), encoding: .utf8)) ?? ""
        let vmSource = (try? String(contentsOf: baseURL.appendingPathComponent("app/Sources/Lobby/RA2HTPlatformViewModel.swift"), encoding: .utf8)) ?? ""

        let joinWithPwdRemoved =
            !htVCSource.contains("Join with Password") &&
            !hallVCSource.contains("Join with Password") &&
            htVCSource.contains("confirmAndAcceptInvite(invite, password: nil)") &&
            hallVCSource.contains("performAcceptHTInvite(invite, password: nil)") &&
            htVCSource.contains("shouldFallbackToPasswordPromptOnInviteFailure(") &&
            hallVCSource.contains("shouldFallbackToPasswordPromptOnInviteFailure(") &&
            htVCSource.contains("RA2HTPlatformPresentation.roomInviteDisplay(") &&
            hallVCSource.contains("RA2HTPlatformPresentation.roomInviteDisplay(")

        let roomVersionAndRollbackWired =
            roomVCSource.contains("RA2LobbyAppVersion.networkAndStatusFooterText(") &&
            roomVCSource.contains("versionDisplayString: RA2LobbyAppVersion.displayString") &&
            roomVCSource.contains("configureRoomVersionTitleChrome()") &&
            roomVCSource.contains("primaryActionGeneration") &&
            roomVCSource.contains("pendingGuestTargetReady") &&
            roomVCSource.contains("lastReadyFailureAlert") &&
            !roomVCSource.contains("\"Unready\"") &&
            !vmSource.contains("\"Unready\"")

        check(
            joinWithPwdRemoved && roomVersionAndRollbackWired,
            "UI controllers remove 'Join with Password...', wire one-tap passwordless invite join + .unauthorized fallback, display RA2LobbyAppVersion.displayString in Room footer, and remove legacy 'Unready' labels"
        )
    } else {
        check(false, "RA2_IPAD_DIR_PATH available for invite/version/rollback UI structural audit")
    }
}

func runAllIPadLobbyTests() -> Int32 {
    testSourceTreeEnglishOnlyAndNativeGroupedTableRules()
    testAppVersionInfoAndPlistBaseline()
    testUniversalDeviceFamilyAndIPhone13ViewportLayout()
    testMultiAdapterRegistryAndJoinParser()
    testSpawnIniBuilderParity()
    testUDPTunnelRelayForwardingAndQueue()
    testEndToEndLobbyRoomLifecycle()
    testTokenAuthAndEightHumanCapacity()
    testMixArchiveExtractionAndSpawnerXDPAssembly()
    testDirectLegacyBridgeFallbackHTTPAndHTTPS()
    testMapPreviewDecodingAndEndpointFallback()
    testHTPlatformUIBoundaryAndAntiJitterContracts()
    testHTPlatformSignInFormStabilityAndResponsiveSheetRules()
    testClosedSlotsDynamicHostAuthorityAndPrivateRoomContracts()
    testRoomAnnouncementChatUnreadyAndSavedCredentialPrefill()
    testFriendInvitePasswordlessJoinRoomVersionFooterAndReadyRollback()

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
