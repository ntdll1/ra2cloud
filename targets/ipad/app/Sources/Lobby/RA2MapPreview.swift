import Foundation

/// Normalized 1-based starting position marker (`Pos 1` .. `Pos 8`) mapped onto
/// `[0.0, 1.0] x [0.0, 1.0]` inside the decoded map preview rectangle.
struct RA2MapSpawnPoint: Equatable {
    let index: Int
    let normalizedX: Double
    let normalizedY: Double
}

/// Decoded 24-bit RGB888 map preview bitmap and starting position coordinates extracted
/// from a Red Alert 2 / Yuri's Revenge `.map` or `.yrm` file (or `/api/room/map-preview` INI snippet).
struct RA2DecodedMapPreview: Equatable {
    let width: Int
    let height: Int
    let rgbBytes: Data
    let spawnPoints: [RA2MapSpawnPoint]

    func pixelRGB(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8)? {
        guard x >= 0, x < width, y >= 0, y < height else { return nil }
        let offset = (y * width + x) * 3
        guard offset + 2 < rgbBytes.count else { return nil }
        return (rgbBytes[offset], rgbBytes[offset + 1], rgbBytes[offset + 2])
    }
}

/// Pure-Foundation Westwood `.map` / `.yrm` preview INI extractor and chunked LZO1X/LCW decoder.
enum RA2MapPreviewExtractor {
    private enum TargetSection: String {
        case header = "Header"
        case basic = "Basic"
        case map = "Map"
        case waypoints = "Waypoints"
        case preview = "Preview"
        case previewPack = "PreviewPack"
    }

    private struct ExtractedSections {
        var headerLines: [String] = []
        var basicLines: [String] = []
        var mapLines: [String] = []
        var waypointLines: [String] = []
        var previewLines: [String] = []
        var previewPackLines: [String] = []
    }

    /// Extracts only the lightweight preview-relevant INI sections (`[Header]`, `[Basic]`,
    /// `[Map]`, `[Waypoints]`, `[Preview]`, `[PreviewPack]`) for `GET /api/room/map-preview`.
    /// Returns `nil` when the map lacks a valid decodable embedded `[Preview]` + `[PreviewPack]`
    /// (for example FinalAlert2 `yAsAIA==` dummy placeholders).
    static func extractPreviewINI(fromMapData mapData: Data) -> String? {
        guard !mapData.isEmpty else { return nil }
        let sections = scanTargetSections(from: mapData)
        guard decodeSections(sections) != nil else {
            return nil
        }

        var blocks: [String] = []
        func appendBlock(_ name: String, _ lines: [String]) {
            guard !lines.isEmpty else { return }
            blocks.append("[\(name)]\r\n" + lines.joined(separator: "\r\n"))
        }

        appendBlock("Header", sections.headerLines)
        appendBlock("Basic", sections.basicLines)
        appendBlock("Map", sections.mapLines)
        appendBlock("Waypoints", sections.waypointLines)
        appendBlock("Preview", sections.previewLines)
        appendBlock("PreviewPack", sections.previewPackLines)
        guard !blocks.isEmpty else { return nil }
        return blocks.joined(separator: "\r\n\r\n") + "\r\n"
    }

    /// Decodes the embedded RGB888 `[PreviewPack]` bitmap and starting position coordinates
    /// directly from raw `.map` / `.yrm` bytes without converting heavy terrain sections to `String`.
    static func decodePreview(fromMapData mapData: Data) -> RA2DecodedMapPreview? {
        guard !mapData.isEmpty else { return nil }
        let sections = scanTargetSections(from: mapData)
        return decodeSections(sections)
    }

    /// Decodes the embedded RGB888 `[PreviewPack]` bitmap and starting position coordinates
    /// from a `GET /api/room/map-preview` `preview_ini` snippet.
    static func decodePreview(fromINI previewINI: String) -> RA2DecodedMapPreview? {
        guard let data = previewINI.data(using: .isoLatin1), !data.isEmpty else {
            return nil
        }
        return decodePreview(fromMapData: data)
    }

