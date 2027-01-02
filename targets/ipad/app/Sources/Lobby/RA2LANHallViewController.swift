import UIKit

/// Level 1 of the unified iPadOS multiplayer interface: pure native Light Grouped Table Hall.
/// Supports the two active protocols in `RA2LobbyAdapterRegistry`:
///   1. `RA2Cloud Bridge` (`id: "bridge"`) — Bonjour + UDP LAN discovery, embedded host relay, and HTTP/HTTPS Cloud Bridges.
///   2. `HTPlatform` (`id: "htplatform"`) — Account login/nickname/logout, multi-gateway RTT switching,
///      high-frequency massive room browser with freeze-on-scroll anti-jitter & direct room-number join,
///      and friends / 1-on-1 private chat / room invitations.
final class RA2LANHallViewController: UITableViewController, UITextFieldDelegate, UISearchResultsUpdating, UISearchBarDelegate {
    typealias AssetCheckCompletion = ([String]) -> Void

    private enum BridgeSection: Int, CaseIterable {
        case playerAndNetwork = 0
        case localRooms = 1
    }

    private enum HTSection {
        case platformAndAccount
        case pendingInvites([RA2HTRoomInvite])
        case roomFilters
        case onlineRooms
    }

    private static let basicCellId = "RA2HallBasicCell"
    private static let playerNameCellId = "RA2HallPlayerNameCell"
    private static let protocolCellId = "RA2HallProtocolCell"
    private static let roomCellId = "RA2HallDiscoveredRoomCell"
    private static let htRoomCellId = "RA2HallHTRoomCell"
    private static let htSegmentCellId = "RA2HallHTSegmentCell"
    private static let htSwitchCellId = "RA2HallHTSwitchCell"

    private let registry: RA2LobbyAdapterRegistry
    private let htEventHub = RA2HTPlatformEventHub()
    private var htListenerToken: UUID?
    private var htScrollFreeze: RA2HTPlatformScrollFreezeController?
    private var htSections: [HTSection] = []
    private var lastKnownHTPartitions: [Int32] = []
    private var didAutoPromptNicknameForUid: Int32?

    private var discoveredRooms: [RA2DiscoveredRoom] = []
    private var localIPSummary: String = ""
    private var isSubmittingRoomAction = false
    private weak var activeNicknameField: UITextField?
    private let hallTitleStack = UIStackView()
    private let hallTitlePrimaryLabel = UILabel()
    private let hallTitleVersionLabel = UILabel()
    private let hallVersionFooterLabel = UILabel()
    private var keyboardInsetObserver: RA2KeyboardTableInsetObserver?
    private var lastAppliedCompactPhoneChrome: Bool?
    private var lastAppliedCompactVerticalBar: Bool?

    private lazy var htSearchController: UISearchController = {
        let sc = UISearchController(searchResultsController: nil)
        sc.searchResultsUpdater = self
        sc.obscuresBackgroundDuringPresentation = false
        sc.searchBar.placeholder = "Search room #, room name, or map"
        sc.searchBar.delegate = self
        sc.searchBar.autocapitalizationType = .none
        sc.searchBar.autocorrectionType = .no
        return sc
    }()

    var assetProblemsProvider: (() -> [String])?
    var onRequestAssetCheck: ((AssetCheckCompletion?) -> Void)?

    init(registry: RA2LobbyAdapterRegistry) {
        self.registry = registry
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        htEventHub.removeListener(htListenerToken)
    }

    private var activeHTService: RA2HTPlatformLobbyService? {
        guard registry.activeAdapterId == "htplatform" else { return nil }
        return registry.activeHTPlatformService
    }

    private var isHTPlatformMode: Bool {
        activeHTService != nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        view.backgroundColor = .systemGroupedBackground
        definesPresentationContext = true

        let savedAdapterId = RA2LobbyPreferences.selectedAdapterId
        if savedAdapterId != registry.activeAdapterId {
            if case .failure = registry.selectAdapter(id: savedAdapterId) {
                RA2LobbyPreferences.selectedAdapterId = registry.activeAdapterId
            }
        }

        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.basicCellId)
        tableView.register(RA2PlayerNameTableCell.self, forCellReuseIdentifier: Self.playerNameCellId)
        tableView.register(RA2AccessoryControlTableCell.self, forCellReuseIdentifier: Self.protocolCellId)
        tableView.register(RA2DiscoveredRoomTableCell.self, forCellReuseIdentifier: Self.roomCellId)
        tableView.register(RA2HTRoomTableCell.self, forCellReuseIdentifier: Self.htRoomCellId)
        tableView.register(RA2HTSegmentedFilterTableCell.self, forCellReuseIdentifier: Self.htSegmentCellId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.htSwitchCellId)
        tableView.keyboardDismissMode = .onDrag
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 54
        keyboardInsetObserver = RA2KeyboardTableInsetObserver(tableView: tableView)

        let rc = UIRefreshControl()
        rc.addTarget(self, action: #selector(pullToRefreshTriggered), for: .valueChanged)
        refreshControl = rc

        configureNativeVersionChrome()
        refreshLocalIPSummary()
        applyModeChromeAndBindings()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let footer = tableView.tableFooterView {
            let targetWidth = tableView.bounds.width
            if abs(footer.frame.width - targetWidth) > 0.5 {
                var f = footer.frame
                f.size.width = targetWidth
                footer.frame = f
                tableView.tableFooterView = footer
            }
        }
        syncResponsiveHallChromeIfNeeded()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        syncResponsiveHallChromeIfNeeded()
    }

    private func syncResponsiveHallChromeIfNeeded() {
        let compactPhone = RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self)
        let compactBar = RA2LobbyResponsiveLayout.usesCompactVerticalBar(for: self)
        let phoneChanged = (lastAppliedCompactPhoneChrome != compactPhone)
        let barChanged = (lastAppliedCompactVerticalBar != compactBar)
        guard phoneChanged || barChanged else { return }

