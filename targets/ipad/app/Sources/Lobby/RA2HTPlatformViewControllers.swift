import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Responsive Layout, Safe Modal/Alert Presentation & Account Input State Policy

enum RA2LobbyResponsiveLayout {
    static let compactWidthThreshold: Double = 900.0
    static let compactVerticalHeightThreshold: Double = 460.0

    /// Pure geometry and idiom decision solver shared by UIKit controllers and unit tests.
    /// Ensures iPad `.formSheet` / `.pageSheet` modals (~540 pt sheet width hosted inside a >= 1024 pt
    /// iPad window) are never misclassified as compact iPhone screens, while still activating compact
    /// layout on all iPhones and narrow iPad Split View / Slide Over windows (< 900 pt window width).
    static func resolveUsesCompactPhoneLayout(
        isPhoneIdiom: Bool,
        isPadModalSheet: Bool,
        hostWindowHasCompactHorizontalClass: Bool,
        viewWidth: Double,
        hostWindowWidth: Double,
        hostWindowMaxDimension: Double,
        screenMaxDimension: Double
    ) -> Bool {
        if isPhoneIdiom {
            return true
        }
        if hostWindowHasCompactHorizontalClass && hostWindowWidth > 0 {
            return hostWindowWidth < compactWidthThreshold
        }
        if hostWindowWidth > 0 {
            let effectiveWindowLandscapeWidth = max(hostWindowWidth, hostWindowMaxDimension)
            return effectiveWindowLandscapeWidth < compactWidthThreshold
        }
        if isPadModalSheet {
            return screenMaxDimension > 0 && screenMaxDimension < compactWidthThreshold
        }
        if screenMaxDimension > 0 {
            return screenMaxDimension < compactWidthThreshold
        }
        return viewWidth > 0 && viewWidth < compactWidthThreshold
    }

