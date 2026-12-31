import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Return codes matching `RA2_BRIDGE_OK`, `RA2_BRIDGE_ERR`, and `RA2_BRIDGE_NO_STATS`
/// in `aot/runtime/ra2_bridge_client.h`.
enum RA2BridgeResultCode {
    static let ok: Int32 = 0
    static let err: Int32 = -1
    static let noStats: Int32 = -2
}

/// Pure-Foundation URL / Host / Port / Protocol parser and validator for the iPad Bridge UI.
enum RA2BridgeEndpointParser {
    static let defaultHost = "127.0.0.1"
    static let defaultHTTPPort: Int32 = 18080
    static let defaultHTTPSPort: Int32 = 443
    static let rootURLPathError =
        "Enter the root bridge URL without /vnc.html or /api/ paths."

    struct ResolvedEndpoint: Equatable {
        var host: String
        var port: Int32
        var useHTTPS: Bool
    }

    /// Adjusts the Port field when the user manually switches the HTTP / HTTPS segmented control.
    static func portAfterSwitchingProtocol(currentPortText: String, toHTTPS: Bool) -> String {
        let trimmed = currentPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        if toHTTPS {
            let defaultHTTPPorts: Set<String> = ["", "18080", "16080", "6080", "80"]
            if defaultHTTPPorts.contains(trimmed) {
                return String(defaultHTTPSPort)
            }
            return trimmed
        } else {
            if trimmed.isEmpty || trimmed == String(defaultHTTPSPort) {
                return String(defaultHTTPPort)
            }
            return trimmed
        }
    }

    /// Parses a pasted full URL (`http://...` or `https://...`).
    /// Returns `(nil, nil)` when `raw` does not contain `://` so callers can treat it as a bare host.
    static func parsePastedURL(_ raw: String) -> (endpoint: ResolvedEndpoint?, error: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeRange = trimmed.range(of: "://") else {
            return (nil, nil)
        }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return (nil, "Host or URL must not contain spaces.")
        }

        let scheme = String(trimmed[..<schemeRange.lowerBound]).lowercased()
        guard scheme == "http" || scheme == "https" else {
            return (nil, "Only http:// and https:// bridge URLs are supported.")
        }
        let useHTTPS = (scheme == "https")
        let afterScheme = String(trimmed[schemeRange.upperBound...])
        guard !afterScheme.isEmpty else {
            return (nil, "Host must not be empty.")
        }

        let delimiterSet = CharacterSet(charactersIn: "/?#")
        let authority: String
        let suffix: String
        if let delimRange = afterScheme.rangeOfCharacter(from: delimiterSet) {
            authority = String(afterScheme[..<delimRange.lowerBound])
            suffix = String(afterScheme[delimRange.lowerBound...])
        } else {
            authority = afterScheme
            suffix = ""
        }

        if !suffix.isEmpty && suffix != "/" {
            return (nil, rootURLPathError)
        }
        guard !authority.isEmpty else {
            return (nil, "Host must not be empty.")
        }
        if authority.contains("@") {
            return (nil, "Do not include credentials in the URL; use the Token field.")
        }

        let extractedHost: String
        let resolvedPort: Int32

        if authority.hasPrefix("[") {
            guard let closeIdx = authority.firstIndex(of: "]") else {
                return (nil, "Invalid IPv6 host.")
            }
            let innerStart = authority.index(after: authority.startIndex)
            let inner = String(authority[innerStart..<closeIdx])
            guard isValidIPv6Literal(inner) else {
                return (nil, "Invalid IPv6 host.")
            }
            extractedHost = "[\(inner)]"
            let afterBracket = String(authority[authority.index(after: closeIdx)...])
            if afterBracket.isEmpty {
                resolvedPort = useHTTPS ? defaultHTTPSPort : 80
            } else if afterBracket.hasPrefix(":") {
                let portText = String(afterBracket.dropFirst())
                guard let p = parsePortStrict(portText) else {
                    return (nil, "Port must be between 1 and 65535.")
                }
                resolvedPort = p
            } else {
                return (nil, "Invalid IPv6 host.")
            }
        } else {
            let colonCount = authority.filter { $0 == ":" }.count
            if colonCount == 0 {
                extractedHost = authority
                resolvedPort = useHTTPS ? defaultHTTPSPort : 80
            } else if colonCount == 1 {
                let parts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                let hostPart = String(parts[0])
                let portPart = String(parts[1])
                guard !hostPart.isEmpty else {
                    return (nil, "Host must not be empty.")
                }
                guard let p = parsePortStrict(portPart) else {
                    return (nil, "Port must be between 1 and 65535.")
                }
                extractedHost = hostPart
                resolvedPort = p
            } else {
                return (nil, "Wrap IPv6 addresses in brackets, e.g. https://[::1]:8443.")
            }

            guard isValidHostnameOrIPv4(extractedHost) else {
                return (nil, "Enter a valid hostname or IP address.")
            }
        }

