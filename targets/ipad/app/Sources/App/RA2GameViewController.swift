import UIKit

/// Root full-screen landscape view controller hosting:
///  - RA2MetalView (framebuffer presentation during active matches)
///  - RA2TouchInputView (multi-touch + external keyboard/mouse during active matches)
///  - Compact 3-button tactical HUD overlay (F-Atk, F-Move, Home) + live FPS/CPU/MEM indicator
///  - Unified full-screen Native iPadOS Light Grouped Table Lobby (`UINavigationController`:
///    `RA2LANHallViewController` -> `RA2RoomViewController` -> `RA2MapPickerViewController`),
///    always visible whenever a match is not running.
private final class RA2HUDButton: UIButton {
    override var canBecomeFocused: Bool { false }

    /// A finger on a HUD button switches the last input device back to touch.
    /// Trackpad/mouse clicks (indirectPointer) do not. Nothing is sent to the game.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touches.contains(where: { $0.type != .indirectPointer }) {
            ra2_input_note_touch()
        }
        super.touchesBegan(touches, with: event)
    }
}

final class RA2GameViewController: UIViewController {
    private let metalView = RA2MetalView(frame: .zero, device: nil)
    private let touchView = RA2TouchInputView(frame: .zero)
    private let cursorOverlay = RA2HostCursorOverlayView(frame: .zero)
    private let statusLabel = UILabel()
    private let perfLabel = UILabel()
    private let hudStack = UIStackView()
    private var perfTimer: Timer?
    private var perfLastTime: CFTimeInterval = 0
    private var perfLastUploads: UInt64 = 0
    private var perfLastGameFrame: UInt32 = 0
    private var modeButtons: [(mode: ra2_input_mode_t, button: UIButton)] = []
    private var hudActionButtons: [UIButton] = []
    private var checkingAssets = false

    private let engineController = RA2EngineController()
    private let lobbyBridgeAdapter: RA2BridgeLobbyAdapter
    private let lobbyRegistry: RA2LobbyAdapterRegistry
    private let lobbyContainerView = UIView()
    private var lobbyNavController: UINavigationController?
    private weak var lobbyHallVC: RA2LANHallViewController?
    private var isLobbyVisible = true

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var shouldAutorotate: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    /// Lock the iPadOS pointer ONLY while an active match canvas is shown; while the Native Lobby
    /// or any modal alert is visible, unlock the pointer so UIKit controls work naturally.
    override var prefersPointerLocked: Bool {
        let modalActive = (presentedViewController != nil && presentedViewController?.isBeingDismissed != true)
        return !isLobbyVisible && !modalActive
    }