    static func resolveUsesCompactVerticalBar(
        isPhoneIdiom: Bool,
        hasCompactVerticalSizeClass: Bool,
        isPadModalSheet: Bool,
        viewHeight: Double,
        hostWindowHeight: Double
    ) -> Bool {
        if isPhoneIdiom || hasCompactVerticalSizeClass {
            return true
        }
        if isPadModalSheet {
            let effectiveHostHeight = hostWindowHeight > 0 ? hostWindowHeight : viewHeight
            return effectiveHostHeight > 0 && effectiveHostHeight < compactVerticalHeightThreshold
        }
        let effectiveHeight = viewHeight > 0 ? viewHeight : hostWindowHeight
        return effectiveHeight > 0 && effectiveHeight < compactVerticalHeightThreshold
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

// MARK: - Deterministic Account Form Reload Policy & Visible-Field Draft Harvester

enum RA2HTAccountViewMode: Equatable {
    case signIn
    case nicknameSetup(uid: Int32)
    case profile(RA2HTUserProfile)

    var isTextEntryMode: Bool {
        switch self {
        case .signIn, .nicknameSetup:
            return true
        case .profile:
            return false
        }
    }

    static func resolve(from phase: RA2HTConnectionPhase) -> RA2HTAccountViewMode {
        switch phase {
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

    static func actionForExternalEvent(
        renderedMode: RA2HTAccountViewMode,
        latestPhase: RA2HTConnectionPhase
    ) -> RA2HTAccountExternalEventAction {
        let nextMode = resolve(from: latestPhase)
        switch (renderedMode, nextMode) {
        case (.signIn, .signIn):
            return .updateChromeAndFooterOnly
        case (.nicknameSetup(let oldUid), .nicknameSetup(let newUid)):
            if oldUid == newUid {
                return .updateChromeAndFooterOnly
            }
            return .updateReadOnlyUIDAndFooterOnly(uid: newUid)
        case (.profile, .profile(let nextProfile)):
            return .reloadTableForModeTransition(.profile(nextProfile))
        default:
            return .reloadTableForModeTransition(nextMode)
        }
    }
}

enum RA2HTAccountExternalEventAction: Equatable {
    /// Background gateway RTT probes or unauthenticated phase updates arrived while the user is in
    /// `.signIn` or `.nicknameSetup`: update title/footer only and NEVER call `tableView.reloadData()`.
    case updateChromeAndFooterOnly
    /// Only the read-only UID summary row changed while in `.nicknameSetup`; keep the nickname text cell untouched.
    case updateReadOnlyUIDAndFooterOnly(uid: Int32)
    /// Structural transition across modes (or read-only `.profile` refresh with zero active input fields).
    case reloadTableForModeTransition(RA2HTAccountViewMode)
}

struct RA2HTAccountFormDrafts: Equatable {
    static let usernameFieldTag = 10
    static let passwordFieldTag = 11
    static let verificationCodeFieldTag = 12
    static let nicknameFieldTag = 20

    var username: String
    var password: String = ""
    var verificationCode: String = ""
    var rememberInKeychain: Bool
    var nickname: String = ""
    var isPasswordVisible: Bool = false

    init(
        username: String = RA2HTUIPreferences.lastUsername,
        password: String = "",
        verificationCode: String = "",
        rememberInKeychain: Bool = RA2HTUIPreferences.rememberInKeychain,
        nickname: String = "",
        isPasswordVisible: Bool = false
    ) {
        self.username = username
        self.password = password
        self.verificationCode = verificationCode
        self.rememberInKeychain = rememberInKeychain
        self.nickname = nickname
        self.isPasswordVisible = isPasswordVisible
    }

    var passwordFieldIsSecure: Bool {
        !isPasswordVisible
    }

    var passwordToggleButtonTitle: String {
        isPasswordVisible ? "Hide" : "Show"
    }

    var passwordToggleAccessibilityLabel: String {
        isPasswordVisible ? "Hide Password" : "Show Password"
    }

    mutating func applyFieldText(tag: Int, text: String) {
        switch tag {
        case Self.usernameFieldTag:
            username = text
        case Self.passwordFieldTag:
            password = text
        case Self.verificationCodeFieldTag:
            verificationCode = text
        case Self.nicknameFieldTag:
            nickname = text
        default:
            break
        }
    }

    func acceptsFieldTag(_ tag: Int, in mode: RA2HTAccountViewMode) -> Bool {
        switch mode {
        case .signIn:
            return tag == Self.usernameFieldTag
                || tag == Self.passwordFieldTag
                || tag == Self.verificationCodeFieldTag
        case .nicknameSetup:
            return tag == Self.nicknameFieldTag
        case .profile:
            return false
        }
    }

    mutating func harvestVisibleFields(
        _ pairs: [(tag: Int, text: String)],
        in mode: RA2HTAccountViewMode
    ) {
        for pair in pairs where acceptsFieldTag(pair.tag, in: mode) {
            applyFieldText(tag: pair.tag, text: pair.text)
        }
    }

    mutating func togglePasswordVisibility(
        livePasswordFieldText: String?
    ) -> (isSecure: Bool, buttonTitle: String, accessibilityLabel: String, preservedText: String) {
        if let live = livePasswordFieldText {
            password = live
        }
        isPasswordVisible.toggle()
        return (
            isSecure: passwordFieldIsSecure,
            buttonTitle: passwordToggleButtonTitle,
            accessibilityLabel: passwordToggleAccessibilityLabel,
            preservedText: password
        )
    }

    mutating func clearSensitiveFieldsAfterAuthOrLogout() {
        password = ""
        verificationCode = ""
        isPasswordVisible = false
    }

    static func initialDrafts(
        savedCredentials: RA2HTCredentials?,
        fallbackUsername: String = RA2HTUIPreferences.lastUsername,
        fallbackRememberInKeychain: Bool = RA2HTUIPreferences.rememberInKeychain
    ) -> RA2HTAccountFormDrafts {
        let cleanFallbackUser = fallbackUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if let saved = savedCredentials {
            let cleanSavedUser = saved.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveUser = cleanSavedUser.isEmpty ? cleanFallbackUser : cleanSavedUser
            let shouldRemember = saved.rememberInKeychain
            return RA2HTAccountFormDrafts(
                username: effectiveUser,
                password: shouldRemember ? saved.password : "",
                verificationCode: "",
                rememberInKeychain: shouldRemember,
                nickname: "",
                isPasswordVisible: false
            )
        }
        return RA2HTAccountFormDrafts(
            username: cleanFallbackUser,
            password: "",
            verificationCode: "",
            rememberInKeychain: fallbackRememberInKeychain,
            nickname: "",
            isPasswordVisible: false
        )
    }

    /// Hydrates sign-in fields from persisted credentials when entering `.signIn` without
    /// clobbering any non-empty draft text the user has already edited in the active session.
    mutating func prefillFromSavedCredentialsIfNeeded(
        _ savedCredentials: RA2HTCredentials?,
        forceOverwrite: Bool = false
    ) {
        guard let saved = savedCredentials else { return }
        let cleanSavedUser = saved.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentTrimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)

        if forceOverwrite || currentTrimmedUser.isEmpty {
            if !cleanSavedUser.isEmpty {
                username = cleanSavedUser
            }
        }

        let updatedTrimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let userMatchesSaved = cleanSavedUser.isEmpty
            || updatedTrimmedUser.isEmpty
            || (updatedTrimmedUser.caseInsensitiveCompare(cleanSavedUser) == .orderedSame)

        if forceOverwrite || (password.isEmpty && userMatchesSaved) {
            if saved.rememberInKeychain && !saved.password.isEmpty {
                password = saved.password
            } else if forceOverwrite {
                password = ""
            }
            rememberInKeychain = saved.rememberInKeychain
        }
    }
}

#if canImport(UIKit)

extension RA2LobbyResponsiveLayout {
    private static func resolveHostWindow(for vc: UIViewController) -> UIWindow? {
        if let win = vc.viewIfLoaded?.window {
            return win
        }
        if let navWin = vc.navigationController?.viewIfLoaded?.window {
            return navWin
        }
        if let presWin = vc.presentingViewController?.viewIfLoaded?.window {
            return presWin
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            if let keyWin = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first {
                return keyWin
            }
        }
        return nil
    }

    static func isPresentedInPadModalSheet(_ vc: UIViewController) -> Bool {
        guard vc.traitCollection.userInterfaceIdiom == .pad else { return false }
        var cursor: UIViewController? = vc
        while let current = cursor {
            let style = current.modalPresentationStyle
            if style == .formSheet || style == .pageSheet || style == .popover {
                return true
            }
            if current.presentingViewController != nil && style != .fullScreen && style != .overFullScreen {
                return true
            }
            if let nav = current.navigationController, nav !== current {
                cursor = nav
            } else {
                cursor = current.parent
            }
        }
        return false
    }

    static func usesCompactPhoneLayout(for vc: UIViewController) -> Bool {
        let isPhone = (vc.traitCollection.userInterfaceIdiom == .phone)
        let padModalSheet = isPresentedInPadModalSheet(vc)
        let hostWindow = resolveHostWindow(for: vc)
        let winBounds = hostWindow?.bounds ?? .zero
        let hostWinCompactH = (hostWindow?.traitCollection.horizontalSizeClass == .compact)
        let viewWidth = Double(vc.viewIfLoaded?.bounds.width ?? 0)
        let screenBounds = UIScreen.main.bounds
        let screenMax = Double(max(screenBounds.width, screenBounds.height))
        return resolveUsesCompactPhoneLayout(
            isPhoneIdiom: isPhone,
            isPadModalSheet: padModalSheet,
            hostWindowHasCompactHorizontalClass: hostWinCompactH,
            viewWidth: viewWidth,
            hostWindowWidth: Double(winBounds.width),
            hostWindowMaxDimension: Double(max(winBounds.width, winBounds.height)),
            screenMaxDimension: screenMax
        )
    }

    static func usesCompactVerticalBar(for vc: UIViewController) -> Bool {
        let isPhone = (vc.traitCollection.userInterfaceIdiom == .phone)
        let padModalSheet = isPresentedInPadModalSheet(vc)
        let compactVClass = (!padModalSheet && vc.traitCollection.verticalSizeClass == .compact)
        let viewHeight = Double(vc.viewIfLoaded?.bounds.height ?? 0)
        let hostWindowHeight = Double(resolveHostWindow(for: vc)?.bounds.height ?? 0)
        return resolveUsesCompactVerticalBar(
            isPhoneIdiom: isPhone,
            hasCompactVerticalSizeClass: compactVClass,
            isPadModalSheet: padModalSheet,
            viewHeight: viewHeight,
            hostWindowHeight: hostWindowHeight
        )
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

    static func configureAlertSecureTextField(
        _ tf: UITextField,
        placeholder: String,
        initialText: String = ""
    ) {
        tf.isSecureTextEntry = true
        tf.clearsOnBeginEditing = false
        tf.clearsOnInsertion = false
        tf.clearButtonMode = .whileEditing
        tf.autocapitalizationType = .none
        tf.autocorrectionType = .no
        tf.spellCheckingType = .no
        tf.smartQuotesType = .no
        tf.smartDashesType = .no
        tf.smartInsertDeleteType = .no
        tf.keyboardType = .asciiCapable
        tf.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: UIColor.placeholderText]
        )
        if !initialText.isEmpty {
            tf.text = initialText
        }
        tf.clearsOnBeginEditing = false
        tf.clearsOnInsertion = false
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
    private static let secureFieldCellId = "RA2CompactFormSecureFieldCell"
    private static let actionCellId = "RA2CompactFormActionCell"

    private let sectionHeaderText: String
    private let footerMessageText: String?
    private let submitButtonTitle: String
    private let fieldSpecs: [FieldSpec]
    private var draftValues: [String]
    private var revealedSecureFieldRows: Set<Int> = []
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
        tableView.register(RA2HTTextFieldTableCell.self, forCellReuseIdentifier: Self.secureFieldCellId)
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

    private func syncDraftsFromVisibleTextFields() {
        guard isViewLoaded else { return }
        for cell in tableView.visibleCells {
            if let fieldCell = cell as? RA2HTTextFieldTableCell {
                let idx = fieldCell.textField.tag
                if idx >= 0, idx < draftValues.count {
                    draftValues[idx] = fieldCell.textField.text ?? ""
                }
            }
        }
        for idx in 0..<fieldSpecs.count {
            if let fieldCell = tableView.cellForRow(at: IndexPath(row: idx, section: 0)) as? RA2HTTextFieldTableCell {
                draftValues[idx] = fieldCell.textField.text ?? ""
            }
        }
    }

    @objc private func submitTapped() {
        syncDraftsFromVisibleTextFields()
        view.endEditing(true)
        onSubmitHandler(draftValues, self)
    }

    @objc private func fieldEditingChanged(_ sender: UITextField) {
        let idx = sender.tag
        guard idx >= 0, idx < draftValues.count else { return }
        draftValues[idx] = sender.text ?? ""
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        textField.clearsOnBeginEditing = false
        textField.clearsOnInsertion = false
        keyboardInsetObserver?.scrollRowVisible(for: textField, animated: true)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        let idx = textField.tag
        guard idx >= 0, idx < draftValues.count else { return }
        draftValues[idx] = textField.text ?? ""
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

    override func tableView(
        _ tableView: UITableView,
        didEndDisplaying cell: UITableViewCell,
        forRowAt indexPath: IndexPath
    ) {
        guard indexPath.section == 0,
              let fieldCell = cell as? RA2HTTextFieldTableCell
        else {
            return
        }
        let idx = fieldCell.textField.tag
        if idx >= 0, idx < draftValues.count {
            draftValues[idx] = fieldCell.textField.text ?? ""
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            let row = indexPath.row
            let spec = fieldSpecs[row]
            let reuseId = spec.isSecureTextEntry ? Self.secureFieldCellId : Self.fieldCellId
            let cell = tableView.dequeueReusableCell(withIdentifier: reuseId, for: indexPath) as! RA2HTTextFieldTableCell
            cell.titleLabel.text = spec.label
            cell.textField.tag = row
            let returnKey: UIReturnKeyType = (row + 1 < fieldSpecs.count) ? .next : .go
            if spec.isSecureTextEntry {
                let isVisible = revealedSecureFieldRows.contains(row)
                cell.configureAsPasswordField(
                    text: draftValues[row],
                    placeholder: spec.placeholder,
                    isPasswordVisible: isVisible,
                    isEnabled: true,
                    returnKeyType: returnKey
                ) { [weak self, weak cell] in
                    guard let self = self, let cell = cell else { return }
                    let liveText = cell.textField.text ?? self.draftValues[row]
                    self.draftValues[row] = liveText
                    if self.revealedSecureFieldRows.contains(row) {
                        self.revealedSecureFieldRows.remove(row)
                    } else {
                        self.revealedSecureFieldRows.insert(row)
                    }
                    let nowVisible = self.revealedSecureFieldRows.contains(row)
                    cell.applyPasswordVisibilityChange(
                        isPasswordVisible: nowVisible,
                        preservedText: liveText,
                        placeholder: spec.placeholder,
                        isEnabled: true
                    )
                    self.draftValues[row] = liveText
                }
            } else {
                cell.configureAsStandardField(
                    text: draftValues[row],
                    placeholder: spec.placeholder,
                    keyboardType: spec.keyboardType,
                    autocapitalizationType: spec.autocapitalizationType,
                    textContentType: nil,
                    returnKeyType: returnKey,
                    isEnabled: true
                )
            }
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

// MARK: - Shared Pure-Light Grouped Form Field Cell

final class RA2HTTextFieldTableCell: UITableViewCell {
    let titleLabel = UILabel()
    let textField = UITextField()
    let trailingActionButton = UIButton(type: .system)
    private let trailingStack = UIStackView()
    private var onTrailingAction: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        overrideUserInterfaceStyle = .light
        selectionStyle = .none

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel.textColor = .label
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        textField.borderStyle = .none
        textField.font = .systemFont(ofSize: 17, weight: .regular)
        textField.textColor = .label
        textField.textAlignment = .right
        textField.clearButtonMode = .whileEditing
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.smartQuotesType = .no
        textField.smartDashesType = .no
        textField.smartInsertDeleteType = .no
        textField.clearsOnBeginEditing = false
        textField.clearsOnInsertion = false
        textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        trailingActionButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        trailingActionButton.setTitleColor(.systemBlue, for: .normal)
        trailingActionButton.setTitleColor(.tertiaryLabel, for: .disabled)
        trailingActionButton.setContentHuggingPriority(.required, for: .horizontal)
        trailingActionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingActionButton.isHidden = true
        trailingActionButton.addTarget(self, action: #selector(trailingActionTapped), for: .touchUpInside)

        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.axis = .horizontal
        trailingStack.alignment = .center
        trailingStack.distribution = .fill
        trailingStack.spacing = 10
        trailingStack.addArrangedSubview(textField)
        trailingStack.addArrangedSubview(trailingActionButton)

        contentView.addSubview(titleLabel)
        contentView.addSubview(trailingStack)

        let guide = contentView.layoutMarginsGuide
        let minHeight = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        minHeight.priority = .defaultHigh

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            titleLabel.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 12),
            titleLabel.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -12),

            trailingStack.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 16),
            trailingStack.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            trailingStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            trailingStack.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 6),
            trailingStack.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -6),

            textField.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            trailingActionButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            minHeight
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearTrailingAction()
    }

    @objc private func trailingActionTapped() {
        onTrailingAction?()
    }

    func setTrailingAction(
        title: String,
        accessibilityLabel: String,
        isEnabled: Bool,
        handler: @escaping () -> Void
    ) {
        onTrailingAction = handler
        trailingActionButton.setTitle(title, for: .normal)
        trailingActionButton.accessibilityLabel = accessibilityLabel
        trailingActionButton.isEnabled = isEnabled
        trailingActionButton.isHidden = false
    }

    func clearTrailingAction() {
        onTrailingAction = nil
        trailingActionButton.isHidden = true
        trailingActionButton.setTitle(nil, for: .normal)
        trailingActionButton.accessibilityLabel = nil
    }

    private func applyStyledPlaceholder(_ placeholder: String) {
        textField.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: UIColor.placeholderText,
                .font: UIFont.systemFont(ofSize: 17, weight: .regular)
            ]
        )
    }

