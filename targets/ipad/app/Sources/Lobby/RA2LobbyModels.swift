import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Constants, metadata tables, room snapshots, and local IPv4 enumerator shared by
/// the multi-adapter protocol stack and the native iPadOS Grouped Table lobby views.
/// Pure Foundation + POSIX so it compiles standalone under `swiftc` on macOS.
enum RA2LobbyCatalog {
    struct OptionItem: Equatable {
        let id: Int
        let name: String
    }

    struct ColorItem: Equatable {
        let id: Int
        let name: String
        let rgbHex: UInt32
    }

    struct RuleDescriptor: Equatable {
        let key: String
        let title: String
        let defaultValue: Bool
        let usesYesNo: Bool
    }

    static let randomAlliesSideId: Int = 21
    static let randomSovietSideId: Int = 22
    static let spectatorSideId: Int = 11

    static let randomColorId: Int = -1
    static let htWireRandomColorId: Int = 20
    static let randomColorItem = ColorItem(id: -1, name: "Random", rgbHex: 0x8E8E93)

    static let countries: [OptionItem] = [
        .init(id: 0, name: "Random"),
        .init(id: 1, name: "America"),
        .init(id: 2, name: "Korea"),
        .init(id: 3, name: "France"),
        .init(id: 4, name: "Germany"),
        .init(id: 5, name: "Great Britain"),
        .init(id: 6, name: "Libya"),
        .init(id: 7, name: "Iraq"),
        .init(id: 8, name: "Russia"),
        .init(id: 9, name: "Cuba"),
        .init(id: 10, name: "Yuri")
    ]

    static let htPlatformCountries: [OptionItem] = [
        .init(id: 0, name: "Random"),
        .init(id: randomAlliesSideId, name: "Random Allies"),
        .init(id: randomSovietSideId, name: "Random Soviet"),
        .init(id: 1, name: "America"),
        .init(id: 2, name: "Korea"),
        .init(id: 3, name: "France"),
        .init(id: 4, name: "Germany"),
        .init(id: 5, name: "Great Britain"),
        .init(id: 6, name: "Libya"),
        .init(id: 7, name: "Iraq"),
        .init(id: 8, name: "Russia"),
        .init(id: 9, name: "Cuba"),
        .init(id: 10, name: "Yuri"),
        .init(id: spectatorSideId, name: "Spectator")
    ]

    static let colors: [ColorItem] = [
        .init(id: 0, name: "Yellow", rgbHex: 0xF2CE2B),
        .init(id: 1, name: "Red", rgbHex: 0xE03636),
        .init(id: 2, name: "Blue", rgbHex: 0x3574E8),
        .init(id: 3, name: "Green", rgbHex: 0x32B850),
        .init(id: 4, name: "Orange", rgbHex: 0xEE8A24),
        .init(id: 5, name: "Sky Blue", rgbHex: 0x3CC4E8),
        .init(id: 6, name: "Purple", rgbHex: 0x9B4AE2),
        .init(id: 7, name: "Pink", rgbHex: 0xE868B8)
    ]

    static func isRandomSide(_ id: Int) -> Bool {
        id == 0 || id == 20
    }

    static func isRandomColor(_ id: Int) -> Bool {
        id < 0 || id == htWireRandomColorId
    }

    static func colorMenuOptions(includeRandom: Bool) -> [ColorItem] {
        includeRandom ? ([randomColorItem] + colors) : colors
    }

    static let aiDifficulties: [OptionItem] = [
        .init(id: 2, name: "Easy AI"),
        .init(id: 1, name: "Normal AI"),
        .init(id: 0, name: "Hard AI")
    ]

    static let teams: [OptionItem] = [
        .init(id: 0, name: "None"),
        .init(id: 1, name: "Team A"),
        .init(id: 2, name: "Team B"),
        .init(id: 3, name: "Team C"),
        .init(id: 4, name: "Team D")
    ]

    static let gameSpeeds: [OptionItem] = [
        .init(id: 0, name: "0 - Fastest (Uncapped)"),
        .init(id: 1, name: "1 - Default (62.5 FPS)"),
        .init(id: 2, name: "2 - Fast (31 FPS)"),
        .init(id: 3, name: "3 - Medium (21 FPS)"),
        .init(id: 4, name: "4 - Slow (16 FPS)")
    ]

    static let creditPresets: [Int] = [5000, 10000, 15000, 20000, 30000, 50000, 100000]

    static let defaultSlotSides: [Int] = [1, 8, 2, 3, 4, 5, 6, 7]
    static let defaultSlotColors: [Int] = [1, 2, 0, 3, 4, 5, 6, 7]

    /// All 13 room boolean options (2 top-level + 11 in `settings.rules`).
    static let allRuleDescriptors: [RuleDescriptor] = [
        .init(key: "Superweapons", title: "Superweapons", defaultValue: true, usesYesNo: false),
        .init(key: "Crates", title: "Crates", defaultValue: true, usesYesNo: false),
        .init(key: "ShortGame", title: "Short Game", defaultValue: true, usesYesNo: false),
        .init(key: "MCVRedeploy", title: "MCV Redeploys", defaultValue: true, usesYesNo: false),
        .init(key: "BuildOffAlly", title: "Build Off Ally", defaultValue: true, usesYesNo: false),
        .init(key: "MultiEngineer", title: "Multi Engineer", defaultValue: false, usesYesNo: false),
        .init(key: "BridgeDestroy", title: "Destroyable Bridges", defaultValue: true, usesYesNo: false),
        .init(key: "AlliesAllowed", title: "Alliances Allowed", defaultValue: true, usesYesNo: false),
        .init(key: "FogOfWar", title: "Fog of War", defaultValue: false, usesYesNo: true),
        .init(key: "Ra2Mode", title: "Classic RA2 Mode", defaultValue: false, usesYesNo: false),
        .init(key: "Bases", title: "Bases", defaultValue: true, usesYesNo: true),
        .init(key: "AttackNeutralUnits", title: "Attack Neutral Units", defaultValue: true, usesYesNo: true),
        .init(key: "DisableChat", title: "Disable Chat", defaultValue: false, usesYesNo: false)
    ]

