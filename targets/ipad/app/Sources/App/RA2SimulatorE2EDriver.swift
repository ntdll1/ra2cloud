#if targetEnvironment(simulator)
import UIKit
import Darwin

/// Simulator-only localhost UIKit + AOT telemetry & UI automation driver.
/// Compiled out completely on `iphoneos` device builds and inert on Simulator
/// unless `RA2_SIM_E2E_PORT` is explicitly set in the process environment.
final class RA2SimulatorE2EDriver {
    static let shared = RA2SimulatorE2EDriver()

    private let lock = NSLock()
    private let connQueue = DispatchQueue(
        label: "com.ra2ipad.sim-e2e.conn",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private var listenFD: Int32 = -1
    private var acceptThread: Thread?
    private var running = false
    private weak var window: UIWindow?
    private weak var gameVC: RA2GameViewController?

    private init() {}

    func startIfConfigured(window: UIWindow, gameViewController: RA2GameViewController) {
        guard let rawPort = ProcessInfo.processInfo.environment["RA2_SIM_E2E_PORT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let port = Int32(rawPort),
              port >= 1024 && port <= 65535
        else {
            return
        }

        stop()

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            RA2HostLog.log("[sim-e2e] failed to create control socket errno=\(errno)")
            return
        }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }

        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            RA2HostLog.log("[sim-e2e] failed to bind/listen 127.0.0.1:\(port) errno=\(err)")
            return
        }

