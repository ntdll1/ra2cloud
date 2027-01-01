import Foundation

/// Westwood MIX archive reader (top-level and nested sub-MIX), pure-English official
/// multiplayer map catalog extractor (`missionsmd.pkt` + `missions.pkt`), and deterministic
/// YR 1.001 `spawner.xdp` byte-exact assembler from `ra2md.mix -> localmd.mix -> rulesmd.ini`.
final class RA2MixArchiveHandle {
    struct Entry: Equatable {
        let id: UInt32
        let absoluteOffset: UInt64
        let size: UInt32
    }

    let fileURL: URL
    let archiveName: String
    let flags: UInt32
    private let baseOffset: UInt64
    private let archiveSize: UInt64
    private let entriesById: [UInt32: Entry]

    private init(
        fileURL: URL,
        archiveName: String,
        flags: UInt32,
        baseOffset: UInt64,
        archiveSize: UInt64,
        entriesById: [UInt32: Entry]
    ) {
        self.fileURL = fileURL
        self.archiveName = archiveName
        self.flags = flags
        self.baseOffset = baseOffset
        self.archiveSize = archiveSize
        self.entriesById = entriesById
    }

    static func open(fileURL: URL) -> RA2MixArchiveHandle? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              fileSize >= 6
        else {
            return nil
        }
        return openRegion(
            fileURL: fileURL,
            archiveName: fileURL.lastPathComponent,
            baseOffset: 0,
            archiveSize: fileSize
        )
    }

    func openNestedArchive(named subMixName: String) -> RA2MixArchiveHandle? {
        guard let subEntry = entry(forFileName: subMixName),
              subEntry.size >= 6
        else {
            return nil
        }
        return Self.openRegion(
            fileURL: fileURL,
            archiveName: "\(archiveName)/\(subMixName)",
            baseOffset: subEntry.absoluteOffset,
            archiveSize: UInt64(subEntry.size)
        )
    }

    var entryCount: Int {
        entriesById.count
    }

    func contains(fileName: String) -> Bool {
        guard let ent = entry(forFileName: fileName) else { return false }
        return ent.size > 0
    }

    func entry(forFileName fileName: String) -> Entry? {
        let hashId = fileName.withCString { ra2_mix_hash_name($0) }
        return entriesById[hashId]
    }

    func extractData(forFileName fileName: String) -> Data? {
        guard let ent = entry(forFileName: fileName), ent.size > 0 else {
            return nil
        }
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: ent.absoluteOffset)
            guard let data = try fh.read(upToCount: Int(ent.size)),
                  data.count == Int(ent.size)
            else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private static func openRegion(
        fileURL: URL,
        archiveName: String,
        baseOffset: UInt64,
        archiveSize: UInt64
    ) -> RA2MixArchiveHandle? {
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? fh.close() }

        let initialRead = Int(min(UInt64(512), archiveSize))
        guard var headerData = readSlice(handle: fh, offset: baseOffset, length: initialRead),
              !headerData.isEmpty
        else {
            return nil
        }

        var cIndex = ra2_mix_index_t()
        var neededBytes: UInt64 = 0
        var rc = headerData.withUnsafeBytes { raw -> Int32 in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return -1
            }
            return ra2_mix_parse_header(ptr, UInt64(headerData.count), archiveSize, &cIndex, &neededBytes)
        }

        if rc == -2 {
            guard neededBytes > UInt64(headerData.count),
                  neededBytes <= archiveSize,
                  neededBytes <= 8 * 1024 * 1024,
                  let fullHeader = readSlice(handle: fh, offset: baseOffset, length: Int(neededBytes))
            else {
                ra2_mix_free_index(&cIndex)
                return nil
            }
            headerData = fullHeader
            rc = headerData.withUnsafeBytes { raw -> Int32 in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                return ra2_mix_parse_header(ptr, UInt64(headerData.count), archiveSize, &cIndex, &neededBytes)
            }
        }

        guard rc == 0 else {
            ra2_mix_free_index(&cIndex)
            return nil
        }
        defer { ra2_mix_free_index(&cIndex) }

        var dict: [UInt32: Entry] = [:]
        dict.reserveCapacity(Int(cIndex.count))
        if let entriesPtr = cIndex.entries {
            for idx in 0..<Int(cIndex.count) {
                let item = entriesPtr[idx]
                dict[item.id] = Entry(
                    id: item.id,
                    absoluteOffset: baseOffset + UInt64(item.offset),
                    size: item.size
                )
            }
        }

        return RA2MixArchiveHandle(
            fileURL: fileURL,
            archiveName: archiveName,
            flags: cIndex.flags,
            baseOffset: baseOffset,
            archiveSize: archiveSize,
            entriesById: dict
        )
    }

    private static func readSlice(handle: FileHandle, offset: UInt64, length: Int) -> Data? {
        guard length > 0 else { return Data() }
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: length), data.count == length else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }
}

