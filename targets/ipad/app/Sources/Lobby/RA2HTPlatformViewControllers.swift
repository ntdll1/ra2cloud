import UIKit

// MARK: - Responsive Layout, Safe Modal/Alert Presentation & Keyboard-Safe Scrolling

enum RA2LobbyResponsiveLayout {
    static let compactWidthThreshold: CGFloat = 900.0

    static func usesCompactPhoneLayout(for vc: UIViewController) -> Bool {
        if vc.traitCollection.userInterfaceIdiom == .phone {
            return true
        }
        let viewWidth = vc.viewIfLoaded?.bounds.width ?? 0
        let windowWidth = vc.viewIfLoaded?.window?.bounds.width ?? UIScreen.main.bounds.width
        let effectiveWidth = viewWidth > 0 ? viewWidth : windowWidth
        return effectiveWidth > 0 && effectiveWidth < compactWidthThreshold
    }

    static func usesCompactVerticalBar(for vc: UIViewController) -> Bool {
        if vc.traitCollection.userInterfaceIdiom == .phone {
            return true
        }
        if vc.traitCollection.verticalSizeClass == .compact {
            return true
        }
        let viewHeight = vc.viewIfLoaded?.bounds.height ?? 0
        return viewHeight > 0 && viewHeight < 460.0
    }

    static func topmostPresenter(from base: UIViewController) -> UIViewController {
        var presenter = base
        while let next = presenter.presentedViewController, !next.isBeingDismissed {
            presenter = next
        }
        return presenter
    }

    static func presentLightModalNavigation(
        root: UIViewController,
        from presenter: UIViewController
    ) {
        let nav = UINavigationController(rootViewController: root)
        nav.overrideUserInterfaceStyle = .light
        nav.modalPresentationStyle = (presenter.traitCollection.userInterfaceIdiom == .phone)
            ? .fullScreen
            : .formSheet
        topmostPresenter(from: presenter).present(nav, animated: true)
    }

    static func presentAlertSafely(
        on base: UIViewController,
        title: String,
        message: String,
        replaceExisting: Bool = true
    ) {
        let presenter = topmostPresenter(from: base)
        if presenter is UIAlertController {
            if !replaceExisting {
                return
            }
            presenter.dismiss(animated: false) { [weak base] in
                guard let base = base else { return }
                presentAlertSafely(
                    on: base,
                    title: title,
                    message: message,
                    replaceExisting: false
                )
            }
            return
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.overrideUserInterfaceStyle = .light
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter.present(alert, animated: true)
    }
}

/// Ensures grouped `UITableView` forms remain smoothly scrollable above the iPhone landscape
/// soft keyboard without double-counting `UITableViewController`'s built-in inset adjustments.
final class RA2KeyboardTableInsetObserver {
    private weak var tableView: UITableView?
    private var tokens: [NSObjectProtocol] = []
    private var appliedExtraBottomInset: CGFloat = 0
    private var latestKeyboardScreenFrame: CGRect = .null
    private var isKeyboardHiding = true

    init(tableView: UITableView) {
        self.tableView = tableView
        let nc = NotificationCenter.default
        tokens.append(nc.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleKeyboardNotification(note, hiding: false)
        })
        tokens.append(nc.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleKeyboardNotification(note, hiding: true)
        })
    }

    deinit {
        let nc = NotificationCenter.default
        for token in tokens {
            nc.removeObserver(token)
        }
    }

    private func handleKeyboardNotification(_ note: Notification, hiding: Bool) {
        isKeyboardHiding = hiding
        if let rectVal = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue {
            latestKeyboardScreenFrame = rectVal.cgRectValue
        } else if hiding {
            latestKeyboardScreenFrame = .null
        }
        DispatchQueue.main.async { [weak self] in
            self?.reconcileBottomInsetAndScrollActiveField()
        }
    }

    private func reconcileBottomInsetAndScrollActiveField() {
        guard let tv = tableView else { return }
        let overlap: CGFloat
        if isKeyboardHiding || latestKeyboardScreenFrame.isNull || latestKeyboardScreenFrame.isEmpty {
            overlap = 0
        } else if let window = tv.window {
            let kbInWindow = window.convert(latestKeyboardScreenFrame, from: nil)
            let tvInWindow = tv.convert(tv.bounds, to: window)
            let intersection = tvInWindow.intersection(kbInWindow)
            if intersection.isNull || intersection.height <= 0 {
                overlap = 0
            } else {
                overlap = max(0, tvInWindow.maxY - intersection.minY)
            }
        } else {
            overlap = 0
        }

        let baseAdjustedBottom = max(0, tv.adjustedContentInset.bottom - appliedExtraBottomInset)
        let neededExtra = (overlap > 0) ? max(0, overlap + 12.0 - baseAdjustedBottom) : 0
        let delta = neededExtra - appliedExtraBottomInset
        if abs(delta) > 0.5 {
            tv.contentInset.bottom = max(0, tv.contentInset.bottom + delta)
            tv.verticalScrollIndicatorInsets.bottom = max(0, tv.verticalScrollIndicatorInsets.bottom + delta)
            appliedExtraBottomInset = neededExtra
        }

        if overlap > 0, let responder = Self.findFirstResponder(in: tv) {
            scrollRowVisible(for: responder, animated: true)
        }
    }

    func scrollRowVisible(for responderView: UIView, animated: Bool = true) {
        guard let tv = tableView else { return }
        var current: UIView? = responderView
        while let view = current, !(view is UITableViewCell) {
            current = view.superview
        }
        if let cell = current as? UITableViewCell {
            let pointInTable = tv.convert(CGPoint(x: cell.bounds.midX, y: cell.bounds.midY), from: cell)
            if let indexPath = tv.indexPath(for: cell) ?? tv.indexPathForRow(at: pointInTable),
               tv.numberOfSections > indexPath.section,
               tv.numberOfRows(inSection: indexPath.section) > indexPath.row
            {
                tv.scrollToRow(at: indexPath, at: .middle, animated: animated)
                return
            }
        }
        let targetRect = tv.convert(responderView.bounds, from: responderView).insetBy(dx: 0, dy: -16)
        tv.scrollRectToVisible(targetRect, animated: animated)
    }

    private static func findFirstResponder(in root: UIView) -> UIView? {
        if root.isFirstResponder {
            return root
        }
        for sub in root.subviews {
            if let found = findFirstResponder(in: sub) {
                return found
            }
        }
        return nil
    }
}

/// Pure-light native grouped-table input form sheet used on iPhone / compact landscape screens
/// in place of multi-field `UIAlertController` prompts so fields and submit controls never hide
/// behind the landscape soft keyboard.
final class RA2CompactFormSheetViewController: UITableViewController, UITextFieldDelegate {
    struct FieldSpec {
        var label: String
        var placeholder: String
        var initialText: String = ""
        var isSecureTextEntry: Bool = false
        var keyboardType: UIKeyboardType = .default
        var autocapitalizationType: UITextAutocapitalizationType = .none
    }

    private static let fieldCellId = "RA2CompactFormFieldCell"
    private static let actionCellId = "RA2CompactFormActionCell"

    private let sectionHeaderText: String
    private let footerMessageText: String?
    private let submitButtonTitle: String
    private let fieldSpecs: [FieldSpec]
    private var draftValues: [String]
    private let onSubmitHandler: ([String], RA2CompactFormSheetViewController) -> Void
    private var keyboardInsetObserver: RA2KeyboardTableInsetObserver?
    private var didAutoFocusFirstField = false

    init(
        title: String,
        sectionHeader: String,
        footerMessage: String?,
        submitTitle: String,
        fields: [FieldSpec],
        onSubmit: @escaping ([String], RA2CompactFormSheetViewController) -> Void
    ) {
        self.sectionHeaderText = sectionHeader
        self.footerMessageText = footerMessage
        self.submitButtonTitle = submitTitle
        self.fieldSpecs = fields
        self.draftValues = fields.map { $0.initialText }
        self.onSubmitHandler = onSubmit
        super.init(style: .grouped)
        self.title = title
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        view.backgroundColor = .systemGroupedBackground

        tableView.register(RA2HTTextFieldTableCell.self, forCellReuseIdentifier: Self.fieldCellId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.actionCellId)
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 44

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "Cancel",
            style: .plain,
            target: self,
            action: #selector(cancelTapped)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: submitButtonTitle,
            style: .done,
            target: self,
            action: #selector(submitTapped)
        )