    static func countryName(for id: Int) -> String {
        if isRandomSide(id) {
            return "Random"
        }
        switch id {
        case randomAlliesSideId:
            return "Random Allies"
        case randomSovietSideId:
            return "Random Soviet"
        case spectatorSideId:
            return "Spectator"
        default:
            return countries.first(where: { $0.id == id })?.name ?? "Side \(id)"
        }
    }

    static func colorItem(for id: Int) -> ColorItem {
        if isRandomColor(id) {
            return randomColorItem
        }
        return colors.first(where: { $0.id == id }) ?? colors[0]
    }

    static func aiDifficultyName(for id: Int) -> String {
        aiDifficulties.first(where: { $0.id == id })?.name ?? "AI"
    }

    static func teamName(for id: Int) -> String {
        teams.first(where: { $0.id == id })?.name ?? "None"
    }

    static func teamShortName(for id: Int) -> String {
        switch id {
        case 1: return "A"
        case 2: return "B"
        case 3: return "C"
        case 4: return "D"
        default: return "None"
        }
    }

    static func positionLabel(for pos: String) -> String {
        let trimmed = pos.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Random"
        }
        if let idx = Int(trimmed), idx >= 0 && idx <= 7 {
            return "\(idx + 1)"
        }
        return "Random"
    }

    static func gameSpeedName(for speed: Int) -> String {
        gameSpeeds.first(where: { $0.id == speed })?.name ?? "\(speed)"
    }
}

enum RA2LobbyRoomStatus: String, Equatable {
    case waiting = "waiting"
    case inGame = "in_game"

    var displayTitle: String {
        switch self {
        case .waiting: return "Waiting"
        case .inGame: return "In Game"
        }
    }
}

enum RA2LobbyNetworkMode: String, Equatable {
    case tunnel = "tunnel"
    case direct = "direct"

    var displayTitle: String {
        switch self {
        case .tunnel: return "UDP Relay"
        case .direct: return "LAN Direct"
        }
    }
}

struct RA2DiscoveredRoom: Equatable {
    var uniqueKey: String
    var adapterId: String
    var roomId: String
    var roomName: String
    var hostName: String
    var hostAddress: String
    var httpPort: Int32
    var useHTTPS: Bool
    var requiresToken: Bool
    var mapName: String
    var humanCount: Int
    var aiCount: Int
    var maxSlots: Int
    var status: RA2LobbyRoomStatus
    var rev: Int
    var discoverySource: String
    var lastSeen: Date

    var endpointDisplay: String {
        let scheme = useHTTPS ? "https" : "http"
        let hostText = RA2BridgeEndpointParser.formatAuthorityHost(hostAddress)
        if useHTTPS && httpPort == 443 {
            return "\(scheme)://\(hostText)"
        }
        return "\(scheme)://\(hostText):\(httpPort)"
    }
}

struct RA2LobbyMapItem: Equatable {
    var id: String
    var label: String
    var minPlayers: Int = 2
    var maxPlayers: Int = 8
    var gameMode: String = "standard"
    var isClassicRA2: Bool = false
    var sourceArchive: String? = nil
    var filePath: String? = nil

    var playerRangeText: String {
        if minPlayers > 0 && maxPlayers > 0 {
            return minPlayers == maxPlayers ? "\(maxPlayers)P" : "\(minPlayers)-\(maxPlayers)P"
        }
        return "2-8P"
    }

    var subtitleText: String {
        var parts: [String] = [playerRangeText]
        if !gameMode.isEmpty {
            parts.append(gameMode)
        }
        if let src = sourceArchive, !src.isEmpty {
            parts.append(src)
        } else if filePath != nil {
            parts.append("Custom File")
        }
        parts.append(id)
        return parts.joined(separator: " · ")
    }

    func toJSON() -> [String: Any] {
        return [
            "id": id,
            "label": label,
            "min_players": minPlayers,
            "max_players": maxPlayers,
            "game_mode": gameMode
        ]
    }

    static func fromJSON(_ dict: [String: Any]) -> RA2LobbyMapItem? {
        let id = (dict["id"] as? String) ?? (dict["path"] as? String) ?? (dict["name"] as? String) ?? ""
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return nil }
        let label = ((dict["label"] as? String) ?? trimmedId).trimmingCharacters(in: .whitespacesAndNewlines)
        let inferredCap = inferPlayerCapacity(fromMapIdentifierOrLabel: trimmedId)
            ?? inferPlayerCapacity(fromMapIdentifierOrLabel: label)
        let minP = (dict["min_players"] as? NSNumber)?.intValue ?? 2
        let maxP = (dict["max_players"] as? NSNumber)?.intValue ?? (inferredCap ?? 8)
        let gm = ((dict["game_mode"] as? String) ?? "standard").trimmingCharacters(in: .whitespacesAndNewlines)
        return RA2LobbyMapItem(
            id: trimmedId,
            label: label.isEmpty ? trimmedId : label,
            minPlayers: max(1, minP),
            maxPlayers: max(max(1, minP), maxP),
            gameMode: gm.isEmpty ? "standard" : gm,
            isClassicRA2: false,
            sourceArchive: nil,
            filePath: nil
        )
    }

    /// Infers map player capacity (2..8) from official RA2/YR filenames (`XMP08T2.map`, `MP03T4.yrm`)
    /// or bracketed display prefixes (`(2) The Alamo`, `[4] Tour of Egypt`) when explicit metadata is absent.
    static func inferPlayerCapacity(fromMapIdentifierOrLabel raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let chars = Array(trimmed)
        if chars.count >= 3,
           (chars[0] == "(" && chars[2] == ")") || (chars[0] == "[" && chars[2] == "]"),
           let n = chars[1].wholeNumberValue,
           (2...8).contains(n)
        {
            return n
        }

        let fileName = (trimmed as NSString).lastPathComponent
        let stem = (fileName as NSString).deletingPathExtension
        let stemBytes = Array(stem.utf8)
        if stemBytes.count >= 4 {
            let lastByte = stemBytes[stemBytes.count - 1]
            let prevByte = stemBytes[stemBytes.count - 2]
            let beforePrev = stemBytes[stemBytes.count - 3]
            let isT = (prevByte == 0x54 || prevByte == 0x74)
            let beforeIsDigit = (beforePrev >= 0x30 && beforePrev <= 0x39)
            if isT && beforeIsDigit && lastByte >= 0x32 && lastByte <= 0x38 {
                return Int(lastByte - 0x30)
            }
        }
        return nil
    }
}