/// Deterministic byte-exact patcher transforming YR 1.000 `rulesmd.ini` (`742,958 B`)
/// from `ra2md.mix -> localmd.mix` into YR 1.001 `spawner.xdp` (`743,207 B`,
/// `SHA-256 = 9969415aa8c3a08c75ab1bd175069f9492e81e184f6d06d42b6d5c12e8f05705`).
enum RA2SpawnerXDPAssembler {
    private enum PatchOp {
        case replace(match: String, with: [String])
        case insertAfter(match: String, lines: [String], eatFollowingBlank: Bool)
    }

    private static let yr1001SectionPatches: [String: [PatchOp]] = [
        "GHOST": [
            .insertAfter(match: "VoiceSpecialAttack=SealSpecialAttack", lines: ["CreateSound=SealCreated"], eatFollowingBlank: false)
        ],
        "YURIPR": [
            .insertAfter(match: "ImmuneToPsionics=yes", lines: ["ImmuneToPsionicWeapons=yes ;gs Patch"], eatFollowingBlank: false)
        ],
        "CLNT": [
            .replace(match: "UIName=Name:CLNT", with: ["UIName=Name:Hero1"]),
            .replace(match: "Name=Flint Westwood", with: ["Name=Cowboy"]),
            .replace(match: "VoiceSelect=ClintSelect", with: ["VoiceSelect=GISelect"]),
            .replace(match: "VoiceMove=ClintMove", with: ["VoiceMove=GIMove"]),
            .replace(match: "VoiceAttack=ClintAttackCommand", with: ["VoiceAttack=GIAttackCommand"]),
            .replace(match: "VoiceFeedback=ClintFear", with: ["VoiceFeedback=GIFear"]),
            .replace(match: "VoiceSpecialAttack=ClintMove", with: ["VoiceSpecialAttack=GIMove"]),
            .replace(match: "DieSound=ClintDie", with: ["DieSound=GIDie"])
        ],
        "ARND": [
            .replace(match: "UIName=Name:ARND", with: ["UIName=Name:Hero3"]),
            .replace(match: "Name=Arnie Frankenfurter", with: ["Name=Hero"]),
            .replace(match: "VoiceSelect=ArnoldSelect", with: ["VoiceSelect=GISelect"]),
            .replace(match: "VoiceMove=ArnoldMove", with: ["VoiceMove=GIMove"]),
            .replace(match: "VoiceAttack=ArnoldAttackCommand", with: ["VoiceAttack=GIAttackCommand"]),
            .replace(match: "VoiceFeedback=ArnoldFear", with: ["VoiceFeedback=GIFear"]),
            .replace(match: "VoiceSpecialAttack=ArnoldMove", with: ["VoiceSpecialAttack=GIMove"]),
            .replace(match: "DieSound=ArnoldDie", with: ["DieSound=GIDie"])
        ],
        "STLN": [
            .replace(match: "UIName=Name:STLN", with: ["UIName=Name:Hero2"]),
            .replace(match: "Name=Sammy Stallion", with: ["Name=Bodybuilder"]),
            .replace(match: "VoiceSelect=SlySelect", with: ["VoiceSelect=GISelect"]),
            .replace(match: "VoiceMove=SlyMove", with: ["VoiceMove=GIMove"]),
            .replace(match: "VoiceAttack=SlyAttackCommand", with: ["VoiceAttack=GIAttackCommand"]),
            .replace(match: "VoiceFeedback=SlyFear", with: ["VoiceFeedback=GIFear"]),
            .replace(match: "VoiceSpecialAttack=SlyMove", with: ["VoiceSpecialAttack=GIMove"]),
            .replace(match: "DieSound=SlyDie", with: ["DieSound=GIDie"])
        ],
        "PRES": [
            .replace(match: "Soylent=2000", with: ["Soylent=10"]),
            .replace(match: "IFVMode=12", with: ["IFVMode=0"])
        ],
        "HTNK": [
            .replace(
                match: "BuildTimeMultiplier=1.5;Individual control of build time",
                with: ["BuildTimeMultiplier=1.3;Individual control of build time"]
            )
        ],
        "APOC": [
            .insertAfter(match: "ElitePrimary=120mmxE", lines: ["BuildTimeMultiplier=1.0"], eatFollowingBlank: false)
        ],
        "UTNK": [
            .replace(match: "Primary=Comet", with: ["Primary=None"])
        ],
        "TTNK": [
            .replace(
                match: "BuildTimeMultiplier=1.3 ;Individual control of build time",
                with: ["BuildTimeMultiplier=1.2 ;Individual control of build time"]
            )
        ],
        "CAOS": [
            .replace(match: "Strength=200 ;225; 175", with: ["Strength=130 ;225; 175"]),
            .replace(match: "Cost=800", with: ["Cost=1000"]),
            .replace(match: "Soylent=800", with: ["Soylent=1000"]),
            .insertAfter(
                match: "Bunkerable=no; Units default to yes, others default to no",
                lines: ["BuildTimeMultiplier=1.1"],
                eatFollowingBlank: false
            )
        ],
        "SMIN": [
            .replace(match: "Cost=1500", with: ["Cost=1750"]),
            .replace(match: "Soylent=1500", with: ["Soylent=1750"]),
            .insertAfter(match: "Unsellable=yes", lines: ["BuildTimeMultiplier=0.8"], eatFollowingBlank: false)
        ],
        "SCHP": [
            .replace(match: "Cost=1400", with: ["Cost=1100"]),
            .replace(match: "Soylent=1400", with: ["Soylent=1100"]),
            .insertAfter(
                match: "VoiceAttack=SeigeChopperAttackAir",
                lines: ["VoiceSecondaryWeaponAttack=SeigeChopperAttackLand"],
                eatFollowingBlank: false
            )
        ],
        "BPLN": [
            .replace(match: "Strength=100", with: ["Strength=200"])
        ],
        "SPYP": [
            .replace(match: "Strength=400", with: ["Strength=600"])
        ],
        "YAREFN": [
            .replace(match: "Cost=1500", with: ["Cost=1750"]),
            .replace(match: "Soylent=1500", with: ["Soylent=1750"]),
            .insertAfter(match: "Trainable=yes", lines: ["BuildTimeMultiplier=1.15"], eatFollowingBlank: false)
        ],
        "CALA05": [
            .insertAfter(match: "MaxNumberOccupants=10", lines: ["CanOccupyFire=yes"], eatFollowingBlank: false)
        ],
        "AGGattling": [
            .replace(match: "Range=5", with: ["Range=6"])
        ],
        "AGGattling2": [
            .replace(match: "Range=5", with: ["Range=6"])
        ],
        "AGGattling3": [
            .replace(match: "Range=5", with: ["Range=6"])
        ],
        "ChaosAttack": [
            .replace(match: "ROF=30", with: ["ROF=45"])
        ],
        "AGGattlingE": [
            .replace(match: "Range=5", with: ["Range=6"])
        ],
        "AGGattling2E": [
            .replace(match: "Range=5", with: ["Range=6"])
        ],
        "AGGattling3E": [
            .replace(match: "Range=5", with: ["Range=6"])
        ],
        "MagneticBeamE": [
            .replace(match: "Range=10", with: ["Range=12"])
        ],
        "GUARDWH": [
            .insertAfter(
                match: "ProneDamage=50%",
                lines: ["CellSpread=.5;gs patch", "PercentAtMax=.5;gs patch"],
                eatFollowingBlank: true
            )
        ],
        "PsiPulse": [
            .insertAfter(
                match: "PsychicDamage=yes ;gs psychic, but not mind control",
                lines: ["AffectsAllies=no;gs Patch Defaults to yes."],
                eatFollowingBlank: false
            )
        ]
    ]

