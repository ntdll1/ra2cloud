import UIKit

/// Visual palette shared by `RA2LANHallViewController` and `RA2RoomViewController`.
enum RA2LobbyTheme {
    static let background = UIColor(red: 0.07, green: 0.09, blue: 0.13, alpha: 1.0)
    static let barBackground = UIColor(red: 0.10, green: 0.13, blue: 0.18, alpha: 1.0)
    static let cardBackground = UIColor(red: 0.12, green: 0.15, blue: 0.21, alpha: 1.0)
    static let fieldBackground = UIColor(red: 0.08, green: 0.10, blue: 0.15, alpha: 1.0)
    static let border = UIColor(red: 0.22, green: 0.28, blue: 0.38, alpha: 1.0)
    static let accentRed = UIColor(red: 0.80, green: 0.20, blue: 0.20, alpha: 1.0)
    static let accentBlue = UIColor(red: 0.18, green: 0.46, blue: 0.82, alpha: 1.0)
    static let accentGreen = UIColor(red: 0.16, green: 0.62, blue: 0.34, alpha: 1.0)
    static let accentAmber = UIColor(red: 0.82, green: 0.54, blue: 0.14, alpha: 1.0)
    static let primaryText = UIColor(white: 0.95, alpha: 1.0)
    static let secondaryText = UIColor(red: 0.66, green: 0.72, blue: 0.82, alpha: 1.0)

    static func color(fromHex hex: UInt32) -> UIColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return UIColor(red: r, green: g, blue: b, alpha: 1.0)
    }

    static func styleCard(_ view: UIView) {
        view.backgroundColor = cardBackground
        view.layer.cornerRadius = 10
        view.layer.borderWidth = 1
        view.layer.borderColor = border.cgColor
    }

    static func styleTextField(_ field: UITextField, placeholder: String) {
        field.backgroundColor = fieldBackground
        field.textColor = primaryText
        field.layer.cornerRadius = 6
        field.layer.borderWidth = 1
        field.layer.borderColor = border.cgColor
        field.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: secondaryText.withAlphaComponent(0.65)]
        )
        field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        field.leftViewMode = .always
        field.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 1))
        field.rightViewMode = .always
        field.autocorrectionType = .no
        field.smartDashesType = .no
        field.smartQuotesType = .no
    }

    static func makeActionButton(title: String, backgroundColor: UIColor) -> UIButton {
        let btn = UIButton(type: .system)
        btn.setTitle(title, for: .normal)
        btn.setTitleColor(.white, for: .normal)
        btn.setTitleColor(UIColor.white.withAlphaComponent(0.45), for: .disabled)
        btn.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        btn.backgroundColor = backgroundColor
        btn.layer.cornerRadius = 7
        btn.contentEdgeInsets = UIEdgeInsets(top: 9, left: 14, bottom: 9, right: 14)
        return btn
    }
}

private final class RA2DiscoveredRoomCell: UITableViewCell {
    static let reuseIdentifier = "RA2DiscoveredRoomCell"

    private let container = UIView()
    private let titleLabel = UILabel()
    private let statusBadge = UILabel()
    private let metaLabel = UILabel()
    private let addressLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none

        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = RA2LobbyTheme.fieldBackground
        container.layer.cornerRadius = 8
        container.layer.borderWidth = 1
        container.layer.borderColor = RA2LobbyTheme.border.cgColor
        contentView.addSubview(container)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = RA2LobbyTheme.primaryText

        statusBadge.translatesAutoresizingMaskIntoConstraints = false
        statusBadge.font = .systemFont(ofSize: 11, weight: .bold)
        statusBadge.textColor = .white
        statusBadge.textAlignment = .center
        statusBadge.layer.cornerRadius = 5
        statusBadge.clipsToBounds = true

        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        metaLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        metaLabel.textColor = RA2LobbyTheme.secondaryText

        addressLabel.translatesAutoresizingMaskIntoConstraints = false
        addressLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        addressLabel.textColor = RA2LobbyTheme.secondaryText.withAlphaComponent(0.85)