    override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
        isLobbyVisible
    }

    private var pointerLockObserver: NSObjectProtocol?

    init() {
        let bridgeAdapter = RA2BridgeLobbyAdapter(configuration: .init(
            clientId: RA2LobbyPreferences.clientId,
            assetDirectoriesProvider: { [RA2Assets.assetsURL] },
            userDirectoryProvider: { RA2Assets.userURL },
            logger: { RA2HostLog.log($0) }
        ))
        var htConfig = RA2HTPlatformLobbyAdapter.Configuration(
            clientId: RA2LobbyPreferences.clientId,
            assetDirectoriesProvider: { [RA2Assets.assetsURL] },
            userDirectoryProvider: { RA2Assets.userURL }
        )
        #if targetEnvironment(simulator)
        Self.applySimulatorE2EHTConfiguration(&htConfig)
        #endif
        let htAdapter = RA2HTPlatformLobbyAdapter(configuration: htConfig)
        self.lobbyBridgeAdapter = bridgeAdapter
        self.lobbyRegistry = RA2LobbyAdapterRegistry(
            primaryBridgeAdapter: bridgeAdapter,
            htPlatformAdapter: htAdapter
        )
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground

        setupCanvasViews()
        setupHUDOverlay()
        setupNativeLobbyOverlay()

        engineController.onStatusUpdate = { [weak self] text in
            self?.statusLabel.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        engineController.onAssetProblems = { [weak self] problems in
            guard let self = self else { return }
            self.lobbyHallVC?.notifyAssetsUpdated()
            if !problems.isEmpty {
                self.presentTopLobbyAlert(
                    title: "Missing Game Assets",
                    message: RA2Assets.importInstructions + "\n\n" + problems.map { "- " + $0 }.joined(separator: "\n")
                )
            }
        }
        engineController.startHAL(width: 800, height: 600)
        metalView.onBeforeFrame = { [weak self] in
            self?.engineController.syncTouchPark()
        }
        touchView.onBeforeTouch = { [weak self] in
            self?.engineController.syncTouchPark()
        }
        metalView.syncViewportBounds()

        bindLobbyMatchCallbacks()

        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        startPerfTimer()
        recheckAssets()
    }

    deinit {
        perfTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        metalView.syncViewportBounds()
        keepTopLayersOrdered()
        publishHUDRects()
    }

    /// Ensures the Native Lobby overlay sits above everything when not in a match,
    /// and the host cursor overlay stays topmost during gameplay.
    private func keepTopLayersOrdered() {
        if lobbyContainerView.superview === view && !lobbyContainerView.isHidden {
            view.bringSubviewToFront(lobbyContainerView)
        } else if cursorOverlay.superview === view, view.subviews.last !== cursorOverlay {
            view.bringSubviewToFront(cursorOverlay)
        }
    }

    /// HUD buttons in touch-view coordinates, in hudActionButtons order, for
    /// locked mouse hit testing in the HAL.
    private func publishHUDRects() {
        if isLobbyVisible {
            ra2_input_set_hud_rects(nil, 0)
            return
        }
        var rects: [ra2_hud_rect_t] = []
        for button in hudActionButtons {
            let r = button.convert(button.bounds, to: touchView)
            rects.append(ra2_hud_rect_t(x: Float(r.minX), y: Float(r.minY), w: Float(r.width), h: Float(r.height)))
        }
        ra2_input_set_hud_rects(rects, UInt32(rects.count))
    }

    private func activateHUDButton(at index: Int) {
        guard !isLobbyVisible, index >= 0, index < hudActionButtons.count else { return }
        let btn = hudActionButtons[index]
        guard btn.isEnabled else { return }
        btn.sendActions(for: .touchUpInside)
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.metalView.syncViewportBounds()
        }, completion: { [weak self] _ in
            self?.metalView.syncViewportBounds()
        })
    }

    func shutdownForTermination() {
        stopPerfTimer()
        metalView.isPaused = true
        touchView.releaseAllInputs()
        for adapter in lobbyRegistry.adapters {
            adapter.stopDiscovery()
            adapter.leaveOrCloseRoom(completion: nil)
        }
        engineController.stopAll()
    }

    @objc private func appDidBecomeActive() {
        metalView.isPaused = false
        startPerfTimer()
        metalView.syncViewportBounds()
        ra2_input_set_app_active(true)
        restoreGameKeyFocus()
        engineController.resumeAudioIfNeeded()
        if engineController.assetsBlocked && !checkingAssets {
            recheckAssets()
        }
    }

    @objc private func appWillResignActive() {
        touchView.releaseAllInputs()
        ra2_input_set_app_active(false)
        updateModeButtonStyles()
    }

    @objc private func appDidEnterBackground() {
        stopPerfTimer()
        metalView.isPaused = true
        touchView.releaseAllInputs()
        ra2_input_set_app_active(false)
        updateModeButtonStyles()
    }

    @objc private func recheckAssets() {
        guard !checkingAssets else { return }
        checkingAssets = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let problems = RA2Assets.validate()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.checkingAssets = false
                self.engineController.setAssetProblems(problems)
                self.lobbyHallVC?.notifyAssetsUpdated()
            }
        }
    }

    // MARK: - Unified Native Lobby Overlay & Match Transitions

    private func setupNativeLobbyOverlay() {
        lobbyContainerView.translatesAutoresizingMaskIntoConstraints = false
        lobbyContainerView.overrideUserInterfaceStyle = .light
        lobbyContainerView.backgroundColor = .systemGroupedBackground
        view.addSubview(lobbyContainerView)

        NSLayoutConstraint.activate([
            lobbyContainerView.topAnchor.constraint(equalTo: view.topAnchor),
            lobbyContainerView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            lobbyContainerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            lobbyContainerView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        let hallVC = RA2LANHallViewController(registry: lobbyRegistry)
        hallVC.assetProblemsProvider = { [weak self] in
            self?.engineController.latestAssetProblems ?? []
        }
        hallVC.onRequestAssetCheck = { [weak self] completion in
            guard let self = self else {
                completion?([])
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let problems = RA2Assets.validate()
                DispatchQueue.main.async {
                    self.engineController.setAssetProblems(problems)
                    self.lobbyHallVC?.notifyAssetsUpdated()
                    completion?(problems)
                }
            }
        }

        let nav = UINavigationController(rootViewController: hallVC)
        nav.overrideUserInterfaceStyle = .light
        nav.setNavigationBarHidden(false, animated: false)
        addChild(nav)
        nav.view.translatesAutoresizingMaskIntoConstraints = false
        lobbyContainerView.addSubview(nav.view)
        NSLayoutConstraint.activate([
            nav.view.topAnchor.constraint(equalTo: lobbyContainerView.topAnchor),
            nav.view.bottomAnchor.constraint(equalTo: lobbyContainerView.bottomAnchor),
            nav.view.leadingAnchor.constraint(equalTo: lobbyContainerView.leadingAnchor),
            nav.view.trailingAnchor.constraint(equalTo: lobbyContainerView.trailingAnchor)
        ])
        nav.didMove(toParent: self)

        self.lobbyHallVC = hallVC
        self.lobbyNavController = nav
        setLobbyVisible(true)
    }

    private func bindLobbyMatchCallbacks() {
        for adapter in lobbyRegistry.adapters {
            adapter.onMatchLaunch = { [weak self, weak adapter] launchCtx in
                guard let self = self else { return }
                self.startMatchFromNativeLobby(context: launchCtx, adapter: adapter)
            }
        }
    }

    private func setLobbyVisible(_ visible: Bool) {
        isLobbyVisible = visible
        lobbyContainerView.isHidden = !visible
        hudStack.isHidden = visible
        statusLabel.isHidden = visible
        perfLabel.isHidden = visible
        touchView.isUserInteractionEnabled = !visible
        if visible {
            touchView.releaseAllInputs()
            ra2_input_set_mode(RA2_INPUT_MODE_NORMAL, false)
            updateModeButtonStyles()
        }
        keepTopLayersOrdered()
        publishHUDRects()
        setNeedsUpdateOfPrefersPointerLocked()
        setNeedsFocusUpdate()
        if !visible {
            restoreGameKeyFocus()
        }
    }

    private func startMatchFromNativeLobby(
        context: RA2LobbyLaunchContext,
        adapter: RA2LobbyProtocolAdapter?
    ) {
        engineController.launchPreparedMatch(
            job: context.job,
            onMatchStarted: { [weak self] in
                // Hide the Lobby overlay while keeping RA2RoomViewController + embedded
                // HTTP server & UDP tunnel relay alive in the background during gameplay.
                self?.setLobbyVisible(false)
            },
            reportCompletion: { jobId, exitCode, done in
                guard let adapter = adapter else {
                    done(false)
                    return
                }
                adapter.reportMatchDone(jobId: jobId, exitCode: exitCode, completion: done)
            },
            onMatchFinished: { [weak self] exitCode in
                guard let self = self else { return }
                self.setLobbyVisible(true)
                self.lobbyHallVC?.notifyAssetsUpdated()
                if exitCode != 0 && !self.engineController.assetsBlocked {
                    self.presentTopLobbyAlert(
                        title: "Match Exited",
                        message: "The game engine exited with code \(exitCode) (\(RA2HostLog.aotResultName(exitCode))). Check Documents/ra2_host.log for details."
                    )
                }
            }
        )
    }

    private func presentTopLobbyAlert(title: String, message: String) {
        guard isLobbyVisible, let nav = lobbyNavController else { return }
        var top: UIViewController = nav
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        if top is UIAlertController { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        top.present(alert, animated: true)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfPrefersPointerLocked()
        if pointerLockObserver == nil {
            pointerLockObserver = NotificationCenter.default.addObserver(
                forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                let locked = self.view.window?.windowScene?.pointerLockState?.isLocked ?? false
                RA2HostLog.log("[ptr] pointer lock changed: locked=\(locked)")
                self.touchView.pointerLockChanged(locked: locked)
            }
        }
        let locked = view.window?.windowScene?.pointerLockState?.isLocked ?? false
        RA2HostLog.log("[ptr] viewDidAppear pointer locked=\(locked)")
        touchView.pointerLockChanged(locked: locked)
        if !isLobbyVisible {
            touchView.becomeFirstResponder()
        }
        ra2_input_set_app_active(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        touchView.releaseAllInputs()
        ra2_input_set_app_active(false)
        updateModeButtonStyles()
    }

    private func setupCanvasViews() {
        metalView.translatesAutoresizingMaskIntoConstraints = false
        touchView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(metalView)
        view.addSubview(touchView)
        cursorOverlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cursorOverlay)
        touchView.onHUDButtonActivated = { [weak self] index in
            self?.activateHUDButton(at: index)
        }

        NSLayoutConstraint.activate([
            metalView.topAnchor.constraint(equalTo: view.topAnchor),
            metalView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            metalView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            touchView.topAnchor.constraint(equalTo: view.topAnchor),
            touchView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            touchView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            touchView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            cursorOverlay.topAnchor.constraint(equalTo: metalView.topAnchor),
            cursorOverlay.bottomAnchor.constraint(equalTo: metalView.bottomAnchor),
            cursorOverlay.leadingAnchor.constraint(equalTo: metalView.leadingAnchor),
            cursorOverlay.trailingAnchor.constraint(equalTo: metalView.trailingAnchor)
        ])
    }

    private func setupHUDOverlay() {
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = .white
        statusLabel.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        statusLabel.layer.cornerRadius = 6
        statusLabel.clipsToBounds = true
        statusLabel.text = "Initializing..."
        view.addSubview(statusLabel)

        perfLabel.translatesAutoresizingMaskIntoConstraints = false
        perfLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        perfLabel.textColor = UIColor.white.withAlphaComponent(0.9)
        perfLabel.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        perfLabel.layer.cornerRadius = 6
        perfLabel.clipsToBounds = true
        perfLabel.isUserInteractionEnabled = false
        perfLabel.text = "  FPS --  CPU --  MEM --  "
        view.addSubview(perfLabel)

        hudStack.translatesAutoresizingMaskIntoConstraints = false
        hudStack.axis = .vertical
        hudStack.spacing = 8
        hudStack.alignment = .fill
        view.addSubview(hudStack)

        let buttons: [(String, Selector, ra2_input_mode_t?)] = [
            ("F-Atk",  #selector(tapForceAttack), RA2_INPUT_MODE_FORCE_ATTACK),
            ("F-Move", #selector(tapForceMove),   RA2_INPUT_MODE_FORCE_MOVE),
            ("Home",   #selector(tapHome),        nil)
        ]
        for (title, action, mode) in buttons {
            let btn = RA2HUDButton(type: .system)
            btn.setTitle(title, for: .normal)
            btn.setTitleColor(.white, for: .normal)
            btn.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
            btn.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            btn.layer.cornerRadius = 8
            btn.layer.borderWidth = 1
            btn.layer.borderColor = UIColor.white.withAlphaComponent(0.25).cgColor
            btn.contentEdgeInsets = UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
            btn.addTarget(self, action: action, for: .touchUpInside)
            hudStack.addArrangedSubview(btn)
            hudActionButtons.append(btn)
            if let mode {
                modeButtons.append((mode: mode, button: btn))
            }
        }

        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            statusLabel.heightAnchor.constraint(equalToConstant: 24),

            perfLabel.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 4),
            perfLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            perfLabel.heightAnchor.constraint(equalToConstant: 22),

            hudStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            hudStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            hudStack.widthAnchor.constraint(equalToConstant: 72)
        ])
    }

    private func startPerfTimer() {
        guard perfTimer == nil else { return }
        var d = ra2_shell_diag_t()
        ra2_shell_diag_snapshot(&d)
        perfLastTime = CACurrentMediaTime()
        perfLastUploads = d.metal_uploads
        perfLastGameFrame = ra2_aot_peek_u32(RA2HostLog.gameFrameVA)
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshPerfHUD()
        }
        timer.tolerance = 0.2
        perfTimer = timer
    }

    private func stopPerfTimer() {
        perfTimer?.invalidate()
        perfTimer = nil
    }

    private func refreshPerfHUD() {
        let now = CACurrentMediaTime()
        let dt = now - perfLastTime
        guard dt > 0.05 else { return }
        var d = ra2_shell_diag_t()
        ra2_shell_diag_snapshot(&d)
        let uploads = d.metal_uploads
        let renderFPS = uploads >= perfLastUploads ? Double(uploads - perfLastUploads) / dt : 0.0
        let gf = ra2_aot_peek_u32(RA2HostLog.gameFrameVA)
        let logicFPS: Double
        if gf > perfLastGameFrame && perfLastGameFrame > 0 {
            logicFPS = Double(gf - perfLastGameFrame) / dt
        } else {
            logicFPS = 0.0
        }
        perfLastTime = now
        perfLastUploads = uploads
        perfLastGameFrame = gf

        let fpsStr = logicFPS > 0.5
            ? String(format: "%.0f(L%.0f)", renderFPS, logicFPS)
            : String(format: "%.0f", renderFPS)
        let cpuStr = d.cpu_percent >= 0.0
            ? String(format: "%.0f%%", d.cpu_percent)
            : "--"
        let memBytes = d.phys_footprint > 0 ? d.phys_footprint : d.resident
        let memMB = memBytes / 1_048_576
        perfLabel.text = "  FPS \(fpsStr)  CPU \(cpuStr)  MEM \(memMB)M  "
    }

    private var isGameKeyInputActive: Bool {
        let modalActive = (presentedViewController != nil && presentedViewController?.isBeingDismissed != true)
        return !isLobbyVisible && !modalActive
    }

    private func restoreGameKeyFocus() {
        if isGameKeyInputActive {
            _ = touchView.becomeFirstResponder()
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if isGameKeyInputActive {
            restoreGameKeyFocus()
            if touchView.handleKeyPresses(presses, down: true) {
                return
            }
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if isGameKeyInputActive && touchView.handleKeyPresses(presses, down: false) {
            return
        }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if isGameKeyInputActive && touchView.handleKeyPresses(presses, down: false) {
            return
        }
        super.pressesCancelled(presses, with: event)
    }

    private func toggleInputMode(_ mode: ra2_input_mode_t) {
        let next = (ra2_input_get_mode() == mode) ? RA2_INPUT_MODE_NORMAL : mode
        ra2_input_set_mode(next, next != RA2_INPUT_MODE_NORMAL)
        updateModeButtonStyles()
        restoreGameKeyFocus()
    }

    private func updateModeButtonStyles() {
        let active = ra2_input_get_mode()
        for entry in modeButtons {
            let isOn = (entry.mode == active)
            entry.button.backgroundColor = isOn
                ? UIColor.systemOrange.withAlphaComponent(0.85)
                : UIColor.black.withAlphaComponent(0.65)
            entry.button.layer.borderColor = isOn
                ? UIColor.white.withAlphaComponent(0.9).cgColor
                : UIColor.white.withAlphaComponent(0.25).cgColor
        }
    }

    @objc private func tapForceAttack() { toggleInputMode(RA2_INPUT_MODE_FORCE_ATTACK) }
    @objc private func tapForceMove()   { toggleInputMode(RA2_INPUT_MODE_FORCE_MOVE) }

    @objc private func tapHome() {
        ra2_input_tap_command_key(UInt8(ascii: "H"), UInt32(UnicodeScalar("h").value))
        updateModeButtonStyles()
        restoreGameKeyFocus()
    }
}

#if targetEnvironment(simulator)
extension RA2GameViewController {
    static func applySimulatorE2EHTConfiguration(_ config: inout RA2HTPlatformLobbyAdapter.Configuration) {
        guard let rawJSON = ProcessInfo.processInfo.environment["RA2_SIM_HT_CONFIG_JSON"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawJSON.isEmpty,
              let data = rawJSON.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return
        }

        let initialProtocol = (dict["initial_protocol"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "bridge"
        if !initialProtocol.isEmpty {
            RA2LobbyPreferences.selectedAdapterId = initialProtocol
        }

        if let gwArray = dict["gateways"] as? [[String: Any]] {
            var parsedNodes: [RA2HTServerNode] = []
            for item in gwArray {
                guard let id = item["id"] as? String,
                      let name = item["displayName"] as? String,
                      let host = item["host"] as? String,
                      let portNum = (item["port"] as? NSNumber)?.intValue,
                      portNum >= 1 && portNum <= 65535
                else {
                    continue
                }
                parsedNodes.append(RA2HTServerNode(
                    id: id,
                    displayName: name,
                    host: host,
                    port: UInt16(portNum),
                    latencyMs: nil,
                    isCustom: (item["isCustom"] as? Bool) ?? false
                ))
            }
            if !parsedNodes.isEmpty {
                config.initialServerNodes = parsedNodes
                if let wantedActive = dict["active_server_id"] as? String,
                   parsedNodes.contains(where: { $0.id == wantedActive })
                {
                    config.initialActiveServerId = wantedActive
                } else {
                    config.initialActiveServerId = parsedNodes[0].id
                }
            }
        }

        if let mirrorList = dict["map_mirror_urls"] as? [String], !mirrorList.isEmpty {
            config.mapMirrorBaseURLs = mirrorList
        } else if let singleMirror = dict["map_mirror_url"] as? String, !singleMirror.isEmpty {
            config.mapMirrorBaseURLs = [singleMirror]
        }

        config.keychainStore = RA2HTInMemoryKeychainStore()
        if let ephemeralDefaults = UserDefaults(suiteName: "com.ra2ipad.sim-e2e.ht.\(getpid())") {
            config.userDefaults = ephemeralDefaults
        }
        config.roomListCoalesceInterval = 0.20
    }

    var e2eLobbyNavigationController: UINavigationController? { lobbyNavController }
    var e2eLobbyRegistry: RA2LobbyAdapterRegistry { lobbyRegistry }
    var e2eIsLobbyVisible: Bool { isLobbyVisible }
    var e2eIsMatchRunning: Bool { engineController.isMatchRunning }
    var e2eAssetProblems: [String] { engineController.latestAssetProblems }
    var e2eStatusText: String { statusLabel.text ?? "" }
    var e2ePerfText: String { perfLabel.text ?? "" }
    var e2eHUDButtonTitles: [String] { hudActionButtons.compactMap { $0.title(for: .normal) } }
    var e2eBridgeAdapter: RA2BridgeLobbyAdapter { lobbyBridgeAdapter }

    func e2eRecheckAssetsSync() -> [String] {
        let problems = RA2Assets.validate()
        engineController.setAssetProblems(problems)
        lobbyHallVC?.notifyAssetsUpdated()
        return problems
    }

    func e2eRefreshPerfHUDNow() {
        refreshPerfHUD()
    }

    func e2eRequestStopMatch() -> Bool {
        guard engineController.isMatchRunning else { return false }
        ra2_shell_aot_request_stop(0)
        return true
    }
}
#endif