        lastAppliedCompactPhoneChrome = compactPhone
        lastAppliedCompactVerticalBar = compactBar
        updateTitleStackStyle(compactVerticalBar: compactBar)
        if navigationItem.searchController != nil {
            navigationItem.hidesSearchBarWhenScrolling = compactPhone
        }
        configureNavigationItems()
    }

    private func updateTitleStackStyle(compactVerticalBar: Bool) {
        if compactVerticalBar {
            hallTitleStack.axis = .horizontal
            hallTitleStack.alignment = .firstBaseline
            hallTitleStack.spacing = 6
            hallTitlePrimaryLabel.font = .systemFont(ofSize: 15, weight: .semibold)
            hallTitlePrimaryLabel.adjustsFontSizeToFitWidth = true
            hallTitlePrimaryLabel.minimumScaleFactor = 0.82
            hallTitleVersionLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        } else {
            hallTitleStack.axis = .vertical
            hallTitleStack.alignment = .center
            hallTitleStack.spacing = 1
            hallTitlePrimaryLabel.font = .preferredFont(forTextStyle: .headline)
            hallTitlePrimaryLabel.adjustsFontSizeToFitWidth = false
            hallTitlePrimaryLabel.minimumScaleFactor = 1.0
            hallTitleVersionLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        }
        hallTitlePrimaryLabel.invalidateIntrinsicContentSize()
        hallTitleVersionLabel.invalidateIntrinsicContentSize()
        hallTitleStack.invalidateIntrinsicContentSize()
        hallTitleStack.sizeToFit()
    }

    private func configureNativeVersionChrome() {
        let versionBadge = RA2AppVersionInfo.formattedDisplayVersion()

        hallTitlePrimaryLabel.textColor = .label
        hallTitlePrimaryLabel.textAlignment = .center
        hallTitlePrimaryLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        hallTitleVersionLabel.textColor = .secondaryLabel
        hallTitleVersionLabel.textAlignment = .center
        hallTitleVersionLabel.text = versionBadge
        hallTitleVersionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        hallTitleStack.addArrangedSubview(hallTitlePrimaryLabel)
        hallTitleStack.addArrangedSubview(hallTitleVersionLabel)
        let compactBar = RA2LobbyResponsiveLayout.usesCompactVerticalBar(for: self)
        lastAppliedCompactVerticalBar = compactBar
        updateTitleStackStyle(compactVerticalBar: compactBar)
        navigationItem.titleView = hallTitleStack

        let footerContainer = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 34))
        footerContainer.backgroundColor = .clear
        hallVersionFooterLabel.translatesAutoresizingMaskIntoConstraints = false
        hallVersionFooterLabel.font = .preferredFont(forTextStyle: .footnote)
        hallVersionFooterLabel.textColor = .secondaryLabel
        hallVersionFooterLabel.textAlignment = .center
        hallVersionFooterLabel.text = RA2AppVersionInfo.formattedTableFooterText()
        footerContainer.addSubview(hallVersionFooterLabel)
        NSLayoutConstraint.activate([
            hallVersionFooterLabel.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 16),
            hallVersionFooterLabel.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -16),
            hallVersionFooterLabel.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor)
        ])
        tableView.tableFooterView = footerContainer
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshLocalIPSummary()
        applyModeChromeAndBindings()
        registry.activeAdapter.startDiscovery()
        tableView.reloadData()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        commitNicknameIfEditing()
        if let service = activeHTService {
            htScrollFreeze?.forceUnfreezeForExplicitRefresh(service: service)
        }
    }

    func notifyAssetsUpdated() {
        guard isViewLoaded else { return }
        configureNavigationItems()
        tableView.reloadData()
    }

    // MARK: - Mode Switching, Navigation Bar & Adapter Bindings

    private func applyModeChromeAndBindings() {
        let compactPhone = RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self)
        lastAppliedCompactPhoneChrome = compactPhone
        if let service = activeHTService {
            title = "HTPlatform Lobby"
            if navigationItem.searchController !== htSearchController {
                navigationItem.searchController = htSearchController
            }
            navigationItem.hidesSearchBarWhenScrolling = compactPhone
            if htScrollFreeze == nil {
                htScrollFreeze = RA2HTPlatformScrollFreezeController(
                    initialSnapshot: service.roomDirectorySnapshot
                )
            } else {
                htScrollFreeze?.reset(with: service.roomDirectorySnapshot)
            }
            lastKnownHTPartitions = service.roomDirectorySnapshot.availablePartitions
            rebuildHTSections()
            bindHTServiceCallbacks(service)
        } else {
            title = "LAN Lobby"
            if htSearchController.isActive {
                htSearchController.isActive = false
            }
            if navigationItem.searchController != nil {
                navigationItem.searchController = nil
            }
            htEventHub.removeListener(htListenerToken)
            htListenerToken = nil
            htScrollFreeze = nil
            bindBridgeAdapterCallbacks()
        }
        hallTitlePrimaryLabel.text = title
        hallTitleVersionLabel.text = RA2AppVersionInfo.formattedDisplayVersion()
        hallVersionFooterLabel.text = RA2AppVersionInfo.formattedTableFooterText()
        let compactBar = RA2LobbyResponsiveLayout.usesCompactVerticalBar(for: self)
        lastAppliedCompactVerticalBar = compactBar
        updateTitleStackStyle(compactVerticalBar: compactBar)
        configureNavigationItems()
    }

    private func rebuildHTSections() {
        guard let service = activeHTService else {
            htSections = []
            return
        }
        var built: [HTSection] = [.platformAndAccount]
        if !service.pendingInvites.isEmpty {
            built.append(.pendingInvites(service.pendingInvites))
        }
        built.append(.roomFilters)
        built.append(.onlineRooms)
        htSections = built
    }

    private func htSectionIndex(matching predicate: (HTSection) -> Bool) -> Int? {
        htSections.firstIndex(where: predicate)
    }

    private func configureNavigationItems() {
        let compactPhone = RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self)
        let problems = assetProblemsProvider?() ?? []

        let refreshItem: UIBarButtonItem
        if compactPhone && isHTPlatformMode && !problems.isEmpty,
           let refreshImage = UIImage(systemName: "arrow.clockwise")
        {
            refreshItem = UIBarButtonItem(
                image: refreshImage,
                style: .plain,
                target: self,
                action: #selector(refreshTapped)
            )
            refreshItem.accessibilityLabel = "Refresh"
        } else {
            refreshItem = UIBarButtonItem(
                title: "Refresh",
                style: .plain,
                target: self,
                action: #selector(refreshTapped)
            )
        }
        refreshItem.isEnabled = !isSubmittingRoomAction

        var leftItems: [UIBarButtonItem] = [refreshItem]
        if let service = activeHTService {
            let friendsTitle = RA2HTPlatformPresentation.socialBarButtonTitle(
                baseTitle: "Friends",
                friends: service.friends,
                pendingInvites: service.pendingInvites
            )
            let friendsItem = UIBarButtonItem(
                title: friendsTitle,
                style: .plain,
                target: self,
                action: #selector(openHTFriendsTapped)
            )
            friendsItem.isEnabled = !isSubmittingRoomAction
            leftItems.append(friendsItem)
        }

        if !problems.isEmpty {
            let missingItem = UIBarButtonItem(
                title: "Missing Assets",
                style: .plain,
                target: self,
                action: #selector(missingAssetsTapped)
            )
            missingItem.tintColor = .systemRed
            leftItems.append(missingItem)
        }
        navigationItem.leftBarButtonItems = leftItems

        let createBaseTitle = compactPhone ? "Create" : "Create Room"
        if isHTPlatformMode {
            let createItem = UIBarButtonItem(
                title: isSubmittingRoomAction ? "Working..." : createBaseTitle,
                style: .done,
                target: self,
                action: #selector(createHTRoomTapped)
            )
            createItem.isEnabled = !isSubmittingRoomAction

            let joinNumberItem = UIBarButtonItem(
                title: compactPhone ? "Join #..." : "Join Room #...",
                style: .plain,
                target: self,
                action: #selector(joinHTRoomNumberTapped)
            )
            joinNumberItem.isEnabled = !isSubmittingRoomAction

            navigationItem.rightBarButtonItems = [createItem, joinNumberItem]
        } else {
            let createItem = UIBarButtonItem(
                title: isSubmittingRoomAction ? "Working..." : createBaseTitle,
                style: .done,
                target: self,
                action: #selector(createRoomTapped)
            )
            createItem.isEnabled = !isSubmittingRoomAction

            let joinItem = UIBarButtonItem(
                title: compactPhone ? "Join IP..." : "Join Address...",
                style: .plain,
                target: self,
                action: #selector(joinAddressTapped)
            )
            joinItem.isEnabled = !isSubmittingRoomAction

            navigationItem.rightBarButtonItems = [createItem, joinItem]
        }
    }

    private func bindBridgeAdapterCallbacks() {
        registry.activeAdapter.onDiscoveredRoomsChanged = { [weak self] rooms in
            guard let self = self, !self.isHTPlatformMode else { return }
            self.discoveredRooms = rooms
            if self.isViewLoaded {
                self.tableView.reloadSections(IndexSet(integer: BridgeSection.localRooms.rawValue), with: .none)
            }
        }
    }

    private func bindHTServiceCallbacks(_ service: RA2HTPlatformLobbyService) {
        htEventHub.removeListener(htListenerToken)
        htEventHub.attach(to: service)

        htListenerToken = htEventHub.addListener(.init(
            onConnectionPhaseChanged: { [weak self] phase in
                guard let self = self, self.isHTPlatformMode else { return }
                self.configureNavigationItems()
                if self.isViewLoaded, !self.isTableActivelyScrolling {
                    self.rebuildHTSections()
                    self.tableView.reloadData()
                }
                if case .nicknameSetupRequired(let uid) = phase,
                   self.didAutoPromptNicknameForUid != uid,
                   self.presentedViewController == nil
                {
                    self.didAutoPromptNicknameForUid = uid
                    self.presentHTAccountSheet()
                } else if case .authenticated = phase {
                    self.didAutoPromptNicknameForUid = nil
                }
            },
            onServerNodesChanged: { [weak self] _, _ in
                guard let self = self, self.isHTPlatformMode, self.isViewLoaded, !self.isTableActivelyScrolling else {
                    return
                }
                if let sec = self.htSectionIndex(matching: {
                    if case .platformAndAccount = $0 { return true }
                    return false
                }), self.tableView.numberOfSections > sec {
                    self.tableView.reloadSections(IndexSet(integer: sec), with: .none)
                }
            },
            onRoomDirectoryChanged: { [weak self] snapshot in
                guard let self = self, self.isHTPlatformMode, let freeze = self.htScrollFreeze else {
                    return
                }
                let strategy = freeze.receiveSnapshot(snapshot)
                self.applyHTSnapshotStrategy(strategy)
            },
            onFriendsChanged: { [weak self] _ in
                guard let self = self, self.isHTPlatformMode else { return }
                self.configureNavigationItems()
                guard self.isViewLoaded, !self.isTableActivelyScrolling else { return }
                if let sec = self.htSectionIndex(matching: {
                    if case .platformAndAccount = $0 { return true }
                    return false
                }), self.tableView.numberOfSections > sec {
                    self.tableView.reloadSections(IndexSet(integer: sec), with: .none)
                }
            },
            onChatThreadUpdated: { [weak self] _, _ in
                guard let self = self, self.isHTPlatformMode else { return }
                self.configureNavigationItems()
                guard self.isViewLoaded, !self.isTableActivelyScrolling else { return }
                if let sec = self.htSectionIndex(matching: {
                    if case .platformAndAccount = $0 { return true }
                    return false
                }), self.tableView.numberOfSections > sec {
                    self.tableView.reloadSections(IndexSet(integer: sec), with: .none)
                }
            },
            onRoomInviteReceived: { [weak self] _ in
                guard let self = self, self.isHTPlatformMode else { return }
                self.configureNavigationItems()
                guard self.isViewLoaded, !self.isTableActivelyScrolling else { return }
                self.rebuildHTSections()
                self.tableView.reloadData()
            }
        ))
    }

    private var isTableActivelyScrolling: Bool {
        guard isViewLoaded else { return false }
        return tableView.isDragging || tableView.isDecelerating || (htScrollFreeze?.isScrolling ?? false)
    }

    private func applyHTSnapshotStrategy(_ strategy: RA2HTPlatformScrollFreezeController.SnapshotUpdateStrategy) {
        guard isViewLoaded, isHTPlatformMode else { return }
        switch strategy {
        case .deferWhileScrolling:
            return

        case .updateVisibleCellsInPlace(let snapshot):
            guard let roomsSec = htSectionIndex(matching: {
                if case .onlineRooms = $0 { return true }
                return false
            }), tableView.numberOfSections > roomsSec else {
                return
            }
            if let header = tableView.headerView(forSection: roomsSec) {
                header.textLabel?.text = RA2HTPlatformPresentation.roomsSectionHeader(for: snapshot)
                header.setNeedsLayout()
            }
            for indexPath in (tableView.indexPathsForVisibleRows ?? []) where indexPath.section == roomsSec {
                let roomIdx = indexPath.row - 1
                if roomIdx >= 0, roomIdx < snapshot.rooms.count,
                   let cell = tableView.cellForRow(at: indexPath) as? RA2HTRoomTableCell
                {
                    cell.configure(with: snapshot.rooms[roomIdx], enabled: !isSubmittingRoomAction)
                }
            }
            updatePartitionsMenuIfChanged(snapshot.availablePartitions)

        case .reloadSection(let snapshot):
            rebuildHTSections()
            let partitionsChanged = (snapshot.availablePartitions != lastKnownHTPartitions)
            lastKnownHTPartitions = snapshot.availablePartitions

            if tableView.numberOfSections != htSections.count {
                tableView.reloadData()
                return
            }
            var toReload = IndexSet()
            if let roomsSec = htSectionIndex(matching: {
                if case .onlineRooms = $0 { return true }
                return false
            }) {
                toReload.insert(roomsSec)
            }
            if partitionsChanged,
               let filterSec = htSectionIndex(matching: {
                   if case .roomFilters = $0 { return true }
                   return false
               })
            {
                toReload.insert(filterSec)
            }
            if !toReload.isEmpty {
                tableView.reloadSections(toReload, with: .none)
            }
        }
    }

    private func updatePartitionsMenuIfChanged(_ nextPartitions: [Int32]) {
        guard nextPartitions != lastKnownHTPartitions else { return }
        lastKnownHTPartitions = nextPartitions
        if let filterSec = htSectionIndex(matching: {
            if case .roomFilters = $0 { return true }
            return false
        }), tableView.numberOfSections > filterSec {
            tableView.reloadSections(IndexSet(integer: filterSec), with: .none)
        }
    }

    private func refreshLocalIPSummary() {
        let interfaces = RA2LANInterfaceEnumerator.enumerateIPv4Interfaces()
        if let primary = interfaces.first {
            localIPSummary = "\(primary.ip) (\(primary.interfaceName))"
        } else {
            localIPSummary = "Unavailable"
        }
    }

    private func commitNicknameIfEditing() {
        if let field = activeNicknameField {
            let text = (field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                RA2LobbyPreferences.nickname = text
            }
            field.text = RA2LobbyPreferences.nickname
            field.resignFirstResponder()
        }
    }

    // MARK: - UIScrollViewDelegate & UISearchResultsUpdating (Anti-Jitter Freeze Gate)

    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if isHTPlatformMode {
            htScrollFreeze?.beginScrolling(service: activeHTService)
        }
    }

    override func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if isHTPlatformMode && !decelerate {
            settleHTScrollFreeze()
        }
    }

    override func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if isHTPlatformMode {
            settleHTScrollFreeze()
        }
    }

    override func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if isHTPlatformMode && !scrollView.isDragging && !scrollView.isDecelerating {
            settleHTScrollFreeze()
        }
    }

    private func settleHTScrollFreeze() {
        guard let freeze = htScrollFreeze else { return }
        if let postScrollStrategy = freeze.endScrolling(service: activeHTService) {
            applyHTSnapshotStrategy(postScrollStrategy)
        } else {
            rebuildHTSections()
            tableView.reloadData()
        }
    }

    func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        _ = searchBar
        if isHTPlatformMode {
            htScrollFreeze?.setSearchEditing(true, service: activeHTService)
        }
    }

    func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
        _ = searchBar
        if isHTPlatformMode {
            let stillActive = !(htSearchController.searchBar.text ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            htScrollFreeze?.setSearchEditing(stillActive, service: activeHTService)
        }
    }

    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        _ = searchBar
        if isHTPlatformMode {
            htScrollFreeze?.setSearchEditing(false, service: activeHTService)
        }
    }

    func updateSearchResults(for searchController: UISearchController) {
        guard let service = activeHTService else { return }
        let rawText = searchController.searchBar.text ?? ""
        if !searchController.isActive && rawText.isEmpty {
            htScrollFreeze?.setSearchEditing(false, service: service)
        }
        var nextQuery = service.roomQuery
        guard nextQuery.searchText != rawText else { return }
        nextQuery.searchText = rawText
        service.updateRoomQuery(nextQuery)
    }

    // MARK: - Common & Bridge Actions

    @objc private func refreshTapped() {
        commitNicknameIfEditing()
        refreshLocalIPSummary()
        if let service = activeHTService {
            htScrollFreeze?.forceUnfreezeForExplicitRefresh(service: service)
            service.probeServerLatencies()
            service.refreshDiscovery()
            rebuildHTSections()
            tableView.reloadData()
        } else {
            registry.activeAdapter.refreshDiscovery()
            tableView.reloadSections(IndexSet(integer: BridgeSection.playerAndNetwork.rawValue), with: .none)
        }
    }

    @objc private func pullToRefreshTriggered() {
        refreshLocalIPSummary()
        if let service = activeHTService {
            htScrollFreeze?.forceUnfreezeForExplicitRefresh(service: service)
            service.probeServerLatencies()
            service.refreshDiscovery()
        } else {
            registry.activeAdapter.refreshDiscovery()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.40) { [weak self] in
            guard let self = self else { return }
            self.refreshControl?.endRefreshing()
            if self.isHTPlatformMode {
                self.rebuildHTSections()
            }
            self.tableView.reloadData()
        }
    }

    @objc private func missingAssetsTapped() {
        let problems = assetProblemsProvider?() ?? []
        let detailText: String
        if problems.isEmpty {
            detailText = "All required Red Alert 2 / Yuri's Revenge assets are verified."
        } else {
            let bullets = problems.map { "- " + $0 }.joined(separator: "\n")
            detailText = RA2Assets.importInstructions + "\n\nDetected issues:\n" + bullets
        }

        let alert = UIAlertController(
            title: problems.isEmpty ? "Game Assets Ready" : "Missing Game Assets",
            message: detailText,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Check Again", style: .default) { [weak self] _ in
            guard let self = self else { return }
            if let checker = self.onRequestAssetCheck {
                checker { [weak self] updatedProblems in
                    guard let self = self else { return }
                    self.configureNavigationItems()
                    if updatedProblems.isEmpty {
                        self.presentSimpleAlert(
                            title: "Assets Verified",
                            message: "All required game assets are ready in Documents/RA2."
                        )
                    } else {
                        self.missingAssetsTapped()
                    }
                }
            }
        })
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(alert, animated: true)
    }

    @objc private func createRoomTapped() {
        guard !isSubmittingRoomAction else { return }
        commitNicknameIfEditing()

        let nick = RA2LobbyPreferences.nickname
        let defaultRoomName = "\(nick)'s Room"
        let savedRoomName = RA2LobbyPreferences.lastRoomName
        let initialRoomName = savedRoomName.isEmpty ? defaultRoomName : savedRoomName
        let deviceNoun = (traitCollection.userInterfaceIdiom == .phone) ? "iPhone" : "iPad"

        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Create Room",
                sectionHeader: "LOCAL HOST & UDP RELAY",
                footerMessage: "Host a multiplayer room and embedded UDP relay on this \(deviceNoun).",
                submitTitle: "Create",
                fields: [
                    .init(
                        label: "Room Name",
                        placeholder: "Room Name",
                        initialText: initialRoomName,
                        autocapitalizationType: .words
                    ),
                    .init(
                        label: "HTTP Port",
                        placeholder: "16080",
                        initialText: String(RA2LobbyPreferences.lastHostPort),
                        keyboardType: .numbersAndPunctuation
                    ),
                    .init(
                        label: "Token",
                        placeholder: "Optional",
                        isSecureTextEntry: true,
                        keyboardType: .asciiCapable
                    )
                ]
            ) { [weak self] values, sheet in
                guard let self = self, values.count >= 3 else { return }
                let rawRoomName = values[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let rawPortText = values[1].trimmingCharacters(in: .whitespacesAndNewlines)
                let rawToken = values[2].trimmingCharacters(in: .whitespacesAndNewlines)

                let portText = rawPortText.isEmpty ? "16080" : rawPortText
                guard portText.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      let portVal = Int32(portText),
                      portVal >= 1 && portVal <= 65535
                else {
                    sheet.presentValidationError(
                        title: "Unable to Create Room",
                        message: "HTTP port must be an integer between 1 and 65535."
                    )
                    return
                }
                guard RA2BridgeWireContract.isValidHeaderToken(rawToken) else {
                    sheet.presentValidationError(
                        title: "Unable to Create Room",
                        message: "Room token contains invalid control characters."
                    )
                    return
                }

                let effectiveRoomName = rawRoomName.isEmpty ? defaultRoomName : rawRoomName
                RA2LobbyPreferences.lastRoomName = effectiveRoomName
                RA2LobbyPreferences.lastHostPort = portVal

                sheet.completeAndDismiss { [weak self] in
                    self?.performCreateRoom(
                        roomName: effectiveRoomName,
                        httpPort: portVal,
                        token: rawToken
                    )
                }
            }
            presentLightFormSheet(root: form)
            return
        }

        let alert = UIAlertController(
            title: "Create Room",
            message: "Host a multiplayer room and embedded UDP relay on this \(deviceNoun).",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "Room Name"
            tf.text = initialRoomName
            tf.clearButtonMode = .whileEditing
            tf.autocapitalizationType = .words
        }
        alert.addTextField { tf in
            tf.placeholder = "HTTP Port (Default 16080)"
            tf.text = String(RA2LobbyPreferences.lastHostPort)
            tf.keyboardType = .numberPad
            tf.clearButtonMode = .whileEditing
        }
        alert.addTextField { tf in
            RA2LobbyResponsiveLayout.configureAlertSecureTextField(
                tf,
                placeholder: "Token (Optional)"
            )
        }

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Create", style: .default) { [weak self, weak alert] _ in
            guard let self = self, let fields = alert?.textFields, fields.count >= 3 else { return }
            let rawRoomName = (fields[0].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawPortText = (fields[1].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawToken = (fields[2].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            let portText = rawPortText.isEmpty ? "16080" : rawPortText
            guard portText.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let portVal = Int32(portText),
                  portVal >= 1 && portVal <= 65535
            else {
                self.presentSimpleAlert(
                    title: "Unable to Create Room",
                    message: "HTTP port must be an integer between 1 and 65535."
                )
                return
            }
            guard RA2BridgeWireContract.isValidHeaderToken(rawToken) else {
                self.presentSimpleAlert(
                    title: "Unable to Create Room",
                    message: "Room token contains invalid control characters."
                )
                return
            }

            let effectiveRoomName = rawRoomName.isEmpty ? defaultRoomName : rawRoomName
            RA2LobbyPreferences.lastRoomName = effectiveRoomName
            RA2LobbyPreferences.lastHostPort = portVal

            self.performCreateRoom(
                roomName: effectiveRoomName,
                httpPort: portVal,
                token: rawToken
            )
        })
        present(alert, animated: true)
    }

    @objc private func joinAddressTapped() {
        guard !isSubmittingRoomAction else { return }
        commitNicknameIfEditing()

        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Join by IP or URL",
                sectionHeader: "SERVER ENDPOINT",
                footerMessage: "Enter a LAN room IP (e.g. 192.168.1.20:16080) or a root http(s):// Cloud Bridge URL.",
                submitTitle: "Join",
                fields: [
                    .init(
                        label: "Address / URL",
                        placeholder: "192.168.1.20:16080 or https://...",
                        initialText: RA2LobbyPreferences.lastJoinAddress,
                        keyboardType: .URL
                    ),
                    .init(
                        label: "Token",
                        placeholder: "Optional",
                        initialText: RA2Keychain.readToken() ?? "",
                        isSecureTextEntry: true,
                        keyboardType: .asciiCapable
                    )
                ]
            ) { [weak self] values, sheet in
                guard let self = self, values.count >= 2 else { return }
                let rawAddress = values[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let rawToken = values[1].trimmingCharacters(in: .whitespacesAndNewlines)

                switch RA2BridgeLobbyEndpointHelper.parseJoinEndpoint(rawAddress: rawAddress, rawPort: "16080") {
                case .failure(let err):
                    sheet.presentValidationError(
                        title: "Unable to Join Room",
                        message: err.localizedDescription
                    )
                case .success(let endpoint):
                    guard RA2BridgeWireContract.isValidHeaderToken(rawToken) else {
                        sheet.presentValidationError(
                            title: "Unable to Join Room",
                            message: "Token contains invalid control characters."
                        )
                        return
                    }
                    RA2LobbyPreferences.lastJoinAddress = rawAddress
                    RA2LobbyPreferences.lastJoinPort = endpoint.port
                    if !rawToken.isEmpty {
                        RA2Keychain.writeToken(rawToken)
                    }
                    sheet.completeAndDismiss { [weak self] in
                        self?.performJoinRoom(
                            host: endpoint.host,
                            port: endpoint.port,
                            useHTTPS: endpoint.useHTTPS,
                            token: rawToken
                        )
                    }
                }
            }
            presentLightFormSheet(root: form)
            return
        }

        let alert = UIAlertController(
            title: "Join by IP Address or URL",
            message: "Enter a LAN room IP (e.g. 192.168.1.20:16080) or a root http(s):// Cloud Bridge URL.",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "Server Address or URL"
            tf.text = RA2LobbyPreferences.lastJoinAddress
            tf.keyboardType = .URL
            tf.clearButtonMode = .whileEditing
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
        }
        alert.addTextField { tf in
            RA2LobbyResponsiveLayout.configureAlertSecureTextField(
                tf,
                placeholder: "Token (Optional)",
                initialText: RA2Keychain.readToken() ?? ""
            )
        }

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Join", style: .default) { [weak self, weak alert] _ in
            guard let self = self, let fields = alert?.textFields, fields.count >= 2 else { return }
            let rawAddress = (fields[0].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawToken = (fields[1].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            switch RA2BridgeLobbyEndpointHelper.parseJoinEndpoint(rawAddress: rawAddress, rawPort: "16080") {
            case .failure(let err):
                self.presentSimpleAlert(
                    title: "Unable to Join Room",
                    message: err.localizedDescription
                )
            case .success(let endpoint):
                guard RA2BridgeWireContract.isValidHeaderToken(rawToken) else {
                    self.presentSimpleAlert(
                        title: "Unable to Join Room",
                        message: "Token contains invalid control characters."
                    )
                    return
                }
                RA2LobbyPreferences.lastJoinAddress = rawAddress
                RA2LobbyPreferences.lastJoinPort = endpoint.port
                if !rawToken.isEmpty {
                    RA2Keychain.writeToken(rawToken)
                }
                self.performJoinRoom(
                    host: endpoint.host,
                    port: endpoint.port,
                    useHTTPS: endpoint.useHTTPS,
                    token: rawToken
                )
            }
        })
        present(alert, animated: true)
    }

    private func promptTokenAndJoinDiscoveredRoom(_ room: RA2DiscoveredRoom) {
        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Token Required",
                sectionHeader: "ROOM AUTHENTICATION",
                footerMessage: "\"\(room.roomName)\" requires an authentication token.",
                submitTitle: "Join",
                fields: [
                    .init(
                        label: "Room Token",
                        placeholder: "Required",
                        initialText: RA2Keychain.readToken() ?? "",
                        isSecureTextEntry: true,
                        keyboardType: .asciiCapable
                    )
                ]
            ) { [weak self] values, sheet in
                let tok = (values.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard RA2BridgeWireContract.isValidHeaderToken(tok) else {
                    sheet.presentValidationError(
                        title: "Invalid Token",
                        message: "Token contains invalid control characters."
                    )
                    return
                }
                if !tok.isEmpty {
                    RA2Keychain.writeToken(tok)
                }
                sheet.completeAndDismiss { [weak self] in
                    self?.performJoinRoom(
                        host: room.hostAddress,
                        port: room.httpPort,
                        useHTTPS: room.useHTTPS,
                        token: tok
                    )
                }
            }
            presentLightFormSheet(root: form)
            return
        }

        let alert = UIAlertController(
            title: "Token Required",
            message: "\"\(room.roomName)\" requires an authentication token.",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            RA2LobbyResponsiveLayout.configureAlertSecureTextField(
                tf,
                placeholder: "Room Token",
                initialText: RA2Keychain.readToken() ?? ""
            )
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Join", style: .default) { [weak self, weak alert] _ in
            guard let self = self else { return }
            let tok = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !tok.isEmpty {
                RA2Keychain.writeToken(tok)
            }
            self.performJoinRoom(
                host: room.hostAddress,
                port: room.httpPort,
                useHTTPS: room.useHTTPS,
                token: tok
            )
        })
        present(alert, animated: true)
    }

    private func performCreateRoom(roomName: String, httpPort: Int32, token: String) {
        setSubmitting(true)
        let adapter = registry.activeAdapter
        let hostNick: String
        if let htService = adapter as? RA2HTPlatformLobbyService,
           case .authenticated(let profile) = htService.connectionPhase,
           !profile.nickname.isEmpty
        {
            hostNick = profile.nickname
        } else {
            hostNick = RA2LobbyPreferences.nickname
        }

        let params = RA2LobbyCreateRoomParams(
            roomName: roomName,
            hostNickname: hostNick,
            httpPort: httpPort,
            udpRelayPort: 50000,
            discoveryPort: 16081,
            token: token,
            preferredLanIP: RA2LANInterfaceEnumerator.primaryLANIPv4()
        )
        adapter.createRoom(params) { [weak self] result in
            guard let self = self else { return }
            self.setSubmitting(false)
            switch result {
            case .success(let snapshot):
                self.pushRoomScreen(adapter: adapter, snapshot: snapshot, isHost: true)
            case .failure(let err):
                self.presentSimpleAlert(
                    title: "Unable to Create Room",
                    message: err.localizedDescription
                )
            }
        }
    }

    private func performJoinRoom(host: String, port: Int32, useHTTPS: Bool, token: String) {
        setSubmitting(true)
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
            self.setSubmitting(false)
            switch result {
            case .success(let snapshot):
                self.pushRoomScreen(adapter: adapter, snapshot: snapshot, isHost: false)
            case .failure(let err):
                self.presentSimpleAlert(
                    title: "Unable to Join Room",
                    message: err.localizedDescription
                )
            }
        }
    }

    private func pushRoomScreen(
        adapter: RA2LobbyProtocolAdapter,
        snapshot: RA2RoomStateSnapshot,
        isHost: Bool
    ) {
        if htSearchController.isActive {
            htSearchController.isActive = false
        }
        if let htService = adapter as? RA2HTPlatformLobbyService {
            htScrollFreeze?.forceUnfreezeForExplicitRefresh(service: htService)
        }
        adapter.stopDiscovery()
        let roomVC = RA2RoomViewController(
            adapter: adapter,
            initialSnapshot: snapshot,
            isHost: isHost,
            htEventHub: htEventHub
        )
        navigationController?.pushViewController(roomVC, animated: true)
    }

    // MARK: - HTPlatform Specific Sheets & Room Actions

    private func ensureHTAuthenticatedOrPresentAccount() -> RA2HTUserProfile? {
        guard let service = activeHTService else { return nil }
        if case .authenticated(let profile) = service.connectionPhase,
           !profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return profile
        }
        presentHTAccountSheet()
        return nil
    }

    private func presentHTAccountSheet() {
        guard let service = activeHTService else { return }
        let accountVC = RA2HTAccountViewController(service: service, eventHub: htEventHub)
        accountVC.onAuthenticated = { [weak self, weak service] _ in
            guard let self = self else { return }
            service?.startDiscovery()
            self.rebuildHTSections()
            self.configureNavigationItems()
            self.tableView.reloadData()
        }
        presentLightFormSheet(root: accountVC)
    }

    private func presentHTServersSheet() {
        guard let service = activeHTService else { return }
        let serverVC = RA2HTServerListViewController(service: service, eventHub: htEventHub)
        presentLightFormSheet(root: serverVC)
    }

    @objc private func openHTFriendsTapped() {
        guard let service = activeHTService else { return }
        if ensureHTAuthenticatedOrPresentAccount() == nil {
            return
        }
        let friendsVC = RA2HTFriendsViewController(service: service, eventHub: htEventHub)
        friendsVC.onJoinedRoom = { [weak self, weak service] snapshot in
            guard let self = self, let service = service else { return }
            self.pushRoomScreen(adapter: service, snapshot: snapshot, isHost: false)
        }
        presentLightFormSheet(root: friendsVC)
    }

    private func presentLightFormSheet(root: UIViewController) {
        RA2LobbyResponsiveLayout.presentLightModalNavigation(root: root, from: self)
    }

    @objc private func createHTRoomTapped() {
        guard !isSubmittingRoomAction else { return }
        guard let profile = ensureHTAuthenticatedOrPresentAccount() else { return }

        let defaultRoomName = "\(profile.nickname)'s Room"
        let roomPromptFooter = "Create a multiplayer room on the active HTPlatform gateway. Leave Password blank for a public room, or set an optional password to create a private room."
        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Create HTPlatform Room",
                sectionHeader: "ONLINE ROOM SETTINGS",
                footerMessage: roomPromptFooter,
                submitTitle: "Create",
                fields: [
                    .init(
                        label: "Room Name",
                        placeholder: "Room Name",
                        initialText: defaultRoomName,
                        autocapitalizationType: .words
                    ),
                    .init(
                        label: "Password",
                        placeholder: "Optional (Private Room)",
                        isSecureTextEntry: true,
                        keyboardType: .asciiCapable
                    )
                ]
            ) { [weak self] values, sheet in
                guard let self = self, values.count >= 2 else { return }
                let rawName = values[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let password = values[1].trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveName = rawName.isEmpty ? defaultRoomName : rawName
                sheet.completeAndDismiss { [weak self] in
                    self?.performCreateRoom(roomName: effectiveName, httpPort: 17411, token: password)
                }
            }
            presentLightFormSheet(root: form)
            return
        }

        let alert = UIAlertController(
            title: "Create HTPlatform Room",
            message: roomPromptFooter,
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "Room Name"
            tf.text = defaultRoomName
            tf.clearButtonMode = .whileEditing
            tf.autocapitalizationType = .words
        }
        alert.addTextField { tf in
            RA2LobbyResponsiveLayout.configureAlertSecureTextField(
                tf,
                placeholder: "Room Password (Optional, Private Room)"
            )
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Create", style: .default) { [weak self, weak alert] _ in
            guard let self = self, let fields = alert?.textFields, fields.count >= 2 else { return }
            let rawName = (fields[0].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let password = (fields[1].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveName = rawName.isEmpty ? defaultRoomName : rawName
            self.performCreateRoom(roomName: effectiveName, httpPort: 17411, token: password)
        })
        present(alert, animated: true)
    }

    @objc private func joinHTRoomNumberTapped() {
        guard !isSubmittingRoomAction else { return }
        guard ensureHTAuthenticatedOrPresentAccount() != nil else { return }

        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Join by Room Number",
                sectionHeader: "HTPLATFORM ROOM NUMBER",
                footerMessage: "Enter a public or private HTPlatform room number.",
                submitTitle: "Join",
                fields: [
                    .init(
                        label: "Room Number",
                        placeholder: "e.g. 1042",
                        keyboardType: .numbersAndPunctuation
                    ),
                    .init(
                        label: "Password",
                        placeholder: "Optional",
                        isSecureTextEntry: true
                    )
                ]
            ) { [weak self] values, sheet in
                guard let self = self, values.count >= 2 else { return }
                let rawNumber = values[0]
                let rawPassword = values[1].trimmingCharacters(in: .whitespacesAndNewlines)
                switch RA2HTPlatformPresentation.parseRoomNumber(rawNumber) {
                case .failure(let err):
                    sheet.presentValidationError(title: "Unable to Join Room", message: err.localizedDescription)
                case .success(let number):
                    sheet.completeAndDismiss { [weak self] in
                        self?.performJoinHTRoomNumber(number, password: rawPassword.isEmpty ? nil : rawPassword)
                    }
                }
            }
            presentLightFormSheet(root: form)
            return
        }

        let alert = UIAlertController(
            title: "Join by Room Number",
            message: "Enter a public or private HTPlatform room number.",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "Room Number (e.g. 1042)"
            tf.keyboardType = .numberPad
            tf.clearButtonMode = .whileEditing
        }
        alert.addTextField { tf in
            RA2LobbyResponsiveLayout.configureAlertSecureTextField(
                tf,
                placeholder: "Password (Optional)"
            )
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Join", style: .default) { [weak self, weak alert] _ in
            guard let self = self, let fields = alert?.textFields, fields.count >= 2 else { return }
            let rawNumber = fields[0].text ?? ""
            let rawPassword = (fields[1].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            switch RA2HTPlatformPresentation.parseRoomNumber(rawNumber) {
            case .failure(let err):
                self.presentSimpleAlert(title: "Unable to Join Room", message: err.localizedDescription)
            case .success(let number):
                self.performJoinHTRoomNumber(number, password: rawPassword.isEmpty ? nil : rawPassword)
            }
        })
        present(alert, animated: true)
    }

    private func handleSelectHTRoom(_ room: RA2HTRoomSummary) {
        guard !isSubmittingRoomAction else { return }
        guard ensureHTAuthenticatedOrPresentAccount() != nil else { return }

        if room.variant == .unsupportedMod {
            presentSimpleAlert(
                title: "Unsupported Mod Room",
                message: RA2HTPlatformPresentation.unsupportedModAlertMessage(for: room)
            )
            return
        }

        if room.isPasswordProtected {
            if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
                let form = RA2CompactFormSheetViewController(
                    title: "Password Required",
                    sectionHeader: "ROOM #\(room.displayRoomNumber)",
                    footerMessage: "Enter the password for Room #\(room.displayRoomNumber) (\"\(room.roomName)\").",
                    submitTitle: "Join",
                    fields: [
                        .init(
                            label: "Password",
                            placeholder: "Room Password",
                            isSecureTextEntry: true
                        )
                    ]
                ) { [weak self] values, sheet in
                    let pwd = values.first ?? ""
                    sheet.completeAndDismiss { [weak self] in
                        self?.performJoinHTRoomNumber(room.displayRoomNumber, password: pwd)
                    }
                }
                presentLightFormSheet(root: form)
                return
            }

            let alert = UIAlertController(
                title: "Password Required",
                message: "Enter the password for Room #\(room.displayRoomNumber) (\"\(room.roomName)\").",
                preferredStyle: .alert
            )
            alert.addTextField { tf in
                RA2LobbyResponsiveLayout.configureAlertSecureTextField(
                    tf,
                    placeholder: "Room Password"
                )
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Join", style: .default) { [weak self, weak alert] _ in
                let pwd = alert?.textFields?.first?.text ?? ""
                self?.performJoinHTRoomNumber(room.displayRoomNumber, password: pwd)
            })
            present(alert, animated: true)
        } else {
            performJoinHTRoomNumber(room.displayRoomNumber, password: nil)
        }
    }

    private func performJoinHTRoomNumber(_ roomNumber: Int32, password: String?) {
        guard let service = activeHTService else { return }
        setSubmitting(true)
        service.joinRoomByNumber(roomNumber, password: password) { [weak self, weak service] result in
            guard let self = self else { return }
            self.setSubmitting(false)
            switch result {
            case .success(let snapshot):
                if let service = service {
                    self.pushRoomScreen(adapter: service, snapshot: snapshot, isHost: false)
                }
            case .failure(let err):
                self.presentSimpleAlert(title: "Unable to Join Room", message: err.localizedDescription)
            }
        }
    }

    private func handleSelectHTInvite(_ invite: RA2HTRoomInvite) {
        guard let service = activeHTService else { return }
        let display = RA2HTPlatformPresentation.roomInviteDisplay(
            for: invite,
            directoryRooms: service.roomDirectorySnapshot.rooms
        )
        let alert = UIAlertController(
            title: display.alertTitle,
            message: display.alertMessage,
            preferredStyle: .alert
        )
        alert.overrideUserInterfaceStyle = .light
        alert.addAction(UIAlertAction(title: display.hallAcceptActionTitle, style: .default) { [weak self] _ in
            self?.performAcceptHTInvite(invite, password: nil)
        })
        alert.addAction(UIAlertAction(title: "Dismiss Invite", style: .destructive) { [weak self] _ in
            service.dismissRoomInvite(id: invite.id)
            self?.rebuildHTSections()
            self?.configureNavigationItems()
            self?.tableView.reloadData()
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func promptFallbackPasswordForHTInvite(_ invite: RA2HTRoomInvite) {
        let directoryRooms = activeHTService?.roomDirectorySnapshot.rooms ?? []
        let roomNumber = RA2HTPlatformPresentation.effectiveInviteRoomNumber(
            for: invite,
            directoryRooms: directoryRooms
        )
        let fallbackMessage = "The invitation password for Room #\(roomNumber) has changed. Enter the current room password to join."
        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Room Password",
                sectionHeader: "INVITED ROOM #\(roomNumber)",
                footerMessage: fallbackMessage,
                submitTitle: "Join",
                fields: [
                    .init(
                        label: "Password",
                        placeholder: "Password",
                        isSecureTextEntry: true
                    )
                ]
            ) { [weak self] values, sheet in
                let pwd = values.first ?? ""
                sheet.completeAndDismiss { [weak self] in
                    self?.performAcceptHTInvite(invite, password: pwd)
                }
            }
            presentLightFormSheet(root: form)
            return
        }

        let pwdAlert = UIAlertController(
            title: "Room Password",
            message: fallbackMessage,
            preferredStyle: .alert
        )
        pwdAlert.overrideUserInterfaceStyle = .light
        pwdAlert.addTextField { tf in
            RA2LobbyResponsiveLayout.configureAlertSecureTextField(
                tf,
                placeholder: "Password"
            )
        }
        pwdAlert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        pwdAlert.addAction(UIAlertAction(title: "Join", style: .default) { [weak self, weak pwdAlert] _ in
            let pwd = pwdAlert?.textFields?.first?.text ?? ""
            self?.performAcceptHTInvite(invite, password: pwd)
        })
        present(pwdAlert, animated: true)
    }

    private func performAcceptHTInvite(_ invite: RA2HTRoomInvite, password: String?) {
        guard let service = activeHTService, !isSubmittingRoomAction else { return }
        let phaseAtSubmit = service.connectionPhase
        let roomNumber = RA2HTPlatformPresentation.effectiveInviteRoomNumber(
            for: invite,
            directoryRooms: service.roomDirectorySnapshot.rooms
        )
        setSubmitting(true)
        service.acceptRoomInvite(invite, password: password) { [weak self, weak service] result in
            guard let self = self else { return }
            self.setSubmitting(false)
            self.rebuildHTSections()
            self.configureNavigationItems()
            self.tableView.reloadData()
            switch result {
            case .success(let snapshot):
                if let service = service {
                    self.pushRoomScreen(adapter: service, snapshot: snapshot, isHost: false)
                }
            case .failure(let err):
                let latestPhase = service?.connectionPhase ?? phaseAtSubmit
                let effectivePhase: RA2HTConnectionPhase
                if case .authenticated = latestPhase {
                    effectivePhase = latestPhase
                } else {
                    effectivePhase = phaseAtSubmit
                }
                if RA2HTPlatformPresentation.shouldFallbackToPasswordPromptOnInviteFailure(
                    error: err,
                    explicitPassword: password,
                    connectionPhase: effectivePhase
                ) {
                    self.promptFallbackPasswordForHTInvite(invite)
                    return
                }
                self.presentSimpleAlert(
                    title: "Unable to Join Invited Room",
                    message: RA2HTPlatformPresentation.inviteJoinFailureMessage(
                        for: err,
                        roomNumber: roomNumber,
                        connectionPhase: effectivePhase
                    )
                )
            }
        }
    }

    // MARK: - HTPlatform Filter Controls

    @objc private func htWaitingOnlySwitchChanged(_ sender: UISwitch) {
        guard let service = activeHTService else { return }
        var q = service.roomQuery
        q.onlyWaiting = sender.isOn
        service.updateRoomQuery(q)
    }

    @objc private func htHideUnsupportedSwitchChanged(_ sender: UISwitch) {
        guard let service = activeHTService else { return }
        var q = service.roomQuery
        q.hideUnsupportedMods = sender.isOn
        service.updateRoomQuery(q)
    }

    private func buildHTCategoryMenu(service: RA2HTPlatformLobbyService) -> UIMenu {
        let current = service.roomQuery.category
        let actions = RA2HTRoomCategory.allCases.map { cat in
            UIAction(
                title: RA2HTPlatformPresentation.categoryDisplayTitle(cat),
                state: (cat == current) ? .on : .off
            ) { [weak self, weak service] _ in
                guard let service = service else { return }
                var q = service.roomQuery
                q.category = cat
                service.updateRoomQuery(q)
                if let self = self,
                   let sec = self.htSectionIndex(matching: {
                       if case .roomFilters = $0 { return true }
                       return false
                   })
                {
                    self.tableView.reloadSections(IndexSet(integer: sec), with: .none)
                }
            }
        }
        return UIMenu(title: "Room Category", children: actions)
    }

    private func buildHTPartitionMenu(service: RA2HTPlatformLobbyService) -> UIMenu {
        let current = service.roomQuery.partitionId
        let partitions = service.roomDirectorySnapshot.availablePartitions
        var actions: [UIAction] = [
            UIAction(
                title: "All Partitions",
                state: (current == nil) ? .on : .off
            ) { [weak self, weak service] _ in
                guard let service = service else { return }
                var q = service.roomQuery
                q.partitionId = nil
                service.updateRoomQuery(q)
                if let self = self,
                   let sec = self.htSectionIndex(matching: {
                       if case .roomFilters = $0 { return true }
                       return false
                   })
                {
                    self.tableView.reloadSections(IndexSet(integer: sec), with: .none)
                }
            }
        ]
        for pid in partitions {
            actions.append(UIAction(
                title: "Partition #\(pid)",
                state: (current == pid) ? .on : .off
            ) { [weak self, weak service] _ in
                guard let service = service else { return }
                var q = service.roomQuery
                q.partitionId = pid
                service.updateRoomQuery(q)
                if let self = self,
                   let sec = self.htSectionIndex(matching: {
                       if case .roomFilters = $0 { return true }
                       return false
                   })
                {
                    self.tableView.reloadSections(IndexSet(integer: sec), with: .none)
                }
            })
        }
        return UIMenu(title: "Server Partition", children: actions)
    }

    // MARK: - Protocol Selector Menu & Alert Utility

    private func setSubmitting(_ busy: Bool) {
        isSubmittingRoomAction = busy
        configureNavigationItems()
    }

    private func buildProtocolMenu() -> UIMenu {
        let activeId = registry.activeAdapterId
        let actions: [UIAction] = registry.descriptors.map { desc in
            let state: UIMenuElement.State = (desc.id == activeId) ? .on : .off
            return UIAction(title: desc.displayName, state: state) { [weak self] _ in
                guard let self = self else { return }
                self.commitNicknameIfEditing()
                let result = self.registry.selectAdapter(id: desc.id)
                switch result {
                case .success:
                    RA2LobbyPreferences.selectedAdapterId = desc.id
                    self.applyModeChromeAndBindings()
                    self.registry.activeAdapter.startDiscovery()
                    self.tableView.reloadData()
                case .failure(let err):
                    self.tableView.reloadData()
                    self.presentSimpleAlert(
                        title: "Unable to Switch Protocol",
                        message: err.localizedDescription
                    )
                }
            }
        }
        return UIMenu(title: "Multiplayer Protocol", children: actions)
    }

    private func presentSimpleAlert(title: String, message: String) {
        var presenter: UIViewController = self
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
            presenter = presented
        }
        if presenter is UIAlertController {
            presenter.dismiss(animated: false) { [weak self] in
                self?.presentSimpleAlert(title: title, message: message)
            }
            return
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter.present(alert, animated: true)
    }

    // MARK: - UITextFieldDelegate

    func textFieldDidBeginEditing(_ textField: UITextField) {
        keyboardInsetObserver?.scrollRowVisible(for: textField, animated: true)
    }

    @objc private func nicknameEditingChanged(_ sender: UITextField) {
        let text = (sender.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            RA2LobbyPreferences.nickname = text
        }
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        let trimmed = (textField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        RA2LobbyPreferences.nickname = trimmed.isEmpty ? "Commander" : trimmed
        textField.text = RA2LobbyPreferences.nickname
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    // MARK: - UITableViewDataSource & UITableViewDelegate

    override func numberOfSections(in tableView: UITableView) -> Int {
        if isHTPlatformMode {
            return htSections.count
        }
        return BridgeSection.allCases.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        if isHTPlatformMode {
            guard section < htSections.count else { return nil }
            switch htSections[section] {
            case .platformAndAccount:
                return "PLATFORM & ACCOUNT"
            case .pendingInvites(let list):
                return "PENDING ROOM INVITES (\(list.count))"
            case .roomFilters:
                return "ROOM FILTERS"
            case .onlineRooms:
                let snap = htScrollFreeze?.displayedSnapshot
                    ?? activeHTService?.roomDirectorySnapshot
                if let snap = snap {
                    return RA2HTPlatformPresentation.roomsSectionHeader(for: snap)
                }
                return "ONLINE ROOMS"
            }
        }

        guard let sec = BridgeSection(rawValue: section) else { return nil }
        switch sec {
        case .playerAndNetwork:
            return "PLAYER & NETWORK"
        case .localRooms:
            return "LOCAL NETWORK ROOMS"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if isHTPlatformMode {
            guard section < htSections.count else { return nil }
            switch htSections[section] {
            case .onlineRooms:
                return "Live room updates pause automatically while scrolling so rows never jump under your finger. Pull down or tap Refresh to apply queued updates immediately."
            default:
                return nil
            }
        }

        guard let sec = BridgeSection(rawValue: section) else { return nil }
        switch sec {
        case .playerAndNetwork:
            return nil
        case .localRooms:
            return "Tap a discovered LAN room to join immediately, or tap Join by IP Address or URL to connect to a LAN host or an HTTP/HTTPS Cloud Bridge."
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if isHTPlatformMode {
            guard section < htSections.count, let service = activeHTService else { return 0 }
            switch htSections[section] {
            case .platformAndAccount:
                return 4
            case .pendingInvites(let list):
                return list.count
            case .roomFilters:
                return 5
            case .onlineRooms:
                let status = RA2HTPlatformPresentation.accountStatusSummary(for: service.connectionPhase)
                if !status.isAuthenticated {
                    return 2 // Join by Room Number... + Sign In prompt row
                }
                let rooms = htScrollFreeze?.displayedSnapshot.rooms ?? service.roomDirectorySnapshot.rooms
                return 1 + max(1, rooms.count)
            }
        }

        guard let sec = BridgeSection(rawValue: section) else { return 0 }
        switch sec {
        case .playerAndNetwork:
            return 3
        case .localRooms:
            return max(1, discoveredRooms.count) + 1
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if let service = activeHTService, isHTPlatformMode {
            return configureHTCell(at: indexPath, service: service)
        }
        return configureBridgeCell(at: indexPath)
    }

    private func configureBridgeCell(at indexPath: IndexPath) -> UITableViewCell {
        guard let sec = BridgeSection(rawValue: indexPath.section) else {
            return UITableViewCell()
        }

        switch sec {
        case .playerAndNetwork:
            switch indexPath.row {
            case 0:
                let cell = tableView.dequeueReusableCell(
                    withIdentifier: Self.playerNameCellId,
                    for: indexPath
                ) as! RA2PlayerNameTableCell
                cell.titleLabel.text = "Player Name"
                cell.textField.text = RA2LobbyPreferences.nickname
                cell.textField.delegate = self
                cell.textField.removeTarget(self, action: #selector(nicknameEditingChanged(_:)), for: .editingChanged)
                cell.textField.addTarget(self, action: #selector(nicknameEditingChanged(_:)), for: .editingChanged)
                activeNicknameField = cell.textField
                return cell

            case 1:
                let cell = tableView.dequeueReusableCell(
                    withIdentifier: Self.protocolCellId,
                    for: indexPath
                ) as! RA2AccessoryControlTableCell
                cell.configure(
                    title: "Protocol",
                    buttonTitle: registry.activeAdapter.descriptor.displayName,
                    menu: buildProtocolMenu(),
                    enabled: !isSubmittingRoomAction
                )
                return cell

            default:
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                var content = UIListContentConfiguration.valueCell()
                content.text = "Local IP"
                content.secondaryText = localIPSummary
                content.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = content
                cell.accessoryType = .none
                cell.accessoryView = nil
                cell.selectionStyle = .none
                return cell
            }

        case .localRooms:
            let joinRowIndex = max(1, discoveredRooms.count)
            if indexPath.row == joinRowIndex {
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                var content = UIListContentConfiguration.cell()
                content.text = "Join by IP Address or URL..."
                content.textProperties.color = isSubmittingRoomAction ? .tertiaryLabel : .systemBlue
                cell.contentConfiguration = content
                cell.accessoryType = .none
                cell.accessoryView = nil
                cell.selectionStyle = isSubmittingRoomAction ? .none : .default
                return cell
            }

            if discoveredRooms.isEmpty {
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                var content = UIListContentConfiguration.subtitleCell()
                content.text = "No LAN Rooms Found Yet"
                content.textProperties.color = .secondaryLabel
                content.secondaryText = "Listening via Bonjour (_ra2bridge._tcp) and UDP port 16081. Pull down to refresh."
                content.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = content
                cell.accessoryType = .none
                cell.accessoryView = nil
                cell.selectionStyle = .none
                return cell
            }

            let room = discoveredRooms[indexPath.row]
            let cell = tableView.dequeueReusableCell(
                withIdentifier: Self.roomCellId,
                for: indexPath
            ) as! RA2DiscoveredRoomTableCell
            cell.configure(with: room, enabled: !isSubmittingRoomAction)
            return cell
        }
    }

    private func configureHTCell(
        at indexPath: IndexPath,
        service: RA2HTPlatformLobbyService
    ) -> UITableViewCell {
        guard indexPath.section < htSections.count else {
            return UITableViewCell()
        }

        switch htSections[indexPath.section] {
        case .platformAndAccount:
            switch indexPath.row {
            case 0:
                let cell = tableView.dequeueReusableCell(
                    withIdentifier: Self.protocolCellId,
                    for: indexPath
                ) as! RA2AccessoryControlTableCell
                cell.configure(
                    title: "Protocol",
                    buttonTitle: registry.activeAdapter.descriptor.displayName,
                    menu: buildProtocolMenu(),
                    enabled: !isSubmittingRoomAction
                )
                return cell

            case 1:
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                let acct = RA2HTPlatformPresentation.accountStatusSummary(for: service.connectionPhase)
                var content = UIListContentConfiguration.valueCell()
                let titleAttr = NSMutableAttributedString(
                    string: "Account: \(acct.title)",
                    attributes: [
                        .font: UIFont.systemFont(ofSize: 16, weight: .medium),
                        .foregroundColor: UIColor.label
                    ]
                )
                if let sub = acct.subtitle, !sub.isEmpty {
                    titleAttr.append(NSAttributedString(
                        string: "\n" + sub,
                        attributes: [
                            .font: UIFont.systemFont(ofSize: 12, weight: .regular),
                            .foregroundColor: UIColor.secondaryLabel
                        ]
                    ))
                }
                content.attributedText = titleAttr
                content.secondaryText = acct.detail
                content.secondaryTextProperties.color = acct.isAuthenticated ? .secondaryLabel : .systemBlue
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = isSubmittingRoomAction ? .none : .default
                return cell

            case 2:
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                let srv = RA2HTPlatformPresentation.activeServerSummary(
                    nodes: service.serverNodes,
                    activeId: service.activeServerId
                )
                var content = UIListContentConfiguration.valueCell()
                content.text = "Server Gateway"
                content.secondaryText = "\(srv.title) · \(srv.detail)"
                content.secondaryTextProperties.color = .secondaryLabel
                content.secondaryTextProperties.numberOfLines = 1
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = isSubmittingRoomAction ? .none : .default
                return cell

            default:
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                let socialCounts = RA2HTPlatformPresentation.socialCounts(
                    friends: service.friends,
                    pendingInvites: service.pendingInvites
                )
                var content = UIListContentConfiguration.valueCell()
                content.text = "Friends & Invites"
                content.secondaryText = RA2HTPlatformPresentation.socialRowDetail(
                    friends: service.friends,
                    pendingInvites: service.pendingInvites
                )
                content.secondaryTextProperties.color = socialCounts.badgeTotal > 0 ? .systemBlue : .secondaryLabel
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = isSubmittingRoomAction ? .none : .default
                return cell
            }

        case .pendingInvites(let invites):
            let invite = invites[indexPath.row]
            let display = RA2HTPlatformPresentation.roomInviteDisplay(
                for: invite,
                directoryRooms: service.roomDirectorySnapshot.rooms
            )
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
            var content = UIListContentConfiguration.valueCell()
            let titleAttr = NSMutableAttributedString(
                string: display.hallRowTitle,
                attributes: [
                    .font: UIFont.systemFont(ofSize: 16, weight: .medium),
                    .foregroundColor: UIColor.label
                ]
            )
            if let detailLine = display.detailLine {
                titleAttr.append(NSAttributedString(
                    string: "\n" + detailLine,
                    attributes: [
                        .font: UIFont.systemFont(ofSize: 13, weight: .regular),
                        .foregroundColor: UIColor.secondaryLabel
                    ]
                ))
            }
            content.attributedText = titleAttr
            content.secondaryText = "Join"
            content.secondaryTextProperties.color = .systemBlue
            cell.contentConfiguration = content
            cell.accessoryView = nil
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = isSubmittingRoomAction ? .none : .default
            return cell

        case .roomFilters:
            switch indexPath.row {
            case 0:
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.htSwitchCellId, for: indexPath)
                var content = UIListContentConfiguration.cell()
                content.text = "Waiting Rooms Only"
                cell.contentConfiguration = content
                cell.selectionStyle = .none
                let sw = UISwitch()
                sw.isOn = service.roomQuery.onlyWaiting
                sw.addTarget(self, action: #selector(htWaitingOnlySwitchChanged(_:)), for: .valueChanged)
                cell.accessoryView = sw
                return cell

            case 1:
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.htSwitchCellId, for: indexPath)
                var content = UIListContentConfiguration.cell()
                content.text = "Hide Unsupported Mods (Ares / GongHui)"
                cell.contentConfiguration = content
                cell.selectionStyle = .none
                let sw = UISwitch()
                sw.isOn = service.roomQuery.hideUnsupportedMods
                sw.addTarget(self, action: #selector(htHideUnsupportedSwitchChanged(_:)), for: .valueChanged)
                cell.accessoryView = sw
                return cell

            case 2:
                let cell = tableView.dequeueReusableCell(
                    withIdentifier: Self.htSegmentCellId,
                    for: indexPath
                ) as! RA2HTSegmentedFilterTableCell
                cell.configure(
                    title: "Game Variant",
                    selectedVariant: service.roomQuery.variant
                ) { [weak service] chosen in
                    guard let service = service else { return }
                    var q = service.roomQuery
                    q.variant = chosen
                    service.updateRoomQuery(q)
                }
                return cell

            case 3:
                let cell = tableView.dequeueReusableCell(
                    withIdentifier: Self.protocolCellId,
                    for: indexPath
                ) as! RA2AccessoryControlTableCell
                cell.configure(
                    title: "Category",
                    buttonTitle: RA2HTPlatformPresentation.categoryDisplayTitle(service.roomQuery.category),
                    menu: buildHTCategoryMenu(service: service),
                    enabled: true
                )
                return cell

            default:
                let cell = tableView.dequeueReusableCell(
                    withIdentifier: Self.protocolCellId,
                    for: indexPath
                ) as! RA2AccessoryControlTableCell
                cell.configure(
                    title: "Server Partition",
                    buttonTitle: RA2HTPlatformPresentation.partitionDisplayTitle(service.roomQuery.partitionId),
                    menu: buildHTPartitionMenu(service: service),
                    enabled: true
                )
                return cell
            }

        case .onlineRooms:
            if indexPath.row == 0 {
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                var content = UIListContentConfiguration.cell()
                content.text = "Join by Room Number..."
                content.textProperties.color = isSubmittingRoomAction ? .tertiaryLabel : .systemBlue
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .none
                cell.selectionStyle = isSubmittingRoomAction ? .none : .default
                return cell
            }

            let status = RA2HTPlatformPresentation.accountStatusSummary(for: service.connectionPhase)
            if !status.isAuthenticated {
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                var content = UIListContentConfiguration.subtitleCell()
                content.text = "Sign In to Browse HTPlatform Rooms"
                content.textProperties.color = .systemBlue
                content.secondaryText = "Tap here or tap Account above to sign in and stream active online rooms."
                content.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = isSubmittingRoomAction ? .none : .default
                return cell
            }

            let rooms = htScrollFreeze?.displayedSnapshot.rooms ?? service.roomDirectorySnapshot.rooms
            if rooms.isEmpty {
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.basicCellId, for: indexPath)
                var content = UIListContentConfiguration.subtitleCell()
                content.text = "No Matching Rooms"
                content.textProperties.color = .secondaryLabel
                content.secondaryText = "Adjust search or room filters above, or pull down to refresh."
                content.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .none
                cell.selectionStyle = .none
                return cell
            }

            let roomIndex = indexPath.row - 1
            let room = rooms[roomIndex]
            let cell = tableView.dequeueReusableCell(
                withIdentifier: Self.htRoomCellId,
                for: indexPath
            ) as! RA2HTRoomTableCell
            cell.configure(with: room, enabled: !isSubmittingRoomAction)
            return cell
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !isSubmittingRoomAction else { return }

        if let service = activeHTService, isHTPlatformMode {
            guard indexPath.section < htSections.count else { return }
            switch htSections[indexPath.section] {
            case .platformAndAccount:
                switch indexPath.row {
                case 1:
                    presentHTAccountSheet()
                case 2:
                    presentHTServersSheet()
                case 3:
                    openHTFriendsTapped()
                default:
                    break
                }

            case .pendingInvites(let invites):
                guard indexPath.row < invites.count else { return }
                handleSelectHTInvite(invites[indexPath.row])

            case .roomFilters:
                break

            case .onlineRooms:
                if indexPath.row == 0 {
                    joinHTRoomNumberTapped()
                    return
                }
                let status = RA2HTPlatformPresentation.accountStatusSummary(for: service.connectionPhase)
                if !status.isAuthenticated {
                    presentHTAccountSheet()
                    return
                }
                let rooms = htScrollFreeze?.displayedSnapshot.rooms ?? service.roomDirectorySnapshot.rooms
                let roomIdx = indexPath.row - 1
                guard roomIdx >= 0 && roomIdx < rooms.count else { return }
                handleSelectHTRoom(rooms[roomIdx])
            }
            return
        }

        guard let sec = BridgeSection(rawValue: indexPath.section) else { return }
        if sec == .playerAndNetwork {
            if indexPath.row == 0 {
                activeNicknameField?.becomeFirstResponder()
            }
            return
        }

        let joinRowIndex = max(1, discoveredRooms.count)
        if indexPath.row == joinRowIndex {
            joinAddressTapped()
            return
        }

        guard indexPath.row < discoveredRooms.count else { return }
        commitNicknameIfEditing()
        let room = discoveredRooms[indexPath.row]
        if room.requiresToken {
            promptTokenAndJoinDiscoveredRoom(room)
        } else {
            performJoinRoom(
                host: room.hostAddress,
                port: room.httpPort,
                useHTTPS: room.useHTTPS,
                token: ""
            )
        }
    }

    override func tableView(
        _ tableView: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        guard let service = activeHTService,
              isHTPlatformMode,
              indexPath.section < htSections.count,
              case .pendingInvites(let invites) = htSections[indexPath.section],
              indexPath.row < invites.count
        else {
            return nil
        }
        let invite = invites[indexPath.row]
        let dismissAction = UIContextualAction(style: .destructive, title: "Dismiss") { [weak self] _, _, done in
            service.dismissRoomInvite(id: invite.id)
            self?.rebuildHTSections()
            self?.configureNavigationItems()
            self?.tableView.reloadData()
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [dismissAction])
    }
}

// MARK: - Pure Native Grouped Table Cells

private final class RA2PlayerNameTableCell: UITableViewCell {
    let titleLabel = UILabel()
    let textField = UITextField()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel.textColor = .label
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.borderStyle = .none
        textField.font = .systemFont(ofSize: 17, weight: .regular)
        textField.textColor = .label
        textField.textAlignment = .right
        textField.placeholder = "Commander"
        textField.returnKeyType = .done
        textField.clearButtonMode = .whileEditing
        textField.autocorrectionType = .no
        textField.autocapitalizationType = .words

        contentView.addSubview(titleLabel)
        contentView.addSubview(textField)

        let guide = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            titleLabel.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 12),
            titleLabel.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -12),

            textField.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 16),
            textField.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            textField.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }
}

private final class RA2AccessoryControlTableCell: UITableViewCell {
    private let titleLabel = UILabel()
    private let menuButton = UIButton(type: .system)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel.textColor = .label
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        menuButton.translatesAutoresizingMaskIntoConstraints = false
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .regular)
        menuButton.titleLabel?.lineBreakMode = .byTruncatingTail
        menuButton.contentHorizontalAlignment = .trailing

        contentView.addSubview(titleLabel)
        contentView.addSubview(menuButton)

        let guide = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            titleLabel.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 12),
            titleLabel.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -12),

            menuButton.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 16),
            menuButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            menuButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(title: String, buttonTitle: String, menu: UIMenu, enabled: Bool) {
        titleLabel.text = title
        menuButton.setTitle(buttonTitle, for: .normal)
        menuButton.menu = menu
        menuButton.isEnabled = enabled
    }

    #if targetEnvironment(simulator)
    var e2eMenuButton: UIButton { menuButton }
    #endif
}