    /// Applies the 28-section YR 1.001 multiplayer rules patch on raw ISO-8859-1 lines.
    static func assembleYR1001SpawnerXDP(fromRulesMD rulesData: Data) -> Data? {
        guard !rulesData.isEmpty else { return nil }
        let bytes = Array(rulesData)
        let usesCRLF = bytes.contains(0x0D)

        // Split on `\r\n` (when present) or `\n` into raw byte ranges so every byte is preserved 1:1.
        var lineSlices: [ArraySlice<UInt8>] = []
        lineSlices.reserveCapacity(bytes.count / 28)

        var lineStart = 0
        var cursor = 0
        while cursor < bytes.count {
            if usesCRLF {
                if cursor + 1 < bytes.count && bytes[cursor] == 0x0D && bytes[cursor + 1] == 0x0A {
                    lineSlices.append(bytes[lineStart..<cursor])
                    cursor += 2
                    lineStart = cursor
                    continue
                }
            } else if bytes[cursor] == 0x0A {
                lineSlices.append(bytes[lineStart..<cursor])
                cursor += 1
                lineStart = cursor
                continue
            }
            cursor += 1
        }
        lineSlices.append(bytes[lineStart..<bytes.count])

        var outLines: [[UInt8]] = []
        outLines.reserveCapacity(lineSlices.count + 16)

        var currentSection = ""
        var activeOps: [PatchOp]?
        var idx = 0

        while idx < lineSlices.count {
            let slice = lineSlices[idx]
            if let headerName = parseSectionHeaderASCII(slice) {
                currentSection = headerName
                activeOps = yr1001SectionPatches[currentSection]
                outLines.append(Array(slice))
                idx += 1
                continue
            }

            if let ops = activeOps, !slice.isEmpty {
                var matchedOp = false
                for op in ops {
                    switch op {
                    case .replace(let target, let replacements):
                        if sliceEqualsASCII(slice, target) {
                            for rep in replacements {
                                outLines.append(Array(rep.utf8))
                            }
                            matchedOp = true
                        }
                    case .insertAfter(let target, let additions, let eatFollowingBlank):
                        if sliceEqualsASCII(slice, target) {
                            outLines.append(Array(slice))
                            for add in additions {
                                outLines.append(Array(add.utf8))
                            }
                            if eatFollowingBlank, idx + 1 < lineSlices.count, lineSlices[idx + 1].isEmpty {
                                idx += 1
                            }
                            matchedOp = true
                        }
                    }
                    if matchedOp {
                        break
                    }
                }
                if matchedOp {
                    idx += 1
                    continue
                }
            }

            outLines.append(Array(slice))
            idx += 1
        }

        while outLines.count >= 3
            && outLines[outLines.count - 1].isEmpty
            && outLines[outLines.count - 2].isEmpty
            && outLines[outLines.count - 3].isEmpty
        {
            outLines.removeLast()
        }

        var output = Data()
        output.reserveCapacity(rulesData.count + 512)
        for (lineIdx, lineBytes) in outLines.enumerated() {
            if lineIdx > 0 {
                output.append(0x0D)
                output.append(0x0A)
            }
            output.append(contentsOf: lineBytes)
        }
        return output
    }

