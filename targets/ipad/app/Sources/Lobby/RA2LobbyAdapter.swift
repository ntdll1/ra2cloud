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
            return "Authentication failed: a valid room or bridge token is required."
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

    func leaveOrCloseRoom(completion: (() -> Void)?)
}

/// Placeholder adapter for reserved third-party RA2 platforms (`cncnet`, `hongtu`, `lanbowan`,
/// `battlenet`, `ipx_udp`) so future protocol implementations drop in without touching UIKit code.
final class RA2ReservedLobbyAdapter: RA2LobbyProtocolAdapter {
    let descriptor: RA2LobbyAdapterDescriptor
    let clientId: String

    var isHosting: Bool { false }
    var isInRoom: Bool { false }
    var currentRoomSnapshot: RA2RoomStateSnapshot? { nil }

    var onDiscoveredRoomsChanged: (([RA2DiscoveredRoom]) -> Void)?
    var onRoomStateChanged: ((RA2RoomStateSnapshot?) -> Void)?
    var onRoomError: ((String) -> Void)?
    var onMatchLaunch: ((RA2LobbyLaunchContext) -> Void)?

    private let unavailableDetail: String

    init(
        id: String,
        displayName: String,
        subtitle: String,
        unavailableDetail: String,
        clientId: String = "reserved"
    ) {
        self.descriptor = RA2LobbyAdapterDescriptor(
            id: id,
            displayName: displayName,
            subtitle: subtitle,
            isAvailable: false,
            supportsHosting: false,
            supportsDiscovery: false,
            supportsDirectJoin: false
        )
        self.unavailableDetail = unavailableDetail
        self.clientId = clientId
    }

    func startDiscovery() {
        onDiscoveredRoomsChanged?([])
    }

    func refreshDiscovery() {
        onDiscoveredRoomsChanged?([])
    }

    func stopDiscovery() {}

    func createRoom(
        _ params: RA2LobbyCreateRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        completion(.failure(.adapterUnavailable(unavailableDetail)))
    }

    func joinRoom(
        _ params: RA2LobbyJoinRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        completion(.failure(.adapterUnavailable(unavailableDetail)))
    }

    func updateRoom(
        _ mutation: RA2LobbyRoomUpdateMutation,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        completion(.failure(.adapterUnavailable(unavailableDetail)))
    }

    func setReady(
        _ ready: Bool,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        completion(.failure(.adapterUnavailable(unavailableDetail)))
    }

    func startMatch(completion: @escaping (Result<Void, RA2LobbyError>) -> Void) {
        completion(.failure(.adapterUnavailable(unavailableDetail)))
    }

    func reportMatchDone(jobId: String, exitCode: Int32, completion: @escaping (Bool) -> Void) {
        completion(false)
    }

    func loadMapPreview(
        mapName: String,
        allowRemoteFallback: Bool,
        completion: @escaping (RA2DecodedMapPreview?) -> Void
    ) {
        _ = mapName
        _ = allowRemoteFallback
        DispatchQueue.main.async {
            completion(nil)
        }
    }

    func leaveOrCloseRoom(completion: (() -> Void)?) {
        completion?()
    }
}

/// Registry managing the active `RA2BridgeLobbyAdapter` (`id: "bridge"`) and reserved platform stubs.
final class RA2LobbyAdapterRegistry {
    private var orderedIds: [String] = []
    private var adaptersById: [String: RA2LobbyProtocolAdapter] = [:]
    private(set) var activeAdapterId: String

    init(primaryBridgeAdapter: RA2LobbyProtocolAdapter, includeReservedAdapters: Bool = true) {
        self.activeAdapterId = primaryBridgeAdapter.descriptor.id
        register(primaryBridgeAdapter)

        if includeReservedAdapters {
            let cid = primaryBridgeAdapter.clientId
            register(RA2ReservedLobbyAdapter(
                id: "cncnet",
                displayName: "CnCNet",
                subtitle: "CnCNet YR Spawner / UDP Tunnel Protocol (Coming Soon)",
                unavailableDetail: "The native CnCNet adapter is reserved for a future release. Use RA2Cloud Bridge for LAN and cross-platform matches.",
                clientId: cid
            ))
            register(RA2ReservedLobbyAdapter(
                id: "hongtu",
                displayName: "HongTu Platform",
                subtitle: "Native HongTu Lobby Adapter (Coming Soon; join Docker Cloud Bridge via URL)",
                unavailableDetail: "The native HongTu lobby list adapter is reserved. To connect to a HongTu Docker Cloud Bridge, stay on RA2Cloud Bridge and tap Join Address... with your HTTP/HTTPS bridge URL.",
                clientId: cid
            ))
            register(RA2ReservedLobbyAdapter(
                id: "lanbowan",
                displayName: "LanBoWan",
                subtitle: "LanBoWan Platform Adapter (Coming Soon)",
                unavailableDetail: "The LanBoWan protocol adapter is reserved for a future release.",
                clientId: cid
            ))
            register(RA2ReservedLobbyAdapter(
                id: "battlenet",
                displayName: "RA2 Battle.net",
                subtitle: "Red Alert 2 Battle.net Adapter (Coming Soon)",
                unavailableDetail: "The RA2 Battle.net protocol adapter is reserved for a future release.",
                clientId: cid
            ))
            register(RA2ReservedLobbyAdapter(
                id: "ipx_udp",
                displayName: "Classic IPX/UDP",
                subtitle: "Westwood Legacy IPX-over-UDP LAN Protocol (Coming Soon)",
                unavailableDetail: "The legacy IPX-over-UDP LAN adapter is reserved. Use RA2Cloud Bridge for iPad, Windows, and Linux LAN multiplayer.",
                clientId: cid
            ))
        }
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

    var activeAdapter: RA2LobbyProtocolAdapter {
        adaptersById[activeAdapterId] ?? adapters[0]
    }

    @discardableResult
    func selectAdapter(id: String) -> Result<RA2LobbyProtocolAdapter, RA2LobbyError> {
        guard let target = adaptersById[id] else {
            return .failure(.adapterUnavailable("Protocol adapter not found: \(id)"))
        }
        guard target.descriptor.isAvailable else {
            return .failure(.adapterUnavailable(target.descriptor.subtitle + "\n\n" +
                "RA2Cloud Bridge remains active and supports both LAN rooms and HTTP/HTTPS Cloud Bridges."))
        }
        if activeAdapterId != id {
            adaptersById[activeAdapterId]?.stopDiscovery()
            activeAdapterId = id
        }
        return .success(target)
    }
}
