import UIKit

/// Root full-screen landscape view controller hosting:
///  - RA2MetalView (framebuffer presentation)
///  - RA2TouchInputView (multi-touch + external keyboard/mouse)
///  - Compact HUD overlay for RA2 tactical modes (Force-Attack, Force-Move,
///    Home) + bridge status badge + live FPS/CPU/MEM indicator.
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
    private let assetPanel = UIView()
    private let assetTextView = UITextView()
    private let assetRetryButton = UIButton(type: .system)
    private var checkingAssets = false

    private let engineController: RA2EngineController

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    // Landscape only (matches Info.plist; UIRequiresFullScreen keeps it enforced on iPad).
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var shouldAutorotate: Bool { true }
    // Top/bottom edges are RA2 edge-scroll zones: make Notification/Control Centre
    // and the Home indicator need a second swipe.
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    // Lock the iPadOS pointer while the game is shown; RA2TouchInputView then reads
    // raw GCMouse deltas and buttons (no system cursor, no edge gestures, no rotation).
    override var prefersPointerLocked: Bool { true }
    override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool { !assetPanel.isHidden }
    private var pointerLockObserver: NSObjectProtocol?

    init(
        bridgeHost: String = "127.0.0.1",
        bridgePort: Int32 = 18080,
        token: String = "",
        useHTTPS: Bool = false
    ) {
        let cfg = RA2BridgeSession.Config(
            host: bridgeHost,
            port: bridgePort,
            token: token,
            userDir: RA2EngineController.defaultUserDirectory(),
            useHTTPS: useHTTPS
        )
        self.engineController = RA2EngineController(bridgeConfig: cfg)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        setupCanvasViews()
        setupHUDOverlay()

        engineController.onStatusUpdate = { [weak self] text in
            self?.statusLabel.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        setupAssetPanel()
        engineController.onAssetProblems = { [weak self] problems in
            self?.showAssetProblems(problems)
        }
        engineController.startHAL(width: 800, height: 600)
        metalView.onBeforeFrame = { [weak self] in
            self?.engineController.syncTouchPark()
        }
        touchView.onBeforeTouch = { [weak self] in
            self?.engineController.syncTouchPark()
        }
        metalView.syncViewportBounds()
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
        keepCursorOverlayOnTop()
        publishHUDRects()
    }

    /// The host cursor is drawn above everything, including views added later.
    private func keepCursorOverlayOnTop() {
        if cursorOverlay.superview === view, view.subviews.last !== cursorOverlay {
            view.bringSubviewToFront(cursorOverlay)
        }
    }

    /// HUD buttons in touch-view coordinates, in hudActionButtons order, for
    /// locked mouse hit testing in the HAL.
    private func publishHUDRects() {
        var rects: [ra2_hud_rect_t] = []
        for button in hudActionButtons {
            let r = button.convert(button.bounds, to: touchView)
            rects.append(ra2_hud_rect_t(x: Float(r.minX), y: Float(r.minY), w: Float(r.width), h: Float(r.height)))
        }
        ra2_input_set_hud_rects(rects, UInt32(rects.count))
    }

    private func activateHUDButton(at index: Int) {
        guard index >= 0, index < hudActionButtons.count else { return }
        hudActionButtons[index].sendActions(for: .touchUpInside)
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
        // iPadOS kills apps that commit Metal command buffers in the background.
        stopPerfTimer()
        metalView.isPaused = true
        touchView.releaseAllInputs()
        ra2_input_set_app_active(false)
        updateModeButtonStyles()
    }

    @objc private func recheckAssets() {
        guard !checkingAssets else { return }
        checkingAssets = true
        assetRetryButton.isEnabled = false
        if !assetPanel.isHidden {
            assetTextView.text = "Checking game assets..."
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let problems = RA2Assets.validate()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.checkingAssets = false
                self.assetRetryButton.isEnabled = true
                self.engineController.setAssetProblems(problems)
                self.showAssetProblems(problems)
            }
        }
    }

    private func setupAssetPanel() {
        assetPanel.translatesAutoresizingMaskIntoConstraints = false
        assetPanel.backgroundColor = UIColor.black.withAlphaComponent(0.92)
        assetPanel.layer.cornerRadius = 12
        assetPanel.isHidden = true
        view.addSubview(assetPanel)

        assetTextView.translatesAutoresizingMaskIntoConstraints = false
        assetTextView.backgroundColor = .clear
        assetTextView.textColor = .white
        assetTextView.font = .systemFont(ofSize: 17)
        assetTextView.isEditable = false
        assetPanel.addSubview(assetTextView)

        assetRetryButton.translatesAutoresizingMaskIntoConstraints = false
        assetRetryButton.setTitle("Check Again", for: .normal)
        assetRetryButton.titleLabel?.font = .boldSystemFont(ofSize: 17)
        assetRetryButton.addTarget(self, action: #selector(recheckAssets), for: .touchUpInside)
        assetPanel.addSubview(assetRetryButton)

        NSLayoutConstraint.activate([
            assetPanel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            assetPanel.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            assetPanel.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.72),
            assetPanel.heightAnchor.constraint(equalTo: view.safeAreaLayoutGuide.heightAnchor, multiplier: 0.78),

            assetTextView.topAnchor.constraint(equalTo: assetPanel.topAnchor, constant: 16),
            assetTextView.leadingAnchor.constraint(equalTo: assetPanel.leadingAnchor, constant: 16),
            assetTextView.trailingAnchor.constraint(equalTo: assetPanel.trailingAnchor, constant: -16),
            assetTextView.bottomAnchor.constraint(equalTo: assetRetryButton.topAnchor, constant: -8),

            assetRetryButton.centerXAnchor.constraint(equalTo: assetPanel.centerXAnchor),
            assetRetryButton.bottomAnchor.constraint(equalTo: assetPanel.bottomAnchor, constant: -12),
            assetRetryButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    private func showAssetProblems(_ problems: [String]) {
        if problems.isEmpty {
            assetPanel.isHidden = true
            restoreGameKeyFocus()
            return
        }
        let nl = "\n"
        let lines = problems.map { "• " + $0 }.joined(separator: nl)
        assetTextView.text = "Unable to start the game" + nl + nl + RA2Assets.importInstructions + nl + nl + lines
        assetPanel.isHidden = false
        view.bringSubviewToFront(assetPanel)
        keepCursorOverlayOnTop()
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
        touchView.becomeFirstResponder()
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
        // Above the game and the (transparent) input view; never hit-tested.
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
            ("F-Atk",  #selector(tapForceAttack),    RA2_INPUT_MODE_FORCE_ATTACK),
            ("F-Move", #selector(tapForceMove),      RA2_INPUT_MODE_FORCE_MOVE),
            ("Home",   #selector(tapHome),           nil),
            ("Bridge", #selector(tapBridgeSettings), nil)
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
        return !modalActive && assetPanel.isHidden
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

    @objc private func tapForceAttack()    { toggleInputMode(RA2_INPUT_MODE_FORCE_ATTACK) }
    @objc private func tapForceMove()      { toggleInputMode(RA2_INPUT_MODE_FORCE_MOVE) }

    @objc private func tapBridgeSettings() {
        let settings = RA2BridgeSettingsViewController()
        settings.onSave = { [weak self] values in
            self?.engineController.updateBridgeConfig(
                host: values.host,
                port: values.port,
                token: values.token,
                useHTTPS: values.useHTTPS
            )
        }
        settings.onDismiss = { [weak self] in
            self?.restoreGameKeyFocus()
        }
        let nav = UINavigationController(rootViewController: settings)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }

    @objc private func tapHome() {
        ra2_input_tap_command_key(UInt8(ascii: "H"), UInt32(UnicodeScalar("h").value))
        updateModeButtonStyles()
        restoreGameKeyFocus()
    }
}