        keyboardInsetObserver = RA2KeyboardTableInsetObserver(tableView: tableView)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !didAutoFocusFirstField, !fieldSpecs.isEmpty {
            didAutoFocusFirstField = true
            focusField(at: 0)
        }
    }

    @objc private func cancelTapped() {
        view.endEditing(true)
        dismiss(animated: true)
    }

    @objc private func submitTapped() {
        view.endEditing(true)
        onSubmitHandler(draftValues, self)
    }

    @objc private func fieldEditingChanged(_ sender: UITextField) {
        let idx = sender.tag
        guard idx >= 0, idx < draftValues.count else { return }
        draftValues[idx] = sender.text ?? ""
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        keyboardInsetObserver?.scrollRowVisible(for: textField, animated: true)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        let idx = textField.tag
        if idx + 1 < fieldSpecs.count {
            focusField(at: idx + 1)
            return false
        }
        textField.resignFirstResponder()
        submitTapped()
        return true
    }

    private func focusField(at row: Int) {
        guard row >= 0, row < fieldSpecs.count else { return }
        let indexPath = IndexPath(row: row, section: 0)
        tableView.scrollToRow(at: indexPath, at: .middle, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self = self,
                  let cell = self.tableView.cellForRow(at: indexPath) as? RA2HTTextFieldTableCell
            else {
                return
            }
            cell.textField.becomeFirstResponder()
        }
    }

    func presentValidationError(title: String, message: String) {
        RA2LobbyResponsiveLayout.presentAlertSafely(on: self, title: title, message: message)
    }

    func completeAndDismiss(_ completion: @escaping () -> Void) {
        view.endEditing(true)
        dismiss(animated: true, completion: completion)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        2
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? sectionHeaderText : nil
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 0 ? footerMessageText : nil
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? fieldSpecs.count : 1
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.fieldCellId, for: indexPath) as! RA2HTTextFieldTableCell
            let spec = fieldSpecs[indexPath.row]
            cell.titleLabel.text = spec.label
            cell.textField.tag = indexPath.row
            cell.textField.placeholder = spec.placeholder
            cell.textField.text = draftValues[indexPath.row]
            cell.textField.isSecureTextEntry = spec.isSecureTextEntry
            cell.textField.keyboardType = spec.keyboardType
            cell.textField.autocapitalizationType = spec.autocapitalizationType
            cell.textField.returnKeyType = (indexPath.row + 1 < fieldSpecs.count) ? .next : .go
            cell.textField.delegate = self
            cell.textField.removeTarget(self, action: #selector(fieldEditingChanged(_:)), for: .editingChanged)
            cell.textField.addTarget(self, action: #selector(fieldEditingChanged(_:)), for: .editingChanged)
            return cell
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: Self.actionCellId, for: indexPath)
        var content = UIListContentConfiguration.cell()
        content.text = submitButtonTitle
        content.textProperties.color = .systemBlue
        content.textProperties.alignment = .center
        cell.contentConfiguration = content
        cell.accessoryType = .none
        cell.selectionStyle = .default
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 0 {
            if let cell = tableView.cellForRow(at: indexPath) as? RA2HTTextFieldTableCell {
                cell.textField.becomeFirstResponder()
            }
        } else {
            submitTapped()
        }
    }
}

// MARK: - Non-Secret UI Convenience Defaults (Never Stores Passwords or Tokens)

enum RA2HTUIPreferences {
    private static let lastUsernameKey = "ra2_ht_last_username"
    private static let rememberKeychainKey = "ra2_ht_remember_keychain"

