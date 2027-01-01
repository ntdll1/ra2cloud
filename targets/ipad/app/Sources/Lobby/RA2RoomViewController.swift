import UIKit

/// Level 2 of the unified iPadOS multiplayer interface: pure native Light Grouped Table `Room` screen.
/// Renders two side-by-side standard `UITableView(frame: .zero, style: .grouped)` columns separated
/// by a single 1px `UIColor.separator` divider:
///   - Left (~62%): `PLAYERS (1-8)` + `GAME RULES` (13 standard `UISwitch` rows)
///   - Right (~38%): `MATCH SETTINGS` (`Map` -> `RA2MapPickerViewController`, `Starting Units`,
///     `Starting Credits`, `Game Speed`) + `NETWORK & STATUS`
/// Supports `RA2Cloud Bridge` (Host Mode, Room Guest Mode, Direct Bridge Guest Mode) and `HTPlatform`
/// (8-slot room mutations, guest own-slot attribute selection, and in-room friend invite sheet).
final class RA2RoomViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private enum LeftSection: Int, CaseIterable {
        case players = 0
        case gameRules = 1
    }

    private enum RightSection: Int, CaseIterable {
        case matchSettings = 0
        case networkAndStatus = 1
    }

    private enum CompactSettingsSection: Int, CaseIterable {
        case matchSettings = 0
        case gameRules = 1
        case networkAndStatus = 2
    }

    private static let slotCellId = "RA2RoomPlayerSlotCell"
    private static let ruleCellId = "RA2RoomRuleSwitchCell"
    private static let mapPreviewCellId = "RA2RoomMapPreviewCell"
    private static let settingMenuCellId = "RA2RoomSettingMenuCell"
    private static let basicCellId = "RA2RoomBasicValueCell"

    private let adapter: RA2LobbyProtocolAdapter
    private let htEventHub: RA2HTPlatformEventHub?
    private var htListenerToken: UUID?
    private let initialIsHostHint: Bool
    private var isHost: Bool
    private var snapshot: RA2RoomStateSnapshot
    private var isSubmittingPrimaryAction = false
    private var isLeavingRoom = false

    private var loadedPreviewKey = ""
    private var loadedMapPreview: RA2DecodedMapPreview?
    private var isLoadingMapPreview = false
    private var previewRequestGeneration: UInt64 = 0

    private let leftTableView = UITableView(frame: .zero, style: .grouped)
    private let rightTableView = UITableView(frame: .zero, style: .grouped)
    private let verticalSeparator = UIView()

    private var isCompactLayoutActive = false
    private let compactHeaderContainer = UIView()
    private let compactHeaderSeparator = UIView()
    private lazy var compactTabControl: UISegmentedControl = {
        let sc = UISegmentedControl(items: ["Players (1-8)", "Settings & Rules"])
        sc.selectedSegmentIndex = 0
        sc.translatesAutoresizingMaskIntoConstraints = false
        sc.addTarget(self, action: #selector(compactTabChanged(_:)), for: .valueChanged)
        return sc
    }()
    private var splitLayoutConstraints: [NSLayoutConstraint] = []
    private var compactLayoutConstraints: [NSLayoutConstraint] = []

    init(
        adapter: RA2LobbyProtocolAdapter,
        initialSnapshot: RA2RoomStateSnapshot,
        isHost: Bool,
        htEventHub: RA2HTPlatformEventHub? = nil
    ) {
        self.adapter = adapter
        self.snapshot = initialSnapshot
        self.initialIsHostHint = isHost
        self.isHost = isHost
        if let htService = adapter as? RA2HTPlatformLobbyService {
            let hub = htEventHub ?? RA2HTPlatformEventHub()
            hub.attach(to: htService)
            self.htEventHub = hub
        } else {
            self.htEventHub = htEventHub
        }
        super.init(nibName: nil, bundle: nil)
        self.refreshDynamicHostAuthority()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        htEventHub?.removeListener(htListenerToken)
    }

    private var htService: RA2HTPlatformLobbyService? {
        adapter as? RA2HTPlatformLobbyService
    }

    private var isHTPlatformRoom: Bool {
        adapter.descriptor.id == "htplatform" || htService != nil
    }

    private var authenticatedHTUid: Int32? {
        if let service = htService,
           case .authenticated(let profile) = service.connectionPhase
        {
            return profile.uid
        }
        return nil
    }

    private func isLocalHumanSlot(_ slot: RA2RoomSlot) -> Bool {
        snapshot.matchesLocalHumanSlot(
            slot,
            localClientId: adapter.clientId,
            authenticatedHTUid: authenticatedHTUid
        )
    }

    private func refreshDynamicHostAuthority() {
        isHost = snapshot.resolvesHostAuthority(
            localClientId: adapter.clientId,
            authenticatedHTUid: authenticatedHTUid,
            adapterIsHosting: adapter.isHosting,
            fallbackIsHost: initialIsHostHint
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        view.backgroundColor = .systemGroupedBackground
        navigationItem.hidesBackButton = true

        setupSplitGroupedTables()
        bindAdapterCallbacks()
        refreshAllUI()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyResponsiveLayoutIfNeeded(force: false)
        if let latest = adapter.currentRoomSnapshot {
            snapshot = latest
        }
        refreshDynamicHostAuthority()
        refreshAllUI()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        applyResponsiveLayoutIfNeeded(force: false)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyResponsiveLayoutIfNeeded(force: false)
    }

    // MARK: - Layout & Adapter Binding

    private func setupSplitGroupedTables() {
        leftTableView.translatesAutoresizingMaskIntoConstraints = false
        leftTableView.dataSource = self
        leftTableView.delegate = self
        leftTableView.register(RA2PlayerSlotTableCell.self, forCellReuseIdentifier: Self.slotCellId)
        leftTableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.ruleCellId)
        leftTableView.rowHeight = UITableView.automaticDimension
        leftTableView.estimatedRowHeight = 44

        rightTableView.translatesAutoresizingMaskIntoConstraints = false
        rightTableView.dataSource = self
        rightTableView.delegate = self
        rightTableView.register(RA2RoomMapPreviewTableCell.self, forCellReuseIdentifier: Self.mapPreviewCellId)
        rightTableView.register(RA2RightMenuTableCell.self, forCellReuseIdentifier: Self.settingMenuCellId)
        rightTableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.ruleCellId)
        rightTableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.basicCellId)
        rightTableView.rowHeight = UITableView.automaticDimension
        rightTableView.estimatedRowHeight = 44

        verticalSeparator.translatesAutoresizingMaskIntoConstraints = false
        verticalSeparator.backgroundColor = .separator

        compactHeaderContainer.translatesAutoresizingMaskIntoConstraints = false
        compactHeaderContainer.backgroundColor = .systemGroupedBackground
        compactHeaderSeparator.translatesAutoresizingMaskIntoConstraints = false
        compactHeaderSeparator.backgroundColor = .separator

        compactHeaderContainer.addSubview(compactTabControl)
        compactHeaderContainer.addSubview(compactHeaderSeparator)

        view.addSubview(compactHeaderContainer)
        view.addSubview(leftTableView)
        view.addSubview(verticalSeparator)
        view.addSubview(rightTableView)

        let hairlineWidth = 1.0 / max(traitCollection.displayScale, 2.0)

        splitLayoutConstraints = [
            leftTableView.topAnchor.constraint(equalTo: view.topAnchor),
            leftTableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            leftTableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            leftTableView.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.62),

            verticalSeparator.topAnchor.constraint(equalTo: view.topAnchor),
            verticalSeparator.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            verticalSeparator.leadingAnchor.constraint(equalTo: leftTableView.trailingAnchor),
            verticalSeparator.widthAnchor.constraint(equalToConstant: hairlineWidth),

            rightTableView.topAnchor.constraint(equalTo: view.topAnchor),
            rightTableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            rightTableView.leadingAnchor.constraint(equalTo: verticalSeparator.trailingAnchor),
            rightTableView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ]

        compactLayoutConstraints = [
            compactHeaderContainer.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            compactHeaderContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            compactHeaderContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            compactTabControl.topAnchor.constraint(equalTo: compactHeaderContainer.topAnchor, constant: 5),
            compactTabControl.bottomAnchor.constraint(equalTo: compactHeaderContainer.bottomAnchor, constant: -6),
            compactTabControl.leadingAnchor.constraint(equalTo: compactHeaderContainer.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            compactTabControl.trailingAnchor.constraint(equalTo: compactHeaderContainer.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            compactTabControl.heightAnchor.constraint(equalToConstant: 28),

            compactHeaderSeparator.leadingAnchor.constraint(equalTo: compactHeaderContainer.leadingAnchor),
            compactHeaderSeparator.trailingAnchor.constraint(equalTo: compactHeaderContainer.trailingAnchor),
            compactHeaderSeparator.bottomAnchor.constraint(equalTo: compactHeaderContainer.bottomAnchor),
            compactHeaderSeparator.heightAnchor.constraint(equalToConstant: hairlineWidth),

            leftTableView.topAnchor.constraint(equalTo: compactHeaderContainer.bottomAnchor),
            leftTableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            leftTableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            leftTableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            rightTableView.topAnchor.constraint(equalTo: compactHeaderContainer.bottomAnchor),
            rightTableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            rightTableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rightTableView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ]

        applyResponsiveLayoutIfNeeded(force: true)
    }

    private func applyResponsiveLayoutIfNeeded(force: Bool) {
        let wantedCompact = RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self)
        guard force || (wantedCompact != isCompactLayoutActive) else { return }
        isCompactLayoutActive = wantedCompact

        if wantedCompact {
            NSLayoutConstraint.deactivate(splitLayoutConstraints)
            NSLayoutConstraint.activate(compactLayoutConstraints)
            compactHeaderContainer.isHidden = false
            verticalSeparator.isHidden = true
            updateCompactTabVisibility()
        } else {
            NSLayoutConstraint.deactivate(compactLayoutConstraints)
            NSLayoutConstraint.activate(splitLayoutConstraints)
            compactHeaderContainer.isHidden = true
            verticalSeparator.isHidden = false
            leftTableView.isHidden = false
            rightTableView.isHidden = false
        }

        if !force {
            configureNavigationBarItems()
            leftTableView.reloadData()
            rightTableView.reloadData()
        }
    }

    private func updateCompactTabVisibility() {
        guard isCompactLayoutActive else {
            leftTableView.isHidden = false
            rightTableView.isHidden = false
            return
        }
        let showPlayers = (compactTabControl.selectedSegmentIndex == 0)
        leftTableView.isHidden = !showPlayers
        rightTableView.isHidden = showPlayers
    }

    @objc private func compactTabChanged(_ sender: UISegmentedControl) {
        _ = sender
        updateCompactTabVisibility()
        if compactTabControl.selectedSegmentIndex == 0 {
            leftTableView.reloadData()
        } else {
            rightTableView.reloadData()
        }
    }

    private func bindAdapterCallbacks() {
        adapter.onRoomStateChanged = { [weak self] updated in
            guard let self = self else { return }
            guard let snap = updated else {
                if !self.isLeavingRoom {
                    self.isLeavingRoom = true
                    self.navigationController?.popToRootViewController(animated: true)
                }
                return
            }
            self.snapshot = snap
            self.refreshDynamicHostAuthority()
            self.refreshAllUI()
        }

        adapter.onRoomError = { [weak self] errorMessage in
            guard let self = self, !self.isLeavingRoom else { return }
            self.presentErrorAlert(
                title: "Room Error",
                message: errorMessage,
                replaceExistingAlert: false
            )
        }

        if let hub = htEventHub {
            htListenerToken = hub.addListener(.init(
                onFriendsChanged: { [weak self] _ in
                    self?.configureNavigationBarItems()
                },
                onChatThreadUpdated: { [weak self] _, _ in
                    self?.configureNavigationBarItems()
                },
                onRoomInviteReceived: { [weak self] _ in
                    self?.configureNavigationBarItems()
                }
            ))
        }
    }

    private var canEditRoomSettings: Bool {
        isHost && !snapshot.isDirectBridgeMode && snapshot.status == .waiting && !isSubmittingPrimaryAction
    }

    private var currentGuestReadyState: Bool {
        if snapshot.isDirectBridgeMode {
            return snapshot.slots.first?.ready ?? false
        }
        return snapshot.slots.first(where: { isLocalHumanSlot($0) })?.ready ?? false
    }

    private func canEditSlotAttributes(at index: Int) -> Bool {
        guard index >= 0, index < snapshot.slots.count else {
            return false
        }
        let slot = snapshot.slots[index]
        guard slot.kind == .human || slot.kind == .ai else {
            return false
        }
        if canEditRoomSettings {
            return true
        }
        guard isHTPlatformRoom,
              !isHost,
              !snapshot.isDirectBridgeMode,
              snapshot.status == .waiting,
              !isSubmittingPrimaryAction,
              !currentGuestReadyState
        else {
            return false
        }
        return isLocalHumanSlot(slot)
    }

    private func refreshAllUI() {
        refreshDynamicHostAuthority()
        if isHTPlatformRoom && !snapshot.roomId.isEmpty {
            title = "#\(snapshot.roomId) · \(snapshot.roomName)"
        } else {
            title = snapshot.roomName
        }
        configureNavigationBarItems()
        syncCurrentMapPreviewIfNeeded()
        leftTableView.reloadData()
        rightTableView.reloadData()
    }

    private func syncCurrentMapPreviewIfNeeded() {
        if snapshot.isDirectBridgeMode {
            loadedPreviewKey = "__direct__"
            loadedMapPreview = nil
            isLoadingMapPreview = false
            return
        }

        let targetMap = snapshot.settings.mapName.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextKey = "\(snapshot.roomId)|\(targetMap.lowercased())"
        guard nextKey != loadedPreviewKey else {
            return
        }

        loadedPreviewKey = nextKey
        loadedMapPreview = nil
        isLoadingMapPreview = true
        previewRequestGeneration &+= 1
        let generation = previewRequestGeneration
        let allowRemote = !isHost && !snapshot.isDirectBridgeMode

        adapter.loadMapPreview(
            mapName: targetMap,
            allowRemoteFallback: allowRemote
        ) { [weak self] decoded in
            guard let self = self, self.previewRequestGeneration == generation else {
                return
            }
            self.loadedMapPreview = decoded
            self.isLoadingMapPreview = false
            guard self.isViewLoaded else { return }
            let previewIndexPath = IndexPath(row: 0, section: RightSection.matchSettings.rawValue)
            if self.rightTableView.numberOfSections > previewIndexPath.section,
               self.rightTableView.numberOfRows(inSection: previewIndexPath.section) > previewIndexPath.row
            {
                self.rightTableView.reloadRows(at: [previewIndexPath], with: .none)
            } else {
                self.rightTableView.reloadData()
            }
        }
    }

    private func currentMapPreviewCaption() -> String {
        if snapshot.isDirectBridgeMode {
            return "Remote Cloud Bridge assigns map on launch"
        }
        let mapTitle = snapshot.selectedMapDisplayTitle
        let matchedItem = snapshot.maps.first {
            $0.id.caseInsensitiveCompare(snapshot.settings.mapName) == .orderedSame
        }
        var parts: [String] = [mapTitle]
        if let item = matchedItem {
            parts.append(item.playerRangeText)
            if !item.gameMode.isEmpty {
                parts.append(item.gameMode)
            }
        }
        if let preview = loadedMapPreview {
            parts.append("\(preview.width)x\(preview.height)")
        } else if isLoadingMapPreview {
            parts.append("Loading...")
        }
        if canEditRoomSettings {
            parts.append("Tap to Change")
        }
        return parts.joined(separator: " · ")
    }

    private func configureNavigationBarItems() {
        let leaveTitle: String
        if isHost {
            leaveTitle = isCompactLayoutActive ? "Close" : "Close Room"
        } else {
            leaveTitle = "Leave"
        }
        let leaveItem = UIBarButtonItem(
            title: leaveTitle,
            style: .plain,
            target: self,
            action: #selector(leaveTapped)
        )
        leaveItem.isEnabled = !isSubmittingPrimaryAction
        navigationItem.leftBarButtonItem = leaveItem

        let primaryItem: UIBarButtonItem
        if isHost {
            let startTitle = isSubmittingPrimaryAction ? "Starting..." : "Start Match"
            primaryItem = UIBarButtonItem(
                title: startTitle,
                style: .done,
                target: self,
                action: #selector(primaryActionTapped)
            )
            primaryItem.isEnabled = !isSubmittingPrimaryAction && (snapshot.status == .waiting)
        } else {
            let ready = currentGuestReadyState
            let guestTitle: String
            if isSubmittingPrimaryAction {
                guestTitle = "Updating..."
            } else {
                guestTitle = ready ? "Unready" : "Ready"
            }
            primaryItem = UIBarButtonItem(
                title: guestTitle,
                style: ready ? .plain : .done,
                target: self,
                action: #selector(primaryActionTapped)
            )
            primaryItem.isEnabled = !isSubmittingPrimaryAction && (snapshot.status == .waiting)
        }

        if let service = htService {
            let inviteTitle = RA2HTPlatformPresentation.socialBarButtonTitle(
                baseTitle: "Invite",
                friends: service.friends,
                pendingInvites: service.pendingInvites
            )
            let inviteItem = UIBarButtonItem(
                title: inviteTitle,
                style: .plain,
                target: self,
                action: #selector(inviteHTFriendsTapped)
            )
            inviteItem.isEnabled = !isSubmittingPrimaryAction

            let copyTitle = isCompactLayoutActive ? "Copy #" : "Copy Room #"
            let copyRoomItem = UIBarButtonItem(
                title: copyTitle,
                style: .plain,
                target: self,
                action: #selector(copyRoomNumberTapped)
            )
            navigationItem.rightBarButtonItems = [primaryItem, inviteItem, copyRoomItem]
        } else {
            let copyItem = UIBarButtonItem(
                title: "Copy URL",
                style: .plain,
                target: self,
                action: #selector(copyURLTapped)
            )
            navigationItem.rightBarButtonItems = [primaryItem, copyItem]
        }
    }

    // MARK: - Navigation & Primary Actions

    @objc private func leaveTapped() {
        guard !isLeavingRoom else { return }
        isLeavingRoom = true
        adapter.leaveOrCloseRoom { [weak self] in
            self?.navigationController?.popToRootViewController(animated: true)
        }
    }

    @objc private func copyURLTapped() {
        let urlText = snapshot.joinURLString
        UIPasteboard.general.string = urlText
        presentErrorAlert(
            title: "Address Copied",
            message: "\(urlText) has been copied to the clipboard.",
            replaceExistingAlert: true
        )
    }

    @objc private func copyRoomNumberTapped() {
        let roomTag = "#\(snapshot.roomId)"
        UIPasteboard.general.string = snapshot.roomId
        presentErrorAlert(
            title: "Room Number Copied",
            message: "HTPlatform Room \(roomTag) has been copied to the clipboard.",
            replaceExistingAlert: true
        )
    }

    @objc private func inviteHTFriendsTapped() {
        guard let service = htService else { return }
        let hub = htEventHub ?? RA2HTPlatformEventHub()
        hub.attach(to: service)
        let friendsVC = RA2HTFriendsViewController(service: service, eventHub: hub)
        friendsVC.onJoinedRoom = { [weak self] nextSnapshot in
            guard let self = self else { return }
            self.snapshot = nextSnapshot
            self.bindAdapterCallbacks()
            self.refreshAllUI()
        }
        RA2LobbyResponsiveLayout.presentLightModalNavigation(root: friendsVC, from: self)
    }

    @objc private func primaryActionTapped() {
        guard !isSubmittingPrimaryAction else { return }

        if isHost {
            isSubmittingPrimaryAction = true
            configureNavigationBarItems()

            adapter.startMatch { [weak self] result in
                guard let self = self else { return }
                self.isSubmittingPrimaryAction = false
                self.configureNavigationBarItems()

                if case .failure(let err) = result {
                    self.presentErrorAlert(
                        title: "Unable to Start Match",
                        message: err.localizedDescription,
                        replaceExistingAlert: true
                    )
                }
            }
        } else {
            let targetReady = !currentGuestReadyState
            isSubmittingPrimaryAction = true
            configureNavigationBarItems()

            adapter.setReady(targetReady) { [weak self] result in
                guard let self = self else { return }
                self.isSubmittingPrimaryAction = false
                switch result {
                case .success(let updated):
                    self.snapshot = updated
                    self.refreshAllUI()
                case .failure(let err):
                    self.configureNavigationBarItems()
                    self.presentErrorAlert(
                        title: "Unable to Update Ready State",
                        message: err.localizedDescription,
                        replaceExistingAlert: true
                    )
                }
            }
        }
    }

    // MARK: - Room Mutations

    private func sendRoomMutation(_ mutation: RA2LobbyRoomUpdateMutation) {
        adapter.updateRoom(mutation) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let updated):
                self.snapshot = updated
                self.refreshAllUI()
            case .failure(let err):
                self.refreshAllUI()
                self.presentErrorAlert(
                    title: "Unable to Update Room",
                    message: err.localizedDescription,
                    replaceExistingAlert: true
                )
            }
        }
    }

    private func mutateSlotOccupant(at index: Int, transform: (inout RA2RoomSlot) -> Void) {
        guard canEditRoomSettings, index >= 0, index < snapshot.slots.count else { return }
        var slotsCopy = snapshot.slots
        transform(&slotsCopy[index])
        sendRoomMutation(RA2LobbyRoomUpdateMutation(slots: slotsCopy))
    }

    private func mutateSlotAttribute(at index: Int, transform: (inout RA2RoomSlot) -> Void) {
        guard canEditSlotAttributes(at: index), index >= 0, index < snapshot.slots.count else { return }
        var slotsCopy = snapshot.slots
        transform(&slotsCopy[index])
        sendRoomMutation(RA2LobbyRoomUpdateMutation(slots: slotsCopy))
    }

    private func mutateSettings(transform: (inout RA2RoomMatchSettings) -> Void) {
        guard canEditRoomSettings else { return }
        var settingsCopy = snapshot.settings
        transform(&settingsCopy)
        sendRoomMutation(RA2LobbyRoomUpdateMutation(settings: settingsCopy))
    }

    @objc private func ruleSwitchChanged(_ sender: UISwitch) {
        let idx = sender.tag
        guard canEditRoomSettings,
              idx >= 0,
              idx < RA2LobbyCatalog.allRuleDescriptors.count
        else {
            sender.setOn(!sender.isOn, animated: true)
            return
        }
        let descriptor = RA2LobbyCatalog.allRuleDescriptors[idx]
        let newValue = sender.isOn
        mutateSettings { settings in
            settings.setRuleValue(newValue, forKey: descriptor.key)
        }
    }

    private func pushMapPicker() {
        guard canEditRoomSettings else { return }
        let picker = RA2MapPickerViewController(
            maps: snapshot.maps,
            selectedMapId: snapshot.settings.mapName,
            adapter: adapter
        ) { [weak self] chosenMap in
            self?.mutateSettings { settings in
                settings.mapName = chosenMap.id
            }
        }
        navigationController?.pushViewController(picker, animated: true)
    }

    private func presentErrorAlert(
        title: String,
        message: String,
        replaceExistingAlert: Bool
    ) {
        var presenter: UIViewController = self
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
            presenter = presented
        }
        if presenter is UIAlertController {
            if !replaceExistingAlert {
                return
            }
            presenter.dismiss(animated: false) { [weak self] in
                self?.presentErrorAlert(title: title, message: message, replaceExistingAlert: false)
            }
            return
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter.present(alert, animated: true)
    }

    // MARK: - Menus for Match & Network Settings

    private func makeStartingUnitsMenu() -> UIMenu {
        let current = snapshot.settings.unitCount
        let actions = (0...10).map { count in
            UIAction(
                title: "\(count)",
                state: (count == current) ? .on : .off
            ) { [weak self] _ in
                self?.mutateSettings { $0.unitCount = count }
            }
        }
        return UIMenu(title: "Starting Units", children: actions)
    }

    private func makeStartingCreditsMenu() -> UIMenu {
        let current = snapshot.settings.credits
        let actions = RA2LobbyCatalog.creditPresets.map { amount in
            UIAction(
                title: Self.formatCredits(amount),
                state: (amount == current) ? .on : .off
            ) { [weak self] _ in
                self?.mutateSettings { $0.credits = amount }
            }
        }
        return UIMenu(title: "Starting Credits", children: actions)
    }

    private func makeGameSpeedMenu() -> UIMenu {
        let current = snapshot.settings.gameSpeed
        let actions = RA2LobbyCatalog.gameSpeeds.map { item in
            UIAction(
                title: item.name,
                state: (item.id == current) ? .on : .off
            ) { [weak self] _ in
                self?.mutateSettings { $0.gameSpeed = item.id }
            }
        }
        return UIMenu(title: "Game Speed", children: actions)
    }

    private func makeConnectionModeMenu() -> UIMenu {
        let current = snapshot.networkMode
        let modes: [RA2LobbyNetworkMode] = [.tunnel, .direct]
        let actions = modes.map { mode in
            UIAction(
                title: mode.displayTitle,
                state: (mode == current) ? .on : .off
            ) { [weak self] _ in
                self?.sendRoomMutation(RA2LobbyRoomUpdateMutation(networkMode: mode))
            }
        }
        return UIMenu(title: "Connection Mode", children: actions)
    }

    private func makeHostInterfaceMenu() -> UIMenu {
        let currentIP = snapshot.tunnelIP
        let actions = snapshot.availableLanIPs.map { iface in
            UIAction(
                title: iface.label,
                state: (iface.ip == currentIP) ? .on : .off
            ) { [weak self] _ in
                self?.sendRoomMutation(RA2LobbyRoomUpdateMutation(tunnelIP: iface.ip))
            }
        }
        return UIMenu(title: "Advertise Host IP", children: actions)
    }

    private func readinessStatusText() -> String {
        if snapshot.status == .inGame {
            return "Match in Progress"
        }
        if snapshot.isDirectBridgeMode {
            return currentGuestReadyState ? "Polling /api/launch..." : "Connected (Tap Ready)"
        }
        if !snapshot.allGuestsReady {
            return "Waiting: \(snapshot.unreadyHumanGuestNames.joined(separator: ", "))"
        }
        if snapshot.participantCount < 2 {
            return "Add AI or Wait for Guest"
        }
        return "All Ready (\(snapshot.humanCount) Human, \(snapshot.aiCount) AI)"
    }

    private static func formatCredits(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    // MARK: - UITableViewDataSource & UITableViewDelegate

    func numberOfSections(in tableView: UITableView) -> Int {
        if tableView === leftTableView {
            return isCompactLayoutActive ? 1 : LeftSection.allCases.count
        }
        return isCompactLayoutActive
            ? CompactSettingsSection.allCases.count
            : RightSection.allCases.count
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        if tableView === leftTableView {
            guard let sec = LeftSection(rawValue: section) else { return nil }
            switch sec {
            case .players:
                return "PLAYERS (1-8)"
            case .gameRules:
                return "GAME RULES"
            }
        }
        if isCompactLayoutActive {
            guard let sec = CompactSettingsSection(rawValue: section) else { return nil }
            switch sec {
            case .matchSettings:
                return "MATCH SETTINGS"
            case .gameRules:
                return "GAME RULES"
            case .networkAndStatus:
                return "NETWORK & STATUS"
            }
        }
        guard let sec = RightSection(rawValue: section) else { return nil }
        switch sec {
        case .matchSettings:
            return "MATCH SETTINGS"
        case .networkAndStatus:
            return "NETWORK & STATUS"
        }
    }

    func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if tableView === leftTableView {
            if section == LeftSection.players.rawValue {
                if snapshot.isDirectBridgeMode {
                    return "Connected to a launch-only remote bridge. Player slots and match rules are assigned by the remote server."
                }
                if isCompactLayoutActive {
                    return "Map: \(snapshot.selectedMapDisplayTitle) · \(readinessStatusText())"
                }
            }
            return nil
        }

        let isNetworkFooterSection: Bool
        if isCompactLayoutActive {
            isNetworkFooterSection = (section == CompactSettingsSection.networkAndStatus.rawValue)
        } else {
            isNetworkFooterSection = (section == RightSection.networkAndStatus.rawValue)
        }
        guard isNetworkFooterSection else {
            return nil
        }
        if isHTPlatformRoom {
            return "Share Room #\(snapshot.roomId) or tap Invite in the top bar to invite online HTPlatform friends."
        }
        if snapshot.isDirectBridgeMode {
            return "Direct Bridge Guest Mode (\(snapshot.joinURLString)). Tap Ready in the top-right bar to poll /api/launch; after the match ends, results are reported to /api/done and you return here automatically."
        }
        return "Windows PC players on the same network can join with PowerShell:\npowershell -ExecutionPolicy Bypass -File .\\ra2ol_win_client.ps1 -Server \(snapshot.joinURLString)"
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if tableView === leftTableView {
            guard let sec = LeftSection(rawValue: section) else { return 0 }
            switch sec {
            case .players:
                return 8
            case .gameRules:
                return RA2LobbyCatalog.allRuleDescriptors.count
            }
        }
        if isCompactLayoutActive {
            guard let sec = CompactSettingsSection(rawValue: section) else { return 0 }
            switch sec {
            case .matchSettings:
                return 5
            case .gameRules:
                return RA2LobbyCatalog.allRuleDescriptors.count
            case .networkAndStatus:
                return (snapshot.isDirectBridgeMode || isHTPlatformRoom) ? 3 : 4
            }
        }
        guard let sec = RightSection(rawValue: section) else { return 0 }
        switch sec {
        case .matchSettings:
            return 5
        case .networkAndStatus:
            return (snapshot.isDirectBridgeMode || isHTPlatformRoom) ? 3 : 4
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if tableView === leftTableView {
            return configureLeftCell(at: indexPath)
        }
        return configureRightCell(at: indexPath)
    }

    private func configureLeftCell(at indexPath: IndexPath) -> UITableViewCell {
        guard let sec = LeftSection(rawValue: indexPath.section) else {
            return UITableViewCell()
        }

        switch sec {
        case .players:
            let cell = leftTableView.dequeueReusableCell(
                withIdentifier: Self.slotCellId,
                for: indexPath
            ) as! RA2PlayerSlotTableCell
            let slotIndex = indexPath.row
            let mapMaxPlayers = snapshot.selectedMapMaxPlayers
            let slotNumber = slotIndex + 1
            let slot = (slotIndex < snapshot.slots.count)
                ? snapshot.slots[slotIndex]
                : RA2RoomSlot.emptySlot(number: slotNumber)
            let isWithinMapCapacity = (slotNumber <= mapMaxPlayers)
            cell.configure(
                slot: slot,
                compactMetrics: isCompactLayoutActive,
                isWithinMapCapacity: isWithinMapCapacity,
                isHTPlatformRoom: isHTPlatformRoom,
                editableOccupant: canEditRoomSettings && isWithinMapCapacity,
                editableAttributes: canEditSlotAttributes(at: slotIndex),
                isDirectBridgeMode: snapshot.isDirectBridgeMode,
                onSelectOccupant: { [weak self] action in
                    self?.mutateSlotOccupant(at: slotIndex) { s in
                        switch action {
                        case .open:
                            s = RA2RoomSlot.emptySlot(number: slotNumber)
                        case .closed:
                            s = RA2RoomSlot.closedSlot(number: slotNumber)
                        case .ai(let diff):
                            let prevSide = s.side
                            let prevColor = s.color
                            let prevPos = s.pos
                            let prevTeam = s.team
                            s = RA2RoomSlot.aiSlot(
                                number: slotNumber,
                                difficulty: diff,
                                side: prevSide,
                                color: prevColor
                            )
                            s.pos = prevPos
                            s.team = prevTeam
                        }
                    }
                },
                onSelectSide: { [weak self] sideId in
                    self?.mutateSlotAttribute(at: slotIndex) { $0.side = sideId }
                },
                onSelectColor: { [weak self] colorId in
                    self?.mutateSlotAttribute(at: slotIndex) { $0.color = colorId }
                },
                onSelectPos: { [weak self] posRaw in
                    self?.mutateSlotAttribute(at: slotIndex) { $0.pos = posRaw }
                },
                onSelectTeam: { [weak self] teamId in
                    self?.mutateSlotAttribute(at: slotIndex) { $0.team = teamId }
                }
            )
            return cell

        case .gameRules:
            return configureGameRuleCell(in: leftTableView, at: indexPath)
        }
    }

    private func configureGameRuleCell(
        in tableView: UITableView,
        at indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: Self.ruleCellId, for: indexPath)
        let descriptor = RA2LobbyCatalog.allRuleDescriptors[indexPath.row]
        var content = UIListContentConfiguration.cell()
        content.text = descriptor.title
        content.textProperties.color = snapshot.isDirectBridgeMode ? .secondaryLabel : .label
        cell.contentConfiguration = content
        cell.selectionStyle = .none

        let toggle = UISwitch()
        toggle.tag = indexPath.row
        toggle.isOn = snapshot.settings.ruleValue(forKey: descriptor.key)
        toggle.isEnabled = canEditRoomSettings
        toggle.addTarget(self, action: #selector(ruleSwitchChanged(_:)), for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }

    private func configureRightCell(at indexPath: IndexPath) -> UITableViewCell {
        let effectiveRightSection: RightSection
        if isCompactLayoutActive {
            guard let compactSec = CompactSettingsSection(rawValue: indexPath.section) else {
                return UITableViewCell()
            }
            switch compactSec {
            case .matchSettings:
                effectiveRightSection = .matchSettings
            case .gameRules:
                return configureGameRuleCell(in: rightTableView, at: indexPath)
            case .networkAndStatus:
                effectiveRightSection = .networkAndStatus
            }
        } else {
            guard let sec = RightSection(rawValue: indexPath.section) else {
                return UITableViewCell()
            }
            effectiveRightSection = sec
        }

        switch effectiveRightSection {
        case .matchSettings:
            switch indexPath.row {
            case 0:
                let cell = rightTableView.dequeueReusableCell(
                    withIdentifier: Self.mapPreviewCellId,
                    for: indexPath
                ) as! RA2RoomMapPreviewTableCell
                let previewImage = RA2MapPreviewImageRenderer.renderRoomPreview(
                    forMapKey: loadedPreviewKey,
                    preview: loadedMapPreview,
                    slots: snapshot.slots,
                    isDirectBridgeMode: snapshot.isDirectBridgeMode,
                    isLoading: isLoadingMapPreview
                )
                cell.configure(
                    image: previewImage,
                    caption: currentMapPreviewCaption(),
                    tappable: canEditRoomSettings,
                    compactHeight: isCompactLayoutActive
                )
                return cell

            case 1:
                let cell = rightTableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                var content = UIListContentConfiguration.valueCell()
                content.text = "Map"
                content.secondaryText = snapshot.selectedMapDisplayTitle
                content.secondaryTextProperties.color = canEditRoomSettings ? .systemBlue : .secondaryLabel
                content.secondaryTextProperties.numberOfLines = 1
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = canEditRoomSettings ? .disclosureIndicator : .none
                cell.selectionStyle = canEditRoomSettings ? .default : .none
                return cell

            case 2:
                let valText = snapshot.isDirectBridgeMode ? "Remote" : "\(snapshot.settings.unitCount)"
                if canEditRoomSettings {
                    let cell = rightTableView.dequeueReusableCell(
                        withIdentifier: Self.settingMenuCellId,
                        for: indexPath
                    ) as! RA2RightMenuTableCell
                    cell.configure(title: "Starting Units", valueTitle: valText, menu: makeStartingUnitsMenu())
                    return cell
                }
                return makeReadOnlyRightValueCell(title: "Starting Units", value: valText, at: indexPath)

            case 3:
                let valText = snapshot.isDirectBridgeMode
                    ? "Remote"
                    : Self.formatCredits(snapshot.settings.credits)
                if canEditRoomSettings {
                    let cell = rightTableView.dequeueReusableCell(
                        withIdentifier: Self.settingMenuCellId,
                        for: indexPath
                    ) as! RA2RightMenuTableCell
                    cell.configure(title: "Starting Credits", valueTitle: valText, menu: makeStartingCreditsMenu())
                    return cell
                }
                return makeReadOnlyRightValueCell(title: "Starting Credits", value: valText, at: indexPath)

            default:
                let valText = snapshot.isDirectBridgeMode
                    ? "Remote"
                    : RA2LobbyCatalog.gameSpeedName(for: snapshot.settings.gameSpeed)
                if canEditRoomSettings {
                    let cell = rightTableView.dequeueReusableCell(
                        withIdentifier: Self.settingMenuCellId,
                        for: indexPath
                    ) as! RA2RightMenuTableCell
                    cell.configure(title: "Game Speed", valueTitle: valText, menu: makeGameSpeedMenu())
                    return cell
                }
                return makeReadOnlyRightValueCell(title: "Game Speed", value: valText, at: indexPath)
            }

        case .networkAndStatus:
            switch indexPath.row {
            case 0:
                if isHTPlatformRoom {
                    return makeReadOnlyRightValueCell(
                        title: "Connection Mode",
                        value: "HTPlatform UDP Relay",
                        at: indexPath
                    )
                }
                let modeText = snapshot.isDirectBridgeMode
                    ? "Remote Cloud Bridge"
                    : snapshot.networkMode.displayTitle
                if canEditRoomSettings {
                    let cell = rightTableView.dequeueReusableCell(
                        withIdentifier: Self.settingMenuCellId,
                        for: indexPath
                    ) as! RA2RightMenuTableCell
                    cell.configure(title: "Connection Mode", valueTitle: modeText, menu: makeConnectionModeMenu())
                    return cell
                }
                return makeReadOnlyRightValueCell(title: "Connection Mode", value: modeText, at: indexPath)

            case 1:
                if isHTPlatformRoom {
                    let roomVal = snapshot.requiresToken
                        ? "#\(snapshot.roomId) (Private)"
                        : "#\(snapshot.roomId)"
                    return makeReadOnlyRightValueCell(
                        title: "Room Number",
                        value: roomVal,
                        at: indexPath
                    )
                }
                let urlText = snapshot.joinURLString
                if canEditRoomSettings && snapshot.availableLanIPs.count > 1 {
                    let cell = rightTableView.dequeueReusableCell(
                        withIdentifier: Self.settingMenuCellId,
                        for: indexPath
                    ) as! RA2RightMenuTableCell
                    cell.configure(title: "Host Address", valueTitle: urlText, menu: makeHostInterfaceMenu())
                    return cell
                }
                return makeReadOnlyRightValueCell(title: "Host Address", value: urlText, at: indexPath)

            case 2:
                return makeReadOnlyRightValueCell(title: "Status", value: readinessStatusText(), at: indexPath)

            default:
                let cell = rightTableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                var content = UIListContentConfiguration.cell()
                content.text = "Copy Windows Join Command"
                content.textProperties.color = .systemBlue
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .none
                cell.selectionStyle = .default
                return cell
            }
        }
    }

    private func makeReadOnlyRightValueCell(
        title: String,
        value: String,
        at indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = rightTableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
        var content = UIListContentConfiguration.valueCell()
        content.text = title
        content.secondaryText = value
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 1
        cell.contentConfiguration = content
        cell.accessoryView = nil
        cell.accessoryType = .none
        cell.selectionStyle = .none
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard tableView === rightTableView else {
            return
        }
        let effectiveRightSection: RightSection
        if isCompactLayoutActive {
            guard let compactSec = CompactSettingsSection(rawValue: indexPath.section) else { return }
            switch compactSec {
            case .matchSettings:
                effectiveRightSection = .matchSettings
            case .gameRules:
                return
            case .networkAndStatus:
                effectiveRightSection = .networkAndStatus
            }
        } else {
            guard let sec = RightSection(rawValue: indexPath.section) else { return }
            effectiveRightSection = sec
        }

        switch effectiveRightSection {
        case .matchSettings:
            if (indexPath.row == 0 || indexPath.row == 1) && canEditRoomSettings {
                pushMapPicker()
            }
        case .networkAndStatus:
            if indexPath.row == 1 && isHTPlatformRoom {
                copyRoomNumberTapped()
                return
            }
            if indexPath.row == 3 && !snapshot.isDirectBridgeMode && !isHTPlatformRoom {
                let cmd = "powershell -ExecutionPolicy Bypass -File .\\ra2ol_win_client.ps1 -Server \"\(snapshot.joinURLString)\""
                UIPasteboard.general.string = cmd
                presentErrorAlert(
                    title: "Command Copied",
                    message: "Copied Windows PowerShell join command to the clipboard:\n\n\(cmd)",
                    replaceExistingAlert: true
                )
            }
        }
    }
}

// MARK: - Native Flat Grouped Cells for Room View

private final class RA2RoomMapPreviewTableCell: UITableViewCell {
    private let previewImageView = UIImageView()
    private let captionLabel = UILabel()
    private var imageHeightConstraint: NSLayoutConstraint?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        previewImageView.contentMode = .scaleAspectFit
        previewImageView.clipsToBounds = true

        captionLabel.translatesAutoresizingMaskIntoConstraints = false
        captionLabel.font = .systemFont(ofSize: 12, weight: .regular)
        captionLabel.textColor = .secondaryLabel
        captionLabel.textAlignment = .center
        captionLabel.numberOfLines = 1
        captionLabel.lineBreakMode = .byTruncatingMiddle

        contentView.addSubview(previewImageView)
        contentView.addSubview(captionLabel)

        let guide = contentView.layoutMarginsGuide
        let imageHeight = previewImageView.heightAnchor.constraint(equalToConstant: 146)
        imageHeight.priority = .defaultHigh
        imageHeightConstraint = imageHeight

        NSLayoutConstraint.activate([
            previewImageView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            previewImageView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            previewImageView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            imageHeight,

            captionLabel.topAnchor.constraint(equalTo: previewImageView.bottomAnchor, constant: 6),
            captionLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            captionLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            captionLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -9)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(
        image: UIImage,
        caption: String,
        tappable: Bool,
        compactHeight: Bool = false
    ) {
        imageHeightConstraint?.constant = compactHeight ? 104 : 146
        previewImageView.image = image
        captionLabel.text = caption
        selectionStyle = tappable ? .default : .none
    }
}

private final class RA2RightMenuTableCell: UITableViewCell {
    private let titleLabel = UILabel()
    private let menuButton = UIButton(type: .system)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 16, weight: .regular)
        titleLabel.textColor = .label
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        menuButton.translatesAutoresizingMaskIntoConstraints = false
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .regular)
        menuButton.titleLabel?.lineBreakMode = .byTruncatingMiddle
        menuButton.contentHorizontalAlignment = .trailing

        contentView.addSubview(titleLabel)
        contentView.addSubview(menuButton)

        let guide = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            titleLabel.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 11),
            titleLabel.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -11),

            menuButton.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 12),
            menuButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            menuButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(title: String, valueTitle: String, menu: UIMenu) {
        titleLabel.text = title
        menuButton.setTitle(valueTitle, for: .normal)
        menuButton.menu = menu
    }
}

