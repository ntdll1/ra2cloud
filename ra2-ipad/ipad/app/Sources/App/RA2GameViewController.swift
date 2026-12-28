import UIKit

/// Root full-screen landscape view controller hosting:
///  - RA2MetalView (framebuffer presentation)
///  - RA2TouchInputView (multi-touch + external keyboard/mouse)
///  - Compact HUD overlay for RA2 tactical modes (Force-Attack, Force-Move,
///    Waypoint, Right-Click, Sell, Repair, Reset Zoom) + bridge status badge.
final class RA2GameViewController: UIViewController {
    private let metalView = RA2MetalView(frame: .zero, device: nil)
    private let touchView = RA2TouchInputView(frame: .zero)
    private let statusLabel = UILabel()
    private let hudStack = UIStackView()

    private let engineController: RA2EngineController

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    init(bridgeHost: String = "127.0.0.1", bridgePort: Int32 = 18080, token: String = "") {
        let cfg = RA2BridgeSession.Config(
            host: bridgeHost,
            port: bridgePort,
            token: token,
            gameDir: RA2EngineController.defaultGameDirectory()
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
            self?.statusLabel.text = "  \(text)  "
        }
        engineController.startHAL(width: 800, height: 600)
        engineController.startBridgePolling()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        touchView.becomeFirstResponder()
        ra2_input_set_app_active(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        ra2_input_set_app_active(false)
    }

    private func setupCanvasViews() {
        metalView.translatesAutoresizingMaskIntoConstraints = false
        touchView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(metalView)
        view.addSubview(touchView)

        NSLayoutConstraint.activate([
            metalView.topAnchor.constraint(equalTo: view.topAnchor),
            metalView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            metalView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            touchView.topAnchor.constraint(equalTo: view.topAnchor),
            touchView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            touchView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            touchView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    private func setupHUDOverlay() {
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = .white
        statusLabel.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        statusLabel.layer.cornerRadius = 6
        statusLabel.clipsToBounds = true
        statusLabel.text = "  Initializing...  "
        view.addSubview(statusLabel)

        hudStack.translatesAutoresizingMaskIntoConstraints = false
        hudStack.axis = .vertical
        hudStack.spacing = 8
        hudStack.alignment = .fill
        view.addSubview(hudStack)

        let buttons: [(String, Selector)] = [
            ("F-Atk",  #selector(tapForceAttack)),
            ("F-Move", #selector(tapForceMove)),
            ("RMB",    #selector(tapRightClickMode)),
            ("Waypt",  #selector(tapWaypoint)),
            ("Sell",   #selector(tapSell)),
            ("Repair", #selector(tapRepair)),
            ("1:1",    #selector(tapResetZoom)),
            ("Bridge", #selector(tapBridgeSettings))
        ]
        for (title, action) in buttons {
            let btn = UIButton(type: .system)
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
        }

        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            statusLabel.heightAnchor.constraint(equalToConstant: 24),

            hudStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            hudStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            hudStack.widthAnchor.constraint(equalToConstant: 72)
        ])
    }

    @objc private func tapForceAttack()    { ra2_input_set_mode(RA2_INPUT_MODE_FORCE_ATTACK, false) }
    @objc private func tapForceMove()      { ra2_input_set_mode(RA2_INPUT_MODE_FORCE_MOVE, false) }
    @objc private func tapRightClickMode() { ra2_input_set_mode(RA2_INPUT_MODE_RIGHT_CLICK, false) }
    @objc private func tapWaypoint()       { ra2_input_set_mode(RA2_INPUT_MODE_WAYPOINT, false) }
    @objc private func tapResetZoom()      { ra2_video_reset_viewport() }

    @objc private func tapSell() {
        ra2_input_key_event(UInt8(ascii: "X"), true, UInt32(UnicodeScalar("x").value))
        ra2_input_key_event(UInt8(ascii: "X"), false, 0)
    }

    @objc private func tapBridgeSettings() {
        let settings = RA2BridgeSettingsViewController()
        settings.onSave = { [weak self] values in
            self?.engineController.updateBridgeConfig(
                host: values.host, port: values.port, token: values.token)
        }
        let nav = UINavigationController(rootViewController: settings)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }

    @objc private func tapRepair() {
        ra2_input_key_event(UInt8(ascii: "K"), true, UInt32(UnicodeScalar("k").value))
        ra2_input_key_event(UInt8(ascii: "K"), false, 0)
    }
}