    /// Synthesizes `[PreviewPack]` numbered Base64 INI lines (`1=...`, `2=...`) from raw RGB888
    /// pixels using Westwood LZO1X chunk framing so macOS CI unit tests can build realistic fixtures.
    static func encodePreviewPackLines(rgbBytes: Data) -> [String] {
        guard !rgbBytes.isEmpty else { return [] }
        let needed = rgbBytes.withUnsafeBytes { raw -> UInt64 in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return ra2_mix_encode_preview_pack_lzo(ptr, UInt64(raw.count), nil, 0)
        }
        guard needed > 0 else { return [] }

        var packed = Data(count: Int(needed))
        let written = rgbBytes.withUnsafeBytes { srcRaw -> UInt64 in
            packed.withUnsafeMutableBytes { dstRaw -> UInt64 in
                guard let srcPtr = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dstPtr = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else {
                    return 0
                }
                return ra2_mix_encode_preview_pack_lzo(
                    srcPtr,
                    UInt64(srcRaw.count),
                    dstPtr,
                    UInt64(dstRaw.count)
                )
            }
        }
        guard written == needed else { return [] }

        let b64 = packed.base64EncodedString()
        var lines: [String] = []
        var cursor = b64.startIndex
        var lineNo = 1
        while cursor < b64.endIndex {
            let end = b64.index(cursor, offsetBy: 70, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append("\(lineNo)=\(b64[cursor..<end])")
            cursor = end
            lineNo += 1
        }
        return lines
    }

    // MARK: - Fast Byte-Level Section Scanner & Preview Decoder

    private static func scanTargetSections(from data: Data) -> ExtractedSections {
        var out = ExtractedSections()
        var activeSection: TargetSection?

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var cursor = 0

            while cursor < count {
                let lineStart = cursor
                while cursor < count && base[cursor] != 0x0A {
                    cursor += 1
                }
                var lineEnd = cursor
                if lineEnd > lineStart && base[lineEnd - 1] == 0x0D {
                    lineEnd -= 1
                }
                if cursor < count && base[cursor] == 0x0A {
                    cursor += 1
                }

                // Trim leading ASCII whitespace
                var s = lineStart
                while s < lineEnd && (base[s] == 0x20 || base[s] == 0x09) {
                    s += 1
                }
                // Trim trailing ASCII whitespace
                var e = lineEnd
                while e > s && (base[e - 1] == 0x20 || base[e - 1] == 0x09) {
                    e -= 1
                }
                if s >= e || base[s] == 0x3B { // empty or ';' comment
                    continue
                }

                if base[s] == 0x5B { // '[' section header
                    var close = s + 1
                    while close < e && base[close] != 0x5D {
                        close += 1
                    }
                    if close < e {
                        activeSection = matchTargetSection(base: base, start: s + 1, end: close)
                    } else {
                        activeSection = nil
                    }
                    continue
                }

                guard let sec = activeSection else {
                    continue
                }

                // Strip trailing inline ';...' comment before storing clean key=value line
                var cleanEnd = e
                var scan = s
                while scan < e {
                    if base[scan] == 0x3B {
                        cleanEnd = scan
                        break
                    }
                    scan += 1
                }
                while cleanEnd > s && (base[cleanEnd - 1] == 0x20 || base[cleanEnd - 1] == 0x09) {
                    cleanEnd -= 1
                }
                guard cleanEnd > s else { continue }

                let sliceData = Data(bytes: base.advanced(by: s), count: cleanEnd - s)
                guard let lineStr = String(data: sliceData, encoding: .isoLatin1),
                      lineStr.contains("=")
                else {
                    continue
                }

                switch sec {
                case .header:
                    out.headerLines.append(lineStr)
                case .basic:
                    out.basicLines.append(lineStr)
                case .map:
                    out.mapLines.append(lineStr)
                case .waypoints:
                    out.waypointLines.append(lineStr)
                case .preview:
                    out.previewLines.append(lineStr)
                case .previewPack:
                    out.previewPackLines.append(lineStr)
                }
            }
        }
        return out
    }

