import UIKit

/// Level 1 of the unified iPadOS multiplayer interface: pure native Light Grouped Table (`LAN Lobby`).
/// Supports Bonjour + UDP LAN room discovery, one-step local room creation, and direct IP/URL joining
/// (seamlessly connecting to both room-capable LAN hosts and launch-only HTTP/HTTPS Cloud Bridges).
final class RA2LANHallViewController: UITableViewController, UITextFieldDelegate {
    typealias AssetCheckCompletion = ([String]) -> Void

    private enum Section: Int, CaseIterable {
        case playerAndNetwork = 0
        case localRooms = 1
    }

    private static let basicCellId = "RA2HallBasicCell"
    private static let playerNameCellId = "RA2HallPlayerNameCell"
    private static let protocolCellId = "RA2HallProtocolCell"
    private static let roomCellId = "RA2HallDiscoveredRoomCell"

    private let registry: RA2LobbyAdapterRegistry
    private var discoveredRooms: [RA2DiscoveredRoom] = []
    private var localIPSummary: String = ""
    private var isSubmittingRoomAction = false
    private weak var activeNicknameField: UITextField?

    var assetProblemsProvider: (() -> [String])?
    var onRequestAssetCheck: ((AssetCheckCompletion?) -> Void)?

    init(registry: RA2LobbyAdapterRegistry) {
        self.registry = registry
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        title = "LAN Lobby"
        view.backgroundColor = .systemGroupedBackground

        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.basicCellId)
        tableView.register(RA2PlayerNameTableCell.self, forCellReuseIdentifier: Self.playerNameCellId)
        tableView.register(RA2AccessoryControlTableCell.self, forCellReuseIdentifier: Self.protocolCellId)
        tableView.register(RA2DiscoveredRoomTableCell.self, forCellReuseIdentifier: Self.roomCellId)
        tableView.keyboardDismissMode = .onDrag
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52

        let rc = UIRefreshControl()
        rc.addTarget(self, action: #selector(pullToRefreshTriggered), for: .valueChanged)
        refreshControl = rc

        refreshLocalIPSummary()
        configureNavigationItems()
        bindActiveAdapterCallbacks()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshLocalIPSummary()
        configureNavigationItems()
        bindActiveAdapterCallbacks()
        registry.activeAdapter.startDiscovery()
        tableView.reloadData()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        commitNicknameIfEditing()
    }

    func notifyAssetsUpdated() {
        guard isViewLoaded else { return }
        configureNavigationItems()
        tableView.reloadData()
    }

    // MARK: - Navigation Bar & Discovery Wiring

    private func configureNavigationItems() {
        let refreshItem = UIBarButtonItem(
            title: "Refresh",
            style: .plain,
            target: self,
            action: #selector(refreshTapped)
        )
        refreshItem.isEnabled = !isSubmittingRoomAction

        var leftItems: [UIBarButtonItem] = [refreshItem]
        let problems = assetProblemsProvider?() ?? []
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

        let createItem = UIBarButtonItem(
            title: isSubmittingRoomAction ? "Working..." : "Create Room",
            style: .done,
            target: self,
            action: #selector(createRoomTapped)
        )
        createItem.isEnabled = !isSubmittingRoomAction

        let joinItem = UIBarButtonItem(
            title: "Join Address...",
            style: .plain,
            target: self,
            action: #selector(joinAddressTapped)
        )
        joinItem.isEnabled = !isSubmittingRoomAction

        navigationItem.rightBarButtonItems = [createItem, joinItem]
    }