private final class RA2HTSegmentedFilterTableCell: UITableViewCell {
    private let titleLabel = UILabel()
    private let segmentedControl = UISegmentedControl(
        items: RA2HTGameVariant.allCases.map { RA2HTPlatformPresentation.variantSegmentTitle($0) }
    )
    private var onSelect: ((RA2HTGameVariant) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel.textColor = .label
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        segmentedControl.translatesAutoresizingMaskIntoConstraints = false
        segmentedControl.addTarget(self, action: #selector(segmentChanged), for: .valueChanged)

        contentView.addSubview(titleLabel)
        contentView.addSubview(segmentedControl)

        let guide = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),

            segmentedControl.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 16),
            segmentedControl.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            segmentedControl.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            segmentedControl.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 46)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(
        title: String,
        selectedVariant: RA2HTGameVariant,
        onSelect: @escaping (RA2HTGameVariant) -> Void
    ) {
        titleLabel.text = title
        self.onSelect = onSelect
        if let idx = RA2HTGameVariant.allCases.firstIndex(of: selectedVariant) {
            segmentedControl.selectedSegmentIndex = idx
        } else {
            segmentedControl.selectedSegmentIndex = 0
        }
    }

    @objc private func segmentChanged() {
        let idx = segmentedControl.selectedSegmentIndex
        guard idx >= 0 && idx < RA2HTGameVariant.allCases.count else { return }
        onSelect?(RA2HTGameVariant.allCases[idx])
    }
}