    func configureAsStandardField(
        text: String,
        placeholder: String,
        keyboardType: UIKeyboardType,
        autocapitalizationType: UITextAutocapitalizationType,
        textContentType: UITextContentType?,
        returnKeyType: UIReturnKeyType,
        isEnabled: Bool
    ) {
        if textField.isSecureTextEntry {
            textField.isSecureTextEntry = false
        }
        clearTrailingAction()
        textField.clearButtonMode = .whileEditing
        textField.clearsOnBeginEditing = false
        textField.clearsOnInsertion = false
        textField.autocapitalizationType = autocapitalizationType
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.smartQuotesType = .no
        textField.smartDashesType = .no
        textField.smartInsertDeleteType = .no
        textField.keyboardType = keyboardType
        textField.textContentType = textContentType
        textField.returnKeyType = returnKeyType
        textField.isEnabled = isEnabled
        applyStyledPlaceholder(placeholder)
        if textField.text != text {
            textField.text = text
        }
        textField.clearsOnBeginEditing = false
        textField.clearsOnInsertion = false
    }

    /// Configures a dedicated password cell by setting `isSecureTextEntry` and input traits
    /// BEFORE assigning `attributedPlaceholder` and `text`, preventing blank password rendering
    /// and subsequent-keystroke text clearing on iOS/iPadOS.
    func configureAsPasswordField(
        text: String,
        placeholder: String,
        isPasswordVisible: Bool,
        isEnabled: Bool,
        returnKeyType: UIReturnKeyType,
        onToggleVisibility: @escaping () -> Void
    ) {
        let wantSecure = !isPasswordVisible
        if textField.isSecureTextEntry != wantSecure {
            textField.isSecureTextEntry = wantSecure
        }
        textField.clearButtonMode = .never
        textField.clearsOnBeginEditing = false
        textField.clearsOnInsertion = false
        textField.autocapitalizationType = .none
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.smartQuotesType = .no
        textField.smartDashesType = .no
        textField.smartInsertDeleteType = .no
        textField.keyboardType = .asciiCapable
        textField.textContentType = .password
        textField.returnKeyType = returnKeyType
        textField.isEnabled = isEnabled
        applyStyledPlaceholder(placeholder)
        if textField.text != text {
            textField.text = text
        }
        textField.clearsOnBeginEditing = false
        textField.clearsOnInsertion = false
        textField.setNeedsLayout()

        setTrailingAction(
            title: isPasswordVisible ? "Hide" : "Show",
            accessibilityLabel: isPasswordVisible ? "Hide Password" : "Show Password",
            isEnabled: isEnabled,
            handler: onToggleVisibility
        )
    }