    static var lastUsername: String {
        get {
            UserDefaults.standard.string(forKey: lastUsernameKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        set {
            UserDefaults.standard.set(
                newValue.trimmingCharacters(in: .whitespacesAndNewlines),
                forKey: lastUsernameKey
            )
        }
    }

    static var rememberInKeychain: Bool {
        get {
            if UserDefaults.standard.object(forKey: rememberKeychainKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: rememberKeychainKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: rememberKeychainKey)
        }
    }
}

// MARK: - Shared Pure-Light Grouped Form Field Cell

final class RA2HTTextFieldTableCell: UITableViewCell {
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
        textField.clearButtonMode = .whileEditing
        textField.autocorrectionType = .no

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

// MARK: - 1. Account Authentication, Initial Nickname Setup & Profile Sheet

final class RA2HTAccountViewController: UITableViewController, UITextFieldDelegate {
    private enum Mode: Equatable {
        case signIn
        case nicknameSetup(uid: Int32)
        case profile(RA2HTUserProfile)
    }

    private static let fieldCellId = "RA2HTAccountFieldCell"
    private static let switchCellId = "RA2HTAccountSwitchCell"
    private static let valueCellId = "RA2HTAccountValueCell"
    private static let actionCellId = "RA2HTAccountActionCell"

    private let service: RA2HTPlatformLobbyService
    private let eventHub: RA2HTPlatformEventHub
    private var listenerToken: UUID?

    private var usernameDraft: String = RA2HTUIPreferences.lastUsername
    private var passwordDraft: String = ""
    private var verifyCodeDraft: String = ""
    private var rememberInKeychainDraft: Bool = RA2HTUIPreferences.rememberInKeychain
    private var nicknameDraft: String = ""
    private var isSubmitting = false
    private var keyboardInsetObserver: RA2KeyboardTableInsetObserver?

    var onAuthenticated: ((RA2HTUserProfile) -> Void)?

    init(
        service: RA2HTPlatformLobbyService,
        eventHub: RA2HTPlatformEventHub
    ) {
        self.service = service
        self.eventHub = eventHub
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        eventHub.removeListener(listenerToken)
    }

    private var currentMode: Mode {
        switch service.connectionPhase {
        case .nicknameSetupRequired(let uid):
            return .nicknameSetup(uid: uid)
        case .authenticated(let profile):
            if profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .nicknameSetup(uid: profile.uid)
            }
            return .profile(profile)
        default:
            return .signIn
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        view.backgroundColor = .systemGroupedBackground

        tableView.register(RA2HTTextFieldTableCell.self, forCellReuseIdentifier: Self.fieldCellId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.switchCellId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.valueCellId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.actionCellId)
        tableView.keyboardDismissMode = .onDrag
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 46
        keyboardInsetObserver = RA2KeyboardTableInsetObserver(tableView: tableView)

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "Done",
            style: .plain,
            target: self,
            action: #selector(doneTapped)
        )

        eventHub.attach(to: service)
        listenerToken = eventHub.addListener(.init(
            onConnectionPhaseChanged: { [weak self] _ in
                guard let self = self, self.isViewLoaded else { return }
                self.updateNavigationTitle()
                self.tableView.reloadData()
            },
            onServerNodesChanged: { [weak self] _, _ in
                guard let self = self, self.isViewLoaded else { return }
                self.tableView.reloadData()
            }
        ))

        updateNavigationTitle()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateNavigationTitle()
    }

    private func updateNavigationTitle() {
        switch currentMode {
        case .signIn:
            title = "HTPlatform Sign In"
        case .nicknameSetup:
            title = "Set Display Nickname"
        case .profile:
            title = "HTPlatform Account"
        }

        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            switch currentMode {
            case .signIn:
                let item = UIBarButtonItem(
                    title: isSubmitting ? "Signing In..." : "Sign In",
                    style: .done,
                    target: self,
                    action: #selector(compactPrimaryBarTapped)
                )
                item.isEnabled = !isSubmitting
                navigationItem.rightBarButtonItem = item
            case .nicknameSetup:
                let item = UIBarButtonItem(
                    title: isSubmitting ? "Saving..." : "Save",
                    style: .done,
                    target: self,
                    action: #selector(compactPrimaryBarTapped)
                )
                item.isEnabled = !isSubmitting
                navigationItem.rightBarButtonItem = item
            case .profile:
                navigationItem.rightBarButtonItem = nil
            }
        } else {
            navigationItem.rightBarButtonItem = nil
        }
    }

    @objc private func compactPrimaryBarTapped() {
        switch currentMode {
        case .signIn:
            performSignIn()
        case .nicknameSetup:
            performSubmitNickname()
        case .profile:
            break
        }
    }

    @objc private func doneTapped() {
        view.endEditing(true)
        dismiss(animated: true)
    }

    @objc private func textFieldEditingChanged(_ sender: UITextField) {
        switch sender.tag {
        case 10:
            usernameDraft = sender.text ?? ""
        case 11:
            passwordDraft = sender.text ?? ""
        case 12:
            verifyCodeDraft = sender.text ?? ""
        case 20:
            nicknameDraft = sender.text ?? ""
        default:
            break
        }
    }

    @objc private func rememberSwitchChanged(_ sender: UISwitch) {
        rememberInKeychainDraft = sender.isOn
        RA2HTUIPreferences.rememberInKeychain = sender.isOn
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        keyboardInsetObserver?.scrollRowVisible(for: textField, animated: true)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if textField.tag == 10 {
            let passwordPath = IndexPath(row: 1, section: 0)
            if tableView.numberOfSections > 0, tableView.numberOfRows(inSection: 0) > 1 {
                tableView.scrollToRow(at: passwordPath, at: .middle, animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    if let cell = self?.tableView.cellForRow(at: passwordPath) as? RA2HTTextFieldTableCell {
                        cell.textField.becomeFirstResponder()
                    }
                }
            }
            return false
        }
        textField.resignFirstResponder()
        if textField.tag == 11 || textField.tag == 12 {
            performSignIn()
        } else if textField.tag == 20 {
            performSubmitNickname()
        }
        return true
    }

    private func performSignIn() {
        guard !isSubmitting else { return }
        view.endEditing(true)

        let cleanUser = usernameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVerify = verifyCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !passwordDraft.isEmpty else {
            presentAlert(title: "Missing Credentials", message: "Enter both your HTPlatform username and password.")
            return
        }

        RA2HTUIPreferences.lastUsername = cleanUser
        RA2HTUIPreferences.rememberInKeychain = rememberInKeychainDraft

        isSubmitting = true
        updateNavigationTitle()
        tableView.reloadData()

        let creds = RA2HTCredentials(
            username: cleanUser,
            password: passwordDraft,
            verificationCode: cleanVerify.isEmpty ? nil : cleanVerify,
            rememberInKeychain: rememberInKeychainDraft
        )
        service.login(with: creds) { [weak self] result in
            guard let self = self else { return }
            self.isSubmitting = false
            switch result {
            case .success(let profile):
                self.passwordDraft = ""
                self.verifyCodeDraft = ""
                self.updateNavigationTitle()
                self.tableView.reloadData()
                if !profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   case .authenticated = self.service.connectionPhase
                {
                    self.onAuthenticated?(profile)
                    self.dismiss(animated: true)
                }
            case .failure(let err):
                self.updateNavigationTitle()
                self.tableView.reloadData()
                self.presentAlert(title: "Unable to Sign In", message: err.localizedDescription)
            }
        }
    }

    private func performSubmitNickname() {
        guard !isSubmitting else { return }
        view.endEditing(true)

        switch RA2HTPlatformPresentation.validateInitialNickname(nicknameDraft) {
        case .failure(let err):
            presentAlert(title: "Invalid Nickname", message: err.localizedDescription)
        case .success(let validNickname):
            isSubmitting = true
            updateNavigationTitle()
            tableView.reloadData()

            service.submitInitialNickname(validNickname) { [weak self] result in
                guard let self = self else { return }
                self.isSubmitting = false
                switch result {
                case .success(let profile):
                    self.updateNavigationTitle()
                    self.tableView.reloadData()
                    self.onAuthenticated?(profile)
                    self.dismiss(animated: true)
                case .failure(let err):
                    self.updateNavigationTitle()
                    self.tableView.reloadData()
                    self.presentAlert(title: "Unable to Set Nickname", message: err.localizedDescription)
                }
            }
        }
    }

    private func performSignOut() {
        guard !isSubmitting else { return }
        if service.isInRoom {
            presentAlert(
                title: "Leave Current Room First",
                message: "Leave or close your active multiplayer room before signing out of HTPlatform."
            )
            return
        }
        isSubmitting = true
        updateNavigationTitle()
        tableView.reloadData()
        service.logout { [weak self] in
            guard let self = self else { return }
            self.isSubmitting = false
            self.passwordDraft = ""
            self.verifyCodeDraft = ""
            self.updateNavigationTitle()
            self.tableView.reloadData()
        }
    }

    private func presentAlert(title: String, message: String) {
        RA2LobbyResponsiveLayout.presentAlertSafely(on: self, title: title, message: message)
    }

    // MARK: - UITableViewDataSource & UITableViewDelegate

    override func numberOfSections(in tableView: UITableView) -> Int {
        2
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch currentMode {
        case .signIn:
            return section == 0 ? "ACCOUNT CREDENTIALS" : "SESSION"
        case .nicknameSetup:
            return section == 0 ? "DISPLAY NICKNAME SETUP" : "ACTIONS"
        case .profile:
            return section == 0 ? "PROFILE SUMMARY" : "SESSION"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch currentMode {
        case .signIn:
            if section == 0 {
                let server = RA2HTPlatformPresentation.activeServerSummary(
                    nodes: service.serverNodes,
                    activeId: service.activeServerId
                )
                let keychainPlatform = (traitCollection.userInterfaceIdiom == .phone) ? "iOS" : "iPadOS"
                return "Target gateway: \(server.title) (\(server.detail)). Passwords and session tokens are stored exclusively in the \(keychainPlatform) Keychain when Remember in Keychain is enabled."
            }
            return nil
        case .nicknameSetup:
            if section == 0 {
                return "First-time HTPlatform accounts must choose a unique display nickname (2-16 characters, no spaces) before entering the lobby."
            }
            return nil
        case .profile(let profile):
            if section == 0, let warning = profile.warningBanner?.trimmingCharacters(in: .whitespacesAndNewlines), !warning.isEmpty {
                return "Platform Conduct Notice: \(warning)"
            }
            return nil
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch currentMode {
        case .signIn:
            return section == 0 ? 4 : 1
        case .nicknameSetup:
            return section == 0 ? 2 : 2
        case .profile:
            return section == 0 ? 5 : 2
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch currentMode {
        case .signIn:
            if indexPath.section == 0 {
                switch indexPath.row {
                case 0:
                    let cell = tableView.dequeueReusableCell(withIdentifier: Self.fieldCellId, for: indexPath) as! RA2HTTextFieldTableCell
                    cell.titleLabel.text = "Username"
                    cell.textField.tag = 10
                    cell.textField.placeholder = "Account Name"
                    cell.textField.text = usernameDraft
                    cell.textField.isSecureTextEntry = false
                    cell.textField.autocapitalizationType = .none
                    cell.textField.keyboardType = .asciiCapable
                    cell.textField.returnKeyType = .next
                    cell.textField.isEnabled = !isSubmitting
                    cell.textField.delegate = self
                    cell.textField.removeTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    cell.textField.addTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    return cell

                case 1:
                    let cell = tableView.dequeueReusableCell(withIdentifier: Self.fieldCellId, for: indexPath) as! RA2HTTextFieldTableCell
                    cell.titleLabel.text = "Password"
                    cell.textField.tag = 11
                    cell.textField.placeholder = "Required"
                    cell.textField.text = passwordDraft
                    cell.textField.isSecureTextEntry = true
                    cell.textField.autocapitalizationType = .none
                    cell.textField.keyboardType = .default
                    cell.textField.returnKeyType = .go
                    cell.textField.isEnabled = !isSubmitting
                    cell.textField.delegate = self
                    cell.textField.removeTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    cell.textField.addTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    return cell

                case 2:
                    let cell = tableView.dequeueReusableCell(withIdentifier: Self.fieldCellId, for: indexPath) as! RA2HTTextFieldTableCell
                    cell.titleLabel.text = "Verification Code"
                    cell.textField.tag = 12
                    cell.textField.placeholder = "Optional"
                    cell.textField.text = verifyCodeDraft
                    cell.textField.isSecureTextEntry = false
                    cell.textField.autocapitalizationType = .none
                    cell.textField.keyboardType = .asciiCapable
                    cell.textField.returnKeyType = .go
                    cell.textField.isEnabled = !isSubmitting
                    cell.textField.delegate = self
                    cell.textField.removeTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    cell.textField.addTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    return cell

                default:
                    let cell = tableView.dequeueReusableCell(withIdentifier: Self.switchCellId, for: indexPath)
                    var content = UIListContentConfiguration.cell()
                    content.text = "Remember in Keychain"
                    cell.contentConfiguration = content
                    cell.selectionStyle = .none
                    let sw = UISwitch()
                    sw.isOn = rememberInKeychainDraft
                    sw.isEnabled = !isSubmitting
                    sw.addTarget(self, action: #selector(rememberSwitchChanged(_:)), for: .valueChanged)
                    cell.accessoryView = sw
                    return cell
                }
            } else {
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.actionCellId, for: indexPath)
                var content = UIListContentConfiguration.cell()
                content.text = isSubmitting ? "Signing In..." : "Sign In"
                content.textProperties.color = isSubmitting ? .secondaryLabel : .systemBlue
                content.textProperties.alignment = .center
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .none
                cell.selectionStyle = isSubmitting ? .none : .default
                return cell
            }

        case .nicknameSetup(let uid):
            if indexPath.section == 0 {
                if indexPath.row == 0 {
                    return makeReadOnlyValueCell(title: "Platform UID", value: "\(uid)", indexPath: indexPath)
                }
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.fieldCellId, for: indexPath) as! RA2HTTextFieldTableCell
                cell.titleLabel.text = "Display Nickname"
                cell.textField.tag = 20
                cell.textField.placeholder = "2-16 chars, no spaces"
                cell.textField.text = nicknameDraft
                cell.textField.isSecureTextEntry = false
                cell.textField.autocapitalizationType = .words
                cell.textField.keyboardType = .default
                cell.textField.returnKeyType = .done
                cell.textField.isEnabled = !isSubmitting
                cell.textField.delegate = self
                cell.textField.removeTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                cell.textField.addTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                return cell
            } else {
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.actionCellId, for: indexPath)
                var content = UIListContentConfiguration.cell()
                if indexPath.row == 0 {
                    content.text = isSubmitting ? "Saving Nickname..." : "Save Nickname & Enter Lobby"
                    content.textProperties.color = isSubmitting ? .secondaryLabel : .systemBlue
                } else {
                    content.text = "Sign Out"
                    content.textProperties.color = isSubmitting ? .secondaryLabel : .systemRed
                }
                content.textProperties.alignment = .center
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .none
                cell.selectionStyle = isSubmitting ? .none : .default
                return cell
            }

        case .profile(let profile):
            if indexPath.section == 0 {
                switch indexPath.row {
                case 0:
                    return makeReadOnlyValueCell(title: "Nickname", value: profile.nickname, indexPath: indexPath)
                case 1:
                    return makeReadOnlyValueCell(title: "Platform UID", value: "\(profile.uid)", indexPath: indexPath)
                case 2:
                    return makeReadOnlyValueCell(title: "Experience", value: "\(profile.experience) EXP", indexPath: indexPath)
                case 3:
                    return makeReadOnlyValueCell(
                        title: "Membership",
                        value: RA2HTPlatformPresentation.membershipSummary(for: profile),
                        indexPath: indexPath
                    )
                default:
                    return makeReadOnlyValueCell(
                        title: "Chat Status",
                        value: profile.isMuted ? "Muted" : "Normal",
                        indexPath: indexPath
                    )
                }
            } else {
                if indexPath.row == 0 {
                    let srv = RA2HTPlatformPresentation.activeServerSummary(
                        nodes: service.serverNodes,
                        activeId: service.activeServerId
                    )
                    return makeReadOnlyValueCell(
                        title: "Active Gateway",
                        value: "\(srv.title) (\(srv.detail))",
                        indexPath: indexPath
                    )
                }
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.actionCellId, for: indexPath)
                var content = UIListContentConfiguration.cell()
                content.text = isSubmitting ? "Signing Out..." : "Sign Out"
                content.textProperties.color = isSubmitting ? .secondaryLabel : .systemRed
                content.textProperties.alignment = .center
                cell.contentConfiguration = content
                cell.accessoryView = nil
                cell.accessoryType = .none
                cell.selectionStyle = isSubmitting ? .none : .default
                return cell
            }
        }
    }

    private func makeReadOnlyValueCell(title: String, value: String, indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: Self.valueCellId, for: indexPath)
        var content = UIListContentConfiguration.valueCell()
        content.text = title
        content.secondaryText = value
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryView = nil
        cell.accessoryType = .none
        cell.selectionStyle = .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !isSubmitting else { return }

        switch currentMode {
        case .signIn:
            if indexPath.section == 0,
               let fieldCell = tableView.cellForRow(at: indexPath) as? RA2HTTextFieldTableCell
            {
                fieldCell.textField.becomeFirstResponder()
            } else if indexPath.section == 1 {
                performSignIn()
            }
        case .nicknameSetup:
            if indexPath.section == 0, indexPath.row == 1,
               let fieldCell = tableView.cellForRow(at: indexPath) as? RA2HTTextFieldTableCell
            {
                fieldCell.textField.becomeFirstResponder()
            } else if indexPath.section == 1 {
                if indexPath.row == 0 {
                    performSubmitNickname()
                } else {
                    performSignOut()
                }
            }
        case .profile:
            if indexPath.section == 1 && indexPath.row == 1 {
                performSignOut()
            }
        }
    }
}

