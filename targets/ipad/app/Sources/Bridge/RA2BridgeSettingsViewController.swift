import UIKit

/// Form for configuring the lobby bridge protocol (HTTP / HTTPS), host (or pasted root URL),
/// port, and Keychain-backed Bearer token.
final class RA2BridgeSettingsViewController: UIViewController, UITextFieldDelegate {
    private let protocolControl = UISegmentedControl(items: ["HTTP", "HTTPS"])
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

        protocolControl.selectedSegmentIndex = current.useHTTPS ? 1 : 0
        protocolControl.addTarget(self, action: #selector(protocolChanged), for: .valueChanged)

        configure(
            hostField,
            placeholder: "e.g. 192.168.1.10 or https://bridge.example.com",
            text: current.host
        )
        hostField.keyboardType = .URL
        hostField.autocapitalizationType = .none
        hostField.autocorrectionType = .no
        hostField.smartDashesType = .no
        hostField.smartQuotesType = .no
        hostField.clearButtonMode = .whileEditing
        hostField.delegate = self
        hostField.addTarget(
            self,
            action: #selector(hostEditingDidEnd),
            for: [.editingDidEnd, .editingDidEndOnExit]
        )

        hostHintLabel.text =
            "Supports HTTP (LAN / Tailscale) and HTTPS (Cloudflare Tunnel / TLS proxy). "
            + "Paste a full https://... root URL to auto-fill Protocol & Port, or enter Host and Port separately."
        hostHintLabel.textColor = .secondaryLabel
        hostHintLabel.font = .systemFont(ofSize: 12)
        hostHintLabel.numberOfLines = 0

        configure(portField, placeholder: "Port", text: String(current.port))
        portField.keyboardType = .numberPad

        configure(tokenField, placeholder: "Token (stored in Keychain)", text: current.token)
        tokenField.isSecureTextEntry = true
        tokenField.autocapitalizationType = .none
        tokenField.autocorrectionType = .no
        tokenField.smartDashesType = .no
        tokenField.smartQuotesType = .no

        errorLabel.textColor = .systemRed
        errorLabel.font = .systemFont(ofSize: 13)
        errorLabel.numberOfLines = 0

        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        scrollView.keyboardDismissMode = .interactive
        view.addSubview(scrollView)

        let stack = UIStackView(arrangedSubviews: [
            label("Protocol"), protocolControl,
            label("Host"), hostField, hostHintLabel,
            label("Port"), portField,
            label("Token"), tokenField,
            errorLabel
        ])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -40)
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

    @objc private func protocolChanged() {
        let toHTTPS = (protocolControl.selectedSegmentIndex == 1)
        let currentHost = (hostField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if currentHost.contains("://"),
           let parsed = RA2BridgeEndpointParser.parsePastedURL(currentHost).endpoint
        {
            hostField.text = parsed.host
        }
        portField.text = RA2BridgeEndpointParser.portAfterSwitchingProtocol(
            currentPortText: portField.text ?? "",
            toHTTPS: toHTTPS
        )
        errorLabel.text = nil
    }

    @objc private func hostEditingDidEnd() {
        let current = (hostField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if current.contains("://") {
            applyPastedURL(current)
        }
    }

    func textField(
        _ textField: UITextField,
        shouldChangeCharactersIn range: NSRange,
        replacementString string: String
    ) -> Bool {
        guard textField === hostField, string.count > 1 else {
            return true
        }
        let current = textField.text ?? ""
        guard let swiftRange = Range(range, in: current) else {
            return true
        }
        let updated = current.replacingCharacters(in: swiftRange, with: string)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard updated.contains("://") else {
            return true
        }
        applyPastedURL(updated)
        return false
    }

    private func applyPastedURL(_ rawURL: String) {
        let parsed = RA2BridgeEndpointParser.parsePastedURL(rawURL)
        if let ep = parsed.endpoint {
            protocolControl.selectedSegmentIndex = ep.useHTTPS ? 1 : 0
            hostField.text = ep.host
            portField.text = String(ep.port)
            errorLabel.text = nil
        } else if let err = parsed.error {
            hostField.text = rawURL
            errorLabel.text = err
        }
    }

    @objc private func cancelTapped() {
        dismiss(animated: true)
    }

    @objc private func saveTapped() {
        let selectedHTTPS = (protocolControl.selectedSegmentIndex == 1)
        let resolved = RA2BridgeEndpointParser.resolve(
            rawHost: hostField.text ?? "",
            rawPort: portField.text ?? "",
            selectedHTTPS: selectedHTTPS
        )
        guard let endpoint = resolved.endpoint else {
            errorLabel.text = resolved.error
            return
        }

        protocolControl.selectedSegmentIndex = endpoint.useHTTPS ? 1 : 0
        hostField.text = endpoint.host
        portField.text = String(endpoint.port)
        errorLabel.text = nil

        let values = RA2BridgeSettings.Values(
            host: endpoint.host,
            port: endpoint.port,
            token: (tokenField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            useHTTPS: endpoint.useHTTPS
        )
        RA2BridgeSettings.save(values)
        onSave?(values)
        dismiss(animated: true)
    }
}