    func applyPasswordVisibilityChange(
        isPasswordVisible: Bool,
        preservedText: String,
        placeholder: String,
        isEnabled: Bool
    ) {
        let wasFirstResponder = textField.isFirstResponder
        textField.isSecureTextEntry = !isPasswordVisible
        textField.clearsOnBeginEditing = false
        textField.clearsOnInsertion = false
        applyStyledPlaceholder(placeholder)
        if wasFirstResponder {
            textField.text = ""
            if !preservedText.isEmpty {
                textField.insertText(preservedText)
            }
        } else {
            textField.text = preservedText
        }
        textField.clearsOnBeginEditing = false
        textField.clearsOnInsertion = false
        textField.setNeedsLayout()

        trailingActionButton.setTitle(isPasswordVisible ? "Hide" : "Show", for: .normal)
        trailingActionButton.accessibilityLabel = isPasswordVisible ? "Hide Password" : "Show Password"
        trailingActionButton.isEnabled = isEnabled
    }
}

// MARK: - 1. Account Authentication, Initial Nickname Setup & Profile Sheet

final class RA2HTAccountViewController: UITableViewController, UITextFieldDelegate {
    private static let fieldCellId = "RA2HTAccountFieldCell"
    private static let secureFieldCellId = "RA2HTAccountSecureFieldCell"
    private static let switchCellId = "RA2HTAccountSwitchCell"
    private static let valueCellId = "RA2HTAccountValueCell"
    private static let actionCellId = "RA2HTAccountActionCell"