// MARK: - 2. Multi-Server Gateway Latency Probing, Switching & Custom Relay Sheet

final class RA2HTServerListViewController: UITableViewController {
    private static let serverCellId = "RA2HTServerNodeCell"
    private static let actionCellId = "RA2HTServerActionCell"

    private let service: RA2HTPlatformLobbyService
    private let eventHub: RA2HTPlatformEventHub
    private var listenerToken: UUID?
    private var isSwitchingServer = false

    init(
        service: RA2HTPlatformLobbyService,
        eventHub: RA2HTPlatformEventHub
    ) {
        self.service = service
        self.eventHub = eventHub
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        eventHub.removeListener(listenerToken)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        title = "Server Gateways"
        view.backgroundColor = .systemGroupedBackground

        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.serverCellId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.actionCellId)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "Done",
            style: .plain,
            target: self,
            action: #selector(doneTapped)
        )
        configureRightBarItem()

        eventHub.attach(to: service)
        listenerToken = eventHub.addListener(.init(
            onServerNodesChanged: { [weak self] _, _ in
                guard let self = self, self.isViewLoaded else { return }
                self.tableView.reloadData()
            }
        ))

        service.probeServerLatencies()
    }

    private func configureRightBarItem() {
        let probeItem = UIBarButtonItem(
            title: isSwitchingServer ? "Switching..." : "Probe Latency",
            style: .plain,
            target: self,
            action: #selector(probeTapped)
        )
        probeItem.isEnabled = !isSwitchingServer
        navigationItem.rightBarButtonItem = probeItem
    }

    @objc private func doneTapped() {
        dismiss(animated: true)
    }

    @objc private func probeTapped() {
        service.probeServerLatencies()
    }

    private func promptCustomGateway() {
        let existingCustom = service.serverNodes.first(where: { $0.isCustom })
        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Custom Gateway",
                sectionHeader: "CUSTOM GATEWAY OR TCP RELAY",
                footerMessage: "Configure a custom TCP gateway or overseas relay forwarding port 17411.",
                submitTitle: "Save",
                fields: [
                    .init(
                        label: "Display Name",
                        placeholder: "e.g. Overseas Relay",
                        initialText: existingCustom?.displayName ?? "",
                        autocapitalizationType: .words
                    ),
                    .init(
                        label: "Host / IP",
                        placeholder: "Hostname or IPv4",
                        initialText: existingCustom?.host ?? "",
                        keyboardType: .URL
                    ),
                    .init(
                        label: "TCP Port",
                        placeholder: "17411",
                        initialText: existingCustom.map { String($0.port) } ?? "17411",
                        keyboardType: .numbersAndPunctuation
                    )
                ]
            ) { [weak self] values, sheet in
                guard let self = self, values.count >= 3 else { return }
                let result = RA2HTPlatformPresentation.validateCustomServer(
                    id: existingCustom?.id ?? "custom-proxy",
                    displayName: values[0],
                    host: values[1],
                    portText: values[2]
                )
                switch result {
                case .failure(let err):
                    sheet.presentValidationError(title: "Invalid Gateway", message: err.localizedDescription)
                case .success(let node):
                    sheet.completeAndDismiss { [weak self] in
                        guard let self = self else { return }
                        self.service.upsertCustomServer(node)
                        self.service.probeServerLatencies()
                        self.tableView.reloadData()
                    }
                }
            }
            RA2LobbyResponsiveLayout.presentLightModalNavigation(root: form, from: self)
            return
        }

        let alert = UIAlertController(
            title: "Custom Gateway or TCP Relay",
            message: "Configure a custom TCP gateway or overseas relay forwarding port 17411.",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "Display Name (e.g. Overseas Relay)"
            tf.text = existingCustom?.displayName ?? ""
            tf.clearButtonMode = .whileEditing
            tf.autocapitalizationType = .words
        }
        alert.addTextField { tf in
            tf.placeholder = "Hostname or IPv4 Address"
            tf.text = existingCustom?.host ?? ""
            tf.clearButtonMode = .whileEditing
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
            tf.keyboardType = .URL
        }
        alert.addTextField { tf in
            tf.placeholder = "TCP Port (Default 17411)"
            tf.text = existingCustom.map { String($0.port) } ?? "17411"
            tf.clearButtonMode = .whileEditing
            tf.keyboardType = .numberPad
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
            guard let self = self, let fields = alert?.textFields, fields.count >= 3 else { return }
            let result = RA2HTPlatformPresentation.validateCustomServer(
                id: existingCustom?.id ?? "custom-proxy",
                displayName: fields[0].text ?? "",
                host: fields[1].text ?? "",
                portText: fields[2].text ?? ""
            )
            switch result {
            case .failure(let err):
                self.presentSimpleAlert(title: "Invalid Gateway", message: err.localizedDescription)
            case .success(let node):
                self.service.upsertCustomServer(node)
                self.service.probeServerLatencies()
                self.tableView.reloadData()
            }
        })
        present(alert, animated: true)
    }

    private func selectGateway(_ node: RA2HTServerNode) {
        guard !isSwitchingServer else { return }
        if node.id == service.activeServerId {
            return
        }
        if service.isInRoom {
            presentSimpleAlert(
                title: "Leave Current Room First",
                message: "Exit your active room before switching HTPlatform gateways."
            )
            return
        }

        isSwitchingServer = true
        configureRightBarItem()
        tableView.reloadData()

        service.switchServer(serverId: node.id) { [weak self] result in
            guard let self = self else { return }
            self.isSwitchingServer = false
            self.configureRightBarItem()
            self.tableView.reloadData()
            if case .failure(let err) = result {
                self.presentSimpleAlert(title: "Unable to Switch Gateway", message: err.localizedDescription)
            }
        }
    }

    private func presentSimpleAlert(title: String, message: String) {
        RA2LobbyResponsiveLayout.presentAlertSafely(on: self, title: title, message: message)
    }

    // MARK: - UITableViewDataSource & UITableViewDelegate

    override func numberOfSections(in tableView: UITableView) -> Int {
        2
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? "GATEWAY SERVERS" : "CUSTOM PROXY OR RELAY"
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if section == 0 {
            return "Switching gateways gracefully closes the current TCP connection, connects to the selected node, and re-hydrates the room directory."
        }
        return "Add a custom TCP relay endpoint (such as fwd_proxy.py on port 17411) when connecting from outside mainland China."
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? service.serverNodes.count : 1
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.serverCellId, for: indexPath)
            let node = service.serverNodes[indexPath.row]
            let isActive = (node.id == service.activeServerId)

            var content = UIListContentConfiguration.valueCell()
            content.text = node.isCustom ? "\(node.displayName) (Custom)" : node.displayName
            let latency = RA2HTPlatformPresentation.latencyText(for: node.latencyMs)
            content.secondaryText = "\(node.host):\(node.port) · \(latency)"
            if let ms = node.latencyMs, ms < 0 {
                content.secondaryTextProperties.color = .systemRed
            } else {
                content.secondaryTextProperties.color = .secondaryLabel
            }
            cell.contentConfiguration = content
            cell.accessoryType = isActive ? .checkmark : .none
            cell.selectionStyle = isSwitchingServer ? .none : .default
            return cell
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: Self.actionCellId, for: indexPath)
        var content = UIListContentConfiguration.cell()
        content.text = "Add or Update Custom Gateway..."
        content.textProperties.color = isSwitchingServer ? .tertiaryLabel : .systemBlue
        cell.contentConfiguration = content
        cell.accessoryType = .none
        cell.selectionStyle = isSwitchingServer ? .none : .default
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !isSwitchingServer else { return }
        if indexPath.section == 0 {
            let nodes = service.serverNodes
            guard indexPath.row < nodes.count else { return }
            selectGateway(nodes[indexPath.row])
        } else {
            promptCustomGateway()
        }
    }
}

// MARK: - 3. Friends Roster, Presence, Unread Badges & Incoming Room Invites Sheet

final class RA2HTFriendsViewController: UITableViewController {
    private enum SectionKind {
        case pendingInvites([RA2HTRoomInvite])
        case onlineFriends([RA2HTFriend])
        case offlineFriends([RA2HTFriend])
    }

