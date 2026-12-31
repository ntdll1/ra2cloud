import UIKit

/// Single row in the 8-slot Room table (`1..8`), shared by Host (editable) and Guest (read-only).
private final class RA2RoomSlotRowView: UIView {
    let slotNumber: Int

    private let indexLabel = UILabel()
    let roleButton = UIButton(type: .system)
    private let readyBadge = UILabel()
    let countryButton = UIButton(type: .system)
    let colorButton = UIButton(type: .system)
    private let colorSwatch = UIView()
    let positionButton = UIButton(type: .system)
    let teamButton = UIButton(type: .system)

    init(slotNumber: Int) {
        self.slotNumber = slotNumber
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = RA2LobbyTheme.fieldBackground
        layer.cornerRadius = 6
        layer.borderWidth = 1
        layer.borderColor = RA2LobbyTheme.border.cgColor

        indexLabel.text = "\(slotNumber)"
        indexLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
        indexLabel.textColor = RA2LobbyTheme.secondaryText
        indexLabel.textAlignment = .center
        indexLabel.widthAnchor.constraint(equalToConstant: 22).isActive = true

        stylePickerButton(roleButton, alignment: .left)
        roleButton.setContentHuggingPriority(.defaultLow, for: .horizontal)

        readyBadge.font = .systemFont(ofSize: 11, weight: .bold)
        readyBadge.textAlignment = .center
        readyBadge.layer.cornerRadius = 4
        readyBadge.clipsToBounds = true
        readyBadge.widthAnchor.constraint(equalToConstant: 64).isActive = true
        readyBadge.heightAnchor.constraint(equalToConstant: 22).isActive = true

        stylePickerButton(countryButton)
        countryButton.widthAnchor.constraint(equalToConstant: 78).isActive = true

        stylePickerButton(colorButton)
        colorButton.contentEdgeInsets = UIEdgeInsets(top: 5, left: 22, bottom: 5, right: 6)
        colorButton.widthAnchor.constraint(equalToConstant: 78).isActive = true

        colorSwatch.translatesAutoresizingMaskIntoConstraints = false
        colorSwatch.layer.cornerRadius = 5
        colorSwatch.layer.borderWidth = 1
        colorSwatch.layer.borderColor = UIColor.white.withAlphaComponent(0.5).cgColor
        colorSwatch.isUserInteractionEnabled = false
        colorButton.addSubview(colorSwatch)

        stylePickerButton(positionButton)
        positionButton.widthAnchor.constraint(equalToConstant: 70).isActive = true

        stylePickerButton(teamButton)
        teamButton.widthAnchor.constraint(equalToConstant: 58).isActive = true

        let row = UIStackView(arrangedSubviews: [
            indexLabel,
            roleButton,
            readyBadge,
            countryButton,
            colorButton,
            positionButton,
            teamButton
        ])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 5
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),

            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),

            colorSwatch.leadingAnchor.constraint(equalTo: colorButton.leadingAnchor, constant: 7),
            colorSwatch.centerYAnchor.constraint(equalTo: colorButton.centerYAnchor),
            colorSwatch.widthAnchor.constraint(equalToConstant: 10),
            colorSwatch.heightAnchor.constraint(equalToConstant: 10)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func stylePickerButton(_ btn: UIButton, alignment: UIControl.ContentHorizontalAlignment = .center) {
        btn.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        btn.titleLabel?.lineBreakMode = .byTruncatingTail
        btn.setTitleColor(RA2LobbyTheme.primaryText, for: .normal)
        btn.setTitleColor(RA2LobbyTheme.secondaryText.withAlphaComponent(0.65), for: .disabled)
        btn.backgroundColor = RA2LobbyTheme.cardBackground
        btn.layer.cornerRadius = 5
        btn.layer.borderWidth = 1
        btn.layer.borderColor = RA2LobbyTheme.border.cgColor
        btn.contentHorizontalAlignment = alignment
        btn.contentEdgeInsets = UIEdgeInsets(top: 5, left: 7, bottom: 5, right: 7)
        btn.heightAnchor.constraint(equalToConstant: 28).isActive = true
        btn.showsMenuAsPrimaryAction = true
    }

    func render(slot: RA2RoomSlot, isHostViewer: Bool) {
        let isEmpty = (slot.kind == .empty)
        alpha = isEmpty ? 0.72 : 1.0

        switch slot.kind {
        case .empty:
            roleButton.setTitle("空位 (Empty)", for: .normal)
            readyBadge.text = "-"
            readyBadge.textColor = RA2LobbyTheme.secondaryText
            readyBadge.backgroundColor = .clear
        case .ai:
            let aiName = RA2LobbyCatalog.aiDifficultyName(for: slot.difficulty ?? 2)
            roleButton.setTitle("🤖 \(aiName)", for: .normal)
            readyBadge.text = "电脑"
            readyBadge.textColor = RA2LobbyTheme.secondaryText
            readyBadge.backgroundColor = RA2LobbyTheme.cardBackground
        case .human:
            let pTag = slot.platformBadgeText
            let pName = slot.name ?? slot.clientId ?? "Player\(slot.slot)"
            roleButton.setTitle("\(pTag) \(pName)", for: .normal)
            if slot.isHost {
                readyBadge.text = "房主"
                readyBadge.textColor = .white
                readyBadge.backgroundColor = RA2LobbyTheme.accentBlue
            } else if slot.ready {
                readyBadge.text = "已准备 ✓"
                readyBadge.textColor = .white
                readyBadge.backgroundColor = RA2LobbyTheme.accentGreen
            } else {
                readyBadge.text = "未准备"
                readyBadge.textColor = .white
                readyBadge.backgroundColor = RA2LobbyTheme.accentAmber
            }
        }

        let countryTitle = RA2LobbyCatalog.countryName(for: slot.side)
        countryButton.setTitle(countryTitle, for: .normal)

        let colorItem = RA2LobbyCatalog.colorItem(for: slot.color)
        colorButton.setTitle(colorItem.name, for: .normal)
        colorSwatch.backgroundColor = RA2LobbyTheme.color(fromHex: colorItem.rgbHex)
        colorSwatch.isHidden = isEmpty

        positionButton.setTitle(RA2LobbyCatalog.positionLabel(for: slot.pos), for: .normal)
        teamButton.setTitle(RA2LobbyCatalog.teamName(for: slot.team), for: .normal)

        let canEditRole = isHostViewer && !(slot.kind == .human && slot.isHost)
        let canEditAttrs = isHostViewer && !isEmpty
        roleButton.isEnabled = canEditRole
        countryButton.isEnabled = canEditAttrs
        colorButton.isEnabled = canEditAttrs
        positionButton.isEnabled = canEditAttrs
        teamButton.isEnabled = canEditAttrs
    }
}