        if extractedHost.utf8.count >= 256 {
            return (nil, "Host is too long (max 255 bytes).")
        }
        if useHTTPS && buildHTTPSURL(host: extractedHost, port: resolvedPort, pathAndQuery: "/api/health") == nil {
            return (nil, "Enter a valid hostname or IP address.")
        }
        return (ResolvedEndpoint(host: extractedHost, port: resolvedPort, useHTTPS: useHTTPS), nil)
    }

    /// Validates a bare hostname or IP address (no `http://` or `https://` prefix).
    static func validatePlainHost(_ raw: String) -> (host: String?, error: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (nil, "Host must not be empty.")
        }
        if trimmed.contains("://") {
            return (nil, "Enter a valid hostname, IP, or root http(s):// URL.")
        }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return (nil, "Enter only the hostname or IP without paths, query strings, or spaces.")
        }
        if trimmed.contains("/") || trimmed.contains("?") || trimmed.contains("#") {
            let lower = trimmed.lowercased()
            if lower.contains("/vnc") || lower.contains("/api") {
                return (nil, rootURLPathError)
            }
            return (nil, "Enter only the hostname or IP without paths, query strings, or spaces.")
        }
        if trimmed.contains("@") || trimmed.contains("\\") {
            return (nil, "Enter only the hostname or IP without paths, query strings, or spaces.")
        }
        if trimmed.utf8.count >= 256 {
            return (nil, "Host is too long (max 255 bytes).")
        }

        if trimmed.hasPrefix("[") {
            if trimmed.contains("]:") {
                return (nil, "Enter the port in the Port field instead of Host.")
            }
            guard trimmed.hasSuffix("]") else {
                return (nil, "Invalid IPv6 host.")
            }
            let inner = String(trimmed.dropFirst().dropLast())
            guard isValidIPv6Literal(inner) else {
                return (nil, "Invalid IPv6 host.")
            }
            return (trimmed, nil)
        }

        let colonCount = trimmed.filter { $0 == ":" }.count
        if colonCount == 1 {
            return (nil, "Enter the port in the Port field instead of Host.")
        }
        if colonCount > 1 {
            guard isValidIPv6Literal(trimmed) else {
                return (nil, "Invalid IPv6 host.")
            }
            return (trimmed, nil)
        }

        guard isValidHostnameOrIPv4(trimmed) else {
            return (nil, "Enter a valid hostname or IP address.")
        }
        return (trimmed, nil)
    }

    /// Resolves the final `(host, port, useHTTPS)` from the Settings form inputs.
    /// Full `http://...` / `https://...` URLs in `rawHost` automatically override protocol and port.
    static func resolve(
        rawHost: String,
        rawPort: String,
        selectedHTTPS: Bool
    ) -> (endpoint: ResolvedEndpoint?, error: String?) {
        let trimmedHost = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.contains("://") {
            return parsePastedURL(trimmedHost)
        }

        let hostResult = validatePlainHost(trimmedHost)
        guard let validHost = hostResult.host else {
            return (nil, hostResult.error)
        }

        let portText = rawPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = parsePortStrict(portText) else {
            return (nil, "Port must be between 1 and 65535.")
        }
        if selectedHTTPS && buildHTTPSURL(host: validHost, port: port, pathAndQuery: "/api/health") == nil {
            return (nil, "Enter a valid hostname or IP address.")
        }
        return (ResolvedEndpoint(host: validHost, port: port, useHTTPS: selectedHTTPS), nil)
    }

    /// Ensures IPv6 literals are bracketed when used in a URL authority (`[::1]`).
    static func formatAuthorityHost(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            return trimmed
        }
        if trimmed.contains(":") {
            return "[\(trimmed)]"
        }
        return trimmed
    }

    /// Constructs `https://<host>[:port]<pathAndQuery>`, omitting `:443` on the default HTTPS port
    /// so Cloudflare Tunnel / SNI / PaaS virtual hosts see the canonical `:authority` header.
    static func buildHTTPSURL(host: String, port: Int32, pathAndQuery: String) -> URL? {
        guard port > 0 && port <= 65535 else { return nil }
        let authHost = formatAuthorityHost(host)
        guard !authHost.isEmpty else { return nil }
        let path = pathAndQuery.hasPrefix("/") ? pathAndQuery : "/" + pathAndQuery
        let portSuffix = (port == defaultHTTPSPort) ? "" : ":\(port)"
        return URL(string: "https://\(authHost)\(portSuffix)\(path)")
    }

    private static func parsePortStrict(_ text: String) -> Int32? {
        guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            return nil
        }
        guard let value = Int32(text), value >= 1 && value <= 65535 else {
            return nil
        }
        return value
    }

    private static func isValidIPv6Literal(_ inner: String) -> Bool {
        guard !inner.isEmpty, inner.contains(":") else { return false }
        for b in inner.utf8 {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isLowerHex = (b >= 0x61 && b <= 0x66)
            let isUpperHex = (b >= 0x41 && b <= 0x46)
            if !(isDigit || isLowerHex || isUpperHex || b == 0x3A || b == 0x2E) {
                return false
            }
        }
        return true
    }

    private static func isValidHostnameOrIPv4(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        let forbidden: Set<UInt8> = [
            0x2F, 0x5C, 0x3F, 0x23, 0x40, 0x5B, 0x5D, 0x3A
        ] // / \ ? # @ [ ] :
        for b in host.utf8 {
            if b <= 0x20 || b >= 0x7F || forbidden.contains(b) {
                return false
            }
        }
        return true
    }
}

