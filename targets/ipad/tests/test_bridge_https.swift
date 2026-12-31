#!/usr/bin/env swift
import Foundation

#if !RA2_BRIDGE_TEST_COMPILED
// Self-bootstrapping entry so `swift targets/ipad/tests/test_bridge_https.swift`
// compiles the real production pure-Foundation modules (`RA2BridgeCore.swift` +
// `RA2BridgeSession.swift`) together with this test suite and executes the binary.
func bootstrapAndRunBridgeTests() -> Never {
    let testFileURL = URL(fileURLWithPath: #filePath).standardizedFileURL
    let ipadDirURL = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    let coreFileURL = ipadDirURL.appendingPathComponent("app/Sources/Bridge/RA2BridgeCore.swift")
    let sessionFileURL = ipadDirURL.appendingPathComponent("app/Sources/Bridge/RA2BridgeSession.swift")

    let fm = FileManager.default
    for src in [coreFileURL, sessionFileURL, testFileURL] {
        guard fm.fileExists(atPath: src.path) else {
            FileHandle.standardError.write(Data("missing source file: \(src.path)\n".utf8))
            exit(2)
        }
    }

    let tempDir = fm.temporaryDirectory.appendingPathComponent(
        "ra2-ipad-https-test-\(UUID().uuidString)",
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
    let binURL = tempDir.appendingPathComponent("test_bridge_https_bin")
    do {
        try "import Foundation\nexit(runAllBridgeHTTPSTests())\n".write(
            to: mainSwiftURL,
            atomically: true,
            encoding: .utf8
        )
    } catch {
        FileHandle.standardError.write(Data("failed to write main.swift: \(error)\n".utf8))
        exit(2)
    }

    let compileProc = Process()
    if fm.isExecutableFile(atPath: "/usr/bin/xcrun") {
        compileProc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compileProc.arguments = [
            "swiftc",
            "-DRA2_BRIDGE_TEST_COMPILED",
            coreFileURL.path,
            sessionFileURL.path,
            testFileURL.path,
            mainSwiftURL.path,
            "-o", binURL.path
        ]
    } else {
        compileProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        compileProc.arguments = [
            "swiftc",
            "-DRA2_BRIDGE_TEST_COMPILED",
            coreFileURL.path,
            sessionFileURL.path,
            testFileURL.path,
            mainSwiftURL.path,
            "-o", binURL.path
        ]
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
        FileHandle.standardError.write(Data("failed to execute test binary: \(error)\n".utf8))
        exit(2)
    }
    try? fm.removeItem(at: tempDir)
    exit(runProc.terminationStatus)
}

bootstrapAndRunBridgeTests()

#else

final class MockBridgeURLProtocol: URLProtocol {
    struct RecordedRequest {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data

        func header(_ name: String) -> String? {
            let target = name.lowercased()
            for (k, v) in headers where k.lowercased() == target {
                return v
            }
            return nil
        }
    }

    struct MockResponse {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
        let error: Error?

        static func http(
            _ statusCode: Int,
            headers: [String: String] = ["Content-Type": "application/json"],
            body: Data = Data()
        ) -> MockResponse {
            return MockResponse(statusCode: statusCode, headers: headers, body: body, error: nil)
        }

        static func failure(_ error: Error) -> MockResponse {
            return MockResponse(statusCode: 0, headers: [:], body: Data(), error: error)
        }
    }

    private static let lock = NSLock()
    private static var _requests: [RecordedRequest] = []
    private static var _inFlightCount = 0
    private static var _stopLoadingCount = 0
    private static var _handler: ((RecordedRequest) -> MockResponse?)?

    static func reset(handler: @escaping (RecordedRequest) -> MockResponse?) {
        lock.lock()
        _requests.removeAll()
        _inFlightCount = 0
        _stopLoadingCount = 0
        _handler = handler
        lock.unlock()
    }

    static var requests: [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    static var inFlightCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _inFlightCount
    }

    static var stopLoadingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopLoadingCount
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        let url = request.url ?? URL(string: "https://invalid.local")!
        let rec = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.readBody(from: request)
        )

        Self.lock.lock()
        Self._requests.append(rec)
        Self._inFlightCount += 1
        let handler = Self._handler
        Self.lock.unlock()

        guard let response = handler?(rec) else {
            // Leave request open in flight (used to verify stopPolling() cancellation).
            return
        }

        Self.lock.lock()
        if Self._inFlightCount > 0 {
            Self._inFlightCount -= 1
        }
        Self.lock.unlock()

        if let err = response.error {
            client?.urlProtocol(self, didFailWithError: err)
            return
        }

        let httpResp = HTTPURLResponse(
            url: url,
            statusCode: response.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: response.headers
        )!
        client?.urlProtocol(self, didReceive: httpResp, cacheStoragePolicy: .notAllowed)
        if !response.body.isEmpty {
            client?.urlProtocol(self, didLoad: response.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.lock.lock()
        Self._stopLoadingCount += 1
        if Self._inFlightCount > 0 {
            Self._inFlightCount -= 1
        }
        Self.lock.unlock()
    }

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }
        var out = Data()
        let chunkSize = 16 * 1024
        var buf = [UInt8](repeating: 0, count: chunkSize)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: chunkSize)
            if n > 0 {
                out.append(buf, count: n)
            } else {
                break
            }
        }
        return out
    }
}