/// 11 rule flags inside `settings.rules` (`Superweapons` and `Crates` sit on `RA2RoomMatchSettings`).
struct RA2RoomRules: Equatable {
    var shortGame: Bool = true
    var mcvRedeploy: Bool = true
    var buildOffAlly: Bool = true
    var multiEngineer: Bool = false
    var bridgeDestroy: Bool = true
    var alliesAllowed: Bool = true
    var fogOfWar: Bool = false
    var ra2Mode: Bool = false
    var bases: Bool = true
    var attackNeutralUnits: Bool = true
    var disableChat: Bool = false

    func toJSON() -> [String: Bool] {
        return [
            "ShortGame": shortGame,
            "MCVRedeploy": mcvRedeploy,
            "BuildOffAlly": buildOffAlly,
            "MultiEngineer": multiEngineer,
            "BridgeDestroy": bridgeDestroy,
            "AlliesAllowed": alliesAllowed,
            "FogOfWar": fogOfWar,
            "Ra2Mode": ra2Mode,
            "Bases": bases,
            "AttackNeutralUnits": attackNeutralUnits,
            "DisableChat": disableChat
        ]
    }

    static func fromJSON(_ dict: [String: Any]?) -> RA2RoomRules {
        var out = RA2RoomRules()
        guard let d = dict else { return out }
        if let v = d["ShortGame"] as? Bool { out.shortGame = v }
        if let v = d["MCVRedeploy"] as? Bool { out.mcvRedeploy = v }
        if let v = d["BuildOffAlly"] as? Bool { out.buildOffAlly = v }
        if let v = d["MultiEngineer"] as? Bool { out.multiEngineer = v }
        if let v = d["BridgeDestroy"] as? Bool { out.bridgeDestroy = v }
        if let v = d["AlliesAllowed"] as? Bool { out.alliesAllowed = v }
        if let v = d["FogOfWar"] as? Bool { out.fogOfWar = v }
        if let v = d["Ra2Mode"] as? Bool { out.ra2Mode = v }
        if let v = d["Bases"] as? Bool { out.bases = v }
        if let v = d["AttackNeutralUnits"] as? Bool { out.attackNeutralUnits = v }
        if let v = d["DisableChat"] as? Bool { out.disableChat = v }
        return out
    }
}

struct RA2RoomMatchSettings: Equatable {
    var mapName: String = "mp.dat"
    var unitCount: Int = 10
    var credits: Int = 10000
    var gameSpeed: Int = 1
    var superweapons: Bool = true
    var crates: Bool = true
    var rules: RA2RoomRules = RA2RoomRules()

    func ruleValue(forKey key: String) -> Bool {
        switch key {
        case "Superweapons": return superweapons
        case "Crates": return crates
        case "ShortGame": return rules.shortGame
        case "MCVRedeploy": return rules.mcvRedeploy
        case "BuildOffAlly": return rules.buildOffAlly
        case "MultiEngineer": return rules.multiEngineer
        case "BridgeDestroy": return rules.bridgeDestroy
        case "AlliesAllowed": return rules.alliesAllowed
        case "FogOfWar": return rules.fogOfWar
        case "Ra2Mode": return rules.ra2Mode
        case "Bases": return rules.bases
        case "AttackNeutralUnits": return rules.attackNeutralUnits
        case "DisableChat": return rules.disableChat
        default: return false
        }
    }

    mutating func setRuleValue(_ value: Bool, forKey key: String) {
        switch key {
        case "Superweapons": superweapons = value
        case "Crates": crates = value
        case "ShortGame": rules.shortGame = value
        case "MCVRedeploy": rules.mcvRedeploy = value
        case "BuildOffAlly": rules.buildOffAlly = value
        case "MultiEngineer": rules.multiEngineer = value
        case "BridgeDestroy": rules.bridgeDestroy = value
        case "AlliesAllowed": rules.alliesAllowed = value
        case "FogOfWar": rules.fogOfWar = value
        case "Ra2Mode": rules.ra2Mode = value
        case "Bases": rules.bases = value
        case "AttackNeutralUnits": rules.attackNeutralUnits = value
        case "DisableChat": rules.disableChat = value
        default: break
        }
    }

    func toJSON() -> [String: Any] {
        return [
            "map_name": mapName,
            "unit_count": min(max(unitCount, 0), 10),
            "credits": min(max(credits, 0), 100_000),
            "game_speed": min(max(gameSpeed, 0), 4),
            "superweapons": superweapons,
            "crates": crates,
            "rules": rules.toJSON()
        ]
    }