private final class RA2DiscoveredRoomTableCell: UITableViewCell {
    private let roomTitleLabel = UILabel()
    private let roomSubtitleLabel = UILabel()
    private let roomDetailLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        accessoryType = .disclosureIndicator

        roomTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        roomTitleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        roomTitleLabel.textColor = .label
        roomTitleLabel.numberOfLines = 1
        roomTitleLabel.lineBreakMode = .byTruncatingTail

        roomSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        roomSubtitleLabel.font = .systemFont(ofSize: 13, weight: .regular)
        roomSubtitleLabel.textColor = .secondaryLabel
        roomSubtitleLabel.numberOfLines = 1
        roomSubtitleLabel.lineBreakMode = .byTruncatingMiddle

        roomDetailLabel.translatesAutoresizingMaskIntoConstraints = false
        roomDetailLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        roomDetailLabel.textColor = .secondaryLabel
        roomDetailLabel.textAlignment = .right
        roomDetailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        roomDetailLabel.setContentHuggingPriority(.required, for: .horizontal)

        let textStack = UIStackView(arrangedSubviews: [roomTitleLabel, roomSubtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        contentView.addSubview(textStack)
        contentView.addSubview(roomDetailLabel)

        let guide = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            textStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 9),
            textStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -9),

            roomDetailLabel.leadingAnchor.constraint(greaterThanOrEqualTo: textStack.trailingAnchor, constant: 12),
            roomDetailLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            roomDetailLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(with room: RA2DiscoveredRoom, enabled: Bool) {
        let lockSuffix = room.requiresToken ? " (Protected)" : ""
        roomTitleLabel.text = room.roomName + lockSuffix
        let hostEndpoint: String
        if room.useHTTPS && room.httpPort == 443 {
            hostEndpoint = room.hostAddress
        } else {
            hostEndpoint = "\(room.hostAddress):\(room.httpPort)"
        }
        roomSubtitleLabel.text = "Host: \(room.hostName) · Map: \(room.mapName) · \(hostEndpoint)"
        let occupied = min(room.humanCount + room.aiCount, room.maxSlots)
        roomDetailLabel.text = "\(occupied)/\(room.maxSlots) · \(room.status.displayTitle)"
        selectionStyle = enabled ? .default : .none
    }
}