        container.addSubview(titleLabel)
        container.addSubview(statusBadge)
        container.addSubview(metaLabel)
        container.addSubview(addressLabel)

        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            container.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            container.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 2),
            container.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -2),

            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 9),
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusBadge.leadingAnchor, constant: -8),

            statusBadge.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            statusBadge.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            statusBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 58),
            statusBadge.heightAnchor.constraint(equalToConstant: 21),

            metaLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            metaLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            metaLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),

            addressLabel.topAnchor.constraint(equalTo: metaLabel.bottomAnchor, constant: 3),
            addressLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            addressLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            addressLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -9)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(with room: RA2DiscoveredRoom, isSelectedRow: Bool) {
        let lockPrefix = room.requiresToken ? "[加密] " : ""
        titleLabel.text = lockPrefix + room.roomName
        statusBadge.text = "  \(room.status.displayTitle)  "
        statusBadge.backgroundColor = (room.status == .waiting)
            ? RA2LobbyTheme.accentGreen
            : RA2LobbyTheme.accentAmber

        let total = room.humanCount + room.aiCount
        metaLabel.text = "房主: \(room.hostName)  ·  地图: \(room.mapName)  ·  人数: \(total)/\(room.maxSlots) (真人 \(room.humanCount))"
        addressLabel.text = "\(room.endpointDisplay)  ·  协议: Bridge (\(room.discoverySource))"

        container.layer.borderWidth = isSelectedRow ? 2.0 : 1.0
        container.layer.borderColor = isSelectedRow
            ? RA2LobbyTheme.accentBlue.cgColor
            : RA2LobbyTheme.border.cgColor
        container.backgroundColor = isSelectedRow
            ? RA2LobbyTheme.accentBlue.withAlphaComponent(0.18)
            : RA2LobbyTheme.fieldBackground
    }
}

/// Level 1 of the native iPad multiplayer lobby:
///   - Top bar: Nickname editor, Multi-adapter selector (Bridge + 5 reserved platforms),
///     Local LAN IP & asset readiness badge, External Cloud Bridge switch button.
///   - Left column: Live Bonjour + UDP `16081` LAN room list with refresh & join.
///   - Right column: Create Room (as Host) & Manual IP:Port / URL direct join (as Guest).
final class RA2LANHallViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {
    private let registry: RA2LobbyAdapterRegistry

    var onSwitchToExternalBridge: (() -> Void)?
    var onRequestAssetCheck: (() -> Void)?
    var assetProblemsProvider: (() -> [String])?

    // Top bar controls
    private let nicknameField = UITextField()
    private let adapterButton = UIButton(type: .system)
    private let ipStatusLabel = UILabel()
    private let assetStatusButton = UIButton(type: .system)
    private let externalBridgeButton = UIButton(type: .system)

    // Left column (Discovered Rooms)
    private let roomsHeaderLabel = UILabel()
    private let refreshRoomsButton = UIButton(type: .system)
    private let joinSelectedButton = RA2LobbyTheme.makeActionButton(
        title: "加入选中房间",
        backgroundColor: RA2LobbyTheme.accentBlue
    )
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let emptyRoomsLabel = UILabel()

    // Right column (Create Room + Manual Join)
    private let createRoomNameField = UITextField()
    private let createPortField = UITextField()
    private let createTokenField = UITextField()
    private let createRoomButton = RA2LobbyTheme.makeActionButton(
        title: "创建房间 (作为主机)",
        backgroundColor: RA2LobbyTheme.accentRed
    )

    private let joinAddressField = UITextField()
    private let joinPortField = UITextField()
    private let joinTokenField = UITextField()
    private let joinDirectButton = RA2LobbyTheme.makeActionButton(
        title: "直连加入 (作为从机)",
        backgroundColor: RA2LobbyTheme.accentBlue
    )

    private let feedbackLabel = UILabel()

    private var discoveredRooms: [RA2DiscoveredRoom] = []
    private var selectedRoomKey: String?
    private var isBusyConnecting = false
    private weak var activeRoomViewController: RA2RoomViewController?