    static func fromJSON(_ dict: [String: Any]?) -> RA2RoomMatchSettings {
        var out = RA2RoomMatchSettings()
        guard let d = dict else { return out }
        if let m = d["map_name"] as? String, !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.mapName = m.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let u = (d["unit_count"] as? NSNumber)?.intValue {
            out.unitCount = min(max(u, 0), 10)
        }
        if let c = (d["credits"] as? NSNumber)?.intValue {
            out.credits = min(max(c, 0), 100_000)
        }
        if let s = (d["game_speed"] as? NSNumber)?.intValue {
            out.gameSpeed = min(max(s, 0), 4)
        }
        if let sw = d["superweapons"] as? Bool { out.superweapons = sw }
        if let cr = d["crates"] as? Bool { out.crates = cr }
        out.rules = RA2RoomRules.fromJSON(d["rules"] as? [String: Any])
        return out
    }
}

struct RA2RoomSlot: Equatable {
    enum Kind: String, Equatable {
        case empty = "empty"
        case closed = "closed"
        case human = "human"
        case ai = "ai"
    }

    var slot: Int
    var kind: Kind
    var clientId: String?
    var playerId: String?
    var name: String?
    var platform: String?
    var isHost: Bool
    var ready: Bool
    var autoReady: Bool
    var online: Bool
    var difficulty: Int?
    var side: Int
    var color: Int
    var pos: String
    var team: Int
    var lanIP: String?
    var tunnelIPFormat: String?

    static func emptySlot(number: Int) -> RA2RoomSlot {
        let idx = min(max(number - 1, 0), 7)
        return RA2RoomSlot(
            slot: idx + 1,
            kind: .empty,
            clientId: nil,
            playerId: nil,
            name: nil,
            platform: nil,
            isHost: false,
            ready: false,
            autoReady: false,
            online: false,
            difficulty: nil,
            side: RA2LobbyCatalog.defaultSlotSides[idx],
            color: RA2LobbyCatalog.defaultSlotColors[idx],
            pos: "",
            team: 0,
            lanIP: nil,
            tunnelIPFormat: nil
        )
    }

    static func closedSlot(number: Int) -> RA2RoomSlot {
        let idx = min(max(number - 1, 0), 7)
        return RA2RoomSlot(
            slot: idx + 1,
            kind: .closed,
            clientId: nil,
            playerId: nil,
            name: nil,
            platform: nil,
            isHost: false,
            ready: false,
            autoReady: false,
            online: false,
            difficulty: nil,
            side: RA2LobbyCatalog.defaultSlotSides[idx],
            color: RA2LobbyCatalog.defaultSlotColors[idx],
            pos: "",
            team: 0,
            lanIP: nil,
            tunnelIPFormat: nil
        )
    }

    static func aiSlot(number: Int, difficulty: Int = 2, side: Int? = nil, color: Int? = nil) -> RA2RoomSlot {
        let idx = min(max(number - 1, 0), 7)
        return RA2RoomSlot(
            slot: idx + 1,
            kind: .ai,
            clientId: nil,
            playerId: nil,
            name: nil,
            platform: nil,
            isHost: false,
            ready: true,
            autoReady: false,
            online: true,
            difficulty: min(max(difficulty, 0), 2),
            side: side ?? RA2LobbyCatalog.defaultSlotSides[idx],
            color: color ?? RA2LobbyCatalog.defaultSlotColors[idx],
            pos: "",
            team: 0,
            lanIP: nil,
            tunnelIPFormat: nil
        )
    }

    var platformBadgeText: String {
        guard kind == .human else { return "" }
        let p = (platform ?? "").lowercased()
        if p == "win" || p == "windows" { return "[Win]" }
        if p == "ipad" || p == "ios" { return "[iPad]" }
        if p == "linux" { return "[Linux]" }
        return "[PC]"
    }

    var statusDisplayText: String {
        switch kind {
        case .empty, .closed:
            return "-"
        case .ai:
            return "AI"
        case .human:
            if isHost { return "Host" }
            return ready ? "Ready" : "Not Ready"
        }
    }

    func toJSON() -> [String: Any] {
        var obj: [String: Any] = [
            "slot": slot,
            "kind": kind.rawValue,
            "side": side,
            "color": color,
            "pos": pos,
            "team": team
        ]
        switch kind {
        case .empty, .closed:
            break
        case .ai:
            obj["difficulty"] = difficulty ?? 2
        case .human:
            obj["client_id"] = clientId ?? ""
            obj["player_id"] = playerId ?? "P\(slot)"
            obj["name"] = name ?? "Player\(slot)"
            obj["platform"] = platform ?? "ipad"
            obj["is_host"] = isHost
            obj["ready"] = ready
            obj["auto_ready"] = autoReady
            obj["online"] = online
            if let ip = lanIP, !ip.isEmpty {
                obj["lan_ip"] = ip
            }
            if let fmt = tunnelIPFormat, !fmt.isEmpty {
                obj["tunnel_ip_format"] = fmt
            }
        }
        return obj
    }