private var failureMessages: [String] = []
private var passCount = 0

private func check(_ condition: Bool, _ label: String) {
    if condition {
        passCount += 1
        print("PASS: \(label)")
    } else {
        failureMessages.append(label)
        print("FAIL: \(label)")
    }
}

private func pumpMainRunLoop(for duration: TimeInterval) {
    let deadline = Date().addingTimeInterval(duration)
    while Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }
}

private func waitUntil(timeout: TimeInterval = 4.0, _ predicate: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !predicate() && Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    return predicate()
}

private var noopPlainTransport: RA2BridgeSession.PlainHTTPTransport {
    RA2BridgeSession.PlainHTTPTransport(
        pollLaunch: { _, _ in (-1, nil) },
        postDone: { _, _, _ in RA2BridgeResultCode.err }
    )
}

private func makeTempUserDir() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ra2-bridge-user-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeLaunchJSON(
    jobId: String = "20261231_145500_77",
    cmd: String? = Data("gamemd-spawn.exe -SPAWN".utf8).base64EncodedString(),
    files: [String: String]? = nil
) -> Data {
    let defaultFiles: [String: String] = [
        "spawn.ini": Data("[Settings]\r\nName=PadPlayer\r\n[Tunnel]\r\nIp=-1234567890\r\nPort=50000\r\n".utf8).base64EncodedString(),
        "mp.dat": Data([0x4D, 0x50, 0x01, 0x02]).base64EncodedString(),
        "spawner.xdp": Data([0x58, 0x44, 0x50, 0x99]).base64EncodedString()
    ]
    var obj: [String: Any] = [
        "job_id": jobId,
        "files": files ?? defaultFiles
    ]
    if let cmd = cmd {
        obj["cmd"] = cmd
    }
    return try! JSONSerialization.data(withJSONObject: obj, options: [])
}