    private static func parseSectionHeaderASCII(_ slice: ArraySlice<UInt8>) -> String? {
        var s = slice.startIndex
        let e = slice.endIndex
        while s < e && (slice[s] == 0x20 || slice[s] == 0x09) {
            s += 1
        }
        guard s < e, slice[s] == 0x5B else { return nil } // '['
        let nameStart = s + 1
        var closeIdx = nameStart
        while closeIdx < e && slice[closeIdx] != 0x5D { // ']'
            closeIdx += 1
        }
        guard closeIdx < e else { return nil }
        return String(bytes: slice[nameStart..<closeIdx], encoding: .isoLatin1)?
            .trimmingCharacters(in: .whitespaces)
    }

    private static func sliceEqualsASCII(_ slice: ArraySlice<UInt8>, _ ascii: String) -> Bool {
        let utf8 = ascii.utf8
        guard slice.count == utf8.count else { return false }
        var sIdx = slice.startIndex
        for b in utf8 {
            if slice[sIdx] != b { return false }
            sIdx += 1
        }
        return true
    }
}

/// Builds valid unencrypted or RSA-40 + Blowfish encrypted Westwood `.mix` archives in memory
/// so unit tests on macOS CI can exercise the full C11 decryption + PKT + XDP pipeline without
/// committing copyrighted game archives.
enum RA2MixArchiveBuilder {
    static func buildArchive(
        files: [(name: String, data: Data)],
        encrypted: Bool,
        includeSHA1Flag: Bool = false
    ) -> Data {
        struct PreparedItem {
            let id: UInt32
            let relOffset: UInt32
            let size: UInt32
            let data: Data
        }

        // Sort entries by signed or unsigned ID order (ra2_mix_find_id scans linearly,
        // sorting by unsigned ID keeps deterministic layout).
        let hashed = files.map { pair -> (id: UInt32, data: Data) in
            let hid = pair.name.withCString { ra2_mix_hash_name($0) }
            return (hid, pair.data)
        }.sorted { $0.id < $1.id }

        var body = Data()
        var items: [PreparedItem] = []
        items.reserveCapacity(hashed.count)
        for h in hashed {
            let off = UInt32(body.count)
            let sz = UInt32(h.data.count)
            body.append(h.data)
            items.append(PreparedItem(id: h.id, relOffset: off, size: sz, data: h.data))
        }

        let count = UInt16(items.count)
        let dataSize = UInt32(body.count)

        var plainIndex = Data()
        plainIndex.reserveCapacity(6 + items.count * 12 + 8)
        appendLE16(&plainIndex, count)
        appendLE32(&plainIndex, dataSize)
        for item in items {
            appendLE32(&plainIndex, item.id)
            appendLE32(&plainIndex, item.relOffset)
            appendLE32(&plainIndex, item.size)
        }

        var archive = Data()
        var flags: UInt32 = 0
        if includeSHA1Flag { flags |= 0x0001_0000 }
        if encrypted { flags |= 0x0002_0000 }

        if flags != 0 {
            appendLE32(&archive, flags)
        }

        if encrypted {
            while (plainIndex.count % 8) != 0 {
                plainIndex.append(0)
            }
            // Deterministic 80-byte key_source with both 40-byte limbs strictly < k_mix_rsa_mod.
            var keySource = [UInt8](repeating: 0, count: 80)
            for idx in 0..<36 {
                keySource[idx] = UInt8((idx * 7 + 3) & 0xFF)
                keySource[40 + idx] = UInt8((idx * 11 + 5) & 0xFF)
            }
            archive.append(contentsOf: keySource)

            var encHeader = [UInt8](repeating: 0, count: plainIndex.count)
            plainIndex.withUnsafeBytes { plainRaw in
                guard let plainPtr = plainRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return
                }
                ra2_mix_encrypt_header(keySource, plainPtr, UInt64(plainIndex.count), &encHeader)
            }
            archive.append(contentsOf: encHeader)
        } else {
            archive.append(plainIndex)
        }

        archive.append(body)
        if includeSHA1Flag {
            // Append 20-byte trailer placeholder matching flags & 0x00010000 archives.
            archive.append(Data(repeating: 0xA5, count: 20))
        }
        return archive
    }

    private static func appendLE16(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendLE32(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 24) & 0xFF))
    }
}

/// Thread-safe cached catalog for official MIX multiplayer maps, MIX map byte extraction,
/// and `spawner.xdp` automatic assembly across one or more asset directories.
final class RA2MixCatalog {
    static let shared = RA2MixCatalog()