    private static let friendCellId = "RA2HTFriendRowCell"
    private static let inviteCellId = "RA2HTInviteRowCell"
    private static let emptyCellId = "RA2HTFriendEmptyCell"

    private let service: RA2HTPlatformLobbyService
    private let eventHub: RA2HTPlatformEventHub
    private var listenerToken: UUID?
    private var sections: [SectionKind] = []
    private var isPerformingRoomJoin = false

    var onJoinedRoom: ((RA2RoomStateSnapshot) -> Void)?

    init(
        service: RA2HTPlatformLobbyService,
        eventHub: RA2HTPlatformEventHub
    ) {
        self.service = service
        self.eventHub = eventHub
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        eventHub.removeListener(listenerToken)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        title = "Friends & Invites"
        view.backgroundColor = .systemGroupedBackground

        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.friendCellId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.inviteCellId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.emptyCellId)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 54

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "Done",
            style: .plain,
            target: self,
            action: #selector(doneTapped)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Add Friend...",
            style: .plain,
            target: self,
            action: #selector(addFriendTapped)
        )

        eventHub.attach(to: service)
        listenerToken = eventHub.addListener(.init(
            onFriendsChanged: { [weak self] _ in
                self?.reloadSectionsAndTable()
            },
            onChatThreadUpdated: { [weak self] _, _ in
                self?.reloadSectionsAndTable()
            },
            onRoomInviteReceived: { [weak self] _ in
                self?.reloadSectionsAndTable()
            }
        ))

        rebuildSections()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadSectionsAndTable()
    }

    private var localPlayerInWaitingRoom: Bool {
        guard let room = service.currentRoomSnapshot else { return false }
        return room.status == .waiting
    }

    private func rebuildSections() {
        var next: [SectionKind] = []
        let invites = service.pendingInvites
        if !invites.isEmpty {
            next.append(.pendingInvites(invites))
        }
        let partitioned = RA2HTPlatformPresentation.partitionFriends(service.friends)
        next.append(.onlineFriends(partitioned.online))
        if !partitioned.offline.isEmpty {
            next.append(.offlineFriends(partitioned.offline))
        }
        sections = next
    }

    private func reloadSectionsAndTable() {
        rebuildSections()
        if isViewLoaded {
            tableView.reloadData()
        }
    }

    @objc private func doneTapped() {
        dismiss(animated: true)
    }

    @objc private func addFriendTapped() {
        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Add Friend",
                sectionHeader: "ADD HTPLATFORM FRIEND",
                footerMessage: "Enter the exact display nickname of the player you want to add.",
                submitTitle: "Send",
                fields: [
                    .init(label: "Nickname", placeholder: "Player Nickname")
                ]
            ) { [weak self] values, sheet in
                guard let self = self else { return }
                let nick = (values.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !nick.isEmpty else {
                    sheet.presentValidationError(
                        title: "Missing Nickname",
                        message: "Enter a display nickname before sending a friend request."
                    )
                    return
                }
                sheet.completeAndDismiss { [weak self] in
                    guard let self = self else { return }
                    self.service.sendFriendRequest(nickname: nick) { [weak self] result in
                        guard let self = self else { return }
                        switch result {
                        case .success:
                            self.presentSimpleAlert(
                                title: "Friend Request Sent",
                                message: "Sent a friend request to \(nick)."
                            )
                        case .failure(let err):
                            self.presentSimpleAlert(
                                title: "Unable to Add Friend",
                                message: err.localizedDescription
                            )
                        }
                    }
                }
            }
            RA2LobbyResponsiveLayout.presentLightModalNavigation(root: form, from: self)
            return
        }

        let alert = UIAlertController(
            title: "Add HTPlatform Friend",
            message: "Enter the exact display nickname of the player you want to add.",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "Player Nickname"
            tf.clearButtonMode = .whileEditing
            tf.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Send Request", style: .default) { [weak self, weak alert] _ in
            guard let self = self else { return }
            let nick = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            self.service.sendFriendRequest(nickname: nick) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success:
                    self.presentSimpleAlert(
                        title: "Friend Request Sent",
                        message: "Sent a friend request to \(nick)."
                    )
                case .failure(let err):
                    self.presentSimpleAlert(
                        title: "Unable to Add Friend",
                        message: err.localizedDescription
                    )
                }
            }
        })
        present(alert, animated: true)
    }

    private func presentInviteActions(_ invite: RA2HTRoomInvite) {
        let alert = UIAlertController(
            title: "Room Invite (#\(invite.displayRoomNumber))",
            message: "\(invite.senderNickname) invited you to Room #\(invite.displayRoomNumber)\nMap: \(invite.mapName) · \(invite.modeSummary)",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Accept & Join", style: .default) { [weak self] _ in
            self?.confirmAndAcceptInvite(invite, password: nil)
        })
        alert.addAction(UIAlertAction(title: "Join with Password...", style: .default) { [weak self] _ in
            self?.promptPasswordAndAcceptInvite(invite)
        })
        alert.addAction(UIAlertAction(title: "Dismiss Invite", style: .destructive) { [weak self] _ in
            self?.service.dismissRoomInvite(id: invite.id)
            self?.reloadSectionsAndTable()
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func promptPasswordAndAcceptInvite(_ invite: RA2HTRoomInvite) {
        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Room Password",
                sectionHeader: "JOIN ROOM #\(invite.displayRoomNumber)",
                footerMessage: "Enter the password for Room #\(invite.displayRoomNumber).",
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
                    self?.confirmAndAcceptInvite(invite, password: pwd)
                }
            }
            RA2LobbyResponsiveLayout.presentLightModalNavigation(root: form, from: self)
            return
        }

        let alert = UIAlertController(
            title: "Room Password",
            message: "Enter the password for Room #\(invite.displayRoomNumber).",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "Password"
            tf.isSecureTextEntry = true
            tf.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Join", style: .default) { [weak self, weak alert] _ in
            let pwd = alert?.textFields?.first?.text ?? ""
            self?.confirmAndAcceptInvite(invite, password: pwd)
        })
        present(alert, animated: true)
    }

    private func confirmAndAcceptInvite(_ invite: RA2HTRoomInvite, password: String?) {
        guard !isPerformingRoomJoin else { return }
        if service.isInRoom {
            let confirm = UIAlertController(
                title: "Leave Current Room?",
                message: "Leave your current room and join Room #\(invite.displayRoomNumber)?",
                preferredStyle: .alert
            )
            confirm.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            confirm.addAction(UIAlertAction(title: "Leave & Join", style: .default) { [weak self] _ in
                guard let self = self else { return }
                self.service.leaveOrCloseRoom { [weak self] in
                    self?.executeAcceptInvite(invite, password: password)
                }
            })
            present(confirm, animated: true)
            return
        }
        executeAcceptInvite(invite, password: password)
    }

    private func executeAcceptInvite(_ invite: RA2HTRoomInvite, password: String?) {
        isPerformingRoomJoin = true
        service.acceptRoomInvite(invite, password: password) { [weak self] result in
            guard let self = self else { return }
            self.isPerformingRoomJoin = false
            self.reloadSectionsAndTable()
            switch result {
            case .success(let snapshot):
                let callback = self.onJoinedRoom
                self.dismiss(animated: true) {
                    callback?(snapshot)
                }
            case .failure(let err):
                self.presentSimpleAlert(title: "Unable to Join Room", message: err.localizedDescription)
            }
        }
    }

    private func sendRoomInvite(to friend: RA2HTFriend) {
        service.sendRoomInvite(toFriendUid: friend.uid) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.presentSimpleAlert(
                    title: "Invitation Sent",
                    message: "Sent a room invitation to \(RA2HTPlatformPresentation.friendDisplayName(friend))."
                )
            case .failure(let err):
                self.presentSimpleAlert(
                    title: "Unable to Send Invite",
                    message: err.localizedDescription
                )
            }
        }
    }

    private func joinFriendRoom(_ friend: RA2HTFriend) {
        guard !isPerformingRoomJoin, let roomId = friend.currentRoomId, roomId > 0 else { return }
        let runJoin = { [weak self] in
            guard let self = self else { return }
            self.isPerformingRoomJoin = true
            self.service.joinRoomByNumber(roomId, password: nil) { [weak self] result in
                guard let self = self else { return }
                self.isPerformingRoomJoin = false
                switch result {
                case .success(let snap):
                    let callback = self.onJoinedRoom
                    self.dismiss(animated: true) {
                        callback?(snap)
                    }
                case .failure(let err):
                    self.presentSimpleAlert(title: "Unable to Join Friend's Room", message: err.localizedDescription)
                }
            }
        }

        if service.isInRoom {
            let confirm = UIAlertController(
                title: "Leave Current Room?",
                message: "Leave your current room to join \(RA2HTPlatformPresentation.friendDisplayName(friend)) in Room #\(roomId)?",
                preferredStyle: .alert
            )
            confirm.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            confirm.addAction(UIAlertAction(title: "Leave & Join", style: .default) { [weak self] _ in
                self?.service.leaveOrCloseRoom {
                    runJoin()
                }
            })
            present(confirm, animated: true)
        } else {
            runJoin()
        }
    }

    private func confirmDeleteFriend(_ friend: RA2HTFriend) {
        let display = RA2HTPlatformPresentation.friendDisplayName(friend)
        let alert = UIAlertController(
            title: "Remove Friend",
            message: "Remove \(display) from your HTPlatform friend list?",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Remove", style: .destructive) { [weak self] _ in
            self?.service.deleteFriend(uid: friend.uid) { [weak self] result in
                guard let self = self else { return }
                self.reloadSectionsAndTable()
                if case .failure(let err) = result {
                    self.presentSimpleAlert(title: "Unable to Remove Friend", message: err.localizedDescription)
                }
            }
        })
        present(alert, animated: true)
    }

    private func presentSimpleAlert(title: String, message: String) {
        RA2LobbyResponsiveLayout.presentAlertSafely(on: self, title: title, message: message)
    }

    // MARK: - UITableViewDataSource & UITableViewDelegate

    override func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .pendingInvites(let list):
            return "PENDING ROOM INVITES (\(list.count))"
        case .onlineFriends(let list):
            return "ONLINE FRIENDS (\(list.count))"
        case .offlineFriends(let list):
            return "OFFLINE FRIENDS (\(list.count))"
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .pendingInvites(let list):
            return list.count
        case .onlineFriends(let list):
            return max(1, list.count)
        case .offlineFriends(let list):
            return list.count
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch sections[indexPath.section] {
        case .pendingInvites(let invites):
            let invite = invites[indexPath.row]
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.inviteCellId, for: indexPath)
            var content = UIListContentConfiguration.subtitleCell()
            content.text = "Room #\(invite.displayRoomNumber) · From \(invite.senderNickname)"
            content.secondaryText = "Map: \(invite.mapName) · \(invite.modeSummary)"
            content.secondaryTextProperties.color = .secondaryLabel
            cell.contentConfiguration = content
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            return cell

        case .onlineFriends(let friends):
            if friends.isEmpty {
                let cell = tableView.dequeueReusableCell(withIdentifier: Self.emptyCellId, for: indexPath)
                var content = UIListContentConfiguration.subtitleCell()
                content.text = "No Friends Online"
                content.textProperties.color = .secondaryLabel
                content.secondaryText = "Tap Add Friend... in the top-right bar to add players by nickname."
                content.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = content
                cell.accessoryType = .none
                cell.selectionStyle = .none
                return cell
            }
            return configureFriendCell(friends[indexPath.row], at: indexPath)

        case .offlineFriends(let friends):
            return configureFriendCell(friends[indexPath.row], at: indexPath)
        }
    }

    private func configureFriendCell(_ friend: RA2HTFriend, at indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: Self.friendCellId, for: indexPath)
        var content = UIListContentConfiguration.valueCell()
        let display = RA2HTPlatformPresentation.friendDisplayName(friend)
        let sub = RA2HTPlatformPresentation.friendSubtitle(
            friend,
            localPlayerInWaitingRoom: localPlayerInWaitingRoom
        )
        content.textProperties.numberOfLines = 2

        let attributed = NSMutableAttributedString(
            string: display,
            attributes: [
                .font: UIFont.systemFont(ofSize: 16, weight: .medium),
                .foregroundColor: friend.presence == .offline ? UIColor.secondaryLabel : UIColor.label
            ]
        )
        attributed.append(NSAttributedString(
            string: "\n" + sub,
            attributes: [
                .font: UIFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: UIColor.secondaryLabel
            ]
        ))
        content.attributedText = attributed

        if friend.unreadMessageCount > 0 {
            content.secondaryText = "\(friend.unreadMessageCount) Unread"
            content.secondaryTextProperties.color = .systemBlue
            content.secondaryTextProperties.font = .systemFont(ofSize: 14, weight: .semibold)
        } else if localPlayerInWaitingRoom && friend.presence == .inLobby {
            content.secondaryText = "Invite / Chat"
            content.secondaryTextProperties.color = .systemBlue
        } else if !service.isInRoom && friend.presence == .inRoom && (friend.currentRoomId ?? 0) > 0 {
            content.secondaryText = "Join / Chat"
            content.secondaryTextProperties.color = .systemBlue
        } else {
            content.secondaryText = "Chat"
            content.secondaryTextProperties.color = .secondaryLabel
        }

        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch sections[indexPath.section] {
        case .pendingInvites(let invites):
            guard indexPath.row < invites.count else { return }
            presentInviteActions(invites[indexPath.row])
        case .onlineFriends(let list):
            guard indexPath.row < list.count else { return }
            pushChat(for: list[indexPath.row])
        case .offlineFriends(let list):
            guard indexPath.row < list.count else { return }
            pushChat(for: list[indexPath.row])
        }
    }

    override func tableView(
        _ tableView: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        switch sections[indexPath.section] {
        case .pendingInvites(let invites):
            guard indexPath.row < invites.count else { return nil }
            let invite = invites[indexPath.row]
            let dismissAction = UIContextualAction(style: .destructive, title: "Dismiss") { [weak self] _, _, done in
                self?.service.dismissRoomInvite(id: invite.id)
                self?.reloadSectionsAndTable()
                done(true)
            }
            return UISwipeActionsConfiguration(actions: [dismissAction])

        case .onlineFriends(let list):
            guard indexPath.row < list.count else { return nil }
            return makeFriendSwipeActions(list[indexPath.row])

        case .offlineFriends(let list):
            guard indexPath.row < list.count else { return nil }
            return makeFriendSwipeActions(list[indexPath.row])
        }
    }

    private func makeFriendSwipeActions(_ friend: RA2HTFriend) -> UISwipeActionsConfiguration {
        var actions: [UIContextualAction] = []
        let removeAction = UIContextualAction(style: .destructive, title: "Remove") { [weak self] _, _, done in
            done(true)
            self?.confirmDeleteFriend(friend)
        }
        actions.append(removeAction)

        if localPlayerInWaitingRoom && friend.presence == .inLobby {
            let inviteAction = UIContextualAction(style: .normal, title: "Invite") { [weak self] _, _, done in
                done(true)
                self?.sendRoomInvite(to: friend)
            }
            inviteAction.backgroundColor = .systemBlue
            actions.append(inviteAction)
        } else if friend.presence == .inRoom, (friend.currentRoomId ?? 0) > 0 {
            let joinAction = UIContextualAction(style: .normal, title: "Join Room") { [weak self] _, _, done in
                done(true)
                self?.joinFriendRoom(friend)
            }
            joinAction.backgroundColor = .systemBlue
            actions.append(joinAction)
        }

        return UISwipeActionsConfiguration(actions: actions)
    }

    private func pushChat(for friend: RA2HTFriend) {
        let chatVC = RA2HTChatViewController(
            friend: friend,
            service: service,
            eventHub: eventHub,
            onJoinedRoom: { [weak self] snap in
                let callback = self?.onJoinedRoom
                self?.dismiss(animated: true) {
                    callback?(snap)
                }
            }
        )
        navigationController?.pushViewController(chatVC, animated: true)
    }
}