private final class RA2PlayerSlotTableCell: UITableViewCell {
    enum OccupantSelection {
        case open
        case closed
        case ai(Int)
    }

    private static var cachedColorCircleImages: [UInt32: UIImage] = [:]

    private static func circleSwatchImage(rgbHex: UInt32) -> UIImage {
        if let existing = cachedColorCircleImages[rgbHex] {
            return existing
        }
        let r = CGFloat((rgbHex >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgbHex >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgbHex & 0xFF) / 255.0
        let color = UIColor(red: r, green: g, blue: b, alpha: 1.0)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10))
        let img = renderer.image { ctx in
            color.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 0.5, y: 0.5, width: 9.0, height: 9.0))
            UIColor.separator.setStroke()
            ctx.cgContext.setLineWidth(0.5)
            ctx.cgContext.strokeEllipse(in: CGRect(x: 0.5, y: 0.5, width: 9.0, height: 9.0))
        }.withRenderingMode(.alwaysOriginal)
        cachedColorCircleImages[rgbHex] = img
        return img
    }

    private let slotNumberLabel = UILabel()

    private let occupantButton = UIButton(type: .system)
    private let occupantReadOnlyLabel = UILabel()

    private let statusLabel = UILabel()

    private let countryButton = UIButton(type: .system)
    private let countryReadOnlyLabel = UILabel()

    private let colorButton = UIButton(type: .system)
    private let colorReadOnlyStack = UIStackView()
    private let colorReadOnlyDot = UIImageView()
    private let colorReadOnlyLabel = UILabel()

    private let posButton = UIButton(type: .system)
    private let posReadOnlyLabel = UILabel()

    private let teamButton = UIButton(type: .system)
    private let teamReadOnlyLabel = UILabel()

    private let rowStack = UIStackView()
    private var countryContainerView: UIView?
    private var colorContainerView: UIView?
    private var posContainerView: UIView?
    private var teamContainerView: UIView?
    private var slotNumberWidthConstraint: NSLayoutConstraint?
    private var statusWidthConstraint: NSLayoutConstraint?
    private var countryWidthConstraint: NSLayoutConstraint?
    private var colorWidthConstraint: NSLayoutConstraint?
    private var posWidthConstraint: NSLayoutConstraint?
    private var teamWidthConstraint: NSLayoutConstraint?
    private var rowTopConstraint: NSLayoutConstraint?
    private var rowBottomConstraint: NSLayoutConstraint?
    private var minHeightConstraint: NSLayoutConstraint?
    private var appliedCompactMetrics: Bool?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        slotNumberLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        slotNumberLabel.textColor = .secondaryLabel
        slotNumberLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let slotNumWidth = slotNumberLabel.widthAnchor.constraint(equalToConstant: 18)
        slotNumWidth.isActive = true
        slotNumberWidthConstraint = slotNumWidth

        Self.stylePullDownButton(occupantButton)
        Self.styleReadOnlyLabel(occupantReadOnlyLabel)

        let occupantContainer = Self.makeSwappableContainer(button: occupantButton, label: occupantReadOnlyLabel)
        occupantContainer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        occupantContainer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        statusLabel.font = .systemFont(ofSize: 13, weight: .regular)
        statusLabel.textColor = .secondaryLabel
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let statusWidth = statusLabel.widthAnchor.constraint(equalToConstant: 68)
        statusWidth.priority = UILayoutPriority(999)
        statusWidth.isActive = true
        statusWidthConstraint = statusWidth

        Self.stylePullDownButton(countryButton)
        Self.styleReadOnlyLabel(countryReadOnlyLabel)
        let countryContainer = Self.makeSwappableContainer(button: countryButton, label: countryReadOnlyLabel)
        countryContainer.setContentCompressionResistancePriority(.required, for: .horizontal)
        let countryWidth = countryContainer.widthAnchor.constraint(equalToConstant: 96)
        countryWidth.priority = UILayoutPriority(999)
        countryWidth.isActive = true
        countryWidthConstraint = countryWidth
        countryContainerView = countryContainer

        Self.stylePullDownButton(colorButton)
        colorButton.imageEdgeInsets = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 4)
        colorButton.titleEdgeInsets = UIEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)

        colorReadOnlyDot.contentMode = .scaleAspectFit
        colorReadOnlyDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            colorReadOnlyDot.widthAnchor.constraint(equalToConstant: 10),
            colorReadOnlyDot.heightAnchor.constraint(equalToConstant: 10)
        ])
        Self.styleReadOnlyLabel(colorReadOnlyLabel)
        colorReadOnlyStack.axis = .horizontal
        colorReadOnlyStack.spacing = 4
        colorReadOnlyStack.alignment = .center
        colorReadOnlyStack.addArrangedSubview(colorReadOnlyDot)
        colorReadOnlyStack.addArrangedSubview(colorReadOnlyLabel)

        let colorContainer = Self.makeSwappableContainer(button: colorButton, customReadOnly: colorReadOnlyStack)
        colorContainer.setContentCompressionResistancePriority(.required, for: .horizontal)
        let colorWidth = colorContainer.widthAnchor.constraint(equalToConstant: 86)
        colorWidth.priority = UILayoutPriority(999)
        colorWidth.isActive = true
        colorWidthConstraint = colorWidth
        colorContainerView = colorContainer

        Self.stylePullDownButton(posButton)
        Self.styleReadOnlyLabel(posReadOnlyLabel)
        let posContainer = Self.makeSwappableContainer(button: posButton, label: posReadOnlyLabel)
        posContainer.setContentCompressionResistancePriority(.required, for: .horizontal)
        let posWidth = posContainer.widthAnchor.constraint(equalToConstant: 56)
        posWidth.priority = UILayoutPriority(999)
        posWidth.isActive = true
        posWidthConstraint = posWidth
        posContainerView = posContainer

        Self.stylePullDownButton(teamButton)
        Self.styleReadOnlyLabel(teamReadOnlyLabel)
        let teamContainer = Self.makeSwappableContainer(button: teamButton, label: teamReadOnlyLabel)
        teamContainer.setContentCompressionResistancePriority(.required, for: .horizontal)
        let teamWidth = teamContainer.widthAnchor.constraint(equalToConstant: 48)
        teamWidth.priority = UILayoutPriority(999)
        teamWidth.isActive = true
        teamWidthConstraint = teamWidth
        teamContainerView = teamContainer

        for sub in [
            slotNumberLabel,
            occupantContainer,
            statusLabel,
            countryContainer,
            colorContainer,
            posContainer,
            teamContainer
        ] {
            rowStack.addArrangedSubview(sub)
        }
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        rowStack.axis = .horizontal
        rowStack.spacing = 8
        rowStack.alignment = .center

        contentView.addSubview(rowStack)
        let guide = contentView.layoutMarginsGuide
        let topCon = rowStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8)
        let bottomCon = rowStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8)
        let heightCon = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        rowTopConstraint = topCon
        rowBottomConstraint = bottomCon
        minHeightConstraint = heightCon

        NSLayoutConstraint.activate([
            rowStack.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            rowStack.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            topCon,
            bottomCon,
            heightCon
        ])
    }

    private func applyResponsiveMetrics(compact: Bool) {
        guard appliedCompactMetrics != compact else { return }
        appliedCompactMetrics = compact

        let fontSize: CGFloat = compact ? 12.5 : 13.0
        slotNumberLabel.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        statusLabel.font = .systemFont(ofSize: fontSize, weight: .regular)

        for btn in [occupantButton, countryButton, colorButton, posButton, teamButton] {
            btn.titleLabel?.font = .systemFont(ofSize: fontSize, weight: .regular)
        }
        for lbl in [countryReadOnlyLabel, colorReadOnlyLabel, posReadOnlyLabel, teamReadOnlyLabel] {
            lbl.font = .systemFont(ofSize: fontSize, weight: .regular)
        }

        slotNumberWidthConstraint?.constant = compact ? 16 : 18
        statusWidthConstraint?.constant = compact ? 62 : 68
        countryWidthConstraint?.constant = compact ? 86 : 96
        colorWidthConstraint?.constant = compact ? 78 : 86
        posWidthConstraint?.constant = compact ? 52 : 56
        teamWidthConstraint?.constant = 48
        rowStack.spacing = compact ? 6 : 8
        rowTopConstraint?.constant = compact ? 5 : 8
        rowBottomConstraint?.constant = compact ? -5 : -8
        minHeightConstraint?.constant = compact ? 38 : 44
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private static func stylePullDownButton(_ button: UIButton) {
        button.showsMenuAsPrimaryAction = true
        button.contentHorizontalAlignment = .leading
        button.titleLabel?.font = .systemFont(ofSize: 13, weight: .regular)
        button.titleLabel?.lineBreakMode = .byTruncatingTail
        button.setTitleColor(.systemBlue, for: .normal)
    }

    private static func styleReadOnlyLabel(_ label: UILabel) {
        label.font = .systemFont(ofSize: 13, weight: .regular)
        label.textColor = .label
        label.lineBreakMode = .byTruncatingTail
    }

    private static func makeSwappableContainer(button: UIButton, label: UILabel) -> UIView {
        makeSwappableContainer(button: button, customReadOnly: label)
    }

    private static func makeSwappableContainer(button: UIButton, customReadOnly: UIView) -> UIView {
        let box = UIView()
        box.translatesAutoresizingMaskIntoConstraints = false
        button.translatesAutoresizingMaskIntoConstraints = false
        customReadOnly.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(button)
        box.addSubview(customReadOnly)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),

            button.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            button.topAnchor.constraint(equalTo: box.topAnchor),
            button.bottomAnchor.constraint(equalTo: box.bottomAnchor),

            customReadOnly.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            customReadOnly.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            customReadOnly.topAnchor.constraint(equalTo: box.topAnchor),
            customReadOnly.bottomAnchor.constraint(equalTo: box.bottomAnchor)
        ])
        return box
    }

    private func setAttributeColumnsHidden(_ hidden: Bool) {
        countryContainerView?.isHidden = hidden
        colorContainerView?.isHidden = hidden
        posContainerView?.isHidden = hidden
        teamContainerView?.isHidden = hidden
    }

    func configure(
        slot: RA2RoomSlot,
        compactMetrics: Bool = false,
        isWithinMapCapacity: Bool = true,
        isHTPlatformRoom: Bool = false,
        editableOccupant: Bool,
        editableAttributes: Bool,
        isDirectBridgeMode: Bool,
        onSelectOccupant: @escaping (OccupantSelection) -> Void,
        onSelectSide: @escaping (Int) -> Void,
        onSelectColor: @escaping (Int) -> Void,
        onSelectPos: @escaping (String) -> Void,
        onSelectTeam: @escaping (Int) -> Void
    ) {
        applyResponsiveMetrics(compact: compactMetrics)
        let fontSize: CGFloat = compactMetrics ? 12.5 : 13.0
        slotNumberLabel.text = "\(slot.slot)"

        let effectiveKind: RA2RoomSlot.Kind
        if !isWithinMapCapacity && (slot.kind == .closed || slot.kind == .empty) {
            effectiveKind = .closed
        } else {
            effectiveKind = slot.kind
        }

        // 1. Occupant (Player / AI / Open / Closed)
        let occupantTitle: String
        switch effectiveKind {
        case .empty:
            occupantTitle = "Open"
        case .closed:
            occupantTitle = "Closed"
        case .ai:
            occupantTitle = RA2LobbyCatalog.aiDifficultyName(for: slot.difficulty ?? 2)
        case .human:
            let base = slot.name ?? slot.playerId ?? "Player \(slot.slot)"
            let badge = slot.platformBadgeText
            occupantTitle = badge.isEmpty ? base : "\(base) \(badge)"
        }

        let canChangeOccupant = editableOccupant
            && isWithinMapCapacity
            && !(effectiveKind == .human && slot.isHost)
        if canChangeOccupant {
            occupantButton.isHidden = false
            occupantReadOnlyLabel.isHidden = true
            occupantButton.setTitle(occupantTitle, for: .normal)
            occupantButton.setTitleColor(
                (effectiveKind == .closed) ? .secondaryLabel : .systemBlue,
                for: .normal
            )

            var actions: [UIAction] = []
            if effectiveKind == .human {
                actions.append(UIAction(
                    title: "Remove Player (Set Open)",
                    attributes: .destructive
                ) { _ in
                    onSelectOccupant(.open)
                })
                actions.append(UIAction(
                    title: "Remove Player & Close Slot",
                    attributes: .destructive
                ) { _ in
                    onSelectOccupant(.closed)
                })
            } else {
                actions.append(UIAction(
                    title: "Open",
                    state: (effectiveKind == .empty) ? .on : .off
                ) { _ in
                    onSelectOccupant(.open)
                })
                actions.append(UIAction(
                    title: "Closed",
                    state: (effectiveKind == .closed) ? .on : .off
                ) { _ in
                    onSelectOccupant(.closed)
                })
                for ai in RA2LobbyCatalog.aiDifficulties {
                    let isSelected = (effectiveKind == .ai) && ((slot.difficulty ?? 2) == ai.id)
                    actions.append(UIAction(
                        title: ai.name,
                        state: isSelected ? .on : .off
                    ) { _ in
                        onSelectOccupant(.ai(ai.id))
                    })
                }
            }
            occupantButton.menu = UIMenu(title: "Slot \(slot.slot)", children: actions)
        } else {
            occupantButton.isHidden = true
            occupantReadOnlyLabel.isHidden = false
            occupantReadOnlyLabel.text = occupantTitle
            occupantReadOnlyLabel.font = .systemFont(
                ofSize: fontSize,
                weight: (effectiveKind == .human && slot.isHost) ? .semibold : .regular
            )
            switch effectiveKind {
            case .closed:
                occupantReadOnlyLabel.textColor = .secondaryLabel
            case .empty:
                occupantReadOnlyLabel.textColor = .tertiaryLabel
            case .ai, .human:
                occupantReadOnlyLabel.textColor = .label
            }
        }

        // Closed slots render gray "Closed" and hide Country / Color / Position / Team columns completely.
        if effectiveKind == .closed {
            statusLabel.isHidden = true
            statusLabel.text = ""
            setAttributeColumnsHidden(true)
            return
        }

        statusLabel.isHidden = false
        setAttributeColumnsHidden(false)

        // 2. Status (plain text: Host / Ready / Not Ready / AI / -)
        statusLabel.text = slot.statusDisplayText
        switch effectiveKind {
        case .empty, .closed:
            statusLabel.textColor = .tertiaryLabel
        case .ai:
            statusLabel.textColor = .secondaryLabel
        case .human:
            if slot.isHost {
                statusLabel.textColor = .secondaryLabel
            } else {
                statusLabel.textColor = slot.ready ? .systemGreen : .systemOrange
            }
        }

        // Empty slots or Direct Bridge slots show dashes for Country / Color / Pos / Team
        let showAttributes = (effectiveKind == .human || effectiveKind == .ai) && !isDirectBridgeMode
        guard showAttributes else {
            countryButton.isHidden = true
            countryReadOnlyLabel.isHidden = false
            countryReadOnlyLabel.text = "-"
            countryReadOnlyLabel.textColor = .tertiaryLabel

            colorButton.isHidden = true
            colorReadOnlyStack.isHidden = false
            colorReadOnlyDot.isHidden = true
            colorReadOnlyLabel.text = "-"
            colorReadOnlyLabel.textColor = .tertiaryLabel

            posButton.isHidden = true
            posReadOnlyLabel.isHidden = false
            posReadOnlyLabel.text = "-"
            posReadOnlyLabel.textColor = .tertiaryLabel

            teamButton.isHidden = true
            teamReadOnlyLabel.isHidden = false
            teamReadOnlyLabel.text = "-"
            teamReadOnlyLabel.textColor = .tertiaryLabel
            return
        }

        let sideText = RA2LobbyCatalog.countryName(for: slot.side)
        let colorItem = RA2LobbyCatalog.colorItem(for: slot.color)
        let colorCircle = Self.circleSwatchImage(rgbHex: colorItem.rgbHex)
        let posLabel = RA2LobbyCatalog.positionLabel(for: slot.pos)
        let posDisplay = (posLabel == "Random") ? "Random" : "Pos \(posLabel)"
        let teamShort = RA2LobbyCatalog.teamShortName(for: slot.team)
        let teamDisplay = (teamShort == "None") ? "None" : "Team \(teamShort)"

        if editableAttributes {
            let countryChoices = isHTPlatformRoom
                ? RA2LobbyCatalog.htPlatformCountries
                : RA2LobbyCatalog.countries
            countryButton.isHidden = false
            countryReadOnlyLabel.isHidden = true
            countryButton.setTitle(sideText, for: .normal)
            countryButton.menu = UIMenu(
                title: "Country",
                children: countryChoices.map { item in
                    let isSelected = (item.id == 0 && RA2LobbyCatalog.isRandomSide(slot.side))
                        || (item.id == slot.side)
                    return UIAction(
                        title: item.name,
                        state: isSelected ? .on : .off
                    ) { _ in
                        onSelectSide(item.id)
                    }
                }
            )

            let colorChoices = RA2LobbyCatalog.colorMenuOptions(includeRandom: isHTPlatformRoom)
            colorButton.isHidden = false
            colorReadOnlyStack.isHidden = true
            colorButton.setImage(colorCircle, for: .normal)
            colorButton.setTitle(colorItem.name, for: .normal)
            colorButton.menu = UIMenu(
                title: "Color",
                children: colorChoices.map { item in
                    let isSelected = (RA2LobbyCatalog.isRandomColor(item.id) && RA2LobbyCatalog.isRandomColor(slot.color))
                        || (item.id == slot.color)
                    return UIAction(
                        title: item.name,
                        image: Self.circleSwatchImage(rgbHex: item.rgbHex),
                        state: isSelected ? .on : .off
                    ) { _ in
                        onSelectColor(item.id)
                    }
                }
            )

            posButton.isHidden = false
            posReadOnlyLabel.isHidden = true
            posButton.setTitle(posDisplay, for: .normal)
            var posActions: [UIAction] = [
                UIAction(
                    title: "Random",
                    state: (posLabel == "Random") ? .on : .off
                ) { _ in
                    onSelectPos("")
                }
            ]
            for idx in 0...7 {
                let rawVal = String(idx)
                posActions.append(UIAction(
                    title: "Position \(idx + 1)",
                    state: (slot.pos == rawVal) ? .on : .off
                ) { _ in
                    onSelectPos(rawVal)
                })
            }
            posButton.menu = UIMenu(title: "Starting Position", children: posActions)

            teamButton.isHidden = false
            teamReadOnlyLabel.isHidden = true
            teamButton.setTitle(teamDisplay, for: .normal)
            teamButton.menu = UIMenu(
                title: "Team",
                children: RA2LobbyCatalog.teams.map { item in
                    UIAction(
                        title: item.name,
                        state: (item.id == slot.team) ? .on : .off
                    ) { _ in
                        onSelectTeam(item.id)
                    }
                }
            )
        } else {
            countryButton.isHidden = true
            countryReadOnlyLabel.isHidden = false
            countryReadOnlyLabel.text = sideText
            countryReadOnlyLabel.textColor = .label

            colorButton.isHidden = true
            colorReadOnlyStack.isHidden = false
            colorReadOnlyDot.isHidden = false
            colorReadOnlyDot.image = colorCircle
            colorReadOnlyLabel.text = colorItem.name
            colorReadOnlyLabel.textColor = .label

            posButton.isHidden = true
            posReadOnlyLabel.isHidden = false
            posReadOnlyLabel.text = posDisplay
            posReadOnlyLabel.textColor = .label

            teamButton.isHidden = true
            teamReadOnlyLabel.isHidden = false
            teamReadOnlyLabel.text = teamDisplay
            teamReadOnlyLabel.textColor = .label
        }
    }
}