private final class RA2HTRoomTableCell: UITableViewCell {
    private let roomTitleLabel = UILabel()
    private let roomSubtitleLabel = UILabel()
    private let roomDetailLabel = UILabel()
    private(set) var representedRoomId: String = ""

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        accessoryType = .disclosureIndicator

        roomTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        roomTitleLabel.font = .monospacedDigitSystemFont(ofSize: 16, weight: .medium)
        roomTitleLabel.textColor = .label
        roomTitleLabel.numberOfLines = 1
        roomTitleLabel.lineBreakMode = .byTruncatingTail

        roomSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        roomSubtitleLabel.font = .systemFont(ofSize: 13, weight: .regular)
        roomSubtitleLabel.textColor = .secondaryLabel
        roomSubtitleLabel.numberOfLines = 1
        roomSubtitleLabel.lineBreakMode = .byTruncatingMiddle

        roomDetailLabel.translatesAutoresizingMaskIntoConstraints = false
        roomDetailLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
        roomDetailLabel.textAlignment = .right
        roomDetailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        roomDetailLabel.setContentHuggingPriority(.required, for: .horizontal)

        let textStack = UIStackView(arrangedSubviews: [roomTitleLabel, roomSubtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.axis = .vertical
        textStack.spacing = 3
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        contentView.addSubview(textStack)
        contentView.addSubview(roomDetailLabel)

        let guide = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            textStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 9),
            textStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -9),

