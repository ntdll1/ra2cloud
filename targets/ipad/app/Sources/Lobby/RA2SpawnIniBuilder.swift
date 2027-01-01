import Foundation

/// Generates per-player `spawn.ini` files aligned with `gamemd-spawn.exe` `Assign_Houses`
/// (`0x00687f10`) and `SpawnLocations` (`0x00b7eb70`), matching `build_room_spawn_inis` in
/// `lobby/lan_lobby.py` and `docs/ipad-lan-lobby-protocol.md` Section 4.
enum RA2SpawnIniBuilder {
    static let baseGamePort: Int = 28581
    static let allyKeys: [String] = [
        "HouseAllyOne",
        "HouseAllyTwo",
        "HouseAllyThree",
        "HouseAllyFour",
        "HouseAllyFive",
        "HouseAllySix",
        "HouseAllySeven"
    ]

    struct Spec {
        var slots: [RA2RoomSlot]
        var settings: RA2RoomMatchSettings
        var networkMode: RA2LobbyNetworkMode
        var tunnelIP: String
        var tunnelPort: Int32 = 50000
        var seed: Int? = nil
        var gameId: Int? = nil
    }

    struct PeerSummary: Equatable {
        let name: String
        let ip: String
        let port: Int
    }

    struct PlayerEntry: Equatable {
        let clientId: String
        let name: String
        let port: Int
        let spawnIni: String
        let lanIP: String
        let others: [PeerSummary]
        let tunnel: String
        let tunnelIPFormat: String
    }

    struct BuildResult: Equatable {
        let entries: [PlayerEntry]
        let seed: Int
        let gameId: Int
        let humanCount: Int
        let aiCount: Int
    }

    private struct NormalizedHouse {
        let isHuman: Bool
        let clientId: String
        let name: String
        let side: Int
        let color: Int
        let pos: String
        let team: Int
        let port: Int
        let lanIP: String
        let tunnelIPFormat: String
        let difficulty: Int
    }

    /// Strips any character outside `[A-Za-z0-9_-]`, applies fallback if empty, and caps to 16 chars.
    static func sanitizePlayerName(_ raw: String?, fallback: String) -> String {
        let input = raw ?? ""
        var allowed = [UInt8]()
        allowed.reserveCapacity(16)
        for b in input.utf8 {
            let isUpper = (b >= 0x41 && b <= 0x5A)
            let isLower = (b >= 0x61 && b <= 0x7A)
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isDashOrUnder = (b == 0x2D || b == 0x5F)
            if isUpper || isLower || isDigit || isDashOrUnder {
                allowed.append(b)
            }
        }
        let cleaned = String(bytes: allowed, encoding: .ascii) ?? ""
        let chosen = cleaned.isEmpty ? fallback : cleaned
        return String(chosen.prefix(16))
    }

    /// Converts dotted IPv4 (`192.168.1.190`) to big-endian unsigned 32-bit decimal string (`"3232235966"`),
    /// required by Windows `Binkw64.dll` in `[Tunnel] Ip=`.
    static func dottedIPv4ToUInt32Decimal(_ ip: String) -> String? {
        guard let octets = RA2LANInterfaceEnumerator.parseIPv4Octets(ip) else {
            return nil
        }
        let val = RA2LANInterfaceEnumerator.octetsToUInt32(octets)
        return String(val)
    }

    static func isValidDirectIPv4(_ ip: String) -> Bool {
        guard let octets = RA2LANInterfaceEnumerator.parseIPv4Octets(ip) else {
            return false
        }
        return !(octets.0 == 0 && octets.1 == 0 && octets.2 == 0 && octets.3 == 0)
    }

