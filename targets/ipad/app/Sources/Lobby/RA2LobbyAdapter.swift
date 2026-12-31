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
            return "鉴权失败：房间需要正确的访问 Token。"
        case .roomFull:
            return "房间已满（8 个槽位均已被玩家占用）。"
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
                subtitle: "CnCNet YR Spawner / UDP Tunnel 协议扩展桩（预留）",
                unavailableDetail: "CnCNet 原生大厅适配器为预留扩展接口；当前局域网与跨端联机请使用 RA2Cloud Bridge。",
                clientId: cid
            ))
            register(RA2ReservedLobbyAdapter(
                id: "hongtu",
                displayName: "鸿图对战平台",
                subtitle: "鸿图原生大厅协议扩展桩（预留，现可通过右上角「外部云桥接」HTTPS 接入）",
                unavailableDetail: "鸿图原生房间列表适配器为预留扩展接口；对接鸿图 Docker 云大厅请点击顶部「外部云桥接」使用 HTTP/HTTPS Bridge。",
                clientId: cid
            ))
            register(RA2ReservedLobbyAdapter(
                id: "lanbowan",
                displayName: "兰博玩",
                subtitle: "兰博玩对战平台协议扩展桩（预留）",
                unavailableDetail: "兰博玩平台协议适配器尚未启用（预留扩展桩）。",
                clientId: cid
            ))
            register(RA2ReservedLobbyAdapter(
                id: "battlenet",
                displayName: "红警战网",
                subtitle: "红警战网大厅协议扩展桩（预留）",
                unavailableDetail: "红警战网协议适配器尚未启用（预留扩展桩）。",
                clientId: cid
            ))
            register(RA2ReservedLobbyAdapter(
                id: "ipx_udp",
                displayName: "原版 IPX-over-UDP",
                subtitle: "Westwood 原版局域网 IPX-over-UDP 广播协议扩展桩（预留）",
                unavailableDetail: "原版 IPX-over-UDP 局域网广播适配器尚未启用（预留扩展桩）；请使用 RA2Cloud Bridge 进行 iPad / Windows / Linux 局域网联机。",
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
            return .failure(.adapterUnavailable("未找到协议适配器：\(id)"))
        }
        guard target.descriptor.isAvailable else {
            return .failure(.adapterUnavailable(
                "\(target.descriptor.displayName) 为预留协议扩展桩，当前请使用 RA2Cloud Bridge（或切至外部云桥接）。"
            ))
        }
        if activeAdapterId != id {
            adaptersById[activeAdapterId]?.stopDiscovery()
            activeAdapterId = id
        }
        return .success(target)
    }
}