private func testURLPasteAndProtocolPortSwitching() {
    let cf = RA2BridgeEndpointParser.parsePastedURL(
        "  https://receiving-ave-emacs-supplement.trycloudflare.com  "
    )
    check(
        cf.endpoint == .init(
            host: "receiving-ave-emacs-supplement.trycloudflare.com",
            port: 443,
            useHTTPS: true
        ) && cf.error == nil,
        "Cloudflare Tunnel root https:// URL auto-fills HTTPS + host + 443"
    )

    let rootSlash = RA2BridgeEndpointParser.parsePastedURL("https://example.com/")
    check(
        rootSlash.endpoint == .init(host: "example.com", port: 443, useHTTPS: true),
        "https://example.com/ trailing slash accepted with port 443"
    )

    let customHTTPS = RA2BridgeEndpointParser.parsePastedURL("https://example.com:8443")
    check(
        customHTTPS.endpoint == .init(host: "example.com", port: 8443, useHTTPS: true),
        "https://example.com:8443 extracts custom port 8443"
    )

    let customHTTP = RA2BridgeEndpointParser.parsePastedURL("http://192.168.1.10:16080")
    check(
        customHTTP.endpoint == .init(host: "192.168.1.10", port: 16080, useHTTPS: false),
        "http://192.168.1.10:16080 switches to HTTP + 16080"
    )

    let defaultHTTP = RA2BridgeEndpointParser.parsePastedURL("http://lobby.local/")
    check(
        defaultHTTP.endpoint == .init(host: "lobby.local", port: 80, useHTTPS: false),
        "http://lobby.local/ defaults port to 80"
    )

    let ipv6HTTPS = RA2BridgeEndpointParser.parsePastedURL("https://[::1]:8443/")
    check(
        ipv6HTTPS.endpoint == .init(host: "[::1]", port: 8443, useHTTPS: true),
        "https://[::1]:8443/ preserves bracketed IPv6 host"
    )

    let vncErr = RA2BridgeEndpointParser.parsePastedURL(
        "https://receiving-ave-emacs-supplement.trycloudflare.com/vnc.html?autoconnect=1&resize=scale"
    )
    check(
        vncErr.endpoint == nil && vncErr.error == RA2BridgeEndpointParser.rootURLPathError,
        "pasting /vnc.html?autoconnect=1 is rejected with exact root URL message"
    )

    let apiErr = RA2BridgeEndpointParser.parsePastedURL("https://example.com/api/launch")
    check(
        apiErr.endpoint == nil && apiErr.error == RA2BridgeEndpointParser.rootURLPathError,
        "pasting /api/launch is rejected with exact root URL message"
    )

    let queryErr = RA2BridgeEndpointParser.parsePastedURL("https://example.com/?token=abc")
    check(
        queryErr.endpoint == nil && queryErr.error == RA2BridgeEndpointParser.rootURLPathError,
        "pasting root URL with query parameters is rejected"
    )

    for defPort in ["", "18080", "16080", "6080", "80"] {
        check(
            RA2BridgeEndpointParser.portAfterSwitchingProtocol(currentPortText: defPort, toHTTPS: true) == "443",
            "switching HTTP port '\(defPort)' -> HTTPS auto-fills 443"
        )
    }
    check(
        RA2BridgeEndpointParser.portAfterSwitchingProtocol(currentPortText: "8443", toHTTPS: true) == "8443" &&
        RA2BridgeEndpointParser.portAfterSwitchingProtocol(currentPortText: "8443", toHTTPS: false) == "8443",
        "custom port 8443 is preserved across HTTP/HTTPS toggles"
    )
    check(
        RA2BridgeEndpointParser.portAfterSwitchingProtocol(currentPortText: "443", toHTTPS: false) == "18080",
        "switching 443 -> HTTP restores 18080"
    )

    let tailscalePlain = RA2BridgeEndpointParser.resolve(
        rawHost: "100.90.12.34",
        rawPort: "16080",
        selectedHTTPS: false
    )
    check(
        tailscalePlain.endpoint == .init(host: "100.90.12.34", port: 16080, useHTTPS: false),
        "plain Tailscale 100.x host + 16080 resolves cleanly for HTTP"
    )
}