#if targetEnvironment(simulator)
extension RA2RoomViewController {
    func e2eStateSnapshot() -> [String: Any] {
        if isViewLoaded {
            leftTableView.layoutIfNeeded()
            rightTableView.layoutIfNeeded()
        }
        return [
            "adapter_id": adapter.descriptor.id,
            "is_htplatform": isHTPlatformRoom,
            "is_host": isHost,
            "compact_layout": isCompactLayoutActive,
            "active_compact_tab": compactTabControl.selectedSegmentIndex,
            "can_edit": canEditRoomSettings,
            "submitting_primary": isSubmittingPrimaryAction,
            "guest_ready": currentGuestReadyState,
            "readiness_text": readinessStatusText(),
            "selected_map_id": snapshot.settings.mapName,
            "selected_map_title": snapshot.selectedMapDisplayTitle,
            "map_preview_loaded": loadedMapPreview != nil,
            "map_preview_loading": isLoadingMapPreview,
            "map_preview_width": loadedMapPreview?.width ?? 0,
            "map_preview_height": loadedMapPreview?.height ?? 0,
            "map_preview_spawns": loadedMapPreview?.spawnPoints.count ?? 0,
            "map_preview_caption": currentMapPreviewCaption(),
            "room": snapshot.toJSON()
        ]
    }

