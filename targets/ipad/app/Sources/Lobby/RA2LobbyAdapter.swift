import Foundation

/// Metadata describing a multiplayer lobby protocol adapter in `RA2LobbyAdapterRegistry`.
struct RA2LobbyAdapterDescriptor: Equatable {
    let id: String
    let displayName: String
    let subtitle: String
    let isAvailable: Bool
    let supportsHosting: Bool
    let supportsDiscovery: Bool
    let supportsDirectJoin: Bool
}

struct RA2LobbyCreateRoomParams: Equatable {
    var roomName: String
    var hostNickname: String
    var httpPort: Int32 = 16080
    var udpRelayPort: Int32 = 50000
    var discoveryPort: Int32 = 16081
    var token: String = ""
    var preferredLanIP: String? = nil
}

struct RA2LobbyJoinRoomParams: Equatable {
    var host: String
    var port: Int32
    var useHTTPS: Bool = false
    var token: String = ""
    var nickname: String
}

struct RA2LobbyRoomUpdateMutation: Equatable {
    var roomName: String? = nil
    var networkMode: RA2LobbyNetworkMode? = nil
    var tunnelIP: String? = nil
    var settings: RA2RoomMatchSettings? = nil
    var slots: [RA2RoomSlot]? = nil
}

enum RA2LobbyError: LocalizedError, Equatable {
    case adapterUnavailable(String)
    case invalidEndpoint(String)
    case unauthorized
    case roomFull
    case notReady(String)
    case invalidConfiguration(String)
    case assetsUnavailable(String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .adapterUnavailable(let msg):
            return msg
        case .invalidEndpoint(let msg):
            return msg
        case .unauthorized:
            return "Authentication failed: valid credentials or a session token are required."
        case .roomFull:
            return "The room is full (all 8 player slots are occupied)."
        case .notReady(let msg):
            return msg
        case .invalidConfiguration(let msg):
            return msg
        case .assetsUnavailable(let msg):
            return msg
        case .networkError(let msg):
            return msg
        }
    }
}

/// Pluggable protocol interface decoupling the two-level iPad Lobby UI from the underlying
/// discovery, room synchronization, and match launch wire transport.
protocol RA2LobbyProtocolAdapter: AnyObject {
    var descriptor: RA2LobbyAdapterDescriptor { get }
    var clientId: String { get }
    var isHosting: Bool { get }
    var isInRoom: Bool { get }
    var currentRoomSnapshot: RA2RoomStateSnapshot? { get }

    var onDiscoveredRoomsChanged: (([RA2DiscoveredRoom]) -> Void)? { get set }
    var onRoomStateChanged: ((RA2RoomStateSnapshot?) -> Void)? { get set }
    var onRoomError: ((String) -> Void)? { get set }
    var onMatchLaunch: ((RA2LobbyLaunchContext) -> Void)? { get set }

    func startDiscovery()
    func refreshDiscovery()
    func stopDiscovery()

    func createRoom(
        _ params: RA2LobbyCreateRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    )

    func joinRoom(
        _ params: RA2LobbyJoinRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    )

    func updateRoom(
        _ mutation: RA2LobbyRoomUpdateMutation,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    )

    func setReady(
        _ ready: Bool,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    )

    func startMatch(
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    )

    func reportMatchDone(
        jobId: String,
        exitCode: Int32,
        completion: @escaping (Bool) -> Void
    )

    func loadMapPreview(
        mapName: String,
        allowRemoteFallback: Bool,
        completion: @escaping (RA2DecodedMapPreview?) -> Void
    )

    func sendRoomChatMessage(
        _ text: String,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    )

    func leaveOrCloseRoom(completion: (() -> Void)?)
}

extension RA2LobbyProtocolAdapter {
    func sendRoomChatMessage(
        _ text: String,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(.failure(.invalidConfiguration("Message cannot be empty.")))
            return
        }
        completion(.failure(.adapterUnavailable("Room chat is not supported by this adapter.")))
    }
}

/// Registry managing the two supported multiplayer lobby protocols on iPadOS:
///   1. `RA2Cloud Bridge` (`id: "bridge"`) — LAN discovery, embedded host relay, and HTTP/HTTPS Cloud Bridges
///   2. `HTPlatform` (`id: "htplatform"`) — HTPlatform Native Online Lobby
final class RA2LobbyAdapterRegistry {
    private var orderedIds: [String] = []
    private var adaptersById: [String: RA2LobbyProtocolAdapter] = [:]
    private(set) var activeAdapterId: String

    init(
        primaryBridgeAdapter: RA2LobbyProtocolAdapter,
        htPlatformAdapter: RA2LobbyProtocolAdapter? = nil
    ) {
        self.activeAdapterId = primaryBridgeAdapter.descriptor.id
        register(primaryBridgeAdapter)

        let htAdapter = htPlatformAdapter
            ?? RA2HTPlatformLobbyAdapter(clientId: primaryBridgeAdapter.clientId)
        register(htAdapter)
    }

    func register(_ adapter: RA2LobbyProtocolAdapter) {
        let id = adapter.descriptor.id
        if adaptersById[id] == nil {
            orderedIds.append(id)
        }
        adaptersById[id] = adapter
    }

    var descriptors: [RA2LobbyAdapterDescriptor] {
        orderedIds.compactMap { adaptersById[$0]?.descriptor }
    }

    var adapters: [RA2LobbyProtocolAdapter] {
        orderedIds.compactMap { adaptersById[$0] }
    }

    func adapter(forId id: String) -> RA2LobbyProtocolAdapter? {
        adaptersById[id]
    }

    var htPlatformService: RA2HTPlatformLobbyService? {
        adaptersById["htplatform"] as? RA2HTPlatformLobbyService
    }

    var activeAdapter: RA2LobbyProtocolAdapter {
        adaptersById[activeAdapterId] ?? adapters[0]
    }

    var activeHTPlatformService: RA2HTPlatformLobbyService? {
        activeAdapter as? RA2HTPlatformLobbyService
    }

    @discardableResult
    func selectAdapter(id: String) -> Result<RA2LobbyProtocolAdapter, RA2LobbyError> {
        guard let target = adaptersById[id] else {
            return .failure(.adapterUnavailable("Protocol adapter not found: \(id)"))
        }
        guard target.descriptor.isAvailable else {
            return .failure(.adapterUnavailable(target.descriptor.subtitle))
        }
        if activeAdapterId != id {
            adaptersById[activeAdapterId]?.stopDiscovery()
            activeAdapterId = id
        }
        return .success(target)
    }
}