    /// Official English titles for PKT `Description=` CSF keys that lack an adjacent `;Comment`
    /// line in `missionsmd.pkt` or `missions.pkt` (ensuring 100% pure English titles even on
    /// Chinese/localized game installations where `ra2md.csf` / `ra2.csf` contain CJK text).
    static let officialEnglishMapNamesByCSFKey: [String: String] = [
        "name:between": "The Hills Have Eyes",
        "name:2xtrble": "Double Trouble",
        "name:dryheat": "Dry Heat",
        "name:4crners": "Four Corners",
        "name:oades": "Isle of Oades",
        "name:week74": "No Rest for the Wicked",
        "name:offdef": "Offense Defense",
        "name:ottersrevenge": "Otter's Revenge",
        "name:arena33": "Arena 33 Forever",
        "name:eastvsbest": "East vs. Best",
        "name:monvalley": "Monument Valley",
        "name:sedonapass": "Sedona Pass",
        "name:tourofegypt": "Tour of Egypt",
        "name:trailerpark": "Trailer Park",
        "name:valgirl": "Death Valley Girl",
        "name:topothehill": "Top o' the Hill",
        "name:week76": "Amazon 01",
        "name:turfwar": "Turf War",
        "name:week60": "Territorial Imperative",
        "desc:c1m1": "Allied Co-op 1: Time Lapse",
        "desc:c1m2": "Allied Co-op 2: Hollywood and Vain",
        "desc:c1m3": "Allied Co-op 3: Power Play",
        "desc:c1m4": "RA2 Allied Co-op 4",
        "desc:c1m5": "RA2 Allied Co-op 5",
        "desc:c2m1": "Soviet Co-op 1: Time Shift",
        "desc:c2m2": "Soviet Co-op 2: Deja Vu",
        "desc:c2m3": "Soviet Co-op 3: Brain Wash",
        "desc:c2m4": "RA2 Soviet Co-op 4",
        "desc:c2m5": "RA2 Soviet Co-op 5",
        "desc:c3m1": "Yuri Co-op 1: Tomb Raided",
        "desc:c3m2": "Yuri Co-op 2: Clonehenge",
        "desc:c3m3": "Yuri Co-op 3: Operation Big Brain",
        "desc:c3m4": "RA2 Campaign Co-op 3-4",
        "desc:c3m5": "RA2 Campaign Co-op 3-5",
        "desc:c4m1": "World Co-op: Monster Movie",
        "desc:c4m2": "RA2 Campaign Co-op 4-2",
        "desc:c4m3": "RA2 Campaign Co-op 4-3",
        "desc:c4m4": "RA2 Campaign Co-op 4-4",
        "desc:c4m5": "RA2 Campaign Co-op 4-5",
        "desc:c5m1": "RA2 Campaign Co-op 5-1",
        "desc:c5m2": "RA2 Campaign Co-op 5-2",
        "desc:c5m3": "RA2 Campaign Co-op 5-3",
        "desc:c5m4": "RA2 Campaign Co-op 5-4",
        "desc:c5m5": "RA2 Campaign Co-op 5-5"
    ]

    private struct CachedDirectoryState {
        let signature: String
        let mapArchives: [RA2MixArchiveHandle]
        let officialMaps: [RA2LobbyMapItem]
        let assembledSpawnerXDP: Data?
    }

    private struct ParsedPKT {
        var orderedMapKeys: [String] = []
        var sectionComments: [String: String] = [:]
        var sectionValues: [String: [String: String]] = [:]
    }

    private let lock = NSLock()
    private var cachedState: CachedDirectoryState?

    func clearCache() {
        lock.lock()
        cachedState = nil
        lock.unlock()
    }

    /// Discovers all official multiplayer maps from `.mix` archives in `assetDirectories`.
    func officialMaps(in assetDirectories: [URL]) -> [RA2LobbyMapItem] {
        let state = resolveState(for: assetDirectories)
        return state.officialMaps
    }

    /// Extracts raw map bytes (`.map` / `.yrm`) from `.mix` archives in `assetDirectories`.
    func extractMapData(named mapName: String, in assetDirectories: [URL]) -> Data? {
        let trimmed = mapName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let state = resolveState(for: assetDirectories)

        var candidates: [String] = [trimmed]
        let low = trimmed.lowercased()
        if !low.hasSuffix(".map") && !low.hasSuffix(".yrm") && low != "mp.dat" {
            candidates.append("\(trimmed).map")
            candidates.append("\(trimmed).yrm")
        }

        for candidate in candidates {
            for archive in state.mapArchives {
                if let data = archive.extractData(forFileName: candidate), !data.isEmpty {
                    return data
                }
            }
        }
        return nil
    }

    /// Extracts `rulesmd.ini` from `ra2md.mix -> localmd.mix` (or top-level `ra2md.mix`)
    /// in `assetDirectories` and assembles the 743,207-byte YR 1.001 `spawner.xdp`.
    func assembledSpawnerXDP(in assetDirectories: [URL]) -> Data? {
        let state = resolveState(for: assetDirectories)
        return state.assembledSpawnerXDP
    }

