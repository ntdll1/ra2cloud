import Foundation
import Security

/// Keychain storage for the lobby bridge token (generic password item).
enum RA2Keychain {
    private static let service = "com.ra2ipad.client.bridge"
    private static let account = "bridge_token"

    private static var baseQuery: [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func readToken() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func writeToken(_ token: String) -> Bool {
        let data = Data(token.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func deleteToken() -> Bool {
        let status = SecItemDelete(baseQuery as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Bridge connection settings.
/// host/port live in UserDefaults; the token lives in the Keychain.
/// A token previously stored in UserDefaults is migrated once and then removed.
enum RA2BridgeSettings {
    static let hostKey = "ra2_bridge_host"
    static let portKey = "ra2_bridge_port"
    static let legacyTokenKey = "ra2_bridge_token"
    static let defaultHost = "127.0.0.1"
    static let defaultPort: Int32 = 18080

    struct Values {
        var host: String
        var port: Int32
        var token: String
    }

    static func migrateLegacyTokenIfNeeded() {
        let defaults = UserDefaults.standard
        guard let legacy = defaults.string(forKey: legacyTokenKey) else { return }
        if !legacy.isEmpty && (RA2Keychain.readToken() ?? "").isEmpty {
            RA2Keychain.writeToken(legacy)
        }
        defaults.removeObject(forKey: legacyTokenKey)
    }

    static func validateHost(_ raw: String) -> (host: String?, error: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (nil, "Host must not be empty.")
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || trimmed.contains("://") {
            return (
                nil,
                "Remove http:// or https:// and enter only the hostname or IP (plain HTTP over LAN or tunnel)."
            )
        }
        if trimmed.contains("/") || trimmed.contains("?") || trimmed.contains("#")
            || trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
        {
            return (nil, "Enter only the hostname or IP without paths, query strings, or spaces.")
        }
        if !trimmed.hasPrefix("[") && trimmed.filter({ $0 == ":" }).count == 1 {
            return (nil, "Enter the port in the Port field instead of Host.")
        }
        if trimmed.utf8.count >= 256 {
            return (nil, "Host is too long (max 255 bytes).")
        }
        return (trimmed, nil)
    }

    static func load() -> Values {
        migrateLegacyTokenIfNeeded()
        let defaults = UserDefaults.standard
        let storedHost = defaults.string(forKey: hostKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let host = storedHost.flatMap { $0.isEmpty ? nil : $0 } ?? defaultHost
        let storedPort = defaults.integer(forKey: portKey)
        let port = (storedPort > 0 && storedPort <= 65535) ? Int32(storedPort) : defaultPort
        return Values(host: host, port: port, token: RA2Keychain.readToken() ?? "")
    }

    static func save(_ values: Values) {
        let defaults = UserDefaults.standard
        defaults.set(values.host, forKey: hostKey)
        defaults.set(Int(values.port), forKey: portKey)
        if values.token.isEmpty {
            RA2Keychain.deleteToken()
        } else {
            RA2Keychain.writeToken(values.token)
        }
        defaults.removeObject(forKey: legacyTokenKey)
    }
}