/// Level 2 of the native iPad multiplayer lobby (shared by Host & Guest):
///   - Left column: 8-slot table (`1..8` with `[iPad]`/`[Win]` tags, Ready badges, 11 countries,
///     8 color swatches, start position, team) + 13 Game Rules switches.
///   - Right column: Map, Starting Units (0..10), Starting Credits (0..100000), Game Speed (0..4),
///     Network Mode (`UDP Tunnel` default / `LAN Direct` + local IP selector) + Start / Ready button.
final class RA2RoomViewController: UIViewController {
    private let adapter: RA2LobbyProtocolAdapter
    private let isHost: Bool
    private var snapshot: RA2RoomStateSnapshot
    private let assetProblemsProvider: (() -> [String])?
    private let onRequestAssetCheck: (() -> Void)?

    // Top bar
    private let leaveButton = UIButton(type: .system)
    private let roomTitleLabel = UILabel()
    private let renameRoomButton = UIButton(type: .system)
    private let roleBadgeLabel = UILabel()
    private let addressLabel = UILabel()
    private let copyAddressButton = UIButton(type: .system)
    private let copyWinCmdButton = UIButton(type: .system)
    private let winHintLabel = UILabel()

    // Left column: 8 slot rows + 13 rule toggle buttons
    private var slotRows: [RA2RoomSlotRowView] = []
    private var ruleButtons: [String: UIButton] = [:]

    // Right column: match settings + network mode + primary action button
    private let mapPickerButton = UIButton(type: .system)
    private let unitsPickerButton = UIButton(type: .system)
    private let creditsPickerButton = UIButton(type: .system)
    private let speedPickerButton = UIButton(type: .system)
    private let netModeControl = UISegmentedControl(items: ["UDP 中继 (推荐)", "局域网直连"])
    private let lanIPPickerButton = UIButton(type: .system)
    private let netHintLabel = UILabel()
    private let readinessLabel = UILabel()
    private let primaryActionButton = RA2LobbyTheme.makeActionButton(
        title: "开始游戏",
        backgroundColor: RA2LobbyTheme.accentRed
    )

    private var isMutatingOrStarting = false