    /// Extracts a printable ASCII `[Basic] Name=` title (plus optional player range & game mode)
    /// from a loose custom `.map` or `.yrm` file without ever returning CJK/non-ASCII text.
    static func inspectLooseMapFile(at fileURL: URL, canonicalId: String) -> RA2LobbyMapItem {
        var displayTitle = canonicalId
        var minPlayers = 2
        var maxPlayers = 8
        var gameMode = "Custom"

        if let fh = try? FileHandle(forReadingFrom: fileURL) {
            defer { try? fh.close() }
            if let headData = try? fh.read(upToCount: 24 * 1024),
               let headText = String(data: headData, encoding: .isoLatin1)
            {
                var currentSection = ""
                var waypointCount = 0
                let lines = headText
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                for rawLine in lines {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.isEmpty || line.hasPrefix(";") { continue }
                    if line.hasPrefix("["), let close = line.firstIndex(of: "]") {
                        currentSection = line[line.index(after: line.startIndex)..<close]
                            .trimmingCharacters(in: .whitespaces)
                            .lowercased()
                        continue
                    }
                    guard let eq = line.firstIndex(of: "=") else { continue }
                    let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                    let rawVal = line[line.index(after: eq)...]
                        .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                        .first
                        .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""

                    if currentSection == "basic" {
                        if key == "name", isPrintableASCII(rawVal), !rawVal.isEmpty {
                            displayTitle = rawVal
                        } else if key == "minplayer", let v = Int(rawVal), v >= 1 && v <= 8 {
                            minPlayers = v
                        } else if key == "maxplayer", let v = Int(rawVal), v >= 1 && v <= 8 {
                            maxPlayers = v
                        } else if key == "gamemode", isPrintableASCII(rawVal), !rawVal.isEmpty {
                            gameMode = formatGameModes(rawVal)
                        }
                    } else if currentSection == "waypoints" {
                        if let wpNum = Int(key), wpNum >= 0 && wpNum <= 7 {
                            waypointCount += 1
                        }
                    }
                }
                if waypointCount >= 2 && maxPlayers == 8 {
                    maxPlayers = min(8, waypointCount)
                }
            }
        }

        if maxPlayers < minPlayers {
            maxPlayers = minPlayers
        }
        return RA2LobbyMapItem(
            id: canonicalId,
            label: displayTitle,
            minPlayers: minPlayers,
            maxPlayers: maxPlayers,
            gameMode: gameMode,
            isClassicRA2: false,
            sourceArchive: nil,
            filePath: fileURL.path
        )
    }

    // MARK: - Internal Resolution & PKT Parsing

    private func resolveState(for assetDirectories: [URL]) -> CachedDirectoryState {
        let mixNames = [
            "ra2md.mix",
            "ra2.mix",
            "langmd.mix",
            "language.mix",
            "multimd.mix",
            "multi.mix",
            "expandspawn06.mix"
        ]
        var locatedFiles: [(lowerName: String, url: URL, size: UInt64, mtime: TimeInterval)] = []
        var seenPaths: Set<String> = []

        for dir in assetDirectories {
            let stdDir = dir.standardizedFileURL
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: stdDir.path) else {
                continue
            }
            for entry in entries.sorted() {
                let low = entry.lowercased()
                let isTargetMix = mixNames.contains(low) || (low.hasPrefix("expand") && low.hasSuffix(".mix"))
                guard isTargetMix else { continue }
                let fullURL = stdDir.appendingPathComponent(entry)
                let stdPath = fullURL.path
                guard !seenPaths.contains(stdPath),
                      let attrs = try? FileManager.default.attributesOfItem(atPath: stdPath),
                      (attrs[.type] as? FileAttributeType) == .typeRegular,
                      let fsize = (attrs[.size] as? NSNumber)?.uint64Value,
                      fsize >= 6
                else {
                    continue
                }
                seenPaths.insert(stdPath)
                let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                locatedFiles.append((low, fullURL, fsize, mtime))
            }
        }

        let signature = locatedFiles
            .map { "\($0.url.path)|\($0.size)|\(Int64($0.mtime * 1000))" }
            .joined(separator: ";")

        lock.lock()
        if let existing = cachedState, existing.signature == signature {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let built = buildDirectoryState(signature: signature, locatedFiles: locatedFiles)

        lock.lock()
        cachedState = built
        lock.unlock()
        return built
    }