private func testSpawnIniNegativeInt32Normalization() {
    check(
        RA2SpawnIniNormalizer.resolveNegativeInt32IPv4("-1234567890") == "182.105.253.46" &&
        RA2SpawnIniNormalizer.resolveNegativeInt32IPv4("-2147483648") == "128.0.0.0" &&
        RA2SpawnIniNormalizer.resolveNegativeInt32IPv4("-1") == "255.255.255.255" &&
        RA2SpawnIniNormalizer.resolveNegativeInt32IPv4("-2147483649") == nil &&
        RA2SpawnIniNormalizer.resolveNegativeInt32IPv4("794672643") == nil,
        "negative int32 IPv4 boundary conversions match run_aot_bridge.py"
    )

    // Include raw GBK bytes (0xBB 0xF0 0xCF 0xDF = "火线" in GBK, invalid UTF-8)
    var rawBytes = Data()
    rawBytes.append(Data("[Settings]\r\nName=".utf8))
    rawBytes.append(Data([0xBB, 0xF0, 0xCF, 0xDF]))
    rawBytes.append(Data("\r\nIp=-999\r\n[Tunnel]\r\nIp=-1234567890\r\nPort=50000\r\n".utf8))
    rawBytes.append(Data("[Other1]\r\nIp=-1062731510\r\nPort=-5817\r\n".utf8))
    rawBytes.append(Data("[Other2]\r\nIp=794672643\r\n[Other7]\r\nIp=-1\r\n[Other8]\r\nIp=-42\r\n".utf8))

    let (normData, rewritten) = RA2SpawnIniNormalizer.normalizeSpawnIniData(rawBytes)
    let normText = String(data: normData, encoding: .isoLatin1) ?? ""
    check(rewritten, "spawn.ini with negative int32 Tunnel/Other Ip reports rewritten=true")
    check(
        normText.contains("[Tunnel]\r\nIp=182.105.253.46\r\n") &&
        normText.contains("[Other1]\r\nIp=192.168.1.10\r\n") &&
        normText.contains("[Other7]\r\nIp=255.255.255.255\r\n"),
        "Tunnel, Other1, and Other7 negative int32 Ip entries rewritten to dotted IPv4"
    )
    check(
        normText.contains("Ip=-999\r\n") &&
        normText.contains("[Other2]\r\nIp=794672643\r\n") &&
        normText.contains("[Other8]\r\nIp=-42\r\n"),
        "Settings, positive uint32, and Other8 entries remain untouched"
    )
    check(
        normData.range(of: Data([0xBB, 0xF0, 0xCF, 0xDF])) != nil,
        "non-UTF8 GBK nickname bytes in spawn.ini are preserved losslessly"
    )

    let (secondData, secondRewritten) = RA2SpawnIniNormalizer.normalizeSpawnIniData(normData)
    check(!secondRewritten && secondData == normData, "spawn.ini normalization is idempotent")
}

private func testCommandLineWireContract() {
    check(
        RA2BridgeWireContract.decodeCommandLine("Z2FtZW1kLXNwYXduLmV4ZSAtU1BBV04=") == "gamemd-spawn.exe -SPAWN",
        "RFC 4648 Base64 cmd decodes to gamemd-spawn.exe -SPAWN"
    )
    check(
        RA2BridgeWireContract.decodeCommandLine("gamemd-spawn.exe -SPAWN") == "gamemd-spawn.exe -SPAWN",
        "legacy plain-text cmd falls back cleanly"
    )
    check(
        RA2BridgeWireContract.decodeCommandLine("") == "",
        "empty cmd decodes to empty string"
    )
    let nulB64 = Data([0x61, 0x00, 0x62]).base64EncodedString()
    check(
        RA2BridgeWireContract.decodeCommandLine(nulB64) == nil,
        "Base64 cmd containing NUL byte is rejected"
    )
    let longB64 = Data(repeating: 0x41, count: 256).base64EncodedString()
    let longPlain = String(repeating: "x", count: 256)
    check(
        RA2BridgeWireContract.decodeCommandLine(longB64) == nil &&
        RA2BridgeWireContract.decodeCommandLine(longPlain) == nil,
        "cmd exceeding 255 bytes (Base64 or plain) is rejected"
    )
}