    static func fromJSON(_ dict: [String: Any], fallbackSlot: Int) -> RA2RoomSlot {
        let slotNum = (dict["slot"] as? NSNumber)?.intValue ?? fallbackSlot
        let idx = min(max(slotNum - 1, 0), 7)
        let kindRaw = ((dict["kind"] as? String) ?? "empty").lowercased()
        let kind = Kind(rawValue: kindRaw) ?? .empty
        let side = (dict["side"] as? NSNumber)?.intValue ?? RA2LobbyCatalog.defaultSlotSides[idx]
        let color = (dict["color"] as? NSNumber)?.intValue ?? RA2LobbyCatalog.defaultSlotColors[idx]
        let pos: String
        if let pStr = dict["pos"] as? String {
            pos = Self.normalizePos(pStr)
        } else if let pNum = (dict["pos"] as? NSNumber)?.intValue, pNum >= 0 && pNum <= 7 {
            pos = String(pNum)
        } else {
            pos = ""
        }
        let team = min(max((dict["team"] as? NSNumber)?.intValue ?? 0, 0), 4)

        switch kind {
        case .empty:
            var s = emptySlot(number: idx + 1)
            s.side = min(max(side, 0), 10)
            s.color = min(max(color, 0), 7)
            s.pos = pos
            s.team = team
            return s
        case .closed:
            var s = closedSlot(number: idx + 1)
            s.side = min(max(side, 0), 10)
            s.color = min(max(color, 0), 7)
            s.pos = pos
            s.team = team
            return s
        case .ai:
            let diff = min(max((dict["difficulty"] as? NSNumber)?.intValue ?? 2, 0), 2)
            var s = aiSlot(number: idx + 1, difficulty: diff, side: min(max(side, 0), 10), color: min(max(color, 0), 7))
            s.pos = pos
            s.team = team
            return s
        case .human:
            let isHost = (dict["is_host"] as? Bool) ?? false
            let autoReady = (dict["auto_ready"] as? Bool) ?? false
            let ready = isHost ? true : ((dict["ready"] as? Bool) ?? autoReady)
            return RA2RoomSlot(
                slot: idx + 1,
                kind: .human,
                clientId: dict["client_id"] as? String,
                playerId: dict["player_id"] as? String,
                name: dict["name"] as? String,
                platform: dict["platform"] as? String,
                isHost: isHost,
                ready: ready,
                autoReady: autoReady,
                online: (dict["online"] as? Bool) ?? true,
                difficulty: nil,
                side: min(max(side, 0), 10),
                color: min(max(color, 0), 7),
                pos: pos,
                team: team,
                lanIP: dict["lan_ip"] as? String,
                tunnelIPFormat: dict["tunnel_ip_format"] as? String
            )
        }
    }

    static func normalizePos(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "-1" || trimmed == "random" {
            return ""
        }
        if let val = Int(trimmed), val >= 0 && val <= 7 {
            return String(val)
        }
        return ""
    }
}

struct RA2LANInterfaceAddress: Equatable {
    var ip: String
    var netmask: String
    var broadcast: String?
    var interfaceName: String
    var label: String
    var score: Int
}

struct RA2RoomChatMessage: Equatable, Identifiable {
    let id: String
    let senderName: String
    let text: String
    let sentAt: Date
    var isSystem: Bool = false

    init(
        id: String,
        senderName: String,
        text: String,
        sentAt: Date = Date(),
        isSystem: Bool = false
    ) {
        self.id = id
        self.senderName = senderName
        self.text = text
        self.sentAt = sentAt
        self.isSystem = isSystem
    }
}

struct RA2RoomStateSnapshot: Equatable {
    var rev: Int
    var roomId: String
    var roomName: String
    var hostName: String
    var hostClientId: String
    var status: RA2LobbyRoomStatus
    var networkMode: RA2LobbyNetworkMode
    var detectedLanIP: String
    var availableLanIPs: [RA2LANInterfaceAddress]
    var tunnelIP: String
    var httpPort: Int32
    var udpPort: Int32
    var useHTTPS: Bool
    var requiresToken: Bool
    var maps: [RA2LobbyMapItem]
    var settings: RA2RoomMatchSettings
    var slots: [RA2RoomSlot]
    var pendingLaunchForClient: Bool
    var serverHostAddress: String
    /// True when connected to a Launch-Only legacy/cloud HTTP(S) Bridge (`/api/room/join` returned 404).
    var isDirectBridgeMode: Bool = false
    var roomAnnouncement: String? = nil
    var roomChatMessages: [RA2RoomChatMessage] = []

    var humanCount: Int {
        slots.filter { $0.kind == .human }.count
    }

    var aiCount: Int {
        slots.filter { $0.kind == .ai }.count
    }

    var participantCount: Int {
        humanCount + aiCount
    }

    var unreadyHumanGuestNames: [String] {
        slots.compactMap { s in
            guard s.kind == .human, !s.isHost, !s.ready else { return nil }
            return s.name ?? s.clientId ?? "Slot \(s.slot)"
        }
    }

    var allGuestsReady: Bool {
        unreadyHumanGuestNames.isEmpty
    }

    var selectedMapDisplayTitle: String {
        if isDirectBridgeMode {
            return "Assigned by Remote Bridge"
        }
        if let found = maps.first(where: { $0.id.caseInsensitiveCompare(settings.mapName) == .orderedSame }) {
            return found.label
        }
        return settings.mapName
    }

    var selectedMapMaxPlayers: Int {
        if isDirectBridgeMode {
            return 8
        }
        let target = settings.mapName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let found = maps.first(where: {
            $0.id.caseInsensitiveCompare(target) == .orderedSame
                || $0.label.caseInsensitiveCompare(target) == .orderedSame
        }) {
            return min(max(found.maxPlayers, 1), 8)
        }
        if let inferred = RA2LobbyMapItem.inferPlayerCapacity(fromMapIdentifierOrLabel: target) {
            return min(max(inferred, 1), 8)
        }
        return 8
    }

    func matchesLocalHumanSlot(
        _ slot: RA2RoomSlot,
        localClientId: String,
        authenticatedHTUid: Int32?
    ) -> Bool {
        guard slot.kind == .human else { return false }
        let cleanLocal = localClientId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLocal.isEmpty && slot.clientId == cleanLocal {
            return true
        }
        if let uid = authenticatedHTUid {
            let uidStr = "\(uid)"
            if slot.playerId == uidStr || slot.clientId == "ht-\(uidStr)" || slot.clientId == uidStr {
                return true
            }
        }
        return false
    }