    private func buildDirectoryState(
        signature: String,
        locatedFiles: [(lowerName: String, url: URL, size: UInt64, mtime: TimeInterval)]
    ) -> CachedDirectoryState {
        var handlesByLowerName: [String: RA2MixArchiveHandle] = [:]
        var expandHandles: [RA2MixArchiveHandle] = []

        for item in locatedFiles {
            guard let handle = RA2MixArchiveHandle.open(fileURL: item.url) else { continue }
            if handlesByLowerName[item.lowerName] == nil {
                handlesByLowerName[item.lowerName] = handle
            }
            if item.lowerName.hasPrefix("expand") && item.lowerName.hasSuffix(".mix") {
                expandHandles.append(handle)
            }
        }

        // 1. Assemble YR 1.001 spawner.xdp from ra2md.mix -> localmd.mix -> rulesmd.ini (or top-level rulesmd.ini)
        var assembledXDP: Data?
        if let ra2md = handlesByLowerName["ra2md.mix"] {
            let rulesData: Data?
            if let localmd = ra2md.openNestedArchive(named: "localmd.mix"),
               let nestedRules = localmd.extractData(forFileName: "rulesmd.ini")
            {
                rulesData = nestedRules
            } else {
                rulesData = ra2md.extractData(forFileName: "rulesmd.ini")
            }
            if let rawRules = rulesData {
                assembledXDP = RA2SpawnerXDPAssembler.assembleYR1001SpawnerXDP(fromRulesMD: rawRules)
            }
        }

        // 2. Collect map archive search chain (`multimd.mix`, `expand*.mix`, `multi.mix`)
        var mapArchives: [RA2MixArchiveHandle] = []
        let multimdHandle = handlesByLowerName["multimd.mix"]
        let multiHandle = handlesByLowerName["multi.mix"]
        if let h = multimdHandle { mapArchives.append(h) }
        for h in expandHandles where !mapArchives.contains(where: { $0.fileURL == h.fileURL }) {
            mapArchives.append(h)
        }
        if let h = multiHandle { mapArchives.append(h) }

        // 3. Extract `missionsmd.pkt` (YR) and `missions.pkt` (Classic RA2)
        var missionsMDText: String?
        if let langmd = handlesByLowerName["langmd.mix"],
           let pktData = langmd.extractData(forFileName: "missionsmd.pkt")
        {
            missionsMDText = String(data: pktData, encoding: .isoLatin1)
        } else if let ra2md = handlesByLowerName["ra2md.mix"] {
            if let localmd = ra2md.openNestedArchive(named: "localmd.mix"),
               let pktData = localmd.extractData(forFileName: "missionsmd.pkt")
            {
                missionsMDText = String(data: pktData, encoding: .isoLatin1)
            } else if let pktData = ra2md.extractData(forFileName: "missionsmd.pkt") {
                missionsMDText = String(data: pktData, encoding: .isoLatin1)
            }
        }

        var missionsRA2Text: String?
        if let ra2 = handlesByLowerName["ra2.mix"] {
            if let local = ra2.openNestedArchive(named: "local.mix"),
               let pktData = local.extractData(forFileName: "missions.pkt")
            {
                missionsRA2Text = String(data: pktData, encoding: .isoLatin1)
            } else if let pktData = ra2.extractData(forFileName: "missions.pkt") {
                missionsRA2Text = String(data: pktData, encoding: .isoLatin1)
            }
        } else if let language = handlesByLowerName["language.mix"],
                  let pktData = language.extractData(forFileName: "missions.pkt")
        {
            missionsRA2Text = String(data: pktData, encoding: .isoLatin1)
        }

        let yrPKT = missionsMDText.map { Self.parsePKT($0) } ?? ParsedPKT()
        let ra2PKT = missionsRA2Text.map { Self.parsePKT($0) } ?? ParsedPKT()

        // Cross-section Description= tag -> pure-English comment dictionary
        var descriptionToEnglishTitle = Self.officialEnglishMapNamesByCSFKey
        for pkt in [yrPKT, ra2PKT] {
            for (secKey, commentTitle) in pkt.sectionComments {
                if let descTag = pkt.sectionValues[secKey.lowercased()]?["description"]?.lowercased(),
                   !descTag.isEmpty,
                   descriptionToEnglishTitle[descTag] == nil
                {
                    descriptionToEnglishTitle[descTag] = commentTitle
                }
            }
        }

        var yrPvPMaps: [RA2LobbyMapItem] = []
        var yrCoopMaps: [RA2LobbyMapItem] = []
        var ra2PvPMaps: [RA2LobbyMapItem] = []
        var ra2CoopMaps: [RA2LobbyMapItem] = []
        var seenMapFileLower: Set<String> = []

        func appendMaps(from pkt: ParsedPKT, defaultClassic: Bool) {
            for rawKey in pkt.orderedMapKeys {
                let mapKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !mapKey.isEmpty else { continue }
                let fileName = mapKey.lowercased().hasSuffix(".map") ? mapKey : "\(mapKey).map"
                let dedup = fileName.lowercased()
                guard !seenMapFileLower.contains(dedup) else { continue }

                var sourceArchiveName: String?
                var isClassic = defaultClassic
                if let yrArch = multimdHandle, yrArch.contains(fileName: fileName) {
                    sourceArchiveName = "multimd.mix"
                    isClassic = false
                } else if let expArch = expandHandles.first(where: { $0.contains(fileName: fileName) }) {
                    sourceArchiveName = expArch.archiveName
                    isClassic = false
                } else if let ra2Arch = multiHandle, ra2Arch.contains(fileName: fileName) {
                    sourceArchiveName = "multi.mix"
                    isClassic = true
                }
                guard let confirmedSource = sourceArchiveName else { continue }
                seenMapFileLower.insert(dedup)

                let kv = pkt.sectionValues[mapKey.lowercased()] ?? [:]
                let minP = max(1, Int(kv["minplayers"] ?? "2") ?? 2)
                let maxP = max(minP, min(8, Int(kv["maxplayers"] ?? "8") ?? 8))
                let rawModes = kv["gamemode"] ?? "standard"
                let formattedModes = Self.formatGameModes(rawModes)
                let isCoop = rawModes.lowercased().contains("cooperative")
                let isMegawealthOnly = (rawModes.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "megawealth")

                var englishTitle = pkt.sectionComments[mapKey]
                if englishTitle == nil,
                   let descTag = kv["description"]?.lowercased(),
                   let mapped = descriptionToEnglishTitle[descTag]
                {
                    englishTitle = mapped
                }
                var finalTitle = englishTitle ?? Self.humanizeMapKey(mapKey)
                if !Self.isPrintableASCII(finalTitle) || finalTitle.isEmpty {
                    finalTitle = Self.humanizeMapKey(mapKey)
                }
                if isMegawealthOnly && !finalTitle.lowercased().contains("megawealth") {
                    finalTitle += " (Megawealth)"
                }

                let item = RA2LobbyMapItem(
                    id: fileName,
                    label: finalTitle,
                    minPlayers: minP,
                    maxPlayers: maxP,
                    gameMode: formattedModes,
                    isClassicRA2: isClassic,
                    sourceArchive: confirmedSource,
                    filePath: nil
                )
                if isClassic {
                    if isCoop { ra2CoopMaps.append(item) } else { ra2PvPMaps.append(item) }
                } else {
                    if isCoop { yrCoopMaps.append(item) } else { yrPvPMaps.append(item) }
                }
            }
        }

        appendMaps(from: yrPKT, defaultClassic: false)
        appendMaps(from: ra2PKT, defaultClassic: true)

        let combinedMaps = yrPvPMaps + yrCoopMaps + ra2PvPMaps + ra2CoopMaps
        return CachedDirectoryState(
            signature: signature,
            mapArchives: mapArchives,
            officialMaps: combinedMaps,
            assembledSpawnerXDP: assembledXDP
        )
    }