            roomDetailLabel.leadingAnchor.constraint(greaterThanOrEqualTo: textStack.trailingAnchor, constant: 12),
            roomDetailLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            roomDetailLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(with room: RA2HTRoomSummary, enabled: Bool) {
        representedRoomId = room.id
        roomTitleLabel.text = RA2HTPlatformPresentation.roomRowTitle(for: room)
        roomTitleLabel.textColor = (room.variant == .unsupportedMod) ? .secondaryLabel : .label
        roomSubtitleLabel.text = RA2HTPlatformPresentation.roomRowSubtitle(for: room)
        roomDetailLabel.text = RA2HTPlatformPresentation.roomRowOccupancy(for: room)
        if room.isStarted || room.currentPlayers >= room.maxPlayers {
            roomDetailLabel.textColor = .secondaryLabel
        } else {
            roomDetailLabel.textColor = .systemGreen
        }
        selectionStyle = enabled ? .default : .none
    }
}

#if targetEnvironment(simulator)
extension RA2LANHallViewController {
    func e2eStateSnapshot() -> [String: Any] {
        if isViewLoaded {
            tableView.layoutIfNeeded()
        }
        let roomsPayload: [[String: Any]] = discoveredRooms.enumerated().map { idx, room in
            [
                "index": idx,
                "room_id": room.roomId,
                "room_name": room.roomName,
                "host_name": room.hostName,
                "host_address": room.hostAddress,
                "http_port": Int(room.httpPort),
                "endpoint": room.endpointDisplay,
                "map_name": room.mapName,
                "human_count": room.humanCount,
                "ai_count": room.aiCount,
                "max_slots": room.maxSlots,
                "status": room.status.rawValue,
                "requires_token": room.requiresToken,
                "discovery_source": room.discoverySource
            ]
        }

        var payload: [String: Any] = [
            "app_version": RA2AppVersionInfo.formattedDisplayVersion(),
            "active_protocol": registry.activeAdapterId,
            "available_protocols": registry.descriptors.map { $0.id },
            "protocol_descriptors": registry.descriptors.map {
                [
                    "id": $0.id,
                    "display_name": $0.displayName,
                    "subtitle": $0.subtitle,
                    "available": $0.isAvailable
                ]
            },
            "protocol_menu_visible": e2eIsProtocolMenuVisible(),
            "player_name": activeNicknameField?.text ?? RA2LobbyPreferences.nickname,
            "saved_nickname": RA2LobbyPreferences.nickname,
            "local_ip": localIPSummary,
            "submitting": isSubmittingRoomAction,
            "discovered_rooms": roomsPayload
        ]

        if let service = activeHTService {
            let snap = htScrollFreeze?.displayedSnapshot ?? service.roomDirectorySnapshot
            let acct = RA2HTPlatformPresentation.accountStatusSummary(for: service.connectionPhase)
            let srv = RA2HTPlatformPresentation.activeServerSummary(
                nodes: service.serverNodes,
                activeId: service.activeServerId
            )
            let social = RA2HTPlatformPresentation.socialCounts(
                friends: service.friends,
                pendingInvites: service.pendingInvites
            )
            let visibleRooms: [[String: Any]] = snap.rooms.prefix(12).map { r in
                [
                    "id": r.id,
                    "display_number": Int(r.displayRoomNumber),
                    "internal_id": Int(r.internalRoomId),
                    "shard_id": Int(r.shardId),
                    "room_name": r.roomName,
                    "map_name": r.mapName,
                    "variant": r.variant.rawValue,
                    "category": r.category.rawValue,
                    "players": r.currentPlayers,
                    "max_players": r.maxPlayers,
                    "locked": r.isPasswordProtected,
                    "started": r.isStarted
                ]
            }
            payload["htplatform"] = [
                "authenticated": acct.isAuthenticated,
                "requires_nickname_setup": acct.requiresNicknameSetup,
                "account_title": acct.title,
                "account_subtitle": acct.subtitle ?? "",
                "active_server_id": service.activeServerId,
                "active_server_title": srv.title,
                "active_server_latency": srv.detail,
                "waiting_only": service.roomQuery.onlyWaiting,
                "hide_unsupported_mods": service.roomQuery.hideUnsupportedMods,
                "variant": service.roomQuery.variant.rawValue,
                "category": service.roomQuery.category.rawValue,
                "partition_id": service.roomQuery.partitionId as Any,
                "available_partitions": snap.availablePartitions.map { Int($0) },
                "search_text": service.roomQuery.searchText,
                "is_frozen": snap.isFrozen,
                "pending_buffered_updates": snap.pendingBufferedUpdatesCount,
                "rooms_section_header": RA2HTPlatformPresentation.roomsSectionHeader(for: snap),
                "shown_rooms_count": snap.rooms.count,
                "total_online_rooms": snap.totalOnlineRoomsCount,
                "online_friends": social.onlineFriends,
                "total_friends": service.friends.count,
                "unread_messages": social.unreadMessages,
                "pending_invites": social.invites,
                "visible_rooms": visibleRooms
            ]
        }

        return payload
    }