    static func buildRoomSpawnInis(_ spec: Spec) throws -> BuildResult {
        var humans: [RA2RoomSlot] = []
        var ais: [RA2RoomSlot] = []
        var seenClients: Set<String> = []

        for slot in spec.slots {
            switch slot.kind {
            case .empty, .closed:
                continue
            case .human:
                let cid = (slot.clientId ?? "__default__").trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedCid = cid.isEmpty ? "__default__" : cid
                if resolvedCid != "__default__" {
                    if seenClients.contains(resolvedCid) {
                        throw RA2LobbyError.invalidConfiguration("Player \(resolvedCid) cannot occupy multiple slots.")
                    }
                    seenClients.insert(resolvedCid)
                }
                humans.append(slot)
            case .ai:
                ais.append(slot)
            }
        }

        let nHumans = humans.count
        let nAIs = ais.count
        if nHumans < 1 {
            throw RA2LobbyError.invalidConfiguration("At least 1 human player is required in the room.")
        }
        if nHumans + nAIs < 2 {
            throw RA2LobbyError.invalidConfiguration("At least 2 participants (human or AI) are required to start a match.")
        }
        if nHumans + nAIs > 8 {
            throw RA2LobbyError.invalidConfiguration("Total participants (human + AI) cannot exceed 8.")
        }

        let tunnelIP = spec.tunnelIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let tunnelPort = Int(spec.tunnelPort)
        if nHumans >= 2 && spec.networkMode == .tunnel {
            if tunnelIP.isEmpty {
                throw RA2LobbyError.invalidConfiguration("UDP Relay mode requires a valid host IPv4 address.")
            }
            if tunnelPort < 1 || tunnelPort > 65535 {
                throw RA2LobbyError.invalidConfiguration("UDP Relay port must be between 1 and 65535.")
            }
        }

        let seed = spec.seed ?? Int.random(in: 10_000...999_999)
        let gameId = spec.gameId ?? Int.random(in: 10_000_000...99_999_999)
        let unitCount = min(max(spec.settings.unitCount, 0), 10)
        let credits = min(max(spec.settings.credits, 0), 100_000)
        let gameSpeed = min(max(spec.settings.gameSpeed, 0), 6)
        let rules = spec.settings.rules

        func tf(_ v: Bool) -> String { v ? "True" : "False" }
        func yn(_ v: Bool) -> String { v ? "Yes" : "No" }

        let aiRequestedColors = Set(ais.compactMap { (0...7).contains($0.color) ? $0.color : nil })
        var usedHumanColors: Set<Int> = []

        func normalizeSpawnSide(_ side: Int) -> Int {
            if RA2LobbyCatalog.isRandomSide(side) { return 0 }
            if side == RA2LobbyCatalog.randomAlliesSideId { return 1 }
            if side == RA2LobbyCatalog.randomSovietSideId { return 8 }
            if side == RA2LobbyCatalog.spectatorSideId { return 1 }
            return min(max(side, 0), 10)
        }

        var normHumans: [NormalizedHouse] = []
        normHumans.reserveCapacity(nHumans)
        for (idx, h) in humans.enumerated() {
            let cidRaw = (h.clientId ?? "__default__").trimmingCharacters(in: .whitespacesAndNewlines)
            let cid = cidRaw.isEmpty ? "__default__" : cidRaw
            let platLower = (h.platform ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let explicitFmt = (h.tunnelIPFormat ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let fmt: String
            if explicitFmt == "uint32" || explicitFmt == "dotted" {
                fmt = explicitFmt
            } else if platLower == "win" || platLower == "windows" || cid.lowercased().hasPrefix("win") {
                fmt = "uint32"
            } else {
                fmt = "dotted"
            }

            // gamemd-spawn.exe Assign_Houses sorts all human houses strictly ascending (<) by Color (0..7)
            // without swapping ties, so human players must carry distinct resolved colors in 0..7.
            let hasExplicitColor = (0...7).contains(h.color)
            let rawColor = hasExplicitColor ? h.color : 0
            let resolvedColor: Int
            if hasExplicitColor && !usedHumanColors.contains(rawColor) {
                resolvedColor = rawColor
            } else if let freeNonAIColor = (0..<8).first(where: { !usedHumanColors.contains($0) && !aiRequestedColors.contains($0) }) {
                resolvedColor = freeNonAIColor
            } else if let freeHumanColor = (0..<8).first(where: { !usedHumanColors.contains($0) }) {
                resolvedColor = freeHumanColor
            } else {
                resolvedColor = rawColor
            }
            usedHumanColors.insert(resolvedColor)

            normHumans.append(NormalizedHouse(
                isHuman: true,
                clientId: cid,
                name: sanitizePlayerName(h.name, fallback: "Player\(idx + 1)"),
                side: normalizeSpawnSide(h.side),
                color: resolvedColor,
                pos: RA2RoomSlot.normalizePos(h.pos),
                team: min(max(h.team, 0), 4),
                port: baseGamePort + idx,
                lanIP: (h.lanIP ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                tunnelIPFormat: fmt,
                difficulty: 1
            ))
        }

        var usedAIColors = usedHumanColors
        var normAIs: [NormalizedHouse] = []
        normAIs.reserveCapacity(nAIs)
        for a in ais {
            let resolvedAIColor: Int
            if (0...7).contains(a.color) {
                resolvedAIColor = a.color
            } else if let freeColor = (0..<8).first(where: { !usedAIColors.contains($0) }) {
                resolvedAIColor = freeColor
            } else {
                resolvedAIColor = 0
            }
            usedAIColors.insert(resolvedAIColor)
            normAIs.append(NormalizedHouse(
                isHuman: false,
                clientId: "",
                name: "",
                side: normalizeSpawnSide(a.side),
                color: resolvedAIColor,
                pos: RA2RoomSlot.normalizePos(a.pos),
                team: min(max(a.team, 0), 4),
                port: 0,
                lanIP: "",
                tunnelIPFormat: "dotted",
                difficulty: min(max(a.difficulty ?? 1, 0), 2)
            ))
        }

        var seenExplicitPositions: Set<String> = []
        for house in (normHumans + normAIs) where !house.pos.isEmpty {
            if seenExplicitPositions.contains(house.pos) {
                let displayPos = (Int(house.pos) ?? 0) + 1
                throw RA2LobbyError.invalidConfiguration(
                    "Duplicate starting position \(displayPos) selected by multiple participants."
                )
            }
            seenExplicitPositions.insert(house.pos)
        }

        let isDirect = (spec.networkMode == .direct && nHumans >= 2)
        if isDirect {
            for h in normHumans {
                if !isValidDirectIPv4(h.lanIP) {
                    throw RA2LobbyError.invalidConfiguration(
                        "LAN Direct mode requires a valid IPv4 address for player \(h.name) (\(h.clientId))."
                    )
                }
            }
        }

        // Global perspective-independent engine House order:
        // Houses[0..<nHumans] = all humans sorted by resolved Color ascending (0..7)
        // Houses[nHumans..<nHumans+nAIs] = all AIs in room slot / [HouseCountries] Multi order
        let orderedHumans = normHumans.sorted { $0.color < $1.color }
        let orderedHouses = orderedHumans + normAIs

        var sharedHouseSectionLines: [String] = []
        if nAIs > 0 {
            sharedHouseSectionLines += ["", "[HouseHandicaps]"]
            for (aidx, ai) in normAIs.enumerated() {
                sharedHouseSectionLines.append("Multi\(nHumans + 1 + aidx)=\(ai.difficulty)")
            }
            sharedHouseSectionLines += ["", "[HouseCountries]"]
            for (aidx, ai) in normAIs.enumerated() {
                sharedHouseSectionLines.append("Multi\(nHumans + 1 + aidx)=\(ai.side)")
            }
            sharedHouseSectionLines += ["", "[HouseColors]"]
            for (aidx, ai) in normAIs.enumerated() {
                sharedHouseSectionLines.append("Multi\(nHumans + 1 + aidx)=\(ai.color)")
            }
        }

        for (hidx, house) in orderedHouses.enumerated() where house.team > 0 {
            let allyIndices = orderedHouses.enumerated().compactMap { (oidx, other) -> Int? in
                (oidx != hidx && other.team == house.team) ? oidx : nil
            }
            if !allyIndices.isEmpty {
                sharedHouseSectionLines += ["", "[Multi\(hidx + 1)_Alliances]"]
                for (k, aindex) in allyIndices.prefix(allyKeys.count).enumerated() {
                    sharedHouseSectionLines.append("\(allyKeys[k])=\(aindex)")
                }
            }
        }

        // Random/unassigned houses MUST omit their MultiX key in [SpawnLocations] so
        // CCINIClass::GetInt("SpawnLocations", "Multi%d", -2) preserves default -2.
        var spawnLocationEntries: [String] = []
        for (hidx, house) in orderedHouses.enumerated() where !house.pos.isEmpty {
            spawnLocationEntries.append("Multi\(hidx + 1)=\(house.pos)")
        }
        if !spawnLocationEntries.isEmpty {
            sharedHouseSectionLines += ["", "[SpawnLocations]"] + spawnLocationEntries
        }

        var entries: [PlayerEntry] = []
        entries.reserveCapacity(nHumans)

        for (myIdx, me) in normHumans.enumerated() {
            let others = normHumans.enumerated().compactMap { $0.offset == myIdx ? nil : $0.element }

            var lines: [String] = [
                "[Settings]",
                "Name=\(me.name)",
                "Scenario=mp.dat",
                "PlayerCount=\(nHumans)",
                "Side=\(me.side)",
                "IsSpectator=False",
                "Color=\(me.color)",
                "AIPlayers=\(nAIs)",
                "Seed=\(seed)",
                "Ra2Mode=\(tf(rules.ra2Mode))",
                "ShortGame=\(tf(rules.shortGame))",
                "Crates=\(tf(spec.settings.crates))",
                "BuildOffAlly=\(tf(rules.buildOffAlly))",
                "Superweapons=\(tf(spec.settings.superweapons))",
                "MCVRedeploy=\(tf(rules.mcvRedeploy))",
                "MultiEngineer=\(tf(rules.multiEngineer))",
                "BridgeDestroy=\(tf(rules.bridgeDestroy))",
                "AlliesAllowed=\(tf(rules.alliesAllowed))",
                "Credits=\(credits)",
                "UnitCount=\(unitCount)",
                "GameSpeed=\(gameSpeed)",
                "GameMode=1",
                "Bases=\(yn(rules.bases))",
                "FogOfWar=\(yn(rules.fogOfWar))",
                "SidebarHack=Yes",
                "AttackNeutralUnits=\(yn(rules.attackNeutralUnits))",
                "ConnTimeout=600",
                "ReconnectTimeout=400",
                "disable_reconn=True",
                "clicks=10",
                "quick_match=False",
                "fix_bug=False",
                "AST=False",
                "GameID=\(gameId)",
                "UU=63443",
                "block_t=false",
                "sss=True",
                "ss=True",
                "Protocol=1",
                "DisableChat=\(tf(rules.disableChat))",
                "Port=\(me.port)",
                "game_version=0",
                "ally_repair=false"
            ]

            for (offset, oh) in others.enumerated() {
                let oidx = offset + 1
                lines += [
                    "",
                    "[Other\(oidx)]",
                    "Name=\(oh.name)",
                    "Side=\(oh.side)",
                    "IsSpectator=False",
                    "Color=\(oh.color)",
                    "Ip=\(isDirect ? oh.lanIP : "0.0.0.0")",
                    "Port=\(oh.port)"
                ]
            }

            lines += sharedHouseSectionLines

            var tunnelIPWritten = tunnelIP
            var tunnelFmt = "dotted"
            if nHumans >= 2 && !isDirect {
                if me.tunnelIPFormat == "uint32",
                   let converted = dottedIPv4ToUInt32Decimal(tunnelIP)
                {
                    tunnelIPWritten = converted
                    tunnelFmt = "uint32"
                }
                lines += [
                    "",
                    "[Tunnel]",
                    "Ip=\(tunnelIPWritten)",
                    "Port=\(tunnelPort)"
                ]
            }

            let iniText = lines.joined(separator: "\r\n") + "\r\n"
            let peers = others.map {
                PeerSummary(name: $0.name, ip: isDirect ? $0.lanIP : "0.0.0.0", port: $0.port)
            }
            entries.append(PlayerEntry(
                clientId: me.clientId,
                name: me.name,
                port: me.port,
                spawnIni: iniText,
                lanIP: me.lanIP,
                others: peers,
                tunnel: (isDirect || nHumans < 2) ? "" : "\(tunnelIPWritten):\(tunnelPort)",
                tunnelIPFormat: (isDirect || nHumans < 2) ? "" : tunnelFmt
            ))
        }

        return BuildResult(
            entries: entries,
            seed: seed,
            gameId: gameId,
            humanCount: nHumans,
            aiCount: nAIs
        )
    }
}