/// Normalizes negative signed 32-bit decimal `Ip=-<digits>` entries in `[Tunnel]` and
/// `[Other1..7]` sections of `spawn.ini` into big-endian dotted IPv4 (`a.b.c.d`).
/// Positive `uint32` and dotted IPv4 values are left untouched, matching `aot/tools/run_aot_bridge.py`.
enum RA2SpawnIniNormalizer {
    static func resolveNegativeInt32IPv4(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, trimmed.first == "-" else { return nil }
        let digits = trimmed.dropFirst()
        guard digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        guard let signed64 = Int64(trimmed),
              signed64 >= -2_147_483_648 && signed64 <= -1
        else {
            return nil
        }
        let uval = UInt32(bitPattern: Int32(signed64))
        let a = (uval >> 24) & 0xFF
        let b = (uval >> 16) & 0xFF
        let c = (uval >> 8) & 0xFF
        let d = uval & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    static func normalizeSpawnIniData(_ data: Data) -> (data: Data, rewritten: Bool) {
        // Use ISO-8859-1 (1:1 byte mapping) so GBK/CP936 player nicknames in spawn.ini
        // are preserved byte-for-byte without UTF-8 decode failures.
        guard let text = String(data: data, encoding: .isoLatin1) else {
            return (data, false)
        }
        let rawLines = text.components(separatedBy: "\n")
        var outLines: [String] = []
        outLines.reserveCapacity(rawLines.count)

        var currentSection = ""
        var rewritten = false

        for rawLine in rawLines {
            let hasCR = rawLine.hasSuffix("\r")
            let body = hasCR ? String(rawLine.dropLast()) : rawLine
            let trimmed = body.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 2 {
                currentSection = String(trimmed.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                outLines.append(rawLine)
                continue
            }

            if !trimmed.hasPrefix(";") && !trimmed.hasPrefix("#"),
               isTargetSection(currentSection),
               let eqIdx = body.firstIndex(of: "=")
            {
                let keyPart = body[..<eqIdx].trimmingCharacters(in: .whitespaces)
                let valPart = body[body.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
                if keyPart.lowercased() == "ip",
                   let dotted = resolveNegativeInt32IPv4(valPart)
                {
                    outLines.append("\(keyPart)=\(dotted)" + (hasCR ? "\r" : ""))
                    rewritten = true
                    continue
                }
            }
            outLines.append(rawLine)
        }

        guard rewritten else {
            return (data, false)
        }
        let joined = outLines.joined(separator: "\n")
        guard let fixedData = joined.data(using: .isoLatin1) else {
            return (data, false)
        }
        return (fixedData, true)
    }

    @discardableResult
    static func normalizeSpawnIniFile(at url: URL) throws -> Bool {
        let raw = try Data(contentsOf: url)
        let (normalized, rewritten) = normalizeSpawnIniData(raw)
        if rewritten {
            try normalized.write(to: url, options: [.atomic])
        }
        return rewritten
    }

    private static func isTargetSection(_ sectionLower: String) -> Bool {
        if sectionLower == "tunnel" {
            return true
        }
        if sectionLower.count == 6,
           sectionLower.hasPrefix("other"),
           let digit = sectionLower.last,
           digit >= "1" && digit <= "7"
        {
            return true
        }
        return false
    }
}

/// Pure-Foundation wire parser and atomic file writer matching `aot/runtime/ra2_bridge_client.c`.
enum RA2BridgeWireContract {
    static let requiredLaunchFiles = ["spawn.ini", "mp.dat", "spawner.xdp"]
    static let maxStatsDmpBytes = 16 * 1024 * 1024 // 16 MiB

    struct DecodedLaunchPayload {
        let jobId: String
        let commandLine: String
        let files: [String: Data]
    }

    /// Validates `job_id` against `^[A-Za-z0-9_.-]{1,maxLength}$` (rejecting `.` and `..`).
    static func isValidJobId(_ jobId: String, maxLength: Int = 127) -> Bool {
        let bytes = Array(jobId.utf8)
        guard !bytes.isEmpty && bytes.count <= maxLength else { return false }
        if jobId == "." || jobId == ".." { return false }
        for b in bytes {
            let isAlphaNum =
                (b >= 0x30 && b <= 0x39) ||
                (b >= 0x41 && b <= 0x5A) ||
                (b >= 0x61 && b <= 0x7A)
            let isAllowedPunct = (b == 0x5F || b == 0x2E || b == 0x2D) // _ . -
            if !(isAlphaNum || isAllowedPunct) {
                return false
            }
        }
        return true
    }

    /// Checks that a Bearer token has no CR/LF/NUL header-injection control bytes.
    static func isValidHeaderToken(_ token: String) -> Bool {
        for b in token.utf8 {
            if b == 0x00 || b == 0x0A || b == 0x0D {
                return false
            }
        }
        return true
    }

    /// Decodes `cmd` per `ra2_bridge_client.c`:
    ///   1. Standard canonical RFC 4648 Base64 first.
    ///   2. Plain-text fallback when not canonical Base64.
    ///   3. Rejects any `\0` byte or decoded/plain length `> 255` bytes.
    static func decodeCommandLine(_ rawCmd: String) -> String? {
        if rawCmd.isEmpty {
            return ""
        }
        let utf8 = Array(rawCmd.utf8)

        var strictShape = (utf8.count % 4 == 0)
        var padCount = 0
        var idx = 0
        while strictShape && idx < utf8.count {
            let b = utf8[idx]
            if b == 0x3D { // '='
                padCount += 1
                if padCount > 2 || idx < utf8.count - 2 {
                    strictShape = false
                }
            } else if padCount > 0 || !isBase64AlphabetByte(b) {
                strictShape = false
            }
            idx += 1
        }

        if strictShape, let decoded = Data(base64Encoded: rawCmd, options: []) {
            if !decoded.isEmpty && decoded.base64EncodedString() == rawCmd {
                guard decoded.count <= 255, !decoded.contains(0) else {
                    return nil
                }
                if let utf8Str = String(data: decoded, encoding: .utf8) {
                    return utf8Str
                }
                return String(data: decoded, encoding: .isoLatin1)
            }
        }

        guard !utf8.contains(0), utf8.count <= 255 else {
            return nil
        }
        return rawCmd
    }

    /// Decodes Base64 strictly after stripping only ASCII whitespace (` `, `\t`, `\r`, `\n`).
    static func decodeStrictBase64(_ raw: String) -> Data? {
        var cleaned = [UInt8]()
        cleaned.reserveCapacity(raw.utf8.count)
        for b in raw.utf8 {
            if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
                continue
            }
            cleaned.append(b)
        }
        guard let cleanedStr = String(bytes: cleaned, encoding: .ascii) else {
            return nil
        }
        return Data(base64Encoded: cleanedStr, options: [])
    }

    /// Parses and validates a `200 OK` JSON body from `GET /api/launch`.
    static func parseLaunchResponseJSON(_ data: Data) -> DecodedLaunchPayload? {
        guard let topObj = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
            return nil
        }
        guard let jobId = topObj["job_id"] as? String,
              isValidJobId(jobId, maxLength: 127)
        else {
            return nil
        }

        let decodedCmd: String
        if let cmdVal = topObj["cmd"] {
            if cmdVal is NSNull {
                decodedCmd = ""
            } else if let cmdStr = cmdVal as? String, let parsed = decodeCommandLine(cmdStr) {
                decodedCmd = parsed
            } else {
                return nil
            }
        } else {
            decodedCmd = ""
        }

        let filesSource: [String: Any]
        if let nested = topObj["files"] {
            guard let nestedDict = nested as? [String: Any] else {
                return nil
            }
            filesSource = nestedDict
        } else {
            filesSource = topObj
        }

        var decodedFiles: [String: Data] = [:]
        for name in requiredLaunchFiles {
            guard let b64Str = filesSource[name] as? String,
                  let fileData = decodeStrictBase64(b64Str),
                  !fileData.isEmpty
            else {
                return nil
            }
            decodedFiles[name] = fileData
        }

        return DecodedLaunchPayload(jobId: jobId, commandLine: decodedCmd, files: decodedFiles)
    }

    /// Atomically writes `spawn.ini` (after negative `int32` `[Tunnel]`/`[Other1..7]` `Ip`
    /// normalization), `mp.dat`, and `spawner.xdp` into `userDir`, then deletes any stale `stats.dmp`.
    static func commitLaunchFiles(_ files: [String: Data], userDir: String) -> Bool {
        var prepared: [(name: String, data: Data)] = []
        prepared.reserveCapacity(requiredLaunchFiles.count)
        for name in requiredLaunchFiles {
            guard let raw = files[name], !raw.isEmpty else {
                return false
            }
            if name == "spawn.ini" {
                let (normalized, _) = RA2SpawnIniNormalizer.normalizeSpawnIniData(raw)
                prepared.append((name, normalized))
            } else {
                prepared.append((name, raw))
            }
        }

        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: userDir, isDirectory: true)
        do {
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let stageToken = UUID().uuidString
        var stagedPairs: [(temp: URL, dest: URL)] = []
        defer {
            for pair in stagedPairs where fm.fileExists(atPath: pair.temp.path) {
                try? fm.removeItem(at: pair.temp)
            }
        }

        for item in prepared {
            let tempURL = dirURL.appendingPathComponent(".ra2_tmp_\(stageToken)_\(item.name)")
            let destURL = dirURL.appendingPathComponent(item.name)
            do {
                try item.data.write(to: tempURL, options: [])
                stagedPairs.append((tempURL, destURL))
            } catch {
                return false
            }
        }

        for pair in stagedPairs {
            let rc = pair.temp.path.withCString { src in
                pair.dest.path.withCString { dst in
                    rename(src, dst)
                }
            }
            if rc != 0 {
                return false
            }
        }

        let statsURL = dirURL.appendingPathComponent("stats.dmp")
        let unlinkRC = statsURL.path.withCString { unlink($0) }
        if unlinkRC != 0 && errno != ENOENT {
            return false
        }
        return true
    }

    /// Reads `<userDir>/stats.dmp` (when non-empty and `<= 16 MiB`) and builds the JSON body
    /// `{"rc":<exitCode>,"stats_dmp":"<b64>"}` for `POST /api/done/<job_id>`.
    static func buildDoneRequestBody(exitCode: Int32, userDir: String) -> (body: Data, hasStats: Bool) {
        let statsURL = URL(fileURLWithPath: userDir, isDirectory: true)
            .appendingPathComponent("stats.dmp")
        var statsB64 = ""
        var hasStats = false

        if let attrs = try? FileManager.default.attributesOfItem(atPath: statsURL.path),
           (attrs[.type] as? FileAttributeType) == .typeRegular,
           let fileSize = (attrs[.size] as? NSNumber)?.intValue,
           fileSize > 0 && fileSize <= maxStatsDmpBytes,
           let raw = try? Data(contentsOf: statsURL),
           !raw.isEmpty && raw.count <= maxStatsDmpBytes
        {
            statsB64 = raw.base64EncodedString()
            hasStats = !statsB64.isEmpty
        }

        let jsonString = "{\"rc\":\(exitCode),\"stats_dmp\":\"\(statsB64)\"}"
        return (Data(jsonString.utf8), hasStats)
    }

    private static func isBase64AlphabetByte(_ b: UInt8) -> Bool {
        return (b >= 0x41 && b <= 0x5A) || // A-Z
               (b >= 0x61 && b <= 0x7A) || // a-z
               (b >= 0x30 && b <= 0x39) || // 0-9
               b == 0x2B ||                // +
               b == 0x2F                   // /
    }
}