    func e2eSetPlayerNameViaUI(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? "Commander" : String(trimmed.prefix(16))
        RA2LobbyPreferences.nickname = effective
        if isViewLoaded && !isHTPlatformMode {
            tableView.layoutIfNeeded()
            if let field = activeNicknameField {
                field.text = effective
                nicknameEditingChanged(field)
                field.resignFirstResponder()
            }
            tableView.reloadSections(IndexSet(integer: BridgeSection.playerAndNetwork.rawValue), with: .none)
            tableView.layoutIfNeeded()
        }
        return RA2LobbyPreferences.nickname
    }

    func e2eSelectProtocolViaUI(_ protocolId: String) -> Bool {
        guard case .success = registry.selectAdapter(id: protocolId) else {
            return false
        }
        RA2LobbyPreferences.selectedAdapterId = protocolId
        if isViewLoaded {
            applyModeChromeAndBindings()
            registry.activeAdapter.startDiscovery()
            tableView.reloadData()
            tableView.layoutIfNeeded()
        }
        return true
    }

    func e2eRefreshDiscoveryViaUI() {
        refreshTapped()
    }

    func e2eCreateRoomViaUI(roomName: String, httpPort: Int32, token: String) -> Bool {
        guard !isSubmittingRoomAction else { return false }
        if isHTPlatformMode {
            let effectiveName = roomName.trimmingCharacters(in: .whitespacesAndNewlines)
            performCreateRoom(roomName: effectiveName, httpPort: 17411, token: token)
            return true
        }

        createRoomTapped()

        let effectiveName = roomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(RA2LobbyPreferences.nickname)'s Room"
            : roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePort: Int32 = (httpPort >= 1 && httpPort <= 65535) ? httpPort : 16080

        let submitBlock = { [weak self] in
            guard let self = self else { return }
            RA2LobbyPreferences.lastRoomName = effectiveName
            RA2LobbyPreferences.lastHostPort = effectivePort
            self.performCreateRoom(
                roomName: effectiveName,
                httpPort: effectivePort,
                token: token
            )
        }

        if let alert = presentedViewController as? UIAlertController {
            if let fields = alert.textFields {
                if fields.count > 0 { fields[0].text = effectiveName }
                if fields.count > 1 { fields[1].text = String(effectivePort) }
                if fields.count > 2 { fields[2].text = token }
            }
            alert.dismiss(animated: false, completion: submitBlock)
        } else if let presented = presentedViewController {
            presented.dismiss(animated: false, completion: submitBlock)
        } else {
            submitBlock()
        }
        return true
    }