        lock.lock()
        self.window = window
        self.gameVC = gameViewController
        self.listenFD = fd
        self.running = true
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.acceptLoop(fd: fd)
        }
        thread.name = "RA2-Sim-E2E-Control"
        thread.qualityOfService = .userInitiated
        self.acceptThread = thread
        thread.start()
        RA2HostLog.log("[sim-e2e] control server listening on http://127.0.0.1:\(port)")
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        let fd = listenFD
        listenFD = -1
        lock.unlock()

        if fd >= 0 {
            close(fd)
        }
        if wasRunning {
            acceptThread?.cancel()
        }
        acceptThread = nil
    }

    private func acceptLoop(fd: Int32) {
        while true {
            lock.lock()
            let active = running && (listenFD == fd)
            lock.unlock()
            if !active { break }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(fd, sa, &clientLen)
                }
            }
            if cfd < 0 {
                if errno == EINTR { continue }
                break
            }
            connQueue.async { [weak self] in
                self?.handleClient(fd: cfd)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let req = readHTTPRequest(fd: fd) else { return }

        if req.method == "GET" && req.path == "/e2e/health" {
            writeJSONResponse(fd: fd, statusCode: 200, payload: [
                "ok": true,
                "pid": Int(getpid())
            ])
            return
        }

        if req.method == "GET" && req.path == "/e2e/state" {
            let payload = runOnMainSync { [weak self] in
                self?.collectStateOnMain() ?? ["ok": false, "error": "driver_unavailable"]
            }
            writeJSONResponse(fd: fd, statusCode: 200, payload: payload)
            return
        }

        if req.method == "GET" && req.path == "/e2e/window_thumb" {
            let result = runOnMainSync { [weak self] in
                self?.captureWindowThumbnailOnMain()
            }
            if let png = result {
                writeBinaryResponse(
                    fd: fd,
                    statusCode: 200,
                    contentType: "image/png",
                    body: png
                )
            } else {
                writeJSONResponse(fd: fd, statusCode: 500, payload: [
                    "ok": false,
                    "error": "window_unavailable"
                ])
            }
            return
        }

        if req.method == "POST" && req.path == "/e2e/action" {
            guard let bodyObj = (try? JSONSerialization.jsonObject(with: req.body, options: [])) as? [String: Any],
                  let actionName = (bodyObj["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !actionName.isEmpty
            else {
                writeJSONResponse(fd: fd, statusCode: 400, payload: [
                    "ok": false,
                    "error": "invalid_action_json"
                ])
                return
            }

            let (code, resp) = runOnMainSync { [weak self] in
                self?.performActionOnMain(action: actionName, params: bodyObj)
                    ?? (500, ["ok": false, "error": "driver_unavailable"])
            }
            writeJSONResponse(fd: fd, statusCode: code, payload: resp)
            return
        }

        writeJSONResponse(fd: fd, statusCode: 404, payload: [
            "ok": false,
            "error": "not_found"
        ])
    }

    private func runOnMainSync<T>(_ block: @escaping () -> T) -> T {
        if Thread.isMainThread {
            return block()
        }
        let sem = DispatchSemaphore(value: 0)
        var out: T!
        DispatchQueue.main.async {
            out = block()
            sem.signal()
        }
        sem.wait()
        return out
    }

    // MARK: - Main Thread UI & AOT State Introspection

    private func collectStateOnMain() -> [String: Any] {
        guard let gvc = gameVC else {
            return ["ok": false, "error": "missing_game_vc"]
        }

        let winBounds = window?.bounds ?? UIScreen.main.bounds
        let scale = UIScreen.main.scale
        let orientationRaw = window?.windowScene?.interfaceOrientation.rawValue ?? 0
        let orientationName: String
        switch window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: orientationName = "landscapeLeft"
        case .landscapeRight: orientationName = "landscapeRight"
        case .portrait: orientationName = "portrait"
        case .portraitUpsideDown: orientationName = "portraitUpsideDown"
        default: orientationName = "unknown"
        }

        var diag = ra2_shell_diag_t()
        ra2_shell_diag_snapshot(&diag)
        var vw: UInt32 = 0
        var vh: UInt32 = 0
        var vfmt = RA2_PIXFMT_RGB565
        ra2_video_get_size(&vw, &vh, &vfmt)
        let gameFrame = ra2_aot_peek_u32(RA2HostLog.gameFrameVA)

        let nav = gvc.e2eLobbyNavigationController
        let topVC = nav?.topViewController

        var screenName = "unknown"
        var hallInfo: [String: Any]?
        var roomInfo: [String: Any]?
        var pickerInfo: [String: Any]?

        if !gvc.e2eIsLobbyVisible {
            screenName = "in_game"
        } else if let picker = topVC as? RA2MapPickerViewController {
            screenName = "map_picker"
            pickerInfo = picker.e2eStateSnapshot()
        } else if let room = topVC as? RA2RoomViewController {
            screenName = "room"
            roomInfo = room.e2eStateSnapshot()
        } else if let hall = topVC as? RA2LANHallViewController {
            screenName = "lan_lobby"
            hallInfo = hall.e2eStateSnapshot()
        }

        let modalChain = presentedChain(from: gvc)
        var modalScreenName = "none"
        var htAccountInfo: [String: Any]?
        var htServersInfo: [String: Any]?
        var htFriendsInfo: [String: Any]?
        var htChatInfo: [String: Any]?

        if let modalTop = findTopModalContentController(in: modalChain) {
            if let acct = modalTop as? RA2HTAccountViewController {
                modalScreenName = "ht_account"
                htAccountInfo = acct.e2eStateSnapshot()
            } else if let srv = modalTop as? RA2HTServerListViewController {
                modalScreenName = "ht_servers"
                htServersInfo = srv.e2eStateSnapshot()
            } else if let frd = modalTop as? RA2HTFriendsViewController {
                modalScreenName = "ht_friends"
                htFriendsInfo = frd.e2eStateSnapshot()
            } else if let chat = modalTop as? RA2HTChatViewController {
                modalScreenName = "ht_chat"
                htChatInfo = chat.e2eStateSnapshot()
            }
        }

        var alertInfo: [String: Any]?
        if let alert = findTopPresentedAlert(from: gvc) {
            alertInfo = [
                "title": alert.title ?? "",
                "message": alert.message ?? "",
                "actions": alert.actions.map { $0.title ?? "" },
                "text_fields": (alert.textFields ?? []).map { $0.text ?? "" }
            ]
        }

        let leftButtons: [[String: Any]] = (topVC?.navigationItem.leftBarButtonItems ?? []).map {
            ["title": $0.title ?? "", "enabled": $0.isEnabled]
        }
        let rightButtons: [[String: Any]] = (topVC?.navigationItem.rightBarButtonItems ?? []).map {
            ["title": $0.title ?? "", "enabled": $0.isEnabled]
        }
        let hasMissingAssetsBtn = leftButtons.contains {
            ($0["title"] as? String) == "Missing Assets"
        }

        var relayDict: [String: Any]?
        if let srv = gvc.e2eBridgeAdapter.activeEmbeddedServer {
            let st = srv.relayStats()
            relayDict = [
                "running": st.isRunning,
                "bound_port": Int(st.boundPort),
                "http_port": Int(srv.httpPort),
                "discovery_port": Int(srv.boundDiscoveryPort),
                "packets_received": st.packetsReceived,
                "packets_forwarded": st.packetsForwarded,
                "packets_queued_initially": st.packetsQueuedInitially,
                "packets_dropped": st.packetsDropped,
                "registered_clients": st.registeredClientIds.map { Int($0) },
                "completed_jobs": srv.resultsSnapshot().count
            ]
        }

        let idiomName: String
        switch gvc.traitCollection.userInterfaceIdiom {
        case .phone: idiomName = "phone"
        case .pad: idiomName = "pad"
        default: idiomName = "other"
        }
        gvc.view.layoutIfNeeded()
        let vpLayout = gvc.resolveCurrentViewportLayout()
        let metalFrame = gvc.e2eMetalCanvasFrameInView
        let touchFrame = gvc.e2eTouchCanvasFrameInView
        let hudFrame = gvc.e2eHUDStackFrameInView

        var payload: [String: Any] = [
            "ok": true,
            "pid": Int(getpid()),
            "client_id": gvc.e2eBridgeAdapter.clientId,
            "device_idiom": idiomName,
            "active_protocol": gvc.e2eLobbyRegistry.activeAdapterId,
            "screen": screenName,
            "modal_screen": modalScreenName,
            "lobby_visible": gvc.e2eIsLobbyVisible,
            "match_running": gvc.e2eIsMatchRunning,
            "window_size_pt": [Double(winBounds.width), Double(winBounds.height)],
            "safe_area_insets_pt": [
                "top": vpLayout.safeInsets.top,
                "left": vpLayout.safeInsets.left,
                "bottom": vpLayout.safeInsets.bottom,
                "right": vpLayout.safeInsets.right
            ],
            "canvas_frame_pt": [
                Double(metalFrame.minX),
                Double(metalFrame.minY),
                Double(metalFrame.width),
                Double(metalFrame.height)
            ],
            "touch_frame_pt": [
                Double(touchFrame.minX),
                Double(touchFrame.minY),
                Double(touchFrame.width),
                Double(touchFrame.height)
            ],
            "fitted_game_rect_pt": [
                vpLayout.fittedGameRectInView.x,
                vpLayout.fittedGameRectInView.y,
                vpLayout.fittedGameRectInView.width,
                vpLayout.fittedGameRectInView.height
            ],
            "right_sidebar_rect_pt": [
                vpLayout.rightBuildSidebarRectInView.x,
                vpLayout.rightBuildSidebarRectInView.y,
                vpLayout.rightBuildSidebarRectInView.width,
                vpLayout.rightBuildSidebarRectInView.height
            ],
            "hud_stack_frame_pt": [
                Double(hudFrame.minX),
                Double(hudFrame.minY),
                Double(hudFrame.width),
                Double(hudFrame.height)
            ],
            "screen_scale": Double(scale),
            "interface_orientation": orientationName,
            "interface_orientation_raw": orientationRaw,
            "nav_title": topVC?.title ?? "",
            "left_bar_buttons": leftButtons,
            "right_bar_buttons": rightButtons,
            "has_missing_assets_button": hasMissingAssetsBtn,
            "asset_problems": gvc.e2eAssetProblems,
            "hud_status_text": gvc.e2eStatusText,
            "hud_perf_text": gvc.e2ePerfText,
            "hud_buttons": gvc.e2eHUDButtonTitles,
            "engine": [
                "game_frame": Int(gameFrame),
                "aot_presented": NSNumber(value: diag.aot_presented),
                "aot_nonblack": NSNumber(value: diag.aot_nonblack),
                "metal_draws": NSNumber(value: diag.metal_draws),
                "metal_uploads": NSNumber(value: diag.metal_uploads),
                "metal_skips": NSNumber(value: diag.metal_skips),
                "video_width": Int(vw),
                "video_height": Int(vh),
                "phys_footprint_mb": Int(diag.phys_footprint / 1_048_576),
                "resident_mb": Int(diag.resident / 1_048_576)
            ],
            "documents_dir": RA2HostLog.documentsRoot.path,
            "assets_dir": RA2Assets.assetsURL.path,
            "user_dir": RA2Assets.userURL.path
        ]
        if let hallInfo = hallInfo { payload["lan_lobby"] = hallInfo }
        if let roomInfo = roomInfo { payload["room_view"] = roomInfo }
        if let pickerInfo = pickerInfo { payload["map_picker"] = pickerInfo }
        if let htAccountInfo = htAccountInfo { payload["ht_account"] = htAccountInfo }
        if let htServersInfo = htServersInfo { payload["ht_servers"] = htServersInfo }
        if let htFriendsInfo = htFriendsInfo { payload["ht_friends"] = htFriendsInfo }
        if let htChatInfo = htChatInfo { payload["ht_chat"] = htChatInfo }
        if let alertInfo = alertInfo { payload["presented_alert"] = alertInfo }
        if let relayDict = relayDict { payload["udp_relay"] = relayDict }
        return payload
    }

    private func captureWindowThumbnailOnMain() -> Data? {
        guard let win = window, win.bounds.width > 10, win.bounds.height > 10 else {
            return nil
        }
        let aspect = win.bounds.height / win.bounds.width
        let targetSize = CGSize(width: 320.0, height: max(120.0, (320.0 * aspect).rounded()))
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: fmt)
        let img = renderer.image { _ in
            _ = win.drawHierarchy(in: CGRect(origin: .zero, size: targetSize), afterScreenUpdates: false)
        }
        return img.pngData()
    }

    private func performActionOnMain(
        action: String,
        params: [String: Any]
    ) -> (Int, [String: Any]) {
        guard let gvc = gameVC else {
            return (500, ["ok": false, "error": "missing_game_vc"])
        }
        let topVC = gvc.e2eLobbyNavigationController?.topViewController

        switch action {
        case "recheck_assets":
            let problems = gvc.e2eRecheckAssetsSync()
            return (200, ["ok": true, "asset_problems": problems])

        case "dismiss_alert":
            if let alert = findTopPresentedAlert(from: gvc) {
                alert.dismiss(animated: false)
                return (200, ["ok": true, "dismissed": true])
            }
            return (200, ["ok": true, "dismissed": false])

        case "set_player_name":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let name = (params["name"] as? String) ?? "Commander"
            let applied = hall.e2eSetPlayerNameViaUI(name)
            return (200, ["ok": true, "player_name": applied])

        case "refresh_discovery":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            hall.e2eRefreshDiscoveryViaUI()
            return (200, ["ok": true])

        case "create_room":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let roomName = (params["room_name"] as? String) ?? ""
            let port = Int32((params["http_port"] as? NSNumber)?.intValue ?? 16080)
            let token = (params["token"] as? String) ?? ""
            let started = hall.e2eCreateRoomViaUI(roomName: roomName, httpPort: port, token: token)
            return (started ? 200 : 409, ["ok": started])

        case "join_discovered_room":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let roomName = params["room_name"] as? String
            let rowIdx = (params["row_index"] as? NSNumber)?.intValue
            let joined = hall.e2eJoinDiscoveredRoomViaUI(roomName: roomName, rowIndex: rowIdx)
            return (joined ? 200 : 409, ["ok": joined])

        case "open_map_picker":
            guard let room = topVC as? RA2RoomViewController else {
                return (409, ["ok": false, "error": "not_on_room_screen"])
            }
            let opened = room.e2eOpenMapPickerViaUI()
            return (opened ? 200 : 409, ["ok": opened])

        case "scroll_to_map":
            guard let picker = topVC as? RA2MapPickerViewController else {
                return (409, ["ok": false, "error": "not_on_map_picker"])
            }
            let mapId = (params["map_id"] as? String) ?? ""
            let scrolled = picker.e2eScrollToMap(mapId: mapId)
            return (scrolled ? 200 : 404, ["ok": scrolled, "map_id": mapId])

        case "select_map":
            guard let picker = topVC as? RA2MapPickerViewController else {
                return (409, ["ok": false, "error": "not_on_map_picker"])
            }
            let mapId = (params["map_id"] as? String) ?? ""
            let selected = picker.e2eSelectMapViaUI(mapId: mapId)
            return (selected ? 200 : 404, ["ok": selected, "map_id": mapId])

        case "tap_room_primary":
            guard let room = topVC as? RA2RoomViewController else {
                return (409, ["ok": false, "error": "not_on_room_screen"])
            }
            let tapped = room.e2eTapPrimaryActionViaUI()
            return (tapped ? 200 : 409, ["ok": tapped])

        case "refresh_perf_hud":
            gvc.e2eRefreshPerfHUDNow()
            return (200, ["ok": true, "hud_perf_text": gvc.e2ePerfText])

        case "stop_match":
            let requested = gvc.e2eRequestStopMatch()
            return (200, ["ok": true, "requested": requested])

        case "select_protocol":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let pid = (params["protocol_id"] as? String) ?? "bridge"
            let ok = hall.e2eSelectProtocolViaUI(pid)
            return (ok ? 200 : 409, ["ok": ok, "active_protocol": gvc.e2eLobbyRegistry.activeAdapterId])

        case "open_protocol_menu":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let ok = hall.e2eOpenProtocolMenuViaUI()
            return (ok ? 200 : 409, ["ok": ok])

        case "dismiss_protocol_menu":
            if let hall = topVC as? RA2LANHallViewController {
                hall.e2eDismissProtocolMenuViaUI()
            }
            return (200, ["ok": true])

        case "ht_open_account":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let ok = hall.e2eOpenHTAccountSheetViaUI()
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_fill_credentials":
            guard let acct = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTAccountViewController else {
                return (409, ["ok": false, "error": "ht_account_not_open"])
            }
            let user = (params["username"] as? String) ?? ""
            let pwd = (params["password"] as? String) ?? ""
            let vcode = (params["verification_code"] as? String) ?? ""
            let rem = (params["remember"] as? Bool) ?? true
            acct.e2eFillCredentialsViaUI(
                username: user,
                password: pwd,
                verificationCode: vcode,
                rememberInKeychain: rem
            )
            return (200, ["ok": true])

        case "ht_submit_signin":
            guard let acct = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTAccountViewController else {
                return (409, ["ok": false, "error": "ht_account_not_open"])
            }
            let ok = acct.e2eSubmitSignInViaUI()
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_submit_nickname":
            guard let acct = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTAccountViewController else {
                return (409, ["ok": false, "error": "ht_account_not_open"])
            }
            let nick = (params["nickname"] as? String) ?? ""
            let ok = acct.e2eSubmitNicknameViaUI(nick)
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_open_servers":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let ok = hall.e2eOpenHTServersSheetViaUI()
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_probe_servers":
            guard let srv = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTServerListViewController else {
                return (409, ["ok": false, "error": "ht_servers_not_open"])
            }
            srv.e2eProbeLatenciesViaUI()
            return (200, ["ok": true])

        case "ht_add_custom_server":
            guard let srv = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTServerListViewController else {
                return (409, ["ok": false, "error": "ht_servers_not_open"])
            }
            let cid = (params["id"] as? String) ?? "custom-proxy"
            let name = (params["display_name"] as? String) ?? "Overseas TCP Relay"
            let host = (params["host"] as? String) ?? "127.0.0.1"
            let port = (params["port"] as? NSNumber)?.intValue ?? 17411
            let ok = srv.e2eAddCustomGatewayViaUI(id: cid, displayName: name, host: host, port: port)
            return (ok ? 200 : 400, ["ok": ok])

        case "ht_switch_server":
            guard let srv = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTServerListViewController else {
                return (409, ["ok": false, "error": "ht_servers_not_open"])
            }
            let serverId = (params["server_id"] as? String) ?? ""
            let ok = srv.e2eSwitchGatewayViaUI(serverId: serverId)
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_close_sheet":
            let chain = presentedChain(from: gvc)
            if let modalTop = findTopModalContentController(in: chain) {
                if let acct = modalTop as? RA2HTAccountViewController {
                    acct.e2eTapDoneViaUI()
                } else if let srv = modalTop as? RA2HTServerListViewController {
                    srv.e2eTapDoneViaUI()
                } else if let frd = modalTop as? RA2HTFriendsViewController {
                    frd.e2eTapDoneViaUI()
                } else {
                    modalTop.dismiss(animated: false)
                }
                return (200, ["ok": true, "closed": true])
            }
            return (200, ["ok": true, "closed": false])

        case "ht_set_filters":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let pid = (params["partition_id"] as? NSNumber).map { Int32($0.intValue) }
            let ok = hall.e2eSetHTFiltersViaUI(
                onlyWaiting: params["only_waiting"] as? Bool,
                hideUnsupportedMods: params["hide_unsupported_mods"] as? Bool,
                variantRaw: params["variant"] as? String,
                categoryRaw: params["category"] as? String,
                partitionId: pid,
                clearPartition: (params["clear_partition"] as? Bool) ?? false
            )
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_set_search_freeze":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let searchText = params["search_text"] as? String
            let frozen = (params["frozen"] as? Bool) ?? false
            let scrollToRooms = (params["scroll_to_rooms"] as? Bool) ?? false
            let ok = hall.e2eSetHTSearchAndFreezeViaUI(
                searchText: searchText,
                frozen: frozen,
                scrollToRoomsSection: scrollToRooms
            )
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_join_room_number":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let roomNo = Int32((params["room_number"] as? NSNumber)?.intValue ?? 0)
            let pwd = params["password"] as? String
            let ok = hall.e2eJoinHTRoomByNumberViaUI(roomNumber: roomNo, password: pwd)
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_respond_friend_request":
            guard let htSvc = gvc.e2eLobbyRegistry.htPlatformService else {
                return (500, ["ok": false, "error": "ht_service_missing"])
            }
            let uid = Int32((params["requester_uid"] as? NSNumber)?.intValue ?? 0)
            let accept = (params["accept"] as? Bool) ?? true
            htSvc.respondToFriendRequest(requesterUid: uid, accept: accept) { _ in }
            return (200, ["ok": true])

        case "ht_open_friends":
            guard let hall = topVC as? RA2LANHallViewController else {
                return (409, ["ok": false, "error": "not_on_lan_lobby"])
            }
            let ok = hall.e2eOpenHTFriendsSheetViaUI()
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_open_chat":
            guard let frd = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTFriendsViewController else {
                return (409, ["ok": false, "error": "ht_friends_not_open"])
            }
            let nick = (params["nickname"] as? String) ?? ""
            let ok = frd.e2eOpenChatForFriendViaUI(nickname: nick)
            return (ok ? 200 : 404, ["ok": ok])

        case "ht_send_chat":
            guard let chat = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTChatViewController else {
                return (409, ["ok": false, "error": "ht_chat_not_open"])
            }
            let msg = (params["text"] as? String) ?? ""
            let ok = chat.e2eSendMessageViaUI(msg)
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_pop_chat":
            guard let chat = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTChatViewController else {
                return (409, ["ok": false, "error": "ht_chat_not_open"])
            }
            let ok = chat.e2ePopBackViaUI()
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_accept_invite":
            guard let frd = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTFriendsViewController else {
                return (409, ["ok": false, "error": "ht_friends_not_open"])
            }
            let pwd = params["password"] as? String
            let ok = frd.e2eAcceptFirstInviteViaUI(password: pwd)
            return (ok ? 200 : 409, ["ok": ok])

        case "ht_send_room_invite":
            guard let frd = findTopModalContentController(in: presentedChain(from: gvc)) as? RA2HTFriendsViewController else {
                return (409, ["ok": false, "error": "ht_friends_not_open"])
            }
            let nick = (params["nickname"] as? String) ?? ""
            let ok = frd.e2eSendRoomInviteToFriendViaUI(nickname: nick)
            return (ok ? 200 : 409, ["ok": ok])

        case "room_open_invite":
            guard let room = topVC as? RA2RoomViewController else {
                return (409, ["ok": false, "error": "not_on_room_screen"])
            }
            let ok = room.e2eOpenInRoomInviteFriendsViaUI()
            return (ok ? 200 : 409, ["ok": ok])

        case "room_configure_slot":
            guard let room = topVC as? RA2RoomViewController else {
                return (409, ["ok": false, "error": "not_on_room_screen"])
            }
            let slotNo = (params["slot"] as? NSNumber)?.intValue ?? 2
            let setOpen = (params["set_open"] as? Bool) ?? false
            let aiDiff = (params["ai_difficulty"] as? NSNumber)?.intValue
            let side = (params["side"] as? NSNumber)?.intValue
            let color = (params["color"] as? NSNumber)?.intValue
            let pos = params["pos"] as? String
            let team = (params["team"] as? NSNumber)?.intValue
            let ok = room.e2eConfigureSlotViaUI(
                slotNumber: slotNo,
                setOpen: setOpen,
                aiDifficulty: aiDiff,
                side: side,
                color: color,
                pos: pos,
                team: team
            )
            return (ok ? 200 : 409, ["ok": ok])

        case "room_leave":
            guard let room = topVC as? RA2RoomViewController else {
                return (409, ["ok": false, "error": "not_on_room_screen"])
            }
            let ok = room.e2eLeaveOrCloseRoomViaUI()
            return (ok ? 200 : 409, ["ok": ok])

        default:
            return (400, ["ok": false, "error": "unknown_action:\(action)"])
        }
    }

    private func presentedChain(from gvc: RA2GameViewController) -> [UIViewController] {
        var roots: [UIViewController] = [gvc]
        if let nav = gvc.e2eLobbyNavigationController {
            roots.append(nav)
            if let top = nav.topViewController {
                roots.append(top)
            }
        }
        var seen = Set<ObjectIdentifier>()
        var chain: [UIViewController] = []
        for r in roots {
            var cur = r.presentedViewController
            while let vc = cur, !vc.isBeingDismissed {
                let oid = ObjectIdentifier(vc)
                if !seen.contains(oid) {
                    seen.insert(oid)
                    chain.append(vc)
                }
                cur = vc.presentedViewController
            }
        }
        return chain
    }

    private func findTopModalContentController(in chain: [UIViewController]) -> UIViewController? {
        for vc in chain.reversed() {
            if vc is UIAlertController { continue }
            if let nav = vc as? UINavigationController {
                return nav.topViewController ?? nav
            }
            return vc
        }
        return nil
    }

    private func findTopPresentedAlert(from root: UIViewController) -> UIAlertController? {
        if let gvc = root as? RA2GameViewController {
            for vc in presentedChain(from: gvc).reversed() {
                if let alert = vc as? UIAlertController {
                    return alert
                }
            }
        }
        var cur: UIViewController = root
        while let next = cur.presentedViewController, !next.isBeingDismissed {
            if let alert = next as? UIAlertController {
                return alert
            }
            cur = next
        }
        return nil
    }

    // MARK: - Minimal POSIX HTTP Wire Helpers

    private struct RawRequest {
        let method: String
        let path: String
        let body: Data
    }

    private func readHTTPRequest(fd: Int32) -> RawRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var sepRange: Range<Data.Index>?

        while sepRange == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
            if buffer.count > 1_048_576 { return nil }
            sepRange = buffer.range(of: sep)
        }

        guard let range = sepRange,
              let hdrStr = String(data: buffer.subdata(in: 0..<range.lowerBound), encoding: .isoLatin1)
        else {
            return nil
        }

        let lines = hdrStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return nil }
        let parts = reqLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? rawTarget

        var contentLen = 0
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if k == "content-length", let parsed = Int(v), parsed >= 0 {
                    contentLen = parsed
                }
            }
        }
        guard contentLen <= 1_048_576 else { return nil }

        var body = Data(buffer[range.upperBound...])
        while body.count < contentLen {
            let n = recv(fd, &chunk, min(chunk.count, contentLen - body.count), 0)
            if n <= 0 { return nil }
            body.append(chunk, count: n)
        }
        if body.count > contentLen {
            body = body.subdata(in: 0..<contentLen)
        }
        return RawRequest(method: method, path: path, body: body)
    }

    private func writeJSONResponse(fd: Int32, statusCode: Int, payload: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: []))
            ?? Data("{\"ok\":false}".utf8)
        writeBinaryResponse(
            fd: fd,
            statusCode: statusCode,
            contentType: "application/json; charset=utf-8",
            body: data
        )
    }

    private func writeBinaryResponse(
        fd: Int32,
        statusCode: Int,
        contentType: String,
        body: Data
    ) {
        let reason: String
        switch statusCode {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 404: reason = "Not Found"
        case 409: reason = "Conflict"
        default: reason = "Internal Server Error"
        }
        let header = [
            "HTTP/1.1 \(statusCode) \(reason)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Connection: close"
        ].joined(separator: "\r\n") + "\r\n\r\n"

        var wire = Data(header.utf8)
        wire.append(body)
        wire.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                sent += n
            }
        }
    }
}
#endif
