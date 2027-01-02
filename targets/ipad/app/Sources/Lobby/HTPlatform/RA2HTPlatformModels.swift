import Foundation

// MARK: - 1. Authentication & Session State

enum RA2HTConnectionPhase: Equatable {
    case disconnected(reason: String?)
    case connecting(serverId: String)
    case connectedUnauthenticated(serverId: String, pingMs: Int?)
    case authenticating(serverId: String)
    case nicknameSetupRequired(uid: Int32)
    case authenticated(RA2HTUserProfile)
    case reconnecting(attempt: Int)
}

struct RA2HTCredentials: Equatable {
    var username: String
    var password: String
    var verificationCode: String?
    var rememberInKeychain: Bool

    init(
        username: String,
        password: String,
        verificationCode: String? = nil,
        rememberInKeychain: Bool = true
    ) {
        self.username = username
        self.password = password
        self.verificationCode = verificationCode
        self.rememberInKeychain = rememberInKeychain
    }
}

struct RA2HTUserProfile: Equatable {
    let uid: Int32
    var nickname: String
    var experience: Int32
    var vipExpiresAt: Date?
    var svipExpiresAt: Date?
    var avatarId: Int32
    var titleId: Int32
    var isMuted: Bool
    var warningBanner: String?
}

// MARK: - 2. Multi-Server / Gateway Line Selection

struct RA2HTServerNode: Equatable, Identifiable {
    let id: String                  // e.g. "official-main", "direct-cn-1", "custom-proxy"
    var displayName: String         // English UI title, e.g. "Official Main Gateway"
    var host: String                // e.g. "svr.htplat.com"
    var port: UInt16                // default 17411
    var latencyMs: Int?             // nil = not probed, <0 = unreachable
    var isCustom: Bool
}

// MARK: - 3. Massive Room Directory, Filtering & Anti-Jitter Snapshot

enum RA2HTGameVariant: String, CaseIterable, Equatable {
    case all = "all"
    case yurisRevenge = "yr"        // Default supported on iPad
    case classicRA2 = "ra2"         // Supported on iPad (Ra2Mode=Yes)
    case unsupportedMod = "mod"     // Ares / GongHui (badged as unsupported on iPad)
}

enum RA2HTRoomCategory: String, CaseIterable, Equatable {
    case all = "all"
    case pvp = "pvp"
    case coop = "coop"
    case defense = "defense"
    case casual = "casual"
}

struct RA2HTRoomQuery: Equatable {
    var onlyWaiting: Bool = true            // Default true: hides in-game rooms
    var hideUnsupportedMods: Bool = false   // Optional toggle to hide Ares/GH rooms
    var variant: RA2HTGameVariant = .all
    var category: RA2HTRoomCategory = .all
    var partitionId: Int32? = nil           // nil = all roomsvrid shards
    var searchText: String = ""             // Matches roomNumber, roomName, or mapName
}

struct RA2HTRoomSummary: Equatable, Identifiable {
    /// Stable composite key "\(shardId):\(internalRoomId)" for UITableViewDiffableDataSource.
    var id: String { "\(shardId):\(internalRoomId)" }
    let internalRoomId: Int32               // Wire roomid for c2g_JoinRoom
    let displayRoomNumber: Int32            // User-facing fakeroomid (>0 ? fakeroomid : internalRoomId)
    let shardId: Int32                      // roomsvrid
    var roomName: String
    var mapName: String
    var variant: RA2HTGameVariant
    var category: RA2HTRoomCategory
    var currentPlayers: Int
    var maxPlayers: Int
    var isPasswordProtected: Bool
    var isStarted: Bool
    var isClassic1006Style: Bool
}

struct RA2HTRoomDirectorySnapshot: Equatable {
    let revision: UInt64
    let rooms: [RA2HTRoomSummary]           // Filtered & deterministically ordered slice
    let totalOnlineRoomsCount: Int          // Unfiltered count across active shards
    let availablePartitions: [Int32]        // Discovered roomsvrid values
    let isFrozen: Bool                      // True while UI holds scroll/search freeze
    let pendingBufferedUpdatesCount: Int    // Queued updates while frozen ("12 updates paused")
    let updatedAt: Date
}

// MARK: - 4. Friends, Presence, Private Chat & Room Invites