private func testHTTPSPoll204To200AndStaleStatsCleanup() {
    let userDir = makeTempUserDir()
    defer { try? FileManager.default.removeItem(at: userDir) }

    let staleStatsURL = userDir.appendingPathComponent("stats.dmp")
    try! Data("STALE_STATS".utf8).write(to: staleStatsURL)

    var pollCall = 0
    var statsExistedAfter204 = false
    MockBridgeURLProtocol.reset { _ in
        pollCall += 1
        if pollCall == 1 {
            return .http(204)
        }
        statsExistedAfter204 = FileManager.default.fileExists(atPath: staleStatsURL.path)
        return .http(200, body: makeLaunchJSON())
    }

    let cfg = RA2BridgeSession.Config(
        host: "receiving-ave-emacs-supplement.trycloudflare.com",
        port: 443,
        token: "secret-bearer-token",
        userDir: userDir.path,
        useHTTPS: true
    )
    let session = RA2BridgeSession(
        config: cfg,
        plainTransport: noopPlainTransport,
        urlProtocolClasses: [MockBridgeURLProtocol.self],
        pollErrorRetryDelay: 0.05
    )

    var launchedJob: RA2BridgeSession.LaunchJob?
    var sawErrorState = false
    session.onStateChange = { state, _ in
        if state == .error { sawErrorState = true }
    }
    session.onLaunchJob = { job in
        launchedJob = job
    }

    // Pass timeoutSec=90 to verify clamping to 55
    session.startPolling(timeoutSec: 90)
    let ok = waitUntil { launchedJob != nil }
    check(ok && !sawErrorState, "HTTPS 204 -> 200 long-poll cycle delivers LaunchJob without error")
    check(
        launchedJob?.jobId == "20261231_145500_77" &&
        launchedJob?.commandLine == "gamemd-spawn.exe -SPAWN" &&
        launchedJob?.filesWritten == 3,
        "decoded LaunchJob matches job_id, Base64 cmd, and 3 written files"
    )

    let reqs = MockBridgeURLProtocol.requests
    check(
        reqs.count == 2 &&
        reqs[0].url.absoluteString == "https://receiving-ave-emacs-supplement.trycloudflare.com/api/launch?timeout=55" &&
        reqs[0].header("Authorization") == "Bearer secret-bearer-token",
        "HTTPS GET /api/launch omits :443, clamps timeout to 55, and sends Bearer header"
    )
    check(
        statsExistedAfter204 && !FileManager.default.fileExists(atPath: staleStatsURL.path),
        "204 preserves stats.dmp while 200 launch deletes stale stats.dmp"
    )

    let writtenSpawn = (try? String(contentsOf: userDir.appendingPathComponent("spawn.ini"), encoding: .isoLatin1)) ?? ""
    check(
        writtenSpawn.contains("Ip=182.105.253.46\r\n"),
        "HTTPS launch normalizes negative int32 [Tunnel] Ip before writing spawn.ini"
    )
}

private func testMissingOrEmptyFilesRejectedWithoutOverwriting() {
    let userDir = makeTempUserDir()
    defer { try? FileManager.default.removeItem(at: userDir) }

    let origSpawn = Data("ORIG_SPAWN".utf8)
    let origMp = Data("ORIG_MP".utf8)
    let origXdp = Data("ORIG_XDP".utf8)
    let origStats = Data("ORIG_STATS".utf8)
    try! origSpawn.write(to: userDir.appendingPathComponent("spawn.ini"))
    try! origMp.write(to: userDir.appendingPathComponent("mp.dat"))
    try! origXdp.write(to: userDir.appendingPathComponent("spawner.xdp"))
    try! origStats.write(to: userDir.appendingPathComponent("stats.dmp"))

    let badPayloads: [Data] = [
        // 1. Missing spawner.xdp
        makeLaunchJSON(jobId: "partial_1", files: [
            "spawn.ini": Data("NEW".utf8).base64EncodedString(),
            "mp.dat": Data("NEW".utf8).base64EncodedString()
        ]),
        // 2. Empty 0-byte mp.dat
        makeLaunchJSON(jobId: "empty_mp", files: [
            "spawn.ini": Data("NEW".utf8).base64EncodedString(),
            "mp.dat": "",
            "spawner.xdp": Data("NEW".utf8).base64EncodedString()
        ]),
        // 3. Invalid job_id path traversal
        makeLaunchJSON(jobId: "../escape")
    ]

    var idx = 0
    MockBridgeURLProtocol.reset { _ in
        let body = badPayloads[min(idx, badPayloads.count - 1)]
        idx += 1
        return .http(200, body: body)
    }

    let cfg = RA2BridgeSession.Config(
        host: "bridge.example.com",
        port: 8443,
        token: "",
        userDir: userDir.path,
        useHTTPS: true
    )
    let session = RA2BridgeSession(
        config: cfg,
        plainTransport: noopPlainTransport,
        urlProtocolClasses: [MockBridgeURLProtocol.self],
        pollErrorRetryDelay: 0.03
    )

    var launched = false
    var errorCount = 0
    session.onLaunchJob = { _ in launched = true }
    session.onStateChange = { st, _ in
        if st == .error { errorCount += 1 }
    }

    session.startPolling(timeoutSec: 5)
    let sawAllThree = waitUntil { errorCount >= 3 }
    session.stopPolling()
    pumpMainRunLoop(for: 0.05)

    check(sawAllThree && !launched, "missing file, 0-byte file, and bad job_id are all rejected")
    check(
        (try? Data(contentsOf: userDir.appendingPathComponent("spawn.ini"))) == origSpawn &&
        (try? Data(contentsOf: userDir.appendingPathComponent("mp.dat"))) == origMp &&
        (try? Data(contentsOf: userDir.appendingPathComponent("spawner.xdp"))) == origXdp &&
        (try? Data(contentsOf: userDir.appendingPathComponent("stats.dmp"))) == origStats,
        "rejected launch payloads leave pre-existing userDir files and stats.dmp intact"
    )
}