// MARK: - 4. 1-on-1 Private Chat & Room Invite / Follow Controller

final class RA2HTChatViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {
    private enum QuickActionRow {
        case inviteToCurrentRoom
        case joinFriendRoom(Int32)
    }

    private static let actionCellId = "RA2HTChatQuickActionCell"
    private static let messageCellId = "RA2HTChatMessageCell"

    private var friend: RA2HTFriend
    private let service: RA2HTPlatformLobbyService
    private let eventHub: RA2HTPlatformEventHub
    private let onJoinedRoom: ((RA2RoomStateSnapshot) -> Void)?
    private var listenerToken: UUID?

    private var messages: [RA2HTChatMessage] = []
    private var isSending = false

    private let tableView = UITableView(frame: .zero, style: .grouped)
    private let topComposeDivider = UIView()
    private let composeContainer = UIView()
    private let messageField = UITextField()
    private let sendButton = UIButton(type: .system)
    private var composeFieldTopConstraint: NSLayoutConstraint?
    private var composeFieldBottomConstraint: NSLayoutConstraint?
    private var composeFieldMinHeightConstraint: NSLayoutConstraint?

    init(
        friend: RA2HTFriend,
        service: RA2HTPlatformLobbyService,
        eventHub: RA2HTPlatformEventHub,
        onJoinedRoom: ((RA2RoomStateSnapshot) -> Void)?
    ) {
        self.friend = friend
        self.service = service
        self.eventHub = eventHub
        self.onJoinedRoom = onJoinedRoom
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        eventHub.removeListener(listenerToken)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        view.backgroundColor = .systemGroupedBackground

        setupViews()
        refreshFriendMetadataAndMessages(scrollToBottom: true)

        eventHub.attach(to: service)
        listenerToken = eventHub.addListener(.init(
            onFriendsChanged: { [weak self] roster in
                guard let self = self else { return }
                if let updated = roster.first(where: { $0.uid == self.friend.uid }) {
                    self.friend = updated
                    self.updateHeaderAndActionsMenu()
                    self.tableView.reloadData()
                }
            },
            onChatThreadUpdated: { [weak self] uid, thread in
                guard let self = self, uid == self.friend.uid else { return }
                self.messages = thread
                if self.view.window != nil {
                    self.service.markChatThreadRead(friendUid: uid)
                }
                self.tableView.reloadData()
                self.scrollToLatestMessage(animated: true)
            }
        ))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        service.markChatThreadRead(friendUid: friend.uid)
    }

    private func setupViews() {
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 56
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.actionCellId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.messageCellId)

        topComposeDivider.translatesAutoresizingMaskIntoConstraints = false
        topComposeDivider.backgroundColor = .separator

        composeContainer.translatesAutoresizingMaskIntoConstraints = false
        composeContainer.backgroundColor = .secondarySystemGroupedBackground