    private let service: RA2HTPlatformLobbyService
    private let eventHub: RA2HTPlatformEventHub
    private var listenerToken: UUID?

    private var drafts: RA2HTAccountFormDrafts
    private var renderedMode: RA2HTAccountViewMode = .signIn
    private var didHydrateInitialSignInCredentials = false
    private var isSubmitting = false
    private var isPerformingTableReload = false
    private(set) var tableReloadCount = 0
    private var keyboardInsetObserver: RA2KeyboardTableInsetObserver?

    var onAuthenticated: ((RA2HTUserProfile) -> Void)?

    init(
        service: RA2HTPlatformLobbyService,
        eventHub: RA2HTPlatformEventHub
    ) {
        self.service = service
        self.eventHub = eventHub
        let initialSaved = service.readSavedCredentials()
        self.drafts = RA2HTAccountFormDrafts.initialDrafts(savedCredentials: initialSaved)
        if let saved = initialSaved {
            let cleanSavedUser = saved.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanSavedUser.isEmpty && RA2HTUIPreferences.lastUsername.isEmpty {
                RA2HTUIPreferences.lastUsername = cleanSavedUser
            }
            if saved.rememberInKeychain && !saved.password.isEmpty {
                RA2HTUIPreferences.rememberInKeychain = true
            }
            self.didHydrateInitialSignInCredentials = true
        }
        self.renderedMode = RA2HTAccountViewMode.resolve(from: service.connectionPhase)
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
        view.backgroundColor = .systemGroupedBackground
        renderedMode = RA2HTAccountViewMode.resolve(from: service.connectionPhase)
        if case .signIn = renderedMode, !didHydrateInitialSignInCredentials {
            hydrateSignInDraftsFromSavedCredentials(forceOverwrite: false)
            didHydrateInitialSignInCredentials = true
        }

        tableView.register(RA2HTTextFieldTableCell.self, forCellReuseIdentifier: Self.fieldCellId)
        tableView.register(RA2HTTextFieldTableCell.self, forCellReuseIdentifier: Self.secureFieldCellId)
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
            onConnectionPhaseChanged: { [weak self] phase in
                self?.handleExternalPhaseOrServerEvent(latestPhase: phase)
            },
            onServerNodesChanged: { [weak self] _, _ in
                guard let self = self else { return }
                self.handleExternalPhaseOrServerEvent(latestPhase: self.service.connectionPhase)
            }
        ))

        updateNavigationTitle()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateNavigationTitle()
        updateSectionZeroFooterInPlace()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateNavigationTitle()
    }

    private func reloadAccountTable() {
        tableReloadCount += 1
        isPerformingTableReload = true
        tableView.reloadData()
        isPerformingTableReload = false
    }

    private func handleExternalPhaseOrServerEvent(latestPhase: RA2HTConnectionPhase) {
        guard isViewLoaded else {
            renderedMode = RA2HTAccountViewMode.resolve(from: latestPhase)
            return
        }
        let action = RA2HTAccountViewMode.actionForExternalEvent(
            renderedMode: renderedMode,
            latestPhase: latestPhase
        )
        switch action {
        case .updateChromeAndFooterOnly:
            updateNavigationTitle()
            updateSectionZeroFooterInPlace()
        case .updateReadOnlyUIDAndFooterOnly(let newUid):
            renderedMode = .nicknameSetup(uid: newUid)
            updateNavigationTitle()
            updateSectionZeroFooterInPlace()
            if let uidCell = tableView.cellForRow(at: IndexPath(row: 0, section: 0)) {
                var content = UIListContentConfiguration.valueCell()
                content.text = "Platform UID"
                content.secondaryText = "\(newUid)"
                content.secondaryTextProperties.color = .secondaryLabel
                uidCell.contentConfiguration = content
            }
        case .reloadTableForModeTransition(let nextMode):
            if case .signIn = nextMode {
                drafts.clearSensitiveFieldsAfterAuthOrLogout()
                hydrateSignInDraftsFromSavedCredentials(forceOverwrite: true)
                didHydrateInitialSignInCredentials = true
            }
            renderedMode = nextMode
            updateNavigationTitle()
            reloadAccountTable()
        }
    }

    private func hydrateSignInDraftsFromSavedCredentials(forceOverwrite: Bool) {
        let saved = service.readSavedCredentials()
        if let saved = saved {
            drafts.prefillFromSavedCredentialsIfNeeded(saved, forceOverwrite: forceOverwrite)
            let cleanSavedUser = saved.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanSavedUser.isEmpty && (forceOverwrite || RA2HTUIPreferences.lastUsername.isEmpty) {
                RA2HTUIPreferences.lastUsername = cleanSavedUser
            }
            RA2HTUIPreferences.rememberInKeychain = drafts.rememberInKeychain
        } else if forceOverwrite {
            drafts.username = RA2HTUIPreferences.lastUsername
            drafts.rememberInKeychain = RA2HTUIPreferences.rememberInKeychain
        }
    }

    private func updateSectionZeroFooterInPlace() {
        guard isViewLoaded,
              let footerText = self.tableView(tableView, titleForFooterInSection: 0),
              let footerView = tableView.footerView(forSection: 0)
        else {
            return
        }
        if var listConfig = footerView.contentConfiguration as? UIListContentConfiguration {
            if listConfig.text != footerText {
                listConfig.text = footerText
                footerView.contentConfiguration = listConfig
            }
        } else if let label = footerView.textLabel, label.text != footerText {
            label.text = footerText
            footerView.setNeedsLayout()
        }
    }

    private func applySubmissionStateInPlace() {
        updateNavigationTitle()
        guard isViewLoaded else { return }
        switch renderedMode {
        case .signIn:
            for row in 0...2 {
                if let fieldCell = tableView.cellForRow(at: IndexPath(row: row, section: 0)) as? RA2HTTextFieldTableCell {
                    fieldCell.textField.isEnabled = !isSubmitting
                    fieldCell.trailingActionButton.isEnabled = !isSubmitting
                }
            }
            if let switchCell = tableView.cellForRow(at: IndexPath(row: 3, section: 0)),
               let sw = switchCell.accessoryView as? UISwitch
            {
                sw.isEnabled = !isSubmitting
            }
            if let actionCell = tableView.cellForRow(at: IndexPath(row: 0, section: 1)) {
                var content = UIListContentConfiguration.cell()
                content.text = isSubmitting ? "Signing In..." : "Sign In"
                content.textProperties.color = isSubmitting ? .secondaryLabel : .systemBlue
                content.textProperties.alignment = .center
                actionCell.contentConfiguration = content
                actionCell.selectionStyle = isSubmitting ? .none : .default
            }
        case .nicknameSetup:
            if let fieldCell = tableView.cellForRow(at: IndexPath(row: 1, section: 0)) as? RA2HTTextFieldTableCell {
                fieldCell.textField.isEnabled = !isSubmitting
            }
            if let saveCell = tableView.cellForRow(at: IndexPath(row: 0, section: 1)) {
                var content = UIListContentConfiguration.cell()
                content.text = isSubmitting ? "Saving Nickname..." : "Save Nickname & Enter Lobby"
                content.textProperties.color = isSubmitting ? .secondaryLabel : .systemBlue
                content.textProperties.alignment = .center
                saveCell.contentConfiguration = content
                saveCell.selectionStyle = isSubmitting ? .none : .default
            }
            if let signOutCell = tableView.cellForRow(at: IndexPath(row: 1, section: 1)) {
                var content = UIListContentConfiguration.cell()
                content.text = "Sign Out"
                content.textProperties.color = isSubmitting ? .secondaryLabel : .systemRed
                content.textProperties.alignment = .center
                signOutCell.contentConfiguration = content
                signOutCell.selectionStyle = isSubmitting ? .none : .default
            }
        case .profile:
            reloadAccountTable()
        }
    }

    private func syncDraftsFromVisibleTextFields() {
        guard isViewLoaded else { return }
        var harvested: [(tag: Int, text: String)] = []
        for cell in tableView.visibleCells {
            if let fieldCell = cell as? RA2HTTextFieldTableCell {
                harvested.append((tag: fieldCell.textField.tag, text: fieldCell.textField.text ?? ""))
            }
        }
        switch renderedMode {
        case .signIn:
            for row in 0...2 {
                if let fieldCell = tableView.cellForRow(at: IndexPath(row: row, section: 0)) as? RA2HTTextFieldTableCell {
                    harvested.append((tag: fieldCell.textField.tag, text: fieldCell.textField.text ?? ""))
                }
            }
        case .nicknameSetup:
            if let fieldCell = tableView.cellForRow(at: IndexPath(row: 1, section: 0)) as? RA2HTTextFieldTableCell {
                harvested.append((tag: fieldCell.textField.tag, text: fieldCell.textField.text ?? ""))
            }
        case .profile:
            break
        }
        drafts.harvestVisibleFields(harvested, in: renderedMode)
    }

    private func updateNavigationTitle() {
        switch renderedMode {
        case .signIn:
            title = "HTPlatform Sign In"
        case .nicknameSetup:
            title = "Set Display Nickname"
        case .profile:
            title = "HTPlatform Account"
        }

        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            switch renderedMode {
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
        switch renderedMode {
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
        drafts.applyFieldText(tag: sender.tag, text: sender.text ?? "")
    }

    @objc private func rememberSwitchChanged(_ sender: UISwitch) {
        drafts.rememberInKeychain = sender.isOn
        RA2HTUIPreferences.rememberInKeychain = sender.isOn
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        textField.clearsOnBeginEditing = false
        textField.clearsOnInsertion = false
        keyboardInsetObserver?.scrollRowVisible(for: textField, animated: true)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        drafts.applyFieldText(tag: textField.tag, text: textField.text ?? "")
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if textField.tag == RA2HTAccountFormDrafts.usernameFieldTag {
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
        syncDraftsFromVisibleTextFields()
        textField.resignFirstResponder()
        if textField.tag == RA2HTAccountFormDrafts.passwordFieldTag
            || textField.tag == RA2HTAccountFormDrafts.verificationCodeFieldTag
        {
            performSignIn()
        } else if textField.tag == RA2HTAccountFormDrafts.nicknameFieldTag {
            performSubmitNickname()
        }
        return true
    }

    private func performSignIn() {
        guard !isSubmitting else { return }
        syncDraftsFromVisibleTextFields()
        view.endEditing(true)

        let cleanUser = drafts.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVerify = drafts.verificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !drafts.password.isEmpty else {
            presentAlert(title: "Missing Credentials", message: "Enter both your HTPlatform username and password.")
            return
        }

        drafts.username = cleanUser
        RA2HTUIPreferences.lastUsername = cleanUser
        RA2HTUIPreferences.rememberInKeychain = drafts.rememberInKeychain

        isSubmitting = true
        applySubmissionStateInPlace()

        let creds = RA2HTCredentials(
            username: cleanUser,
            password: drafts.password,
            verificationCode: cleanVerify.isEmpty ? nil : cleanVerify,
            rememberInKeychain: drafts.rememberInKeychain
        )
        service.login(with: creds) { [weak self] result in
            guard let self = self else { return }
            self.isSubmitting = false
            switch result {
            case .success(let profile):
                self.drafts.clearSensitiveFieldsAfterAuthOrLogout()
                let nextMode = RA2HTAccountViewMode.resolve(from: self.service.connectionPhase)
                if nextMode != self.renderedMode {
                    self.renderedMode = nextMode
                    self.reloadAccountTable()
                } else {
                    self.applySubmissionStateInPlace()
                }
                self.updateNavigationTitle()
                if !profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   case .authenticated = self.service.connectionPhase
                {
                    self.onAuthenticated?(profile)
                    self.dismiss(animated: true)
                }
            case .failure(let err):
                let nextMode = RA2HTAccountViewMode.resolve(from: self.service.connectionPhase)
                if nextMode != self.renderedMode {
                    self.renderedMode = nextMode
                    self.reloadAccountTable()
                } else {
                    self.applySubmissionStateInPlace()
                }
                self.updateNavigationTitle()
                self.updateSectionZeroFooterInPlace()
                self.presentAlert(title: "Unable to Sign In", message: err.localizedDescription)
            }
        }
    }

    private func performSubmitNickname() {
        guard !isSubmitting else { return }
        syncDraftsFromVisibleTextFields()
        view.endEditing(true)

        switch RA2HTPlatformPresentation.validateInitialNickname(drafts.nickname) {
        case .failure(let err):
            presentAlert(title: "Invalid Nickname", message: err.localizedDescription)
        case .success(let validNickname):
            drafts.nickname = validNickname
            isSubmitting = true
            applySubmissionStateInPlace()

            service.submitInitialNickname(validNickname) { [weak self] result in
                guard let self = self else { return }
                self.isSubmitting = false
                switch result {
                case .success(let profile):
                    let nextMode = RA2HTAccountViewMode.resolve(from: self.service.connectionPhase)
                    if nextMode != self.renderedMode {
                        self.renderedMode = nextMode
                        self.reloadAccountTable()
                    } else {
                        self.applySubmissionStateInPlace()
                    }
                    self.updateNavigationTitle()
                    self.onAuthenticated?(profile)
                    self.dismiss(animated: true)
                case .failure(let err):
                    let nextMode = RA2HTAccountViewMode.resolve(from: self.service.connectionPhase)
                    if nextMode != self.renderedMode {
                        self.renderedMode = nextMode
                        self.reloadAccountTable()
                    } else {
                        self.applySubmissionStateInPlace()
                    }
                    self.updateNavigationTitle()
                    self.updateSectionZeroFooterInPlace()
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
        reloadAccountTable()
        service.logout { [weak self] in
            guard let self = self else { return }
            self.isSubmitting = false
            self.drafts.clearSensitiveFieldsAfterAuthOrLogout()
            self.hydrateSignInDraftsFromSavedCredentials(forceOverwrite: true)
            self.didHydrateInitialSignInCredentials = true
            self.renderedMode = RA2HTAccountViewMode.resolve(from: self.service.connectionPhase)
            self.updateNavigationTitle()
            self.reloadAccountTable()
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
        switch renderedMode {
        case .signIn:
            return section == 0 ? "ACCOUNT CREDENTIALS" : "SESSION"
        case .nicknameSetup:
            return section == 0 ? "DISPLAY NICKNAME SETUP" : "ACTIONS"
        case .profile:
            return section == 0 ? "PROFILE SUMMARY" : "SESSION"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch renderedMode {
        case .signIn:
            if section == 0 {
                let server = RA2HTPlatformPresentation.activeServerSummary(
                    nodes: service.serverNodes,
                    activeId: service.activeServerId
                )
                let keychainPlatform = (traitCollection.userInterfaceIdiom == .phone) ? "iOS" : "iPadOS"
                return "Target gateway: \(server.title) (\(server.detail)). Saved credentials and session tokens are stored locally in the \(keychainPlatform) Keychain or protected app container when Remember in Keychain is enabled."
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
        switch renderedMode {
        case .signIn:
            return section == 0 ? 4 : 1
        case .nicknameSetup:
            return section == 0 ? 2 : 2
        case .profile:
            return section == 0 ? 5 : 2
        }
    }

    override func tableView(
        _ tableView: UITableView,
        didEndDisplaying cell: UITableViewCell,
        forRowAt indexPath: IndexPath
    ) {
        guard !isSubmitting,
              !isPerformingTableReload,
              renderedMode.isTextEntryMode,
              let fieldCell = cell as? RA2HTTextFieldTableCell
        else {
            return
        }
        let tag = fieldCell.textField.tag
        if drafts.acceptsFieldTag(tag, in: renderedMode) {
            drafts.applyFieldText(tag: tag, text: fieldCell.textField.text ?? "")
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch renderedMode {
        case .signIn:
            if indexPath.section == 0 {
                switch indexPath.row {
                case 0:
                    let cell = tableView.dequeueReusableCell(withIdentifier: Self.fieldCellId, for: indexPath) as! RA2HTTextFieldTableCell
                    cell.titleLabel.text = "Username"
                    cell.textField.tag = RA2HTAccountFormDrafts.usernameFieldTag
                    cell.configureAsStandardField(
                        text: drafts.username,
                        placeholder: "Account Name",
                        keyboardType: .asciiCapable,
                        autocapitalizationType: .none,
                        textContentType: .username,
                        returnKeyType: .next,
                        isEnabled: !isSubmitting
                    )
                    cell.textField.delegate = self
                    cell.textField.removeTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    cell.textField.addTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    return cell

                case 1:
                    let cell = tableView.dequeueReusableCell(withIdentifier: Self.secureFieldCellId, for: indexPath) as! RA2HTTextFieldTableCell
                    cell.titleLabel.text = "Password"
                    cell.textField.tag = RA2HTAccountFormDrafts.passwordFieldTag
                    cell.configureAsPasswordField(
                        text: drafts.password,
                        placeholder: "Required",
                        isPasswordVisible: drafts.isPasswordVisible,
                        isEnabled: !isSubmitting,
                        returnKeyType: .go
                    ) { [weak self, weak cell] in
                        guard let self = self, let cell = cell else { return }
                        let toggled = self.drafts.togglePasswordVisibility(
                            livePasswordFieldText: cell.textField.text
                        )
                        cell.applyPasswordVisibilityChange(
                            isPasswordVisible: !toggled.isSecure,
                            preservedText: toggled.preservedText,
                            placeholder: "Required",
                            isEnabled: !self.isSubmitting
                        )
                        self.drafts.password = toggled.preservedText
                    }
                    cell.textField.delegate = self
                    cell.textField.removeTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    cell.textField.addTarget(self, action: #selector(textFieldEditingChanged(_:)), for: .editingChanged)
                    return cell

                case 2:
                    let cell = tableView.dequeueReusableCell(withIdentifier: Self.fieldCellId, for: indexPath) as! RA2HTTextFieldTableCell
                    cell.titleLabel.text = "Verification Code"
                    cell.textField.tag = RA2HTAccountFormDrafts.verificationCodeFieldTag
                    cell.configureAsStandardField(
                        text: drafts.verificationCode,
                        placeholder: "Optional",
                        keyboardType: .asciiCapable,
                        autocapitalizationType: .none,
                        textContentType: .oneTimeCode,
                        returnKeyType: .go,
                        isEnabled: !isSubmitting
                    )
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
                    sw.isOn = drafts.rememberInKeychain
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
                cell.textField.tag = RA2HTAccountFormDrafts.nicknameFieldTag
                cell.configureAsStandardField(
                    text: drafts.nickname,
                    placeholder: "2-16 chars, no spaces",
                    keyboardType: .asciiCapable,
                    autocapitalizationType: .none,
                    textContentType: nil,
                    returnKeyType: .done,
                    isEnabled: !isSubmitting
                )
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

        switch renderedMode {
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
        alert.addAction(UIAlertAction(title: display.friendsAcceptActionTitle, style: .default) { [weak self] _ in
            self?.confirmAndAcceptInvite(invite, password: nil)
        })
        alert.addAction(UIAlertAction(title: "Dismiss Invite", style: .destructive) { [weak self] _ in
            self?.service.dismissRoomInvite(id: invite.id)
            self?.reloadSectionsAndTable()
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func promptFallbackPasswordAndAcceptInvite(_ invite: RA2HTRoomInvite) {
        let roomNumber = RA2HTPlatformPresentation.effectiveInviteRoomNumber(
            for: invite,
            directoryRooms: service.roomDirectorySnapshot.rooms
        )
        let fallbackMessage = "The invitation password for Room #\(roomNumber) has changed. Enter the current room password to join."
        if RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self) {
            let form = RA2CompactFormSheetViewController(
                title: "Room Password",
                sectionHeader: "JOIN ROOM #\(roomNumber)",
                footerMessage: fallbackMessage,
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
                    self?.executeAcceptInvite(invite, password: pwd)
                }
            }
            RA2LobbyResponsiveLayout.presentLightModalNavigation(root: form, from: self)
            return
        }

        let alert = UIAlertController(
            title: "Room Password",
            message: fallbackMessage,
            preferredStyle: .alert
        )
        alert.overrideUserInterfaceStyle = .light
        alert.addTextField { tf in
            RA2LobbyResponsiveLayout.configureAlertSecureTextField(
                tf,
                placeholder: "Password"
            )
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Join", style: .default) { [weak self, weak alert] _ in
            let pwd = alert?.textFields?.first?.text ?? ""
            self?.executeAcceptInvite(invite, password: pwd)
        })
        present(alert, animated: true)
    }

    private func confirmAndAcceptInvite(_ invite: RA2HTRoomInvite, password: String?) {
        guard !isPerformingRoomJoin else { return }
        if service.isInRoom {
            let roomNumber = RA2HTPlatformPresentation.effectiveInviteRoomNumber(
                for: invite,
                directoryRooms: service.roomDirectorySnapshot.rooms
            )
            let confirm = UIAlertController(
                title: "Leave Current Room?",
                message: "Leave your current room and join Room #\(roomNumber)?",
                preferredStyle: .alert
            )
            confirm.overrideUserInterfaceStyle = .light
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
        let phaseAtSubmit = service.connectionPhase
        let roomNumber = RA2HTPlatformPresentation.effectiveInviteRoomNumber(
            for: invite,
            directoryRooms: service.roomDirectorySnapshot.rooms
        )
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
                let latestPhase = self.service.connectionPhase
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
                    self.promptFallbackPasswordAndAcceptInvite(invite)
                    return
                }
                self.presentSimpleAlert(
                    title: "Unable to Join Room",
                    message: RA2HTPlatformPresentation.inviteJoinFailureMessage(
                        for: err,
                        roomNumber: roomNumber,
                        connectionPhase: effectivePhase
                    )
                )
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
            let display = RA2HTPlatformPresentation.roomInviteDisplay(
                for: invite,
                directoryRooms: service.roomDirectorySnapshot.rooms
            )
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.inviteCellId, for: indexPath)
            var content = UIListContentConfiguration.subtitleCell()
            content.text = display.friendsSheetRowTitle
            content.secondaryText = display.detailLine
            content.secondaryTextProperties.color = .secondaryLabel
            cell.contentConfiguration = content
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = isPerformingRoomJoin ? .none : .default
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
        let activeMode = isViewLoaded
            ? renderedMode
            : RA2HTAccountViewMode.resolve(from: service.connectionPhase)
        let modeName: String
        var uidVal = 0
        var nickVal = ""
        var expVal = 0
        switch activeMode {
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
            "username_draft": drafts.username,
            "has_password_draft": !drafts.password.isEmpty,
            "password_is_secure": drafts.passwordFieldIsSecure,
            "password_toggle_title": drafts.passwordToggleButtonTitle,
            "remember_in_keychain": drafts.rememberInKeychain,
            "nickname_draft": drafts.nickname,
            "is_submitting": isSubmitting,
            "table_reload_count": tableReloadCount,
            "uses_compact_phone_layout": RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self),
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
        drafts.username = username
        drafts.password = password
        drafts.verificationCode = verificationCode
        drafts.rememberInKeychain = rememberInKeychain
        RA2HTUIPreferences.rememberInKeychain = rememberInKeychain
        if isViewLoaded {
            renderedMode = RA2HTAccountViewMode.resolve(from: service.connectionPhase)
            reloadAccountTable()
            tableView.layoutIfNeeded()
        }
    }

    func e2eSubmitSignInViaUI() -> Bool {
        let activeMode = isViewLoaded
            ? renderedMode
            : RA2HTAccountViewMode.resolve(from: service.connectionPhase)
        guard case .signIn = activeMode, !isSubmitting else { return false }
        performSignIn()
        return true
    }

    func e2eSubmitNicknameViaUI(_ nickname: String) -> Bool {
        let latestMode = RA2HTAccountViewMode.resolve(from: service.connectionPhase)
        guard case .nicknameSetup = latestMode, !isSubmitting else { return false }
        drafts.nickname = nickname
        if isViewLoaded {
            renderedMode = latestMode
            reloadAccountTable()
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

#endif