    /// Dynamically resolves whether the local client holds host authority for this snapshot,
    /// handling live host handoff / incremental room-state updates and room switches cleanly.
    func resolvesHostAuthority(
        localClientId: String,
        authenticatedHTUid: Int32?,
        adapterIsHosting: Bool,
        fallbackIsHost: Bool
    ) -> Bool {
        if isDirectBridgeMode {
            return false
        }
        var localIdentifiers: Set<String> = []
        let cleanLocal = localClientId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLocal.isEmpty {
            localIdentifiers.insert(cleanLocal)
        }
        if let uid = authenticatedHTUid {
            localIdentifiers.insert("\(uid)")
            localIdentifiers.insert("ht-\(uid)")
        }

        if let hostSlot = slots.first(where: { $0.kind == .human && $0.isHost }) {
            if matchesLocalHumanSlot(
                hostSlot,
                localClientId: localClientId,
                authenticatedHTUid: authenticatedHTUid
            ) {
                return true
            }
            if adapterIsHosting {
                return true
            }
            let slotCid = (hostSlot.clientId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let slotPid = (hostSlot.playerId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !localIdentifiers.isEmpty && (!slotCid.isEmpty || !slotPid.isEmpty) {
                return false
            }
        }

        let cleanHostCid = hostClientId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanHostCid.isEmpty && !localIdentifiers.isEmpty {
            if localIdentifiers.contains(cleanHostCid) {
                return true
            }
            if !adapterIsHosting {
                return false
            }
        }

        return adapterIsHosting || fallbackIsHost
    }

    var joinURLString: String {
        let hostAddr = serverHostAddress.isEmpty
            ? (tunnelIP.isEmpty ? (detectedLanIP.isEmpty ? "127.0.0.1" : detectedLanIP) : tunnelIP)
            : serverHostAddress
        let scheme = useHTTPS ? "https" : "http"
        let formattedHost = RA2BridgeEndpointParser.formatAuthorityHost(hostAddr)
        if useHTTPS && httpPort == 443 {
            return "\(scheme)://\(formattedHost)"
        }
        if !useHTTPS && httpPort == 80 {
            return "\(scheme)://\(formattedHost)"
        }
        return "\(scheme)://\(formattedHost):\(httpPort)"
    }

    func toJSON() -> [String: Any] {
        return [
            "ok": true,
            "protocol_version": 1,
            "rev": rev,
            "room_id": roomId,
            "room_name": roomName,
            "host_name": hostName,
            "host_client_id": hostClientId,
            "status": status.rawValue,
            "network_mode": networkMode.rawValue,
            "detected_lan_ip": detectedLanIP,
            "tunnel_ip": tunnelIP,
            "http_port": Int(httpPort),
            "udp_port": Int(udpPort),
            "use_https": useHTTPS,
            "requires_token": requiresToken,
            "maps": maps.map { $0.toJSON() },
            "settings": settings.toJSON(),
            "slots": slots.map { $0.toJSON() },
            "pending_launch_for_client": pendingLaunchForClient
        ]
    }

    static func makeDirectBridgeSnapshot(
        rev: Int = 1,
        clientId: String,
        nickname: String,
        host: String,
        port: Int32,
        useHTTPS: Bool,
        requiresToken: Bool,
        ready: Bool,
        status: RA2LobbyRoomStatus = .waiting
    ) -> RA2RoomStateSnapshot {
        var slots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
        slots[0] = RA2RoomSlot(
            slot: 1,
            kind: .human,
            clientId: clientId,
            playerId: "P1",
            name: nickname,
            platform: "ipad",
            isHost: false,
            ready: ready,
            autoReady: false,
            online: true,
            difficulty: nil,
            side: 0,
            color: 1,
            pos: "",
            team: 0,
            lanIP: RA2LANInterfaceEnumerator.primaryLANIPv4(),
            tunnelIPFormat: "dotted"
        )
        return RA2RoomStateSnapshot(
            rev: rev,
            roomId: "direct-bridge-\(host):\(port)",
            roomName: "Remote Bridge (\(host))",
            hostName: host,
            hostClientId: "",
            status: status,
            networkMode: .tunnel,
            detectedLanIP: RA2LANInterfaceEnumerator.primaryLANIPv4(),
            availableLanIPs: RA2LANInterfaceEnumerator.enumerateIPv4Interfaces(),
            tunnelIP: host,
            httpPort: port,
            udpPort: 50000,
            useHTTPS: useHTTPS,
            requiresToken: requiresToken,
            maps: [RA2LobbyMapItem(id: "mp.dat", label: "Assigned by Remote Bridge")],
            settings: RA2RoomMatchSettings(),
            slots: slots,
            pendingLaunchForClient: false,
            serverHostAddress: host,
            isDirectBridgeMode: true
        )
    }

    static func fromJSON(
        _ dict: [String: Any],
        serverHostAddress: String = "",
        fallbackPort: Int32 = 16080,
        useHTTPS: Bool = false
    ) -> RA2RoomStateSnapshot? {
        guard let roomId = dict["room_id"] as? String, !roomId.isEmpty else {
            return nil
        }
        let rev = (dict["rev"] as? NSNumber)?.intValue ?? 0
        let roomName = (dict["room_name"] as? String) ?? "RA2 Room"
        let hostName = (dict["host_name"] as? String) ?? "Host"
        let hostClientId = (dict["host_client_id"] as? String) ?? ""
        let statusRaw = ((dict["status"] as? String) ?? "waiting").lowercased()
        let status = RA2LobbyRoomStatus(rawValue: statusRaw) ?? .waiting
        let modeRaw = ((dict["network_mode"] as? String) ?? "tunnel").lowercased()
        let networkMode = RA2LobbyNetworkMode(rawValue: modeRaw) ?? .tunnel
        let detectedLanIP = (dict["detected_lan_ip"] as? String) ?? ""
        let tunnelIP = (dict["tunnel_ip"] as? String) ?? detectedLanIP
        let httpPort = Int32((dict["http_port"] as? NSNumber)?.intValue ?? Int(fallbackPort))
        let udpPort = Int32((dict["udp_port"] as? NSNumber)?.intValue ?? 50000)
        let resolvedHTTPS = (dict["use_https"] as? Bool) ?? useHTTPS
        let requiresToken = (dict["requires_token"] as? Bool) ?? false

        var parsedMaps: [RA2LobbyMapItem] = []
        if let rawMaps = dict["maps"] as? [[String: Any]] {
            parsedMaps = rawMaps.compactMap { RA2LobbyMapItem.fromJSON($0) }
        }
        if parsedMaps.isEmpty {
            parsedMaps = [RA2LobbyMapItem(id: "mp.dat", label: "mp.dat")]
        }

        let settings = RA2RoomMatchSettings.fromJSON(dict["settings"] as? [String: Any])

        var normalizedSlots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
        if let rawSlots = dict["slots"] as? [[String: Any]] {
            for (idx, item) in rawSlots.enumerated() {
                let s = RA2RoomSlot.fromJSON(item, fallbackSlot: idx + 1)
                if s.slot >= 1 && s.slot <= 8 {
                    normalizedSlots[s.slot - 1] = s
                }
            }
        }

        let pending = (dict["pending_launch_for_client"] as? Bool) ?? false
        return RA2RoomStateSnapshot(
            rev: rev,
            roomId: roomId,
            roomName: roomName,
            hostName: hostName,
            hostClientId: hostClientId,
            status: status,
            networkMode: networkMode,
            detectedLanIP: detectedLanIP,
            availableLanIPs: RA2LANInterfaceEnumerator.enumerateIPv4Interfaces(),
            tunnelIP: tunnelIP,
            httpPort: httpPort,
            udpPort: udpPort,
            useHTTPS: resolvedHTTPS,
            requiresToken: requiresToken,
            maps: parsedMaps,
            settings: settings,
            slots: normalizedSlots,
            pendingLaunchForClient: pending,
            serverHostAddress: serverHostAddress,
            isDirectBridgeMode: false
        )
    }
}

struct RA2LobbyLaunchContext: Equatable {
    var job: RA2BridgeSession.LaunchJob
    var adapterId: String
    var isHost: Bool
    var roomId: String
}

/// Enumerates local non-loopback IPv4 addresses via POSIX `getifaddrs()` so the Host iPad
/// can advertise/select Wi-Fi LAN (`en0`), Ethernet, or Tailscale (`utun`) addresses, and
/// compute subnet broadcast / `/24` probe ranges for UDP `16081` discovery.
enum RA2LANInterfaceEnumerator {
    static func enumerateIPv4Interfaces() -> [RA2LANInterfaceAddress] {
        var firstPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&firstPtr) == 0, let head = firstPtr else {
            return []
        }
        defer { freeifaddrs(head) }

        var byIP: [String: RA2LANInterfaceAddress] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            let ifa = current.pointee
            cursor = ifa.ifa_next

            let flags = Int32(bitPattern: UInt32(ifa.ifa_flags))
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addrPtr = ifa.ifa_addr,
                  Int32(addrPtr.pointee.sa_family) == AF_INET
            else {
                continue
            }

            let ifName = String(cString: ifa.ifa_name)
            guard let ipStr = ipv4String(from: addrPtr) else { continue }
            let octets = parseIPv4Octets(ipStr)
            guard let o = octets else { continue }
            if o.0 == 127 || o.0 == 0 || (o.0 == 169 && o.1 == 254) || o.0 >= 224 {
                continue
            }

            let maskStr = ifa.ifa_netmask.flatMap { ipv4String(from: $0) } ?? "255.255.255.0"
            var bcastStr: String?
            if (flags & IFF_BROADCAST) != 0, let dstPtr = ifa.ifa_dstaddr {
                bcastStr = ipv4String(from: dstPtr)
            }
            if bcastStr == nil, let maskOctets = parseIPv4Octets(maskStr) {
                let ipU32 = octetsToUInt32(o)
                let maskU32 = octetsToUInt32(maskOctets)
                if maskU32 != 0 && maskU32 != 0xFFFF_FFFF {
                    bcastStr = uint32ToDotted(ipU32 | (~maskU32))
                }
            }

            let (score, note) = scoreCandidate(octets: o, interfaceName: ifName)
            let tags = [ifName, note].filter { !$0.isEmpty }
            let label = tags.isEmpty ? ipStr : "\(ipStr) (\(tags.joined(separator: ", ")))"
            let entry = RA2LANInterfaceAddress(
                ip: ipStr,
                netmask: maskStr,
                broadcast: bcastStr,
                interfaceName: ifName,
                label: label,
                score: score
            )
            if let prev = byIP[ipStr], prev.score >= entry.score {
                continue
            }
            byIP[ipStr] = entry
        }

        return byIP.values.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.ip < $1.ip
        }
    }

    static func primaryLANIPv4() -> String {
        enumerateIPv4Interfaces().first?.ip ?? ""
    }

    /// Computes `/24` unicast peer targets for private LAN interfaces (`192.168.*`, `10.*`, `172.16-31.*`)
    /// so UDP discovery finds PC/iPad hosts even when the Wi-Fi AP drops broadcast/multicast packets.
    static func privateSubnetUnicastTargets(maxSubnets: Int = 2) -> [String] {
        let ifaces = enumerateIPv4Interfaces()
        var targets: [String] = []
        var seenSubnets: Set<String> = []

        for iface in ifaces {
            guard let o = parseIPv4Octets(iface.ip) else { continue }
            let isPrivateLAN =
                (o.0 == 192 && o.1 == 168) ||
                (o.0 == 10) ||
                (o.0 == 172 && o.1 >= 16 && o.1 <= 31)
            guard isPrivateLAN else { continue }
            let lowIf = iface.interfaceName.lowercased()
            if lowIf.contains("utun") || lowIf.contains("awdl") || lowIf.contains("llw") {
                continue
            }
            let prefix = "\(o.0).\(o.1).\(o.2)"
            guard !seenSubnets.contains(prefix) else { continue }
            seenSubnets.insert(prefix)
            for host in 1...254 where UInt8(host) != o.3 {
                targets.append("\(prefix).\(host)")
            }
            if seenSubnets.count >= maxSubnets {
                break
            }
        }
        return targets
    }

    static func parseIPv4Octets(_ ip: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var nums: [UInt8] = []
        nums.reserveCapacity(4)
        for p in parts {
            guard !p.isEmpty, p.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let v = UInt8(p)
            else {
                return nil
            }
            nums.append(v)
        }
        return (nums[0], nums[1], nums[2], nums[3])
    }

    static func octetsToUInt32(_ o: (UInt8, UInt8, UInt8, UInt8)) -> UInt32 {
        return (UInt32(o.0) << 24) | (UInt32(o.1) << 16) | (UInt32(o.2) << 8) | UInt32(o.3)
    }

    static func uint32ToDotted(_ val: UInt32) -> String {
        let a = (val >> 24) & 0xFF
        let b = (val >> 16) & 0xFF
        let c = (val >> 8) & 0xFF
        let d = val & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    private static func ipv4String(from saPtr: UnsafePointer<sockaddr>) -> String? {
        return saPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sinPtr in
            var addr = sinPtr.pointee.sin_addr
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return nil
            }
            return String(cString: buf)
        }
    }

    private static func scoreCandidate(octets o: (UInt8, UInt8, UInt8, UInt8), interfaceName: String) -> (Int, String) {
        var score = 10
        var note = ""
        if o.0 == 192 && o.1 == 168 {
            score += 50
        } else if o.0 == 10 {
            score += 45
        } else if o.0 == 172 && o.1 >= 16 && o.1 <= 31 {
            score += 20
        } else if o.0 == 100 && o.1 >= 64 && o.1 <= 127 {
            score -= 20
            note = "Tailscale/VPN"
        } else if o.0 == 198 && (o.1 == 18 || o.1 == 19) {
            score -= 80
            note = "Proxy"
        }

        let low = interfaceName.lowercased()
        if low == "en0" || low == "en1" || low.hasPrefix("eth") || low.hasPrefix("wlan") {
            score += 25
        } else if low.hasPrefix("awdl") || low.hasPrefix("llw") || low.hasPrefix("bridge") {
            score -= 55
            if note.isEmpty { note = "Virtual" }
        } else if low.hasPrefix("utun") || low.hasPrefix("tun") || low.hasPrefix("wg") {
            score -= 35
            if note.isEmpty { note = "VPN" }
        } else if low.hasPrefix("pdp_ip") {
            score -= 60
            if note.isEmpty { note = "Cellular" }
        }
        return (score, note)
    }
}