private func testHTTPSReportDoneRetryAndBearerHeaders() {
    let userDir = makeTempUserDir()
    defer { try? FileManager.default.removeItem(at: userDir) }

    let statsBytes = Data((0..<1660).map { UInt8(($0 * 31) & 0xFF) })
    try! statsBytes.write(to: userDir.appendingPathComponent("stats.dmp"))

    var attempt = 0
    MockBridgeURLProtocol.reset { _ in
        attempt += 1
        if attempt == 1 {
            return .http(502)
        }
        if attempt == 2 {
            return .failure(NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost))
        }
        return .http(200, body: Data("{\"ok\":true}".utf8))
    }

    let cfg = RA2BridgeSession.Config(
        host: "bridge.example.com",
        port: 8443,
        token: "done-token-xyz",
        userDir: userDir.path,
        useHTTPS: true
    )
    let session = RA2BridgeSession(
        config: cfg,
        plainTransport: noopPlainTransport,
        urlProtocolClasses: [MockBridgeURLProtocol.self],
        reportDoneRetryBackoff: [0.02, 0.03, 0.04]
    )

    var doneResult: Bool?
    var lastDetail = ""
    session.onStateChange = { _, detail in
        lastDetail = detail
    }
    session.reportDone(jobId: "job_done_1", exitCode: 0) { ok in
        doneResult = ok
    }

    let finished = waitUntil { doneResult != nil }
    let reqs = MockBridgeURLProtocol.requests
    check(finished && doneResult == true && reqs.count == 3, "POST /api/done retries on 502 + network error and succeeds on 3rd attempt")

    if let lastReq = reqs.last,
       let json = (try? JSONSerialization.jsonObject(with: lastReq.body, options: [])) as? [String: Any]
    {
        check(
            lastReq.method == "POST" &&
            lastReq.url.absoluteString == "https://bridge.example.com:8443/api/done/job_done_1" &&
            lastReq.header("Authorization") == "Bearer done-token-xyz" &&
            lastReq.header("Content-Type") == "application/json" &&
            (json["rc"] as? Int) == 0 &&
            (json["stats_dmp"] as? String) == statsBytes.base64EncodedString() &&
            lastDetail == "Match reported (with stats.dmp)",
            "POST /api/done sends custom port :8443, Bearer token, rc=0, and Base64 stats_dmp"
        )
    } else {
        check(false, "POST /api/done body JSON parse")
    }

    // Verify no-stats (RA2_BRIDGE_NO_STATS) + empty token omits Authorization header
    try? FileManager.default.removeItem(at: userDir.appendingPathComponent("stats.dmp"))
    MockBridgeURLProtocol.reset { _ in
        return .http(200, body: Data("{\"ok\":true}".utf8))
    }
    let noTokenSession = RA2BridgeSession(
        config: .init(host: "bridge.example.com", port: 443, token: "", userDir: userDir.path, useHTTPS: true),
        plainTransport: noopPlainTransport,
        urlProtocolClasses: [MockBridgeURLProtocol.self],
        reportDoneRetryBackoff: [0.02]
    )
    var noStatsDone: Bool?
    var noStatsDetail = ""
    noTokenSession.onStateChange = { _, detail in noStatsDetail = detail }
    noTokenSession.reportDone(jobId: "job_nostats", exitCode: -1) { ok in
        noStatsDone = ok
    }
    let finishedNoStats = waitUntil { noStatsDone != nil }
    let noStatsReq = MockBridgeURLProtocol.requests.first
    let noStatsJSON = noStatsReq.flatMap {
        (try? JSONSerialization.jsonObject(with: $0.body, options: [])) as? [String: Any]
    }
    check(
        finishedNoStats &&
        noStatsDone == true &&
        noStatsReq?.header("Authorization") == nil &&
        (noStatsJSON?["rc"] as? Int) == -1 &&
        (noStatsJSON?["stats_dmp"] as? String) == "" &&
        noStatsDetail == "Match reported (no stats.dmp)",
        "POST /api/done without stats.dmp reports empty stats_dmp and omits Authorization when token is empty"
    )
}