    private static func parsePKT(_ text: String) -> ParsedPKT {
        var out = ParsedPKT()
        var pendingComment: String?
        var currentSection: String?

        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                pendingComment = nil
                continue
            }
            if trimmed.hasPrefix(";") {
                var body = trimmed.drop(while: { $0 == ";" }).trimmingCharacters(in: .whitespaces)
                if !body.isEmpty && !body.uppercased().hasPrefix("NOTE") {
                    // Strip trailing `[XMP29U2]` key annotation if present
                    if body.hasSuffix("]"), let openBracket = body.lastIndex(of: "[") {
                        body = body[..<openBracket].trimmingCharacters(in: .whitespaces)
                    }
                    if isPrintableASCII(body) && !body.isEmpty {
                        pendingComment = body
                    }
                }
                continue
            }
            if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
                let secName = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]
                    .trimmingCharacters(in: .whitespaces)
                currentSection = secName
                if let comment = pendingComment, !secName.isEmpty {
                    out.sectionComments[secName] = comment
                }
                pendingComment = nil
                continue
            }

            pendingComment = nil
            guard let sec = currentSection, let eqIdx = trimmed.firstIndex(of: "=") else {
                continue
            }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            let rawVal = trimmed[trimmed.index(after: eqIdx)...]
                .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                .first
                .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""

            if sec.lowercased() == "multimaps" {
                if !rawVal.isEmpty {
                    out.orderedMapKeys.append(rawVal)
                }
            } else {
                out.sectionValues[sec.lowercased(), default: [:]][key.lowercased()] = rawVal
            }
        }
        return out
    }

    private static func formatGameModes(_ raw: String) -> String {
        let parts = raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return "Standard" }

        let mapped: [String] = parts.map { token in
            switch token {
            case "standard": return "Standard"
            case "meatgrind": return "Meatgrind"
            case "navalwar": return "Naval War"
            case "nukewar": return "Nuke War"
            case "airwar": return "Air War"
            case "megawealth": return "Megawealth"
            case "duel": return "Duel"
            case "teamgame": return "Team Game"
            case "cooperative": return "Cooperative"
            case "freeforall": return "Free For All"
            case "landrush": return "Land Rush"
            default:
                return token.prefix(1).uppercased() + token.dropFirst()
            }
        }
        return mapped.joined(separator: ", ")
    }

    private static func humanizeMapKey(_ rawKey: String) -> String {
        var clean = rawKey
        if clean.lowercased().hasSuffix(".map") || clean.lowercased().hasSuffix(".yrm") {
            clean = String(clean.dropLast(4))
        }
        let filtered = clean.unicodeScalars.filter { $0.value >= 0x20 && $0.value <= 0x7E }
        let ascii = String(String.UnicodeScalarView(filtered))
        return ascii.isEmpty ? "Multiplayer Map" : ascii
    }

    private static func isPrintableASCII(_ text: String) -> Bool {
        for b in text.utf8 {
            if b < 0x20 || b > 0x7E {
                return false
            }
        }
        return true
    }
}