        messageField.translatesAutoresizingMaskIntoConstraints = false
        messageField.borderStyle = .none
        messageField.font = .systemFont(ofSize: 16, weight: .regular)
        messageField.textColor = .label
        messageField.placeholder = "Write a private message..."
        messageField.returnKeyType = .send
        messageField.clearButtonMode = .whileEditing
        messageField.delegate = self
        messageField.addTarget(self, action: #selector(draftEditingChanged), for: .editingChanged)

        sendButton.translatesAutoresizingMaskIntoConstraints = false
        sendButton.setTitle("Send", for: .normal)
        sendButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        sendButton.isEnabled = false
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        sendButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        sendButton.addTarget(self, action: #selector(sendTapped), for: .touchUpInside)

        view.addSubview(tableView)
        view.addSubview(topComposeDivider)
        view.addSubview(composeContainer)
        composeContainer.addSubview(messageField)
        composeContainer.addSubview(sendButton)

        let hairline = 1.0 / max(traitCollection.displayScale, 2.0)
        let compactBar = RA2LobbyResponsiveLayout.usesCompactVerticalBar(for: self)
        let verticalPad: CGFloat = compactBar ? 6.0 : 10.0
        let fieldMinHeight: CGFloat = compactBar ? 28.0 : 32.0

        let topCon = messageField.topAnchor.constraint(equalTo: composeContainer.topAnchor, constant: verticalPad)
        let bottomCon = messageField.bottomAnchor.constraint(equalTo: composeContainer.bottomAnchor, constant: -verticalPad)
        let heightCon = messageField.heightAnchor.constraint(greaterThanOrEqualToConstant: fieldMinHeight)
        composeFieldTopConstraint = topCon
        composeFieldBottomConstraint = bottomCon
        composeFieldMinHeightConstraint = heightCon

        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: topComposeDivider.topAnchor),

            topComposeDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topComposeDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topComposeDivider.heightAnchor.constraint(equalToConstant: hairline),
            topComposeDivider.bottomAnchor.constraint(equalTo: composeContainer.topAnchor),

            composeContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            composeContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            composeContainer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),

            messageField.leadingAnchor.constraint(equalTo: composeContainer.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            topCon,
            bottomCon,
            heightCon,

            sendButton.leadingAnchor.constraint(equalTo: messageField.trailingAnchor, constant: 12),
            sendButton.trailingAnchor.constraint(equalTo: composeContainer.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            sendButton.centerYAnchor.constraint(equalTo: messageField.centerYAnchor)
        ])
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        let compactBar = RA2LobbyResponsiveLayout.usesCompactVerticalBar(for: self)
        composeFieldTopConstraint?.constant = compactBar ? 6.0 : 10.0
        composeFieldBottomConstraint?.constant = compactBar ? -6.0 : -10.0
        composeFieldMinHeightConstraint?.constant = compactBar ? 28.0 : 32.0
    }

    private func refreshFriendMetadataAndMessages(scrollToBottom: Bool) {
        if let latest = service.friends.first(where: { $0.uid == friend.uid }) {
            friend = latest
        }
        messages = service.chatMessages(forFriendUid: friend.uid)
        service.markChatThreadRead(friendUid: friend.uid)
        updateHeaderAndActionsMenu()
        tableView.reloadData()
        if scrollToBottom {
            scrollToLatestMessage(animated: false)
        }
    }

    private func availableQuickActions() -> [QuickActionRow] {
        var rows: [QuickActionRow] = []
        if let room = service.currentRoomSnapshot, room.status == .waiting, friend.presence == .inLobby {
            rows.append(.inviteToCurrentRoom)
        }
        if friend.presence == .inRoom, let rid = friend.currentRoomId, rid > 0 {
            rows.append(.joinFriendRoom(rid))
        }
        return rows
    }

    private func updateHeaderAndActionsMenu() {
        let display = RA2HTPlatformPresentation.friendDisplayName(friend)
        let presence = RA2HTPlatformPresentation.presenceTitle(friend.presence)
        title = "\(display) · \(presence)"

        var menuItems: [UIAction] = []
        if let room = service.currentRoomSnapshot, room.status == .waiting, friend.presence == .inLobby {
            menuItems.append(UIAction(title: "Invite to Current Room") { [weak self] _ in
                self?.triggerSendInvite()
            })
        }
        if friend.presence == .inRoom, let rid = friend.currentRoomId, rid > 0 {
            menuItems.append(UIAction(title: "Join Room #\(rid)") { [weak self] _ in
                self?.triggerJoinFriendRoom(rid)
            })
        }
        menuItems.append(UIAction(title: "Remove Friend", attributes: .destructive) { [weak self] _ in
            self?.triggerRemoveFriend()
        })

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Actions",
            image: nil,
            primaryAction: nil,
            menu: UIMenu(title: display, children: menuItems)
        )
    }

    @objc private func draftEditingChanged() {
        let trimmed = (messageField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        sendButton.isEnabled = !isSending && !trimmed.isEmpty
    }

    @objc private func sendTapped() {
        guard !isSending else { return }
        let trimmed = (messageField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isSending = true
        sendButton.isEnabled = false
        let uid = friend.uid

        service.sendPrivateMessage(toFriendUid: uid, text: trimmed) { [weak self] result in
            guard let self = self else { return }
            self.isSending = false
            switch result {
            case .success:
                self.messageField.text = ""
                self.draftEditingChanged()
                self.messages = self.service.chatMessages(forFriendUid: uid)
                self.tableView.reloadData()
                self.scrollToLatestMessage(animated: true)
            case .failure(let err):
                self.draftEditingChanged()
                self.presentSimpleAlert(title: "Message Not Sent", message: err.localizedDescription)
            }
        }
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        _ = textField
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.scrollToLatestMessage(animated: true)
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        sendTapped()
        return false
    }

    private func triggerSendInvite() {
        service.sendRoomInvite(toFriendUid: friend.uid) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.presentSimpleAlert(
                    title: "Invitation Sent",
                    message: "Sent a room invitation to \(RA2HTPlatformPresentation.friendDisplayName(self.friend))."
                )
            case .failure(let err):
                self.presentSimpleAlert(title: "Unable to Send Invite", message: err.localizedDescription)
            }
        }
    }

    private func triggerJoinFriendRoom(_ roomNumber: Int32) {
        let runJoin = { [weak self] in
            guard let self = self else { return }
            self.service.joinRoomByNumber(roomNumber, password: nil) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let snap):
                    self.onJoinedRoom?(snap)
                case .failure(let err):
                    self.presentSimpleAlert(title: "Unable to Join Room", message: err.localizedDescription)
                }
            }
        }

        if service.isInRoom {
            let confirm = UIAlertController(
                title: "Leave Current Room?",
                message: "Leave your current room and join Room #\(roomNumber)?",
                preferredStyle: .alert
            )
            confirm.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            confirm.addAction(UIAlertAction(title: "Leave & Join", style: .default) { [weak self] _ in
                self?.service.leaveOrCloseRoom {
                    runJoin()
                }
            })
            present(confirm, animated: true)
        } else {
            runJoin()
        }
    }

    private func triggerRemoveFriend() {
        let display = RA2HTPlatformPresentation.friendDisplayName(friend)
        let alert = UIAlertController(
            title: "Remove Friend",
            message: "Remove \(display) from your HTPlatform friend list?",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Remove", style: .destructive) { [weak self] _ in
            guard let self = self else { return }
            self.service.deleteFriend(uid: self.friend.uid) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success:
                    self.navigationController?.popViewController(animated: true)
                case .failure(let err):
                    self.presentSimpleAlert(title: "Unable to Remove Friend", message: err.localizedDescription)
                }
            }
        })
        present(alert, animated: true)
    }

    private func scrollToLatestMessage(animated: Bool) {
        guard !messages.isEmpty else { return }
        let msgSection = availableQuickActions().isEmpty ? 0 : 1
        guard tableView.numberOfSections > msgSection else { return }
        let count = tableView.numberOfRows(inSection: msgSection)
        guard count > 0 else { return }
        let target = IndexPath(row: count - 1, section: msgSection)
        tableView.scrollToRow(at: target, at: .bottom, animated: animated)
    }

    private func presentSimpleAlert(title: String, message: String) {
        RA2LobbyResponsiveLayout.presentAlertSafely(on: self, title: title, message: message)
    }

    // MARK: - UITableViewDataSource & UITableViewDelegate

    func numberOfSections(in tableView: UITableView) -> Int {
        availableQuickActions().isEmpty ? 1 : 2
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        let actions = availableQuickActions()
        if !actions.isEmpty && section == 0 {
            return "ROOM ACTIONS"
        }
        return "PRIVATE MESSAGES (\(messages.count))"
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        let actions = availableQuickActions()
        if !actions.isEmpty && section == 0 {
            return actions.count
        }
        return max(1, messages.count)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let actions = availableQuickActions()
        if !actions.isEmpty && indexPath.section == 0 {
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.actionCellId, for: indexPath)
            var content = UIListContentConfiguration.cell()
            switch actions[indexPath.row] {
            case .inviteToCurrentRoom:
                let roomId = service.currentRoomSnapshot?.roomId ?? ""
                content.text = roomId.isEmpty
                    ? "Invite \(RA2HTPlatformPresentation.friendDisplayName(friend)) to Current Room"
                    : "Invite \(RA2HTPlatformPresentation.friendDisplayName(friend)) to Room #\(roomId)"
            case .joinFriendRoom(let rid):
                content.text = "Join \(RA2HTPlatformPresentation.friendDisplayName(friend))'s Room (#\(rid))"
            }
            content.textProperties.color = .systemBlue
            cell.contentConfiguration = content
            cell.accessoryType = .none
            cell.selectionStyle = .default
            return cell
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: Self.messageCellId, for: indexPath)
        cell.selectionStyle = .none
        cell.accessoryType = .none

        if messages.isEmpty {
            var content = UIListContentConfiguration.subtitleCell()
            content.text = "No Private Messages Yet"
            content.textProperties.color = .secondaryLabel
            content.secondaryText = "Send a direct 1-on-1 message using the text field below."
            content.secondaryTextProperties.color = .secondaryLabel
            cell.contentConfiguration = content
            return cell
        }

        let msg = messages[indexPath.row]
        let senderName = msg.isOutgoing
            ? "You"
            : RA2HTPlatformPresentation.friendDisplayName(friend)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss"
        let timeText = fmt.string(from: msg.sentAt)

        var content = UIListContentConfiguration.subtitleCell()
        let headerAttr = NSMutableAttributedString(
            string: "\(senderName) · \(timeText)",
            attributes: [
                .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: msg.isOutgoing ? UIColor.systemBlue : UIColor.secondaryLabel
            ]
        )
        content.attributedText = headerAttr
        content.secondaryText = msg.text
        content.secondaryTextProperties.font = .systemFont(ofSize: 16, weight: .regular)
        content.secondaryTextProperties.color = .label
        content.secondaryTextProperties.numberOfLines = 0
        content.textToSecondaryTextVerticalPadding = 4
        cell.contentConfiguration = content
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let actions = availableQuickActions()
        guard !actions.isEmpty && indexPath.section == 0, indexPath.row < actions.count else {
            return
        }
        switch actions[indexPath.row] {
        case .inviteToCurrentRoom:
            triggerSendInvite()
        case .joinFriendRoom(let rid):
            triggerJoinFriendRoom(rid)
        }
    }
}