    init(
        adapter: RA2LobbyProtocolAdapter,
        isHost: Bool,
        initialSnapshot: RA2RoomStateSnapshot,
        assetProblemsProvider: (() -> [String])?,
        onRequestAssetCheck: (() -> Void)?
    ) {
        self.adapter = adapter
        self.isHost = isHost
        self.snapshot = initialSnapshot
        self.assetProblemsProvider = assetProblemsProvider
        self.onRequestAssetCheck = onRequestAssetCheck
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
        buildColumns()
        bindAdapterCallbacks()
        renderSnapshot()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: false)
        bindAdapterCallbacks()
        if let latest = adapter.currentRoomSnapshot {
            snapshot = latest
        }
        renderSnapshot()
    }

    func refreshReadinessState() {
        guard isViewLoaded else { return }
        renderReadinessAndPrimaryButton()
    }

    // MARK: - Top Bar & Two-Column Layout

    private let topBar = UIView()

    private func buildTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.backgroundColor = RA2LobbyTheme.barBackground
        topBar.layer.borderWidth = 1
        topBar.layer.borderColor = RA2LobbyTheme.border.cgColor
        view.addSubview(topBar)

        leaveButton.setTitle(isHost ? "关闭房间" : "离开房间", for: .normal)
        leaveButton.setTitleColor(.white, for: .normal)
        leaveButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        leaveButton.backgroundColor = isHost
            ? RA2LobbyTheme.accentRed.withAlphaComponent(0.85)
            : RA2LobbyTheme.cardBackground
        leaveButton.layer.cornerRadius = 6
        leaveButton.layer.borderWidth = 1
        leaveButton.layer.borderColor = RA2LobbyTheme.border.cgColor
        leaveButton.contentEdgeInsets = UIEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        leaveButton.addTarget(self, action: #selector(leaveTapped), for: .touchUpInside)

        roomTitleLabel.font = .systemFont(ofSize: 16, weight: .bold)
        roomTitleLabel.textColor = RA2LobbyTheme.primaryText

        renameRoomButton.setTitle("改名", for: .normal)
        renameRoomButton.setTitleColor(RA2LobbyTheme.secondaryText, for: .normal)
        renameRoomButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        renameRoomButton.backgroundColor = RA2LobbyTheme.cardBackground
        renameRoomButton.layer.cornerRadius = 5
        renameRoomButton.layer.borderWidth = 1
        renameRoomButton.layer.borderColor = RA2LobbyTheme.border.cgColor
        renameRoomButton.contentEdgeInsets = UIEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        renameRoomButton.isHidden = !isHost
        renameRoomButton.addTarget(self, action: #selector(renameRoomTapped), for: .touchUpInside)

        roleBadgeLabel.font = .systemFont(ofSize: 11.5, weight: .bold)
        roleBadgeLabel.textColor = .white
        roleBadgeLabel.layer.cornerRadius = 5
        roleBadgeLabel.clipsToBounds = true

        addressLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        addressLabel.textColor = RA2LobbyTheme.secondaryText

        styleSmallHeaderButton(copyAddressButton, title: "复制联机地址")
        copyAddressButton.addTarget(self, action: #selector(copyAddressTapped), for: .touchUpInside)

        styleSmallHeaderButton(copyWinCmdButton, title: "复制 Win 命令")
        copyWinCmdButton.addTarget(self, action: #selector(copyWinCommandTapped), for: .touchUpInside)

        let spacer = UIView()
        let topRow = UIStackView(arrangedSubviews: [
            leaveButton,
            roomTitleLabel,
            renameRoomButton,
            roleBadgeLabel,
            spacer,
            addressLabel,
            copyAddressButton,
            copyWinCmdButton
        ])
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 8

        winHintLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        winHintLabel.textColor = RA2LobbyTheme.secondaryText.withAlphaComponent(0.85)
        winHintLabel.lineBreakMode = .byTruncatingMiddle

        let barStack = UIStackView(arrangedSubviews: [topRow, winHintLabel])
        barStack.translatesAutoresizingMaskIntoConstraints = false
        barStack.axis = .vertical
        barStack.spacing = 3
        topBar.addSubview(barStack)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 58),

            barStack.leadingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.leadingAnchor, constant: 14),
            barStack.trailingAnchor.constraint(equalTo: topBar.safeAreaLayoutGuide.trailingAnchor, constant: -14),
            barStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor)
        ])
    }

    private func styleSmallHeaderButton(_ btn: UIButton, title: String) {
        btn.setTitle(title, for: .normal)
        btn.setTitleColor(RA2LobbyTheme.primaryText, for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        btn.backgroundColor = RA2LobbyTheme.cardBackground
        btn.layer.cornerRadius = 5
        btn.layer.borderWidth = 1
        btn.layer.borderColor = RA2LobbyTheme.border.cgColor
        btn.contentEdgeInsets = UIEdgeInsets(top: 5, left: 9, bottom: 5, right: 9)
    }

    private func buildColumns() {
        // Left scroll view (8 Slots + 13 Rules)
        let leftScroll = UIScrollView()
        leftScroll.translatesAutoresizingMaskIntoConstraints = false
        leftScroll.alwaysBounceVertical = true
        view.addSubview(leftScroll)

        let slotsCard = buildSlotsCard()
        let rulesCard = buildRulesCard()

        let leftStack = UIStackView(arrangedSubviews: [slotsCard, rulesCard])
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        leftStack.axis = .vertical
        leftStack.spacing = 10
        leftScroll.addSubview(leftStack)

        // Right card (Match Settings + Network Mode + Pinned Start/Ready Button)
        let rightCard = UIView()
        rightCard.translatesAutoresizingMaskIntoConstraints = false
        RA2LobbyTheme.styleCard(rightCard)
        view.addSubview(rightCard)

        let settingsScroll = UIScrollView()
        settingsScroll.translatesAutoresizingMaskIntoConstraints = false
        settingsScroll.alwaysBounceVertical = true
        rightCard.addSubview(settingsScroll)

        let settingsContent = buildRightSettingsStack()
        settingsContent.translatesAutoresizingMaskIntoConstraints = false
        settingsScroll.addSubview(settingsContent)

        let footer = UIView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.backgroundColor = RA2LobbyTheme.barBackground.withAlphaComponent(0.6)
        rightCard.addSubview(footer)

        readinessLabel.translatesAutoresizingMaskIntoConstraints = false
        readinessLabel.font = .systemFont(ofSize: 12, weight: .medium)
        readinessLabel.textColor = RA2LobbyTheme.secondaryText
        readinessLabel.numberOfLines = 0

        primaryActionButton.translatesAutoresizingMaskIntoConstraints = false
        primaryActionButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        primaryActionButton.addTarget(self, action: #selector(primaryActionTapped), for: .touchUpInside)

        footer.addSubview(readinessLabel)
        footer.addSubview(primaryActionButton)

        NSLayoutConstraint.activate([
            leftScroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 10),
            leftScroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 14),
            leftScroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            leftScroll.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.63),

            leftStack.topAnchor.constraint(equalTo: leftScroll.contentLayoutGuide.topAnchor),
            leftStack.leadingAnchor.constraint(equalTo: leftScroll.contentLayoutGuide.leadingAnchor),
            leftStack.trailingAnchor.constraint(equalTo: leftScroll.contentLayoutGuide.trailingAnchor),
            leftStack.bottomAnchor.constraint(equalTo: leftScroll.contentLayoutGuide.bottomAnchor, constant: -8),
            leftStack.widthAnchor.constraint(equalTo: leftScroll.frameLayoutGuide.widthAnchor),

            rightCard.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 10),
            rightCard.leadingAnchor.constraint(equalTo: leftScroll.trailingAnchor, constant: 10),
            rightCard.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -14),
            rightCard.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),

            settingsScroll.topAnchor.constraint(equalTo: rightCard.topAnchor, constant: 12),
            settingsScroll.leadingAnchor.constraint(equalTo: rightCard.leadingAnchor, constant: 12),
            settingsScroll.trailingAnchor.constraint(equalTo: rightCard.trailingAnchor, constant: -12),
            settingsScroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),

            settingsContent.topAnchor.constraint(equalTo: settingsScroll.contentLayoutGuide.topAnchor),
            settingsContent.leadingAnchor.constraint(equalTo: settingsScroll.contentLayoutGuide.leadingAnchor),
            settingsContent.trailingAnchor.constraint(equalTo: settingsScroll.contentLayoutGuide.trailingAnchor),
            settingsContent.bottomAnchor.constraint(equalTo: settingsScroll.contentLayoutGuide.bottomAnchor, constant: -8),
            settingsContent.widthAnchor.constraint(equalTo: settingsScroll.frameLayoutGuide.widthAnchor),

            footer.leadingAnchor.constraint(equalTo: rightCard.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: rightCard.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: rightCard.bottomAnchor),

            readinessLabel.topAnchor.constraint(equalTo: footer.topAnchor, constant: 10),
            readinessLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 12),
            readinessLabel.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -12),

            primaryActionButton.topAnchor.constraint(equalTo: readinessLabel.bottomAnchor, constant: 8),
            primaryActionButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 12),
            primaryActionButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -12),
            primaryActionButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -12),
            primaryActionButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    private func buildSlotsCard() -> UIView {
        let card = UIView()
        RA2LobbyTheme.styleCard(card)

        let title = UILabel()
        title.text = isHost
            ? "玩家与电脑槽位 (1 - 8) · 主机可点击编辑"
            : "玩家与电脑槽位 (1 - 8) · 实时同步只读"
        title.font = .systemFont(ofSize: 14, weight: .bold)
        title.textColor = RA2LobbyTheme.primaryText

        let headerRow = makeSlotHeaderRow()
        var rows: [UIView] = [title, headerRow]
        slotRows.removeAll()
        for num in 1...8 {
            let rowView = RA2RoomSlotRowView(slotNumber: num)
            slotRows.append(rowView)
            rows.append(rowView)
        }

        let stack = UIStackView(arrangedSubviews: rows)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 5
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12)
        ])
        return card
    }

    private func makeSlotHeaderRow() -> UIView {
        func col(_ text: String, width: CGFloat? = nil, align: NSTextAlignment = .center) -> UILabel {
            let l = UILabel()
            l.text = text
            l.font = .systemFont(ofSize: 11, weight: .semibold)
            l.textColor = RA2LobbyTheme.secondaryText
            l.textAlignment = align
            if let w = width {
                l.widthAnchor.constraint(equalToConstant: w).isActive = true
            }
            return l
        }
        let playerHeader = col("玩家 / 电脑", align: .left)
        playerHeader.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [
            col("#", width: 22),
            playerHeader,
            col("状态", width: 64),
            col("国家", width: 78),
            col("颜色", width: 78),
            col("位置", width: 70),
            col("队伍", width: 58)
        ])
        row.axis = .horizontal
        row.spacing = 5
        return row
    }

    private func buildRulesCard() -> UIView {
        let card = UIView()
        RA2LobbyTheme.styleCard(card)

        let title = UILabel()
        title.text = "游戏规则 (13 项)"
        title.font = .systemFont(ofSize: 14, weight: .bold)
        title.textColor = RA2LobbyTheme.primaryText

        ruleButtons.removeAll()
        var gridRows: [UIView] = [title]
        let descriptors = RA2LobbyCatalog.allRuleDescriptors
        let columns = 4
        var idx = 0
        while idx < descriptors.count {
            var rowViews: [UIView] = []
            for colIdx in 0..<columns {
                let itemIdx = idx + colIdx
                if itemIdx < descriptors.count {
                    let desc = descriptors[itemIdx]
                    let btn = UIButton(type: .system)
                    btn.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
                    btn.titleLabel?.lineBreakMode = .byTruncatingTail
                    btn.contentHorizontalAlignment = .left
                    btn.contentEdgeInsets = UIEdgeInsets(top: 6, left: 8, bottom: 6, right: 6)
                    btn.layer.cornerRadius = 6
                    btn.layer.borderWidth = 1
                    btn.isEnabled = isHost
                    btn.addAction(UIAction { [weak self] _ in
                        self?.toggleRule(key: desc.key)
                    }, for: .touchUpInside)
                    ruleButtons[desc.key] = btn
                    rowViews.append(btn)
                } else {
                    rowViews.append(UIView())
                }
            }
            let hStack = UIStackView(arrangedSubviews: rowViews)
            hStack.axis = .horizontal
            hStack.spacing = 6
            hStack.distribution = .fillEqually
            gridRows.append(hStack)
            idx += columns
        }

        let stack = UIStackView(arrangedSubviews: gridRows)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 6
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12)
        ])
        return card
    }

    private func buildRightSettingsStack() -> UIStackView {
        let title = UILabel()
        title.text = "对局设置与联机模式"
        title.font = .systemFont(ofSize: 14.5, weight: .bold)
        title.textColor = RA2LobbyTheme.primaryText

        for btn in [mapPickerButton, unitsPickerButton, creditsPickerButton, speedPickerButton, lanIPPickerButton] {
            btn.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
            btn.titleLabel?.lineBreakMode = .byTruncatingMiddle
            btn.setTitleColor(RA2LobbyTheme.primaryText, for: .normal)
            btn.setTitleColor(RA2LobbyTheme.secondaryText.withAlphaComponent(0.65), for: .disabled)
            btn.backgroundColor = RA2LobbyTheme.fieldBackground
            btn.layer.cornerRadius = 6
            btn.layer.borderWidth = 1
            btn.layer.borderColor = RA2LobbyTheme.border.cgColor
            btn.contentHorizontalAlignment = .left
            btn.contentEdgeInsets = UIEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)
            btn.heightAnchor.constraint(equalToConstant: 34).isActive = true
            btn.showsMenuAsPrimaryAction = true
            btn.isEnabled = isHost
        }

        netModeControl.selectedSegmentIndex = 0
        netModeControl.isEnabled = isHost
        netModeControl.addTarget(self, action: #selector(netModeChanged), for: .valueChanged)

        netHintLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        netHintLabel.textColor = RA2LobbyTheme.secondaryText
        netHintLabel.numberOfLines = 0

        let unitsCol = labeledControl("初始单位 (0-10)", unitsPickerButton)
        let creditsCol = labeledControl("初始资金", creditsPickerButton)
        let row2 = UIStackView(arrangedSubviews: [unitsCol, creditsCol])
        row2.axis = .horizontal
        row2.spacing = 8
        row2.distribution = .fillEqually

        let stack = UIStackView(arrangedSubviews: [
            title,
            labeledControl("对战地图", mapPickerButton),
            row2,
            labeledControl("游戏速度", speedPickerButton),
            labeledControl("联机模式", netModeControl),
            labeledControl("主机联机 IP (UDP 中继地址)", lanIPPickerButton),
            netHintLabel
        ])
        stack.axis = .vertical
        stack.spacing = 9
        return stack
    }

    private func labeledControl(_ labelText: String, _ control: UIView) -> UIStackView {
        let l = UILabel()
        l.text = labelText
        l.font = .systemFont(ofSize: 12, weight: .semibold)
        l.textColor = RA2LobbyTheme.secondaryText
        let s = UIStackView(arrangedSubviews: [l, control])
        s.axis = .vertical
        s.spacing = 4
        return s
    }

    // MARK: - Adapter Binding & Rendering

    private func bindAdapterCallbacks() {
        adapter.onRoomStateChanged = { [weak self] newSnap in
            guard let self = self else { return }
            guard let snap = newSnap else {
                self.navigationController?.popViewController(animated: true)
                return
            }
            self.snapshot = snap
            self.renderSnapshot()
        }
        adapter.onRoomError = { [weak self] errText in
            self?.readinessLabel.text = "⚠️ \(errText)"
            self?.readinessLabel.textColor = UIColor(red: 1.0, green: 0.45, blue: 0.45, alpha: 1.0)
        }
    }

    private func renderSnapshot() {
        roomTitleLabel.text = snapshot.roomName
        let roleText = isHost ? "主机 (Host)" : "从机 (Guest)"
        roleBadgeLabel.text = "  \(roleText) · \(snapshot.status.displayTitle)  "
        roleBadgeLabel.backgroundColor = isHost ? RA2LobbyTheme.accentBlue : RA2LobbyTheme.accentGreen

        let joinURL = snapshot.joinURLString
        addressLabel.text = joinURL
        winHintLabel.text = "Windows 加入: powershell -ExecutionPolicy Bypass -File .\\ra2ol_win_client.ps1 -Server \(joinURL)  (或 -Discover 自动发现)"

        // Render 8 slots + menus
        for (idx, rowView) in slotRows.enumerated() where idx < snapshot.slots.count {
            let slot = snapshot.slots[idx]
            rowView.render(slot: slot, isHostViewer: isHost)
            if isHost {
                configureMenus(for: rowView, slot: slot)
            }
        }

        // Render 13 rules
        for desc in RA2LobbyCatalog.allRuleDescriptors {
            guard let btn = ruleButtons[desc.key] else { continue }
            let isOn = snapshot.settings.ruleValue(forKey: desc.key)
            let mark = isOn ? "☑" : "☐"
            btn.setTitle("\(mark) \(desc.title)", for: .normal)
            btn.setTitleColor(isOn ? .white : RA2LobbyTheme.secondaryText, for: .normal)
            btn.backgroundColor = isOn
                ? RA2LobbyTheme.accentBlue.withAlphaComponent(0.32)
                : RA2LobbyTheme.fieldBackground
            btn.layer.borderColor = isOn
                ? RA2LobbyTheme.accentBlue.cgColor
                : RA2LobbyTheme.border.cgColor
        }

        // Render right column settings
        let mapTitle = snapshot.maps.first(where: { $0.id == snapshot.settings.mapName })?.label
            ?? snapshot.settings.mapName
        mapPickerButton.setTitle("\(mapTitle) ▾", for: .normal)
        unitsPickerButton.setTitle("\(snapshot.settings.unitCount) 单位 ▾", for: .normal)
        creditsPickerButton.setTitle("$\(snapshot.settings.credits) ▾", for: .normal)
        speedPickerButton.setTitle("\(RA2LobbyCatalog.gameSpeedName(for: snapshot.settings.gameSpeed)) ▾", for: .normal)
        netModeControl.selectedSegmentIndex = (snapshot.networkMode == .tunnel) ? 0 : 1

        let ipShown = snapshot.tunnelIP.isEmpty
            ? (snapshot.detectedLanIP.isEmpty ? "127.0.0.1" : snapshot.detectedLanIP)
            : snapshot.tunnelIP
        lanIPPickerButton.setTitle("\(ipShown) ▾", for: .normal)
        lanIPPickerButton.isEnabled = isHost && (snapshot.networkMode == .tunnel)

        if snapshot.networkMode == .tunnel {
            netHintLabel.text = "UDP 隧道中继已就绪（端口 \(snapshot.udpPort)）：兼容 iPad 与 Windows Binkw64 uint32 隧道握手，无需手动配置路由器端口转发。"
        } else {
            netHintLabel.text = "局域网直连模式：各设备通过 UDP 28581+ 端口直接点对点通信（请确保 Windows 防火墙放行 gamemd-spawn.exe）。"
        }

        if isHost {
            configureRightSettingsMenus()
        }

        renderReadinessAndPrimaryButton()
    }

    private func renderReadinessAndPrimaryButton() {
        let problems = assetProblemsProvider?() ?? []
        let assetsOK = problems.isEmpty

        if isHost {
            primaryActionButton.setTitle(isMutatingOrStarting ? "正在下发开局任务…" : "开始游戏 (Start Match)", for: .normal)
            primaryActionButton.backgroundColor = RA2LobbyTheme.accentRed

            if snapshot.status == .inGame {
                readinessLabel.text = "对局进行中，比赛结束后将自动返回本房间。"
                readinessLabel.textColor = RA2LobbyTheme.accentAmber
                primaryActionButton.isEnabled = false
                primaryActionButton.alpha = 0.5
                return
            }
            if !assetsOK {
                readinessLabel.text = "⚠️ 本机缺少游戏资源 (\(problems.count) 项)，请先在文件 App 导入 Documents/RA2/。"
                readinessLabel.textColor = RA2LobbyTheme.accentAmber
                primaryActionButton.isEnabled = false
                primaryActionButton.alpha = 0.5
                return
            }
            if snapshot.participantCount < 2 {
                readinessLabel.text = "⚠️ 至少需要 2 名参战方（真人或电脑）才能开始游戏。"
                readinessLabel.textColor = RA2LobbyTheme.accentAmber
                primaryActionButton.isEnabled = false
                primaryActionButton.alpha = 0.5
                return
            }
            let unready = snapshot.unreadyHumanGuestNames
            if !unready.isEmpty {
                readinessLabel.text = "⏳ 等待从机准备：\(unready.joined(separator: "、"))"
                readinessLabel.textColor = RA2LobbyTheme.accentAmber
                primaryActionButton.isEnabled = false
                primaryActionButton.alpha = 0.5
                return
            }

            readinessLabel.text = "✓ 参战方 \(snapshot.participantCount) 人（真人 \(snapshot.humanCount) / 电脑 \(snapshot.aiCount)）全部就绪，可点击开始游戏。"
            readinessLabel.textColor = RA2LobbyTheme.accentGreen
            let canStart = !isMutatingOrStarting
            primaryActionButton.isEnabled = canStart
            primaryActionButton.alpha = canStart ? 1.0 : 0.55
        } else {
            let mySlot = snapshot.slots.first(where: { $0.kind == .human && $0.clientId == adapter.clientId })
            let myReady = mySlot?.ready ?? false

            if myReady {
                primaryActionButton.setTitle("已准备 ✓ (点击取消准备)", for: .normal)
                primaryActionButton.backgroundColor = RA2LobbyTheme.accentAmber
            } else {
                primaryActionButton.setTitle("准备 (Ready)", for: .normal)
                primaryActionButton.backgroundColor = RA2LobbyTheme.accentGreen
            }

            if !assetsOK {
                readinessLabel.text = "⚠️ 本机缺少游戏资源 (\(problems.count) 项)，请先导入资源后再准备。"
                readinessLabel.textColor = RA2LobbyTheme.accentAmber
            } else if snapshot.status == .inGame {
                readinessLabel.text = "主机已发车，正在载入对局…"
                readinessLabel.textColor = RA2LobbyTheme.accentGreen
            } else if myReady {
                readinessLabel.text = "✓ 你已准备就绪，等待主机点击开始游戏…"
                readinessLabel.textColor = RA2LobbyTheme.accentGreen
            } else {
                readinessLabel.text = "请核对房间设置后点击下方「准备」，所有从机准备后主机即可开局。"
                readinessLabel.textColor = RA2LobbyTheme.secondaryText
            }

            let canToggle = assetsOK && snapshot.status == .waiting && !isMutatingOrStarting
            primaryActionButton.isEnabled = canToggle || myReady
            primaryActionButton.alpha = primaryActionButton.isEnabled ? 1.0 : 0.5
        }
    }

    // MARK: - Host Menus & Mutations

    private func configureMenus(for rowView: RA2RoomSlotRowView, slot: RA2RoomSlot) {
        let idx = slot.slot - 1

        // Role menu (Empty / Easy AI / Normal AI / Hard AI; or Keep current human)
        var roleActions: [UIAction] = []
        if slot.kind == .human && !slot.isHost {
            let pName = slot.name ?? "玩家"
            roleActions.append(UIAction(title: "\(slot.platformBadgeText) \(pName)", state: .on) { _ in })
            roleActions.append(UIAction(title: "移出槽位 (设为空位)", attributes: .destructive) { [weak self] _ in
                self?.mutateSlot(at: idx) { $0 = RA2RoomSlot.emptySlot(number: idx + 1) }
            })
        } else {
            roleActions.append(UIAction(
                title: "空位 (Empty)",
                state: slot.kind == .empty ? .on : .off
            ) { [weak self] _ in
                self?.mutateSlot(at: idx) { s in
                    var empty = RA2RoomSlot.emptySlot(number: idx + 1)
                    empty.side = s.side
                    empty.color = s.color
                    s = empty
                }
            })
        }
        for ai in RA2LobbyCatalog.aiDifficulties {
            let selected = (slot.kind == .ai && (slot.difficulty ?? 2) == ai.id)
            roleActions.append(UIAction(
                title: "🤖 \(ai.name)",
                state: selected ? .on : .off
            ) { [weak self] _ in
                self?.mutateSlot(at: idx) { s in
                    var next = RA2RoomSlot.aiSlot(number: idx + 1, difficulty: ai.id, side: s.side, color: s.color)
                    next.pos = s.pos
                    next.team = s.team
                    s = next
                }
            })
        }
        rowView.roleButton.menu = UIMenu(title: "槽位 \(slot.slot)", children: roleActions)

        // Country menu (0..10)
        rowView.countryButton.menu = UIMenu(
            title: "选择国家",
            children: RA2LobbyCatalog.countries.map { item in
                UIAction(title: item.name, state: slot.side == item.id ? .on : .off) { [weak self] _ in
                    self?.mutateSlot(at: idx) { $0.side = item.id }
                }
            }
        )

        // Color menu (0..7)
        rowView.colorButton.menu = UIMenu(
            title: "选择颜色",
            children: RA2LobbyCatalog.colors.map { item in
                UIAction(title: item.name, state: slot.color == item.id ? .on : .off) { [weak self] _ in
                    self?.mutateSlot(at: idx) { $0.color = item.id }
                }
            }
        )

        // Position menu (Random / 1..8 -> "" / "0".."7")
        var posActions: [UIAction] = [
            UIAction(title: "随机", state: slot.pos.isEmpty ? .on : .off) { [weak self] _ in
                self?.mutateSlot(at: idx) { $0.pos = "" }
            }
        ]
        for p in 0..<8 {
            let pStr = String(p)
            posActions.append(UIAction(
                title: "位置 \(p + 1)",
                state: slot.pos == pStr ? .on : .off
            ) { [weak self] _ in
                self?.mutateSlot(at: idx) { $0.pos = pStr }
            })
        }
        rowView.positionButton.menu = UIMenu(title: "出生位置", children: posActions)

        // Team menu (0..4)
        rowView.teamButton.menu = UIMenu(
            title: "选择队伍",
            children: RA2LobbyCatalog.teams.map { t in
                UIAction(title: t.name, state: slot.team == t.id ? .on : .off) { [weak self] _ in
                    self?.mutateSlot(at: idx) { $0.team = t.id }
                }
            }
        )
    }

    private func configureRightSettingsMenus() {
        // Map menu
        mapPickerButton.menu = UIMenu(
            title: "选择地图",
            children: snapshot.maps.map { m in
                UIAction(title: m.label, state: snapshot.settings.mapName == m.id ? .on : .off) { [weak self] _ in
                    self?.mutateSettings { $0.mapName = m.id }
                }
            }
        )

        // Starting units (0..10)
        unitsPickerButton.menu = UIMenu(
            title: "初始单位数量",
            children: (0...10).map { count in
                UIAction(title: "\(count) 单位", state: snapshot.settings.unitCount == count ? .on : .off) { [weak self] _ in
                    self?.mutateSettings { $0.unitCount = count }
                }
            }
        )

        // Credits presets + custom prompt
        var creditActions = RA2LobbyCatalog.creditPresets.map { amount in
            UIAction(title: "$\(amount)", state: snapshot.settings.credits == amount ? .on : .off) { [weak self] _ in
                self?.mutateSettings { $0.credits = amount }
            }
        }
        creditActions.append(UIAction(title: "自定义金额 (0 - 100000)…") { [weak self] _ in
            self?.promptCustomCredits()
        })
        creditsPickerButton.menu = UIMenu(title: "初始资金", children: creditActions)

        // Game speed (0..4)
        speedPickerButton.menu = UIMenu(
            title: "游戏速度",
            children: RA2LobbyCatalog.gameSpeeds.map { sp in
                UIAction(title: sp.name, state: snapshot.settings.gameSpeed == sp.id ? .on : .off) { [weak self] _ in
                    self?.mutateSettings { $0.gameSpeed = sp.id }
                }
            }
        )

        // Local LAN / Tailscale IP selector
        var ipActions = snapshot.availableLanIPs.map { iface in
            UIAction(title: iface.label, state: snapshot.tunnelIP == iface.ip ? .on : .off) { [weak self] _ in
                self?.sendRoomMutation(.init(tunnelIP: iface.ip))
            }
        }
        ipActions.append(UIAction(title: "手动输入主机 IP…") { [weak self] _ in
            self?.promptCustomTunnelIP()
        })
        lanIPPickerButton.menu = UIMenu(title: "选择本机联机 IPv4", children: ipActions)
    }

    private func mutateSlot(at index: Int, transform: (inout RA2RoomSlot) -> Void) {
        guard isHost, index >= 0 && index < snapshot.slots.count else { return }
        var updated = snapshot.slots
        transform(&updated[index])
        sendRoomMutation(.init(slots: updated))
    }

    private func mutateSettings(_ transform: (inout RA2RoomMatchSettings) -> Void) {
        guard isHost else { return }
        var updated = snapshot.settings
        transform(&updated)
        sendRoomMutation(.init(settings: updated))
    }

    private func toggleRule(key: String) {
        guard isHost else { return }
        let current = snapshot.settings.ruleValue(forKey: key)
        mutateSettings { $0.setRuleValue(!current, forKey: key) }
    }

    @objc private func netModeChanged() {
        guard isHost else { return }
        let mode: RA2LobbyNetworkMode = (netModeControl.selectedSegmentIndex == 0) ? .tunnel : .direct
        sendRoomMutation(.init(networkMode: mode))
    }

    private func sendRoomMutation(_ mutation: RA2LobbyRoomUpdateMutation) {
        adapter.updateRoom(mutation) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let snap):
                self.snapshot = snap
                self.renderSnapshot()
            case .failure(let err):
                self.readinessLabel.text = "⚠️ \(err.localizedDescription)"
                self.readinessLabel.textColor = .systemRed
            }
        }
    }

    // MARK: - Prompts & Button Actions

    @objc private func renameRoomTapped() {
        guard isHost else { return }
        let alert = UIAlertController(title: "修改房间名", message: nil, preferredStyle: .alert)
        alert.addTextField { [weak self] tf in
            tf.text = self?.snapshot.roomName
            tf.placeholder = "房间名称"
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let name = (alert.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            RA2LobbyPreferences.lastRoomName = name
            self.sendRoomMutation(.init(roomName: name))
        })
        present(alert, animated: true)
    }

    private func promptCustomCredits() {
        let alert = UIAlertController(title: "自定义初始资金", message: "请输入 0 到 100000 之间的整数：", preferredStyle: .alert)
        alert.addTextField { [weak self] tf in
            tf.text = String(self?.snapshot.settings.credits ?? 10000)
            tf.keyboardType = .numberPad
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self] _ in
            guard let raw = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let val = Int(raw)
            else { return }
            self?.mutateSettings { $0.credits = min(max(val, 0), 100_000) }
        })
        present(alert, animated: true)
    }

    private func promptCustomTunnelIP() {
        let alert = UIAlertController(title: "手动指定主机联机 IPv4", message: "例如局域网或 Tailscale 100.x 地址：", preferredStyle: .alert)
        alert.addTextField { [weak self] tf in
            tf.text = self?.snapshot.tunnelIP
            tf.keyboardType = .URL
            tf.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self] _ in
            let raw = (alert.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard RA2LANInterfaceEnumerator.parseIPv4Octets(raw) != nil else { return }
            self?.sendRoomMutation(.init(tunnelIP: raw))
        })
        present(alert, animated: true)
    }

    @objc private func copyAddressTapped() {
        UIPasteboard.general.string = snapshot.joinURLString
        copyAddressButton.setTitle("已复制 ✓", for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.copyAddressButton.setTitle("复制联机地址", for: .normal)
        }
    }

    @objc private func copyWinCommandTapped() {
        let cmd = "powershell -ExecutionPolicy Bypass -File .\\ra2ol_win_client.ps1 -Server \(snapshot.joinURLString)"
        UIPasteboard.general.string = cmd
        copyWinCmdButton.setTitle("已复制 ✓", for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.copyWinCmdButton.setTitle("复制 Win 命令", for: .normal)
        }
    }

    @objc private func leaveTapped() {
        adapter.leaveOrCloseRoom { [weak self] in
            self?.navigationController?.popViewController(animated: true)
        }
    }

    @objc private func primaryActionTapped() {
        let problems = assetProblemsProvider?() ?? []
        if !problems.isEmpty {
            onRequestAssetCheck?()
            renderReadinessAndPrimaryButton()
            return
        }

        if isHost {
            isMutatingOrStarting = true
            renderReadinessAndPrimaryButton()
            adapter.startMatch { [weak self] result in
                guard let self = self else { return }
                self.isMutatingOrStarting = false
                if case .failure(let err) = result {
                    self.readinessLabel.text = "⚠️ 无法开始游戏：\(err.localizedDescription)"
                    self.readinessLabel.textColor = .systemRed
                }
                self.renderReadinessAndPrimaryButton()
            }
        } else {
            let mySlot = snapshot.slots.first(where: { $0.kind == .human && $0.clientId == adapter.clientId })
            let targetReady = !(mySlot?.ready ?? false)
            isMutatingOrStarting = true
            renderReadinessAndPrimaryButton()
            adapter.setReady(targetReady) { [weak self] result in
                guard let self = self else { return }
                self.isMutatingOrStarting = false
                switch result {
                case .success(let snap):
                    self.snapshot = snap
                    self.renderSnapshot()
                case .failure(let err):
                    self.readinessLabel.text = "⚠️ \(err.localizedDescription)"
                    self.readinessLabel.textColor = .systemRed
                    self.renderReadinessAndPrimaryButton()
                }
            }
        }
    }
}