/// UserDefaults-backed non-secret lobby preferences (player nickname, stable client_id, last room fields).
enum RA2LobbyPreferences {
    private static let nicknameKey = "ra2_lobby_nickname"
    private static let clientIdKey = "ra2_lobby_client_id"
    private static let adapterIdKey = "ra2_lobby_adapter_id"
    private static let roomNameKey = "ra2_lobby_room_name"
    private static let hostPortKey = "ra2_lobby_host_port"
    private static let joinAddressKey = "ra2_lobby_join_address"
    private static let joinPortKey = "ra2_lobby_join_port"

    static var clientId: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: clientIdKey), !existing.isEmpty {
            return existing
        }
        let rawHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let generated = "ipad-\(rawHex.prefix(8))"
        defaults.set(generated, forKey: clientIdKey)
        return generated
    }

    static var nickname: String {
        get {
            let raw = UserDefaults.standard.string(forKey: nicknameKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return raw.isEmpty ? "Commander" : String(raw.prefix(16))
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed.isEmpty ? "Commander" : String(trimmed.prefix(16)), forKey: nicknameKey)
        }
    }

    static var selectedAdapterId: String {
        get { UserDefaults.standard.string(forKey: adapterIdKey) ?? "bridge" }
        set { UserDefaults.standard.set(newValue, forKey: adapterIdKey) }
    }

    static var lastRoomName: String {
        get {
            let raw = UserDefaults.standard.string(forKey: roomNameKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return raw.isEmpty ? "\(nickname)'s Room" : raw
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: roomNameKey)
        }
    }

    static var lastHostPort: Int32 {
        get {
            let p = UserDefaults.standard.integer(forKey: hostPortKey)
            return (p >= 1 && p <= 65535) ? Int32(p) : 16080
        }
        set {
            UserDefaults.standard.set(Int(newValue), forKey: hostPortKey)
        }
    }

    static var lastJoinAddress: String {
        get { UserDefaults.standard.string(forKey: joinAddressKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: joinAddressKey) }
    }

    static var lastJoinPort: Int32 {
        get {
            let p = UserDefaults.standard.integer(forKey: joinPortKey)
            return (p >= 1 && p <= 65535) ? Int32(p) : 16080
        }
        set {
            UserDefaults.standard.set(Int(newValue), forKey: joinPortKey)
        }
    }
}

/// Resolves and formats the bundle release & build version (`v<shortVersion> (<build>)`)
/// for lightweight display in the Lobby Hall chrome and correlation against `ra2_host.log`.
enum RA2AppVersionInfo {
    static let fallbackShortVersion = "0.3.0"
    static let fallbackBuildVersion = "1"

    static func resolve(from infoDictionary: [String: Any]?) -> (shortVersion: String, buildVersion: String) {
        let rawShort = (infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawBuild = (infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let shortVer = rawShort.isEmpty ? fallbackShortVersion : rawShort
        let buildVer = rawBuild.isEmpty ? fallbackBuildVersion : rawBuild
        return (shortVer, buildVer)
    }

    static func formattedDisplayVersion(
        from infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> String {
        let resolved = resolve(from: infoDictionary)
        return "v\(resolved.shortVersion) (\(resolved.buildVersion))"
    }

    static func formattedTableFooterText(
        from infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> String {
        "RA2 iPad \(formattedDisplayVersion(from: infoDictionary))"
    }
}