enum RA2HTPresenceState: Int32, Equatable {
    case inLobby = 0
    case inRoom = 1
    case inGame = 2
    case away = 3
    case offline = 4
}

struct RA2HTFriend: Equatable, Identifiable {
    var id: Int32 { uid }
    let uid: Int32
    var nickname: String
    var remark: String
    var avatarId: Int32
    var presence: RA2HTPresenceState
    var currentRoomId: Int32?               // Non-nil when presence == .inRoom && roomid > 0
    var lastLoginAt: Date?
    var unreadMessageCount: Int
}

struct RA2HTChatMessage: Equatable, Identifiable {
    let id: String
    let peerUid: Int32
    let isOutgoing: Bool
    let text: String
    let sentAt: Date
}

struct RA2HTRoomInvite: Equatable, Identifiable {
    let id: String
    let senderUid: Int32
    let senderNickname: String
    let internalRoomId: Int32
    let displayRoomNumber: Int32
    let mapName: String
    let modeSummary: String
    let receivedAt: Date
}

// MARK: - 5. Clean Service Protocol Extension for ra2-ui

protocol RA2HTPlatformLobbyService: RA2LobbyProtocolAdapter {
    // Live observable state
    var connectionPhase: RA2HTConnectionPhase { get }
    var serverNodes: [RA2HTServerNode] { get }
    var activeServerId: String { get }
    var roomQuery: RA2HTRoomQuery { get }
    var roomDirectorySnapshot: RA2HTRoomDirectorySnapshot { get }
    var friends: [RA2HTFriend] { get }
    var pendingInvites: [RA2HTRoomInvite] { get }

    // Event callbacks (always delivered on DispatchQueue.main)
    var onConnectionPhaseChanged: ((RA2HTConnectionPhase) -> Void)? { get set }
    var onServerNodesChanged: (([RA2HTServerNode], String) -> Void)? { get set }
    var onRoomDirectoryChanged: ((RA2HTRoomDirectorySnapshot) -> Void)? { get set }
    var onFriendsChanged: (([RA2HTFriend]) -> Void)? { get set }
    var onChatThreadUpdated: ((Int32, [RA2HTChatMessage]) -> Void)? { get set }
    var onRoomInviteReceived: ((RA2HTRoomInvite) -> Void)? { get set }

    // 1. Account & Session
    func readSavedCredentials() -> RA2HTCredentials?
    func login(
        with credentials: RA2HTCredentials,
        completion: @escaping (Result<RA2HTUserProfile, RA2LobbyError>) -> Void
    )
    func submitInitialNickname(
        _ nickname: String,
        completion: @escaping (Result<RA2HTUserProfile, RA2LobbyError>) -> Void
    )
    func logout(completion: (() -> Void)?)

    // 2. Multi-Server Discovery & Switching
    func probeServerLatencies()
    func switchServer(
        serverId: String,
        completion: @escaping (Result<RA2HTServerNode, RA2LobbyError>) -> Void
    )
    func upsertCustomServer(_ node: RA2HTServerNode)

    // 3. Massive Room Directory & Direct Room-Number Join
    func updateRoomQuery(_ query: RA2HTRoomQuery)
    func setRoomDirectoryFrozen(_ frozen: Bool)
    func joinRoomByNumber(
        _ roomNumber: Int32,
        password: String?,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    )

    // 4. Friends, Private Chat & Room Invites
    func chatMessages(forFriendUid uid: Int32) -> [RA2HTChatMessage]
    func markChatThreadRead(friendUid: Int32)
    func sendPrivateMessage(
        toFriendUid uid: Int32,
        text: String,
        completion: @escaping (Result<RA2HTChatMessage, RA2LobbyError>) -> Void
    )
    func sendFriendRequest(
        nickname: String,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    )
    func respondToFriendRequest(
        requesterUid: Int32,
        accept: Bool,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    )
    func deleteFriend(uid: Int32, completion: @escaping (Result<Void, RA2LobbyError>) -> Void)
    func sendRoomInvite(
        toFriendUid uid: Int32,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    )
    func acceptRoomInvite(
        _ invite: RA2HTRoomInvite,
        password: String?,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    )
    func dismissRoomInvite(id: String)
}

extension RA2HTPlatformLobbyService {
    func readSavedCredentials() -> RA2HTCredentials? {
        nil
    }
}
