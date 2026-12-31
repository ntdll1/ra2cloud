import UIKit

/// Small form for the lobby bridge host, port and token.
final class RA2BridgeSettingsViewController: UIViewController {
    private let hostField = UITextField()
    private let hostHintLabel = UILabel()
    private let portField = UITextField()
    private let tokenField = UITextField()
    private let errorLabel = UILabel()

    var onSave: ((RA2BridgeSettings.Values) -> Void)?
    var onDismiss: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            onDismiss?()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        title = "Bridge"

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .cancel, target: self, action: #selector(cancelTapped))
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .save, target: self, action: #selector(saveTapped))

        let current = RA2BridgeSettings.load()
        configure(hostField, placeholder: "e.g. 192.168.1.10 or bridge.local", text: current.host)
        hostField.keyboardType = .URL
        hostField.autocapitalizationType = .none
        hostField.autocorrectionType = .no

        hostHintLabel.text = "Plain HTTP only (LAN or tunnel). Enter only the host or IP, without http:// or a path."
        hostHintLabel.textColor = .secondaryLabel
        hostHintLabel.font = .systemFont(ofSize: 12)
        hostHintLabel.numberOfLines = 0

        configure(portField, placeholder: "Port", text: String(current.port))
        portField.keyboardType = .numberPad
        configure(tokenField, placeholder: "Token (stored in Keychain)", text: current.token)
        tokenField.isSecureTextEntry = true
        tokenField.autocapitalizationType = .none
        tokenField.autocorrectionType = .no

        errorLabel.textColor = .systemRed
        errorLabel.font = .systemFont(ofSize: 13)
        errorLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [
            label("Host"), hostField, hostHintLabel,
            label("Port"), portField,
            label("Token"), tokenField,
            errorLabel
        ])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20)
        ])
    }

    private func label(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .systemFont(ofSize: 13, weight: .semibold)
        return l
    }

    private func configure(_ field: UITextField, placeholder: String, text: String) {
        field.borderStyle = .roundedRect
        field.placeholder = placeholder
        field.text = text
    }

    @objc private func cancelTapped() {
        dismiss(animated: true)
    }

    @objc private func saveTapped() {
        let hostResult = RA2BridgeSettings.validateHost(hostField.text ?? "")
        guard let host = hostResult.host else {
            errorLabel.text = hostResult.error
            return
        }
        hostField.text = host

        let portText = (portField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int32(portText), port > 0, port <= 65535 else {
            errorLabel.text = "Port must be between 1 and 65535."
            return
        }
        errorLabel.text = nil
        let values = RA2BridgeSettings.Values(
            host: host,
            port: port,
            token: (tokenField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        )
        RA2BridgeSettings.save(values)
        onSave?(values)
        dismiss(animated: true)
    }
}