    func e2eJoinDiscoveredRoomViaUI(roomName: String?, rowIndex: Int?) -> Bool {
        guard !isSubmittingRoomAction, !isHTPlatformMode, !discoveredRooms.isEmpty else { return false }
        let targetIdx: Int
        if let wantedName = roomName?.trimmingCharacters(in: .whitespacesAndNewlines), !wantedName.isEmpty {
            guard let idx = discoveredRooms.firstIndex(where: {
                $0.roomName.caseInsensitiveCompare(wantedName) == .orderedSame
            }) else {
                return false
            }
            targetIdx = idx
        } else {
            let idx = rowIndex ?? 0
            guard idx >= 0 && idx < discoveredRooms.count else { return false }
            targetIdx = idx
        }

        let indexPath = IndexPath(row: targetIdx, section: BridgeSection.localRooms.rawValue)
        tableView.scrollToRow(at: indexPath, at: .middle, animated: false)
        tableView.layoutIfNeeded()
        tableView.selectRow(at: indexPath, animated: false, scrollPosition: .none)
        self.tableView(self.tableView, didSelectRowAt: indexPath)
        return true
    }

    private func e2eFindProtocolMenuCell() -> RA2AccessoryControlTableCell? {
        guard isViewLoaded else { return nil }
        let indexPath = isHTPlatformMode
            ? IndexPath(row: 0, section: 0)
            : IndexPath(row: 1, section: BridgeSection.playerAndNetwork.rawValue)
        guard tableView.numberOfSections > indexPath.section,
              tableView.numberOfRows(inSection: indexPath.section) > indexPath.row
        else {
            return nil
        }
        tableView.scrollToRow(at: indexPath, at: .top, animated: false)
        tableView.layoutIfNeeded()
        return tableView.cellForRow(at: indexPath) as? RA2AccessoryControlTableCell
    }

    private static func e2eViewTreeHasContextMenu(_ view: UIView) -> Bool {
        if !view.isHidden && view.alpha > 0.05 && view.bounds.width > 60 && view.bounds.height > 30 {
            let cls = NSStringFromClass(type(of: view))
            if cls.contains("ContextMenu") && (cls.contains("View") || cls.contains("Platter") || cls.contains("List")) {
                return true
            }
        }
        for sub in view.subviews where e2eViewTreeHasContextMenu(sub) {
            return true
        }
        return false
    }

    func e2eIsProtocolMenuVisible() -> Bool {
        let windows = view.window?.windowScene?.windows ?? (view.window.map { [$0] } ?? [])
        for win in windows where !win.isHidden {
            if Self.e2eViewTreeHasContextMenu(win) {
                return true
            }
        }
        var cur: UIViewController? = self
        while let next = cur?.presentedViewController, !next.isBeingDismissed {
            if let alert = next as? UIAlertController, alert.title == "Multiplayer Protocol" {
                return true
            }
            cur = next
        }
        return false
    }

    func e2eOpenProtocolMenuViaUI() -> Bool {
        guard let cell = e2eFindProtocolMenuCell() else { return false }
        let btn = cell.e2eMenuButton
        let sel = NSSelectorFromString("_presentMenuAtLocation:")
        if let interaction = btn.contextMenuInteraction,
           let m = class_getInstanceMethod(type(of: interaction), sel)
        {
            typealias PresentMenuFn = @convention(c) (AnyObject, Selector, CGPoint) -> Void
            let fn = unsafeBitCast(method_getImplementation(m), to: PresentMenuFn.self)
            fn(interaction, sel, CGPoint(x: btn.bounds.midX, y: btn.bounds.midY))
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak btn] in
            guard let self = self, let btn = btn, !self.e2eIsProtocolMenuVisible() else {
                return
            }
            let sheet = UIAlertController(
                title: "Multiplayer Protocol",
                message: nil,
                preferredStyle: .actionSheet
            )
            sheet.overrideUserInterfaceStyle = .light
            let activeId = self.registry.activeAdapterId
            for desc in self.registry.descriptors {
                let title = (desc.id == activeId)
                    ? "\(desc.displayName) (Selected)"
                    : desc.displayName
                sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                    _ = self?.e2eSelectProtocolViaUI(desc.id)
                })
            }
            if let pop = sheet.popoverPresentationController {
                pop.sourceView = btn
                pop.sourceRect = btn.bounds
                pop.permittedArrowDirections = [.up, .down]
            } else {
                sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            }
            self.present(sheet, animated: false)
        }
        return true
    }

    func e2eDismissProtocolMenuViaUI() {
        if let cell = e2eFindProtocolMenuCell() {
            cell.e2eMenuButton.contextMenuInteraction?.dismissMenu()
        }
        var cur: UIViewController? = self
        while let next = cur?.presentedViewController, !next.isBeingDismissed {
            if let alert = next as? UIAlertController, alert.title == "Multiplayer Protocol" {
                alert.dismiss(animated: false)
                break
            }
            cur = next
        }
    }

    func e2eOpenHTAccountSheetViaUI() -> Bool {
        guard isHTPlatformMode else { return false }
        presentHTAccountSheet()
        return true
    }

    func e2eOpenHTServersSheetViaUI() -> Bool {
        guard isHTPlatformMode else { return false }
        presentHTServersSheet()
        return true
    }

    func e2eOpenHTFriendsSheetViaUI() -> Bool {
        guard isHTPlatformMode else { return false }
        openHTFriendsTapped()
        return true
    }

    func e2eSetHTFiltersViaUI(
        onlyWaiting: Bool?,
        hideUnsupportedMods: Bool?,
        variantRaw: String?,
        categoryRaw: String?,
        partitionId: Int32?,
        clearPartition: Bool
    ) -> Bool {
        guard let service = activeHTService, isHTPlatformMode else { return false }
        var q = service.roomQuery
        if let onlyWaiting = onlyWaiting { q.onlyWaiting = onlyWaiting }
        if let hideUnsupportedMods = hideUnsupportedMods { q.hideUnsupportedMods = hideUnsupportedMods }
        if let variantRaw = variantRaw, let v = RA2HTGameVariant(rawValue: variantRaw) {
            q.variant = v
        }
        if let categoryRaw = categoryRaw, let c = RA2HTRoomCategory(rawValue: categoryRaw) {
            q.category = c
        }
        if clearPartition {
            q.partitionId = nil
        } else if let partitionId = partitionId {
            q.partitionId = partitionId
        }
        service.updateRoomQuery(q)
        rebuildHTSections()
        tableView.reloadData()
        tableView.layoutIfNeeded()
        return true
    }

    func e2eSetHTSearchAndFreezeViaUI(
        searchText: String?,
        frozen: Bool,
        scrollToRoomsSection: Bool
    ) -> Bool {
        guard let service = activeHTService, isHTPlatformMode else { return false }
        if let searchText = searchText {
            htSearchController.searchBar.text = searchText
            var q = service.roomQuery
            q.searchText = searchText
            service.updateRoomQuery(q)
        }
        if frozen {
            htScrollFreeze?.setSearchEditing(true, service: service)
            service.setRoomDirectoryFrozen(true)
            if let freeze = htScrollFreeze {
                _ = freeze.receiveSnapshot(service.roomDirectorySnapshot)
            }
        } else {
            htScrollFreeze?.setSearchEditing(false, service: service)
            htScrollFreeze?.forceUnfreezeForExplicitRefresh(service: service)
            htScrollFreeze?.reset(with: service.roomDirectorySnapshot)
        }
        rebuildHTSections()
        tableView.reloadData()
        tableView.layoutIfNeeded()
        if scrollToRoomsSection,
           let filterSec = htSectionIndex(matching: {
               if case .roomFilters = $0 { return true }
               return false
           }),
           tableView.numberOfSections > filterSec,
           tableView.numberOfRows(inSection: filterSec) > 0
        {
            tableView.scrollToRow(
                at: IndexPath(row: 0, section: filterSec),
                at: .top,
                animated: false
            )
            tableView.layoutIfNeeded()
        } else if !scrollToRoomsSection,
                  tableView.numberOfSections > 0,
                  tableView.numberOfRows(inSection: 0) > 0
        {
            tableView.scrollToRow(
                at: IndexPath(row: 0, section: 0),
                at: .top,
                animated: false
            )
            tableView.layoutIfNeeded()
        }
        return true
    }

    func e2eJoinHTRoomByNumberViaUI(roomNumber: Int32, password: String?) -> Bool {
        guard isHTPlatformMode, !isSubmittingRoomAction else { return false }
        performJoinHTRoomNumber(roomNumber, password: password)
        return true
    }
}
#endif