#if targetEnvironment(simulator)
extension RA2HTAccountViewController {
    func e2eStateSnapshot() -> [String: Any] {
        if isViewLoaded {
            tableView.layoutIfNeeded()
        }
        let modeName: String
        var uidVal = 0
        var nickVal = ""
        var expVal = 0
        switch currentMode {
        case .signIn:
            modeName = "sign_in"
        case .nicknameSetup(let uid):
            modeName = "nickname_setup"
            uidVal = Int(uid)
        case .profile(let prof):
            modeName = "profile"
            uidVal = Int(prof.uid)
            nickVal = prof.nickname
            expVal = Int(prof.experience)
        }
        return [
            "mode": modeName,
            "title": title ?? "",
            "username_draft": usernameDraft,
            "has_password_draft": !passwordDraft.isEmpty,
            "remember_in_keychain": rememberInKeychainDraft,
            "nickname_draft": nicknameDraft,
            "is_submitting": isSubmitting,
            "uid": uidVal,
            "nickname": nickVal,
            "experience": expVal
        ]
    }

    func e2eFillCredentialsViaUI(
        username: String,
        password: String,
        verificationCode: String,
        rememberInKeychain: Bool
    ) {
        usernameDraft = username
        passwordDraft = password
        verifyCodeDraft = verificationCode
        rememberInKeychainDraft = rememberInKeychain
        RA2HTUIPreferences.rememberInKeychain = rememberInKeychain
        if isViewLoaded {
            tableView.reloadData()
            tableView.layoutIfNeeded()
        }
    }

    func e2eSubmitSignInViaUI() -> Bool {
        guard case .signIn = currentMode, !isSubmitting else { return false }
        performSignIn()
        return true
    }

    func e2eSubmitNicknameViaUI(_ nickname: String) -> Bool {
        guard case .nicknameSetup = currentMode, !isSubmitting else { return false }
        nicknameDraft = nickname
        if isViewLoaded {
            tableView.reloadData()
            tableView.layoutIfNeeded()
        }
        performSubmitNickname()
        return true
    }

    func e2eTapDoneViaUI() {
        doneTapped()
    }
}

extension RA2HTServerListViewController {
    func e2eStateSnapshot() -> [String: Any] {
        if isViewLoaded {
            tableView.layoutIfNeeded()
        }
        let nodesPayload: [[String: Any]] = service.serverNodes.map { node in
            [
                "id": node.id,
                "display_name": node.displayName,
                "host": node.host,
                "port": Int(node.port),
                "latency_ms": node.latencyMs as Any,
                "latency_text": RA2HTPlatformPresentation.latencyText(for: node.latencyMs),
                "is_custom": node.isCustom,
                "is_active": node.id == service.activeServerId
            ]
        }
        return [
            "title": title ?? "",
            "active_server_id": service.activeServerId,
            "is_switching": isSwitchingServer,
            "servers": nodesPayload
        ]
    }

    func e2eProbeLatenciesViaUI() {
        probeTapped()
    }

    func e2eAddCustomGatewayViaUI(id: String, displayName: String, host: String, port: Int) -> Bool {
        switch RA2HTPlatformPresentation.validateCustomServer(
            id: id,
            displayName: displayName,
            host: host,
            portText: String(port)
        ) {
        case .failure:
            return false
        case .success(let node):
            service.upsertCustomServer(node)
            service.probeServerLatencies()
            if isViewLoaded {
                tableView.reloadData()
                tableView.layoutIfNeeded()
            }
            return true
        }
    }

    func e2eSwitchGatewayViaUI(serverId: String) -> Bool {
        guard !isSwitchingServer,
              let idx = service.serverNodes.firstIndex(where: { $0.id == serverId })
        else {
            return false
        }
        selectGateway(service.serverNodes[idx])
        return true
    }

    func e2eTapDoneViaUI() {
        doneTapped()
    }
}

extension RA2HTFriendsViewController {
    func e2eStateSnapshot() -> [String: Any] {
        if isViewLoaded {
            tableView.layoutIfNeeded()
        }
        let partitioned = RA2HTPlatformPresentation.partitionFriends(service.friends)
        let friendsPayload: [[String: Any]] = service.friends.map { f in
            [
                "uid": Int(f.uid),
                "nickname": f.nickname,
                "display_name": RA2HTPlatformPresentation.friendDisplayName(f),
                "presence": RA2HTPlatformPresentation.presenceTitle(f.presence),
                "presence_raw": f.presence.rawValue,
                "room_id": f.currentRoomId as Any,
                "unread_count": f.unreadMessageCount
            ]
        }
        let invitesPayload: [[String: Any]] = service.pendingInvites.map { inv in
            [
                "id": inv.id,
                "sender_uid": Int(inv.senderUid),
                "sender_nickname": inv.senderNickname,
                "internal_room_id": Int(inv.internalRoomId),
                "display_room_number": Int(inv.displayRoomNumber),
                "map_name": inv.mapName,
                "mode_summary": inv.modeSummary
            ]
        }
        return [
            "title": title ?? "",
            "in_waiting_room": localPlayerInWaitingRoom,
            "pending_invites_count": service.pendingInvites.count,
            "online_friends_count": partitioned.online.count,
            "offline_friends_count": partitioned.offline.count,
            "friends": friendsPayload,
            "invites": invitesPayload
        ]
    }

    func e2eOpenChatForFriendViaUI(nickname: String) -> Bool {
        let wanted = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return false }
        for (sIdx, sec) in sections.enumerated() {
            switch sec {
            case .onlineFriends(let list), .offlineFriends(let list):
                if let rIdx = list.firstIndex(where: {
                    $0.nickname.caseInsensitiveCompare(wanted) == .orderedSame
                }) {
                    let indexPath = IndexPath(row: rIdx, section: sIdx)
                    tableView.scrollToRow(at: indexPath, at: .middle, animated: false)
                    tableView.layoutIfNeeded()
                    self.tableView(self.tableView, didSelectRowAt: indexPath)
                    return true
                }
            case .pendingInvites:
                continue
            }
        }
        return false
    }

    func e2eSendRoomInviteToFriendViaUI(nickname: String) -> Bool {
        let wanted = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard localPlayerInWaitingRoom,
              let target = service.friends.first(where: {
                  $0.nickname.caseInsensitiveCompare(wanted) == .orderedSame
              })
        else {
            return false
        }
        sendRoomInvite(to: target)
        return true
    }

    func e2eAcceptFirstInviteViaUI(password: String?) -> Bool {
        guard !isPerformingRoomJoin, let first = service.pendingInvites.first else {
            return false
        }
        executeAcceptInvite(first, password: password)
        return true
    }

    func e2eTapDoneViaUI() {
        doneTapped()
    }
}

extension RA2HTChatViewController {
    func e2eStateSnapshot() -> [String: Any] {
        if isViewLoaded {
            tableView.layoutIfNeeded()
        }
        let msgsPayload: [[String: Any]] = messages.map { m in
            [
                "id": m.id,
                "text": m.text,
                "is_outgoing": m.isOutgoing
            ]
        }
        return [
            "title": title ?? "",
            "friend_uid": Int(friend.uid),
            "friend_nickname": friend.nickname,
            "presence": RA2HTPlatformPresentation.presenceTitle(friend.presence),
            "quick_actions_count": availableQuickActions().count,
            "message_count": messages.count,
            "messages": msgsPayload,
            "is_sending": isSending
        ]
    }

    func e2eSendMessageViaUI(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSending, !trimmed.isEmpty else { return false }
        messageField.text = trimmed
        draftEditingChanged()
        sendTapped()
        return true
    }

    func e2ePopBackViaUI() -> Bool {
        guard let nav = navigationController, nav.viewControllers.count > 1 else {
            return false
        }
        nav.popViewController(animated: false)
        return true
    }
}
#endif