    private static func matchTargetSection(
        base: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> TargetSection? {
        var s = start
        var e = end
        while s < e && (base[s] == 0x20 || base[s] == 0x09) { s += 1 }
        while e > s && (base[e - 1] == 0x20 || base[e - 1] == 0x09) { e -= 1 }
        let len = e - s
        guard len >= 3 && len <= 12 else { return nil }

        var lower = [UInt8](repeating: 0, count: len)
        for i in 0..<len {
            let b = base[s + i]
            lower[i] = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
        }
        guard let name = String(bytes: lower, encoding: .ascii) else { return nil }
        switch name {
        case "header": return .header
        case "basic": return .basic
        case "map": return .map
        case "waypoints": return .waypoints
        case "preview": return .preview
        case "previewpack": return .previewPack
        default: return nil
        }
    }

    private static func decodeSections(_ sections: ExtractedSections) -> RA2DecodedMapPreview? {
        guard !sections.previewLines.isEmpty, !sections.previewPackLines.isEmpty else {
            return nil
        }

        var previewW = 0
        var previewH = 0
        for line in sections.previewLines {
            guard let (k, v) = splitKeyValue(line), k.lowercased() == "size" else { continue }
            let nums = v.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if nums.count >= 4 {
                previewW = nums[2]
                previewH = nums[3]
                break
            }
        }
        guard previewW >= 4, previewW <= 1024, previewH >= 4, previewH <= 1024 else {
            return nil
        }

        var numberedChunks: [(orderKey: Int, seq: Int, val: String)] = []
        numberedChunks.reserveCapacity(sections.previewPackLines.count)
        for (seq, line) in sections.previewPackLines.enumerated() {
            guard let (k, v) = splitKeyValue(line), !v.isEmpty else { continue }
            let numKey = Int(k) ?? (1_000_000 + seq)
            numberedChunks.append((numKey, seq, v))
        }
        guard !numberedChunks.isEmpty else { return nil }
        numberedChunks.sort { a, b in
            if a.orderKey != b.orderKey { return a.orderKey < b.orderKey }
            return a.seq < b.seq
        }

        var b64Joined = ""
        b64Joined.reserveCapacity(numberedChunks.count * 72)
        for item in numberedChunks {
            b64Joined.append(item.val)
        }

        // FinalAlert2 / Westwood dummy placeholder check (`yAsAIA==`)
        if b64Joined.hasPrefix("yAsAIA") && b64Joined.count <= 16 {
            return nil
        }
        guard let packedData = Data(base64Encoded: b64Joined, options: .ignoreUnknownCharacters),
              packedData.count >= 5
        else {
            return nil
        }

        let expectedRGBLen = previewW * previewH * 3
        var rgbData = Data(count: expectedRGBLen)
        let rc = packedData.withUnsafeBytes { packedRaw -> Int32 in
            rgbData.withUnsafeMutableBytes { outRaw -> Int32 in
                guard let packedPtr = packedRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let outPtr = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else {
                    return -1
                }
                return ra2_mix_decompress_preview_pack(
                    packedPtr,
                    UInt64(packedRaw.count),
                    outPtr,
                    UInt64(expectedRGBLen)
                )
            }
        }
        guard rc == 0 else { return nil }

        let spawns = extractSpawnPoints(
            headerLines: sections.headerLines,
            mapLines: sections.mapLines,
            waypointLines: sections.waypointLines
        )
        return RA2DecodedMapPreview(
            width: previewW,
            height: previewH,
            rgbBytes: rgbData,
            spawnPoints: spawns
        )
    }

    private static func extractSpawnPoints(
        headerLines: [String],
        mapLines: [String],
        waypointLines: [String]
    ) -> [RA2MapSpawnPoint] {
        // 1. Prefer explicit `[Header]` preview coordinates (`StartX`, `StartY`, `Width`, `Height`, `Waypoint1..8`)
        if !headerLines.isEmpty {
            var startX: Double?
            var startY: Double?
            var boxW: Double?
            var boxH: Double?
            var maxStartingPoints = 8
            var rawWaypoints: [Int: (Double, Double)] = [:]

            for line in headerLines {
                guard let (k, v) = splitKeyValue(line) else { continue }
                let low = k.lowercased()
                switch low {
                case "startx":
                    startX = Double(v)
                case "starty":
                    startY = Double(v)
                case "width":
                    boxW = Double(v)
                case "height":
                    boxH = Double(v)
                case "numberstartingpoints":
                    if let n = Int(v), n >= 1 && n <= 8 {
                        maxStartingPoints = n
                    }
                default:
                    if low.hasPrefix("waypoint"),
                       let idx = Int(low.dropFirst("waypoint".count)),
                       idx >= 1 && idx <= 8
                    {
                        let parts = v.split(separator: ",").compactMap {
                            Double($0.trimmingCharacters(in: .whitespaces))
                        }
                        if parts.count >= 2 && (parts[0] > 0 || parts[1] > 0) {
                            rawWaypoints[idx] = (parts[0], parts[1])
                        }
                    }
                }
            }

            if let sx = startX, let sy = startY,
               let bw = boxW, let bh = boxH,
               bw > 1, bh > 1, !rawWaypoints.isEmpty
            {
                var points: [RA2MapSpawnPoint] = []
                for idx in 1...min(8, maxStartingPoints) {
                    if let (wx, wy) = rawWaypoints[idx] {
                        let nx = clampNormalized((wx - sx) / bw)
                        let ny = clampNormalized((wy - sy) / bh)
                        points.append(RA2MapSpawnPoint(index: idx, normalizedX: nx, normalizedY: ny))
                    }
                }
                if !points.isEmpty {
                    return points
                }
            }
        }

        // 2. Classic RA2 isometric projection fallback using `[Map]` (`Size`, `LocalSize`) + `[Waypoints]` (`0..7`)
        var mapW = 0
        var localX = 0
        var localY = 0
        var localW = 0
        var localH = 0
        for line in mapLines {
            guard let (k, v) = splitKeyValue(line) else { continue }
            let low = k.lowercased()
            let nums = v.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if low == "size", nums.count >= 4 {
                mapW = nums[2]
                if localW == 0 {
                    localW = nums[2]
                    localH = nums[3]
                }
            } else if low == "localsize", nums.count >= 4 {
                localX = nums[0]
                localY = nums[1]
                localW = nums[2]
                localH = nums[3]
            }
        }

        guard mapW > 1, localW > 1, localH > 1, !waypointLines.isEmpty else {
            return []
        }

        let startX = Double(256 - (mapW / 2) + localX)
        let startY = Double((mapW / 2) + 1 + localY)
        let bw = Double(localW)
        let bh = Double(localH)

        var tileWaypoints: [Int: (rx: Int, ry: Int)] = [:]
        for line in waypointLines {
            guard let (k, v) = splitKeyValue(line),
                  let wpIdx = Int(k), wpIdx >= 0 && wpIdx <= 7,
                  let coord = Int(v), coord > 0
            else {
                continue
            }
            let ry = coord / 1000
            let rx = coord % 1000
            tileWaypoints[wpIdx + 1] = (rx, ry)
        }

        var points: [RA2MapSpawnPoint] = []
        for idx in 1...8 {
            if let (rx, ry) = tileWaypoints[idx] {
                let wx = 256.0 + Double(rx - ry) * 0.5
                let wy = Double(rx + ry) * 0.5
                let nx = clampNormalized((wx - startX) / bw)
                let ny = clampNormalized((wy - startY) / bh)
                points.append(RA2MapSpawnPoint(index: idx, normalizedX: nx, normalizedY: ny))
            }
        }
        return points
    }

    private static func splitKeyValue(_ line: String) -> (String, String)? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let k = line[..<eq].trimmingCharacters(in: .whitespaces)
        let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return nil }
        return (k, v)
    }

    private static func clampNormalized(_ value: Double) -> Double {
        return min(max(value, 0.04), 0.96)
    }
}