    private func bindActiveAdapterCallbacks() {
        registry.activeAdapter.onDiscoveredRoomsChanged = { [weak self] rooms in
            guard let self = self else { return }
            self.discoveredRooms = rooms
            if self.isViewLoaded {
                self.tableView.reloadSections(IndexSet(integer: Section.localRooms.rawValue), with: .none)
            }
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

    // MARK: - Actions

    @objc private func refreshTapped() {
        commitNicknameIfEditing()
        refreshLocalIPSummary()
        registry.activeAdapter.refreshDiscovery()
        tableView.reloadSections(IndexSet(integer: Section.playerAndNetwork.rawValue), with: .none)
    }

    @objc private func pullToRefreshTriggered() {
        refreshLocalIPSummary()
        registry.activeAdapter.refreshDiscovery()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.refreshControl?.endRefreshing()
            self?.tableView.reloadData()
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

        let alert = UIAlertController(
            title: "Create Room",
            message: "Host a multiplayer room and embedded UDP relay on this iPad.",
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
            tf.placeholder = "Token (Optional)"
            tf.isSecureTextEntry = true
            tf.clearButtonMode = .whileEditing
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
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
            tf.placeholder = "Token (Optional)"
            tf.text = RA2Keychain.readToken() ?? ""
            tf.isSecureTextEntry = true
            tf.clearButtonMode = .whileEditing
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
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
        let alert = UIAlertController(
            title: "Token Required",
            message: "\"\(room.roomName)\" requires an authentication token.",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "Room Token"
            tf.text = RA2Keychain.readToken() ?? ""
            tf.isSecureTextEntry = true
            tf.clearButtonMode = .whileEditing
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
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
        let params = RA2LobbyCreateRoomParams(
            roomName: roomName,
            hostNickname: RA2LobbyPreferences.nickname,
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
                adapter.stopDiscovery()
                let roomVC = RA2RoomViewController(
                    adapter: adapter,
                    initialSnapshot: snapshot,
                    isHost: true
                )
                self.navigationController?.pushViewController(roomVC, animated: true)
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
                adapter.stopDiscovery()
                let roomVC = RA2RoomViewController(
                    adapter: adapter,
                    initialSnapshot: snapshot,
                    isHost: false
                )
                self.navigationController?.pushViewController(roomVC, animated: true)
            case .failure(let err):
                self.presentSimpleAlert(
                    title: "Unable to Join Room",
                    message: err.localizedDescription
                )
            }
        }
    }

    private func setSubmitting(_ busy: Bool) {
        isSubmittingRoomAction = busy
        configureNavigationItems()
    }

    private func buildProtocolMenu() -> UIMenu {
        let activeId = registry.activeAdapterId
        let actions: [UIAction] = registry.descriptors.map { desc in
            let menuTitle = desc.isAvailable ? desc.displayName : "\(desc.displayName) (Coming Soon)"
            let state: UIMenuElement.State = (desc.id == activeId) ? .on : .off
            return UIAction(title: menuTitle, state: state) { [weak self] _ in
                guard let self = self else { return }
                let result = self.registry.selectAdapter(id: desc.id)
                switch result {
                case .success:
                    RA2LobbyPreferences.selectedAdapterId = desc.id
                    self.bindActiveAdapterCallbacks()
                    self.registry.activeAdapter.startDiscovery()
                    self.tableView.reloadData()
                case .failure(let err):
                    self.tableView.reloadSections(IndexSet(integer: Section.playerAndNetwork.rawValue), with: .none)
                    self.presentSimpleAlert(
                        title: "\(desc.displayName) - Coming Soon",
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
        Section.allCases.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard let sec = Section(rawValue: section) else { return nil }
        switch sec {
        case .playerAndNetwork:
            return "PLAYER & NETWORK"
        case .localRooms:
            return "LOCAL NETWORK ROOMS"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard let sec = Section(rawValue: section) else { return nil }
        switch sec {
        case .playerAndNetwork:
            return nil
        case .localRooms:
            return "Tap a discovered LAN room to join immediately, or tap Join by IP Address or URL to connect to a LAN host or an HTTP/HTTPS Cloud Bridge."
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard let sec = Section(rawValue: section) else { return 0 }
        switch sec {
        case .playerAndNetwork:
            return 3
        case .localRooms:
            // Discovered rooms (or 1 searching placeholder row when empty) + 1 bottom "Join by IP Address or URL..." row
            return max(1, discoveredRooms.count) + 1
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let sec = Section(rawValue: indexPath.section) else {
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

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !isSubmittingRoomAction, let sec = Section(rawValue: indexPath.section) else { return }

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

        menuButton.translatesAutoresizingMaskIntoConstraints = false
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .regular)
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

        roomSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        roomSubtitleLabel.font = .systemFont(ofSize: 13, weight: .regular)
        roomSubtitleLabel.textColor = .secondaryLabel

        roomDetailLabel.translatesAutoresizingMaskIntoConstraints = false
        roomDetailLabel.font = .systemFont(ofSize: 15, weight: .regular)
        roomDetailLabel.textColor = .secondaryLabel
        roomDetailLabel.textAlignment = .right
        roomDetailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        roomDetailLabel.setContentHuggingPriority(.required, for: .horizontal)

        let textStack = UIStackView(arrangedSubviews: [roomTitleLabel, roomSubtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.axis = .vertical
        textStack.spacing = 2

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
        return [
            "player_name": activeNicknameField?.text ?? RA2LobbyPreferences.nickname,
            "saved_nickname": RA2LobbyPreferences.nickname,
            "local_ip": localIPSummary,
            "submitting": isSubmittingRoomAction,
            "discovered_rooms": roomsPayload
        ]
    }

    func e2eSetPlayerNameViaUI(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? "Commander" : String(trimmed.prefix(16))
        RA2LobbyPreferences.nickname = effective
        if isViewLoaded {
            tableView.layoutIfNeeded()
            if let field = activeNicknameField {
                field.text = effective
                nicknameEditingChanged(field)
                field.resignFirstResponder()
            }
            tableView.reloadSections(IndexSet(integer: Section.playerAndNetwork.rawValue), with: .none)
            tableView.layoutIfNeeded()
        }
        return RA2LobbyPreferences.nickname
    }

    func e2eRefreshDiscoveryViaUI() {
        refreshTapped()
    }

    func e2eCreateRoomViaUI(roomName: String, httpPort: Int32, token: String) -> Bool {
        guard !isSubmittingRoomAction else { return false }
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
        } else {
            submitBlock()
        }
        return true
    }

    func e2eJoinDiscoveredRoomViaUI(roomName: String?, rowIndex: Int?) -> Bool {
        guard !isSubmittingRoomAction, !discoveredRooms.isEmpty else { return false }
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

        let indexPath = IndexPath(row: targetIdx, section: Section.localRooms.rawValue)
        tableView.scrollToRow(at: indexPath, at: .middle, animated: false)
        tableView.layoutIfNeeded()
        tableView.selectRow(at: indexPath, animated: false, scrollPosition: .none)
        self.tableView(self.tableView, didSelectRowAt: indexPath)
        return true
    }
}
#endif