private func testStopPollingCancelsInFlightTaskSilently() {
    let userDir = makeTempUserDir()
    defer { try? FileManager.default.removeItem(at: userDir) }

    MockBridgeURLProtocol.reset { _ in
        // Hold the long-poll request open in flight.
        return nil
    }

    let session = RA2BridgeSession(
        config: .init(
            host: "receiving-ave-emacs-supplement.trycloudflare.com",
            port: 443,
            token: "tok",
            userDir: userDir.path,
            useHTTPS: true
        ),
        plainTransport: noopPlainTransport,
        urlProtocolClasses: [MockBridgeURLProtocol.self],
        pollErrorRetryDelay: 0.03
    )

    var states: [(RA2BridgeSession.State, String)] = []
    session.onStateChange = { st, detail in
        states.append((st, detail))
    }

    session.startPolling(timeoutSec: 25)
    let started = waitUntil { MockBridgeURLProtocol.inFlightCount == 1 }
    check(started, "in-flight HTTPS long-poll request started")

    session.stopPolling()
    let cancelled = waitUntil {
        MockBridgeURLProtocol.stopLoadingCount == 1 && states.last?.0 == .idle
    }
    // Pump extra time so URLSession's NSURLErrorCancelled completion executes
    pumpMainRunLoop(for: 0.12)

    check(
        cancelled && !states.contains(where: { $0.0 == .error }),
        "stopPolling() immediately cancels URLSessionDataTask and suppresses NSURLErrorCancelled error state"
    )
}

private func testPlainHTTPSharedSpawnIniNormalization() {
    let userDir = makeTempUserDir()
    defer { try? FileManager.default.removeItem(at: userDir) }

    let plainMock = RA2BridgeSession.PlainHTTPTransport(
        pollLaunch: { cfg, _ in
            let spawnURL = URL(fileURLWithPath: cfg.userDir).appendingPathComponent("spawn.ini")
            try? Data("[Tunnel]\r\nIp=-1234567890\r\nPort=50000\r\n".utf8).write(to: spawnURL)
            return (1, .init(jobId: "plain_job_1", commandLine: "gamemd-spawn.exe -SPAWN", filesWritten: 3))
        },
        postDone: { _, _, _ in RA2BridgeResultCode.ok }
    )

    let session = RA2BridgeSession(
        config: .init(host: "192.168.1.10", port: 16080, token: "", userDir: userDir.path, useHTTPS: false),
        plainTransport: plainMock
    )
    var gotJob: RA2BridgeSession.LaunchJob?
    session.onLaunchJob = { gotJob = $0 }
    session.startPolling(timeoutSec: 5)

    let ok = waitUntil { gotJob != nil }
    let text = (try? String(contentsOf: userDir.appendingPathComponent("spawn.ini"), encoding: .isoLatin1)) ?? ""
    check(
        ok && text.contains("Ip=182.105.253.46\r\n"),
        "plain HTTP (useHTTPS=false) path also normalizes negative int32 [Tunnel] Ip in spawn.ini"
    )
}

func runAllBridgeHTTPSTests() -> Int32 {
    testURLPasteAndProtocolPortSwitching()
    testSpawnIniNegativeInt32Normalization()
    testCommandLineWireContract()
    testHTTPSPoll204To200AndStaleStatsCleanup()
    testMissingOrEmptyFilesRejectedWithoutOverwriting()
    testHTTPSReportDoneRetryAndBearerHeaders()
    testStopPollingCancelsInFlightTaskSilently()
    testPlainHTTPSharedSpawnIniNormalization()

    if failureMessages.isEmpty {
        print("ALL \(passCount) IPAD HTTPS BRIDGE TESTS PASSED")
        return 0
    } else {
        print("FAILED \(failureMessages.count) TEST(S): \(failureMessages)")
        return 1
    }
}
#endif