    init(registry: RA2LobbyAdapterRegistry) {
        self.registry = registry
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = RA2LobbyTheme.background
        navigationController?.setNavigationBarHidden(true, animated: false)

        buildTopBar()
        buildMainColumns()
        bindActiveAdapterCallbacks()
        refreshHeaderDiagnostics()
        rebuildAdapterMenu()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: false)
        bindActiveAdapterCallbacks()
        refreshHeaderDiagnostics()
        registry.activeAdapter.startDiscovery()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        persistDraftInputs()
    }

    func notifyAssetsUpdated() {
        guard isViewLoaded else { return }
        refreshHeaderDiagnostics()
        activeRoomViewController?.refreshReadinessState()
    }

    // MARK: - Layout Construction

    private let topBar = UIView()

    private func buildTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.backgroundColor = RA2LobbyTheme.barBackground
        topBar.layer.borderWidth = 1
        topBar.layer.borderColor = RA2LobbyTheme.border.cgColor
        view.addSubview(topBar)

        let titleLabel = UILabel()
        titleLabel.text = "RA2 局域网大厅"
        titleLabel.font = .systemFont(ofSize: 17, weight: .bold)
        titleLabel.textColor = RA2LobbyTheme.primaryText
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        let nickTitle = UILabel()
        nickTitle.text = "昵称:"
        nickTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        nickTitle.textColor = RA2LobbyTheme.secondaryText

        RA2LobbyTheme.styleTextField(nicknameField, placeholder: "指挥官昵称")
        nicknameField.text = RA2LobbyPreferences.nickname
        nicknameField.font = .systemFont(ofSize: 13.5, weight: .semibold)
        nicknameField.autocapitalizationType = .none
        nicknameField.delegate = self
        nicknameField.addTarget(self, action: #selector(nicknameEdited), for: [.editingChanged, .editingDidEnd])
        nicknameField.widthAnchor.constraint(equalToConstant: 128).isActive = true
        nicknameField.heightAnchor.constraint(equalToConstant: 32).isActive = true

        adapterButton.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
        adapterButton.setTitleColor(RA2LobbyTheme.primaryText, for: .normal)
        adapterButton.backgroundColor = RA2LobbyTheme.cardBackground
        adapterButton.layer.cornerRadius = 6
        adapterButton.layer.borderWidth = 1
        adapterButton.layer.borderColor = RA2LobbyTheme.border.cgColor
        adapterButton.contentEdgeInsets = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        adapterButton.showsMenuAsPrimaryAction = true

        ipStatusLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        ipStatusLabel.textColor = RA2LobbyTheme.secondaryText

        assetStatusButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        assetStatusButton.layer.cornerRadius = 6
        assetStatusButton.contentEdgeInsets = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        assetStatusButton.addTarget(self, action: #selector(assetBadgeTapped), for: .touchUpInside)

        externalBridgeButton.setTitle("外部云桥接", for: .normal)
        externalBridgeButton.setTitleColor(RA2LobbyTheme.primaryText, for: .normal)
        externalBridgeButton.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
        externalBridgeButton.backgroundColor = RA2LobbyTheme.cardBackground
        externalBridgeButton.layer.cornerRadius = 6
        externalBridgeButton.layer.borderWidth = 1
        externalBridgeButton.layer.borderColor = RA2LobbyTheme.border.cgColor
        externalBridgeButton.contentEdgeInsets = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        externalBridgeButton.addTarget(self, action: #selector(externalBridgeTapped), for: .touchUpInside)

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = UIStackView(arrangedSubviews: [
            titleLabel,
            nickTitle,
            nicknameField,
            adapterButton,
            ipStatusLabel,
            spacer,
            assetStatusButton,
            externalBridgeButton
        ])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10
        topBar.addSubview(row)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 52),

            row.leadingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            row.centerYAnchor.constraint(equalTo: topBar.centerYAnchor)
        ])
    }

    private func buildMainColumns() {
        let leftCard = UIView()
        leftCard.translatesAutoresizingMaskIntoConstraints = false
        RA2LobbyTheme.styleCard(leftCard)
        view.addSubview(leftCard)

        roomsHeaderLabel.text = "局域网房间列表 (0)"
        roomsHeaderLabel.font = .systemFont(ofSize: 15, weight: .bold)
        roomsHeaderLabel.textColor = RA2LobbyTheme.primaryText

        refreshRoomsButton.setTitle("刷新搜索", for: .normal)
        refreshRoomsButton.setTitleColor(RA2LobbyTheme.primaryText, for: .normal)
        refreshRoomsButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        refreshRoomsButton.backgroundColor = RA2LobbyTheme.fieldBackground
        refreshRoomsButton.layer.cornerRadius = 6
        refreshRoomsButton.layer.borderWidth = 1
        refreshRoomsButton.layer.borderColor = RA2LobbyTheme.border.cgColor
        refreshRoomsButton.contentEdgeInsets = UIEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
        refreshRoomsButton.addTarget(self, action: #selector(refreshTapped), for: .touchUpInside)

        joinSelectedButton.isEnabled = false
        joinSelectedButton.alpha = 0.55
        joinSelectedButton.addTarget(self, action: #selector(joinSelectedTapped), for: .touchUpInside)

        let leftHeaderSpacer = UIView()
        let leftHeader = UIStackView(arrangedSubviews: [
            roomsHeaderLabel,
            leftHeaderSpacer,
            refreshRoomsButton,
            joinSelectedButton
        ])
        leftHeader.translatesAutoresizingMaskIntoConstraints = false
        leftHeader.axis = .horizontal
        leftHeader.alignment = .center
        leftHeader.spacing = 8
        leftCard.addSubview(leftHeader)

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 76
        tableView.register(RA2DiscoveredRoomCell.self, forCellReuseIdentifier: RA2DiscoveredRoomCell.reuseIdentifier)
        leftCard.addSubview(tableView)

        emptyRoomsLabel.text = "正在通过 Bonjour 与 UDP 16081 搜索局域网内的 iPad / PC 房间…\n\n• 同一局域网下的其他 iPad 房间或 Python lan_lobby.py 房间将自动显示在此列表\n• 若跨网段 / Tailscale / 公网隧道，可在右侧直接输入 IP:端口 或 URL 加入"
        emptyRoomsLabel.font = .systemFont(ofSize: 13, weight: .regular)
        emptyRoomsLabel.textColor = RA2LobbyTheme.secondaryText
        emptyRoomsLabel.numberOfLines = 0
        emptyRoomsLabel.textAlignment = .center
        tableView.backgroundView = emptyRoomsLabel

        // Right column scroll view
        let rightScroll = UIScrollView()
        rightScroll.translatesAutoresizingMaskIntoConstraints = false
        rightScroll.alwaysBounceVertical = true
        rightScroll.keyboardDismissMode = .interactive
        view.addSubview(rightScroll)

        let createCard = buildCreateRoomCard()
        let joinCard = buildManualJoinCard()

        feedbackLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        feedbackLabel.textColor = .systemRed
        feedbackLabel.numberOfLines = 0

        let rightStack = UIStackView(arrangedSubviews: [createCard, joinCard, feedbackLabel])
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.axis = .vertical
        rightStack.spacing = 12
        rightScroll.addSubview(rightStack)

        NSLayoutConstraint.activate([
            leftCard.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 12),
            leftCard.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            leftCard.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            leftCard.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.55),

            leftHeader.topAnchor.constraint(equalTo: leftCard.topAnchor, constant: 12),
            leftHeader.leadingAnchor.constraint(equalTo: leftCard.leadingAnchor, constant: 14),
            leftHeader.trailingAnchor.constraint(equalTo: leftCard.trailingAnchor, constant: -14),

            tableView.topAnchor.constraint(equalTo: leftHeader.bottomAnchor, constant: 10),
            tableView.leadingAnchor.constraint(equalTo: leftCard.leadingAnchor, constant: 12),
            tableView.trailingAnchor.constraint(equalTo: leftCard.trailingAnchor, constant: -12),
            tableView.bottomAnchor.constraint(equalTo: leftCard.bottomAnchor, constant: -10),

            rightScroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 12),
            rightScroll.leadingAnchor.constraint(equalTo: leftCard.trailingAnchor, constant: 12),
            rightScroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            rightScroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),

            rightStack.topAnchor.constraint(equalTo: rightScroll.contentLayoutGuide.topAnchor),
            rightStack.leadingAnchor.constraint(equalTo: rightScroll.contentLayoutGuide.leadingAnchor),
            rightStack.trailingAnchor.constraint(equalTo: rightScroll.contentLayoutGuide.trailingAnchor),
            rightStack.bottomAnchor.constraint(equalTo: rightScroll.contentLayoutGuide.bottomAnchor, constant: -12),
            rightStack.widthAnchor.constraint(equalTo: rightScroll.frameLayoutGuide.widthAnchor)
        ])
    }

    private func buildCreateRoomCard() -> UIView {
        let card = UIView()
        RA2LobbyTheme.styleCard(card)

        let title = makeSectionTitle("创建房间 (作为主机)")
        let subtitle = makeCaption("本机内嵌开启 HTTP 房间服务、UDP 50000 隧道中继与局域网广播，其他 iPad 及 Windows 脚本可直接发现加入。")

        RA2LobbyTheme.styleTextField(createRoomNameField, placeholder: "房间名称")
        createRoomNameField.text = RA2LobbyPreferences.lastRoomName
        createRoomNameField.font = .systemFont(ofSize: 13.5)
        createRoomNameField.heightAnchor.constraint(equalToConstant: 34).isActive = true

        RA2LobbyTheme.styleTextField(createPortField, placeholder: "16080")
        createPortField.text = String(RA2LobbyPreferences.lastHostPort)
        createPortField.keyboardType = .numberPad
        createPortField.font = .monospacedSystemFont(ofSize: 13.5, weight: .regular)
        createPortField.heightAnchor.constraint(equalToConstant: 34).isActive = true

        RA2LobbyTheme.styleTextField(createTokenField, placeholder: "留空为免密公开房间")
        createTokenField.isSecureTextEntry = true
        createTokenField.autocapitalizationType = .none
        createTokenField.font = .systemFont(ofSize: 13.5)
        createTokenField.heightAnchor.constraint(equalToConstant: 34).isActive = true

        let portCol = makeLabeledField("HTTP 端口", createPortField)
        let tokenCol = makeLabeledField("可选 Token", createTokenField)
        let row2 = UIStackView(arrangedSubviews: [portCol, tokenCol])
        row2.axis = .horizontal
        row2.spacing = 10
        row2.distribution = .fillProportionally
        portCol.widthAnchor.constraint(equalToConstant: 105).isActive = true

        createRoomButton.addTarget(self, action: #selector(createRoomTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            title,
            subtitle,
            makeLabeledField("房间名", createRoomNameField),
            row2,
            createRoomButton
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 9
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14)
        ])
        return card
    }

    private func buildManualJoinCard() -> UIView {
        let card = UIView()
        RA2LobbyTheme.styleCard(card)

        let title = makeSectionTitle("输入 IP:端口 / URL 加入 (作为从机)")
        let subtitle = makeCaption("支持填写局域网/Tailscale IP（如 192.168.1.20:16080）或粘贴完整 http(s):// 根链接。")

        RA2LobbyTheme.styleTextField(joinAddressField, placeholder: "如 192.168.1.20 或 http://192.168.1.20:16080")
        joinAddressField.text = RA2LobbyPreferences.lastJoinAddress
        joinAddressField.keyboardType = .URL
        joinAddressField.autocapitalizationType = .none
        joinAddressField.clearButtonMode = .whileEditing
        joinAddressField.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        joinAddressField.delegate = self
        joinAddressField.addTarget(self, action: #selector(joinAddressEditingEnded), for: [.editingDidEnd, .editingDidEndOnExit])
        joinAddressField.heightAnchor.constraint(equalToConstant: 34).isActive = true

        RA2LobbyTheme.styleTextField(joinPortField, placeholder: "16080")
        joinPortField.text = String(RA2LobbyPreferences.lastJoinPort)
        joinPortField.keyboardType = .numberPad
        joinPortField.font = .monospacedSystemFont(ofSize: 13.5, weight: .regular)
        joinPortField.heightAnchor.constraint(equalToConstant: 34).isActive = true

        RA2LobbyTheme.styleTextField(joinTokenField, placeholder: "房间如有密码请填写")
        joinTokenField.isSecureTextEntry = true
        joinTokenField.autocapitalizationType = .none
        joinTokenField.font = .systemFont(ofSize: 13.5)
        joinTokenField.heightAnchor.constraint(equalToConstant: 34).isActive = true

        let portCol = makeLabeledField("端口", joinPortField)
        let tokenCol = makeLabeledField("可选 Token", joinTokenField)
        let row2 = UIStackView(arrangedSubviews: [portCol, tokenCol])
        row2.axis = .horizontal
        row2.spacing = 10
        portCol.widthAnchor.constraint(equalToConstant: 105).isActive = true

        joinDirectButton.addTarget(self, action: #selector(joinDirectTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            title,
            subtitle,
            makeLabeledField("房间地址 / URL", joinAddressField),
            row2,
            joinDirectButton
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 9
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14)
        ])
        return card
    }

    private func makeSectionTitle(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .systemFont(ofSize: 14.5, weight: .bold)
        l.textColor = RA2LobbyTheme.primaryText
        return l
    }

    private func makeCaption(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .systemFont(ofSize: 11.5, weight: .regular)
        l.textColor = RA2LobbyTheme.secondaryText
        l.numberOfLines = 0
        return l
    }

    private func makeLabeledField(_ title: String, _ field: UIView) -> UIStackView {
        let l = UILabel()
        l.text = title
        l.font = .systemFont(ofSize: 12, weight: .semibold)
        l.textColor = RA2LobbyTheme.secondaryText
        let s = UIStackView(arrangedSubviews: [l, field])
        s.axis = .vertical
        s.spacing = 4
        return s
    }

    // MARK: - Adapter Binding & Menu

    private func bindActiveAdapterCallbacks() {
        let adapter = registry.activeAdapter
        adapter.onDiscoveredRoomsChanged = { [weak self] rooms in
            guard let self = self else { return }
            self.discoveredRooms = rooms
            self.roomsHeaderLabel.text = "局域网房间列表 (\(rooms.count))"
            self.emptyRoomsLabel.isHidden = !rooms.isEmpty
            if let sel = self.selectedRoomKey, !rooms.contains(where: { $0.uniqueKey == sel }) {
                self.selectedRoomKey = nil
            }
            if self.selectedRoomKey == nil, let first = rooms.first {
                self.selectedRoomKey = first.uniqueKey
            }
            self.updateJoinSelectedButtonState()
            self.tableView.reloadData()
        }
    }

    private func rebuildAdapterMenu() {
        let activeId = registry.activeAdapterId
        let activeDesc = registry.activeAdapter.descriptor
        adapterButton.setTitle("协议: \(activeDesc.displayName) ▾", for: .normal)

        let actions = registry.descriptors.map { desc -> UIAction in
            let suffix = desc.isAvailable ? "" : " (预留)"
            let state: UIMenuElement.State = (desc.id == activeId) ? .on : .off
            return UIAction(
                title: desc.displayName + suffix,
                subtitle: desc.subtitle,
                state: state
            ) { [weak self] _ in
                self?.handleAdapterSelection(desc)
            }
        }
        adapterButton.menu = UIMenu(title: "选择联机协议适配器", children: actions)
    }

    private func handleAdapterSelection(_ desc: RA2LobbyAdapterDescriptor) {
        switch registry.selectAdapter(id: desc.id) {
        case .success(let adapter):
            RA2LobbyPreferences.selectedAdapterId = adapter.descriptor.id
            rebuildAdapterMenu()
            bindActiveAdapterCallbacks()
            adapter.startDiscovery()
            showFeedback(nil, isError: false)
        case .failure(let err):
            rebuildAdapterMenu()
            showFeedback(err.localizedDescription, isError: false)
        }
    }

    private func refreshHeaderDiagnostics() {
        let lanIP = RA2LANInterfaceEnumerator.primaryLANIPv4()
        ipStatusLabel.text = lanIP.isEmpty ? "本机 IP: 未连接局域网" : "本机 IP: \(lanIP)"

        let problems = assetProblemsProvider?() ?? []
        if problems.isEmpty {
            assetStatusButton.setTitle("游戏资源就绪 ✓", for: .normal)
            assetStatusButton.setTitleColor(.white, for: .normal)
            assetStatusButton.backgroundColor = RA2LobbyTheme.accentGreen.withAlphaComponent(0.85)
        } else {
            assetStatusButton.setTitle("缺少资源 (\(problems.count)) · 点此检查", for: .normal)
            assetStatusButton.setTitleColor(.white, for: .normal)
            assetStatusButton.backgroundColor = RA2LobbyTheme.accentAmber
        }
    }

    private func updateJoinSelectedButtonState() {
        let enabled = !isBusyConnecting && (selectedRoomKey != nil)
        joinSelectedButton.isEnabled = enabled
        joinSelectedButton.alpha = enabled ? 1.0 : 0.55
    }

    private func setConnectingBusy(_ busy: Bool) {
        isBusyConnecting = busy
        createRoomButton.isEnabled = !busy
        createRoomButton.alpha = busy ? 0.55 : 1.0
        joinDirectButton.isEnabled = !busy
        joinDirectButton.alpha = busy ? 0.55 : 1.0
        updateJoinSelectedButtonState()
    }

    private func showFeedback(_ text: String?, isError: Bool = true) {
        feedbackLabel.text = text
        feedbackLabel.textColor = isError
            ? UIColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 1.0)
            : RA2LobbyTheme.accentAmber
    }

    private func persistDraftInputs() {
        let nick = (nicknameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !nick.isEmpty {
            RA2LobbyPreferences.nickname = nick
        }
        let rname = (createRoomNameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !rname.isEmpty {
            RA2LobbyPreferences.lastRoomName = rname
        }
        if let hp = Int32((createPortField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)),
           hp >= 1 && hp <= 65535
        {
            RA2LobbyPreferences.lastHostPort = hp
        }
        RA2LobbyPreferences.lastJoinAddress = (joinAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let jp = Int32((joinPortField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)),
           jp >= 1 && jp <= 65535
        {
            RA2LobbyPreferences.lastJoinPort = jp
        }
    }

    // MARK: - Actions

    @objc private func nicknameEdited() {
        let trimmed = (nicknameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            RA2LobbyPreferences.nickname = trimmed
        }
    }

    @objc private func refreshTapped() {
        refreshHeaderDiagnostics()
        registry.activeAdapter.refreshDiscovery()
        showFeedback("已发送局域网 Bonjour 与 UDP 16081 探测。", isError: false)
    }

    @objc private func assetBadgeTapped() {
        let problems = assetProblemsProvider?() ?? []
        if problems.isEmpty {
            onRequestAssetCheck?()
            refreshHeaderDiagnostics()
            return
        }
        let detail = RA2Assets.importInstructions + "\n\n" + problems.map { "• " + $0 }.joined(separator: "\n")
        let alert = UIAlertController(title: "游戏资源检查", message: detail, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "重新检查", style: .default) { [weak self] _ in
            self?.onRequestAssetCheck?()
        })
        alert.addAction(UIAlertAction(title: "关闭", style: .cancel))
        present(alert, animated: true)
    }

    @objc private func externalBridgeTapped() {
        view.endEditing(true)
        persistDraftInputs()
        onSwitchToExternalBridge?()
    }

    @objc private func createRoomTapped() {
        view.endEditing(true)
        persistDraftInputs()

        let portText = (createPortField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePortText = portText.isEmpty ? "16080" : portText
        guard let port = Int32(effectivePortText), port >= 1 && port <= 65535 else {
            showFeedback("HTTP 端口必须在 1 到 65535 之间。")
            return
        }

        let nick = RA2LobbyPreferences.nickname
        let roomNameRaw = (createRoomNameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let roomName = roomNameRaw.isEmpty ? "\(nick)'s Room" : roomNameRaw
        let token = (createTokenField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard RA2BridgeWireContract.isValidHeaderToken(token) else {
            showFeedback("Token 包含非法字符。")
            return
        }

        setConnectingBusy(true)
        showFeedback("正在启动本机房间服务与 UDP 隧道中继…", isError: false)

        let params = RA2LobbyCreateRoomParams(
            roomName: roomName,
            hostNickname: nick,
            httpPort: port,
            udpRelayPort: 50000,
            discoveryPort: 16081,
            token: token,
            preferredLanIP: RA2LANInterfaceEnumerator.primaryLANIPv4()
        )
        let adapter = registry.activeAdapter
        adapter.createRoom(params) { [weak self] result in
            guard let self = self else { return }
            self.setConnectingBusy(false)
            switch result {
            case .failure(let err):
                self.showFeedback(err.localizedDescription)
            case .success(let snapshot):
                self.showFeedback(nil)
                self.pushRoomViewController(adapter: adapter, isHost: true, initialSnapshot: snapshot)
            }
        }
    }

    @objc private func joinSelectedTapped() {
        guard let key = selectedRoomKey,
              let room = discoveredRooms.first(where: { $0.uniqueKey == key })
        else {
            return
        }
        joinDiscoveredRoom(room)
    }

    private func joinDiscoveredRoom(_ room: RA2DiscoveredRoom) {
        view.endEditing(true)
        persistDraftInputs()

        let existingToken = (joinTokenField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if room.requiresToken && existingToken.isEmpty {
            let alert = UIAlertController(
                title: "需要房间 Token",
                message: "房间「\(room.roomName)」启用了访问验证，请输入 Token：",
                preferredStyle: .alert
            )
            alert.addTextField { tf in
                tf.placeholder = "Token"
                tf.isSecureTextEntry = true
                tf.autocorrectionType = .no
                tf.autocapitalizationType = .none
            }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(title: "加入", style: .default) { [weak self] _ in
                let entered = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                self?.joinTokenField.text = entered
                self?.performJoin(
                    host: room.hostAddress,
                    port: room.httpPort,
                    useHTTPS: room.useHTTPS,
                    token: entered
                )
            })
            present(alert, animated: true)
            return
        }

        performJoin(
            host: room.hostAddress,
            port: room.httpPort,
            useHTTPS: room.useHTTPS,
            token: existingToken
        )
    }

    @objc private func joinDirectTapped() {
        view.endEditing(true)
        persistDraftInputs()

        let rawAddr = joinAddressField.text ?? ""
        let rawPort = joinPortField.text ?? ""
        let token = (joinTokenField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        switch RA2BridgeLobbyEndpointHelper.parseJoinEndpoint(rawAddress: rawAddr, rawPort: rawPort) {
        case .failure(let err):
            showFeedback(err.localizedDescription)
        case .success(let ep):
            joinAddressField.text = ep.useHTTPS ? "https://\(ep.host)" + (ep.port == 443 ? "" : ":\(ep.port)") : ep.host
            joinPortField.text = String(ep.port)
            RA2LobbyPreferences.lastJoinAddress = ep.host
            RA2LobbyPreferences.lastJoinPort = ep.port
            performJoin(host: ep.host, port: ep.port, useHTTPS: ep.useHTTPS, token: token)
        }
    }

    private func performJoin(host: String, port: Int32, useHTTPS: Bool, token: String) {
        setConnectingBusy(true)
        let scheme = useHTTPS ? "https" : "http"
        showFeedback("正在加入房间 \(scheme)://\(host):\(port)…", isError: false)

        let adapter = registry.activeAdapter
        let params = RA2LobbyJoinRoomParams(
            host: host,
            port: port,
            useHTTPS: useHTTPS,
            token: token,
            nickname: RA2LobbyPreferences.nickname
        )
        adapter.joinRoom(params) { [weak self] result in
            guard let self = self else { return }
            self.setConnectingBusy(false)
            switch result {
            case .failure(let err):
                self.showFeedback(err.localizedDescription)
            case .success(let snapshot):
                self.showFeedback(nil)
                self.pushRoomViewController(adapter: adapter, isHost: false, initialSnapshot: snapshot)
            }
        }
    }

    private func pushRoomViewController(
        adapter: RA2LobbyProtocolAdapter,
        isHost: Bool,
        initialSnapshot: RA2RoomStateSnapshot
    ) {
        adapter.stopDiscovery()
        let roomVC = RA2RoomViewController(
            adapter: adapter,
            isHost: isHost,
            initialSnapshot: initialSnapshot,
            assetProblemsProvider: assetProblemsProvider,
            onRequestAssetCheck: onRequestAssetCheck
        )
        activeRoomViewController = roomVC
        navigationController?.pushViewController(roomVC, animated: true)
    }

    // MARK: - UITextField Paste Helper

    @objc private func joinAddressEditingEnded() {
        let raw = (joinAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.contains("://") else { return }
        let parsed = RA2BridgeEndpointParser.parsePastedURL(raw)
        if let ep = parsed.endpoint {
            joinPortField.text = String(ep.port)
            showFeedback(nil)
        } else if let err = parsed.error {
            showFeedback(err)
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    // MARK: - UITableViewDataSource & Delegate

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        discoveredRooms.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(
            withIdentifier: RA2DiscoveredRoomCell.reuseIdentifier,
            for: indexPath
        ) as? RA2DiscoveredRoomCell else {
            return UITableViewCell()
        }
        let room = discoveredRooms[indexPath.row]
        cell.configure(with: room, isSelectedRow: room.uniqueKey == selectedRoomKey)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard indexPath.row < discoveredRooms.count else { return }
        let room = discoveredRooms[indexPath.row]
        if selectedRoomKey == room.uniqueKey {
            // Second tap on an already selected room joins directly
            joinDiscoveredRoom(room)
            return
        }
        selectedRoomKey = room.uniqueKey
        joinAddressField.text = room.hostAddress
        joinPortField.text = String(room.httpPort)
        updateJoinSelectedButtonState()
        tableView.reloadData()
    }
}