    func e2eOpenMapPickerViaUI() -> Bool {
        guard canEditRoomSettings else { return false }
        if isCompactLayoutActive && compactTabControl.selectedSegmentIndex != 1 {
            compactTabControl.selectedSegmentIndex = 1
            updateCompactTabVisibility()
            rightTableView.reloadData()
        }
        let indexPath = IndexPath(row: 1, section: RightSection.matchSettings.rawValue)
        rightTableView.scrollToRow(at: indexPath, at: .middle, animated: false)
        rightTableView.layoutIfNeeded()
        rightTableView.selectRow(at: indexPath, animated: false, scrollPosition: .none)
        self.tableView(self.rightTableView, didSelectRowAt: indexPath)
        return true
    }

    func e2eTapPrimaryActionViaUI() -> Bool {
        guard let item = navigationItem.rightBarButtonItems?.first,
              item.isEnabled,
              let action = item.action
        else {
            return false
        }
        return UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
    }

    func e2eOpenInRoomInviteFriendsViaUI() -> Bool {
        guard isHTPlatformRoom else { return false }
        inviteHTFriendsTapped()
        return true
    }

    func e2eConfigureSlotViaUI(
        slotNumber: Int,
        setOpen: Bool,
        aiDifficulty: Int?,
        side: Int?,
        color: Int?,
        pos: String?,
        team: Int?,
        setClosed: Bool = false
    ) -> Bool {
        let idx = slotNumber - 1
        guard idx >= 0, idx < snapshot.slots.count else { return false }
        let withinMapCap = (slotNumber <= snapshot.selectedMapMaxPlayers)
        var slotsCopy = snapshot.slots
        if setClosed {
            guard canEditRoomSettings && withinMapCap else { return false }
            slotsCopy[idx] = RA2RoomSlot.closedSlot(number: slotNumber)
        } else if setOpen {
            guard canEditRoomSettings && withinMapCap else { return false }
            slotsCopy[idx] = RA2RoomSlot.emptySlot(number: slotNumber)
        } else if let diff = aiDifficulty {
            guard canEditRoomSettings && withinMapCap else { return false }
            let prevSide = side ?? slotsCopy[idx].side
            let prevColor = color ?? slotsCopy[idx].color
            let prevPos = pos ?? slotsCopy[idx].pos
            let prevTeam = team ?? slotsCopy[idx].team
            var ai = RA2RoomSlot.aiSlot(
                number: slotNumber,
                difficulty: diff,
                side: prevSide,
                color: prevColor
            )
            ai.pos = prevPos
            ai.team = prevTeam
            slotsCopy[idx] = ai
        } else {
            guard canEditSlotAttributes(at: idx) else { return false }
            if let side = side { slotsCopy[idx].side = side }
            if let color = color { slotsCopy[idx].color = color }
            if let pos = pos { slotsCopy[idx].pos = pos }
            if let team = team { slotsCopy[idx].team = team }
        }
        sendRoomMutation(RA2LobbyRoomUpdateMutation(slots: slotsCopy))
        return true
    }

    func e2eLeaveOrCloseRoomViaUI() -> Bool {
        leaveTapped()
        return true
    }
}
#endif
