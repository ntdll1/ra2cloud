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
/// host/port/useHTTPS live in UserDefaults; the token lives exclusively in the Keychain.
/// A token previously stored in UserDefaults is migrated once and then removed.
enum RA2BridgeSettings {
    static let hostKey = "ra2_bridge_host"
    static let portKey = "ra2_bridge_port"
    static let httpsKey = "ra2_bridge_https"
    static let legacyTokenKey = "ra2_bridge_token"
    static let defaultHost = RA2BridgeEndpointParser.defaultHost
    static let defaultPort: Int32 = RA2BridgeEndpointParser.defaultHTTPPort
    static let defaultHTTPSPort: Int32 = RA2BridgeEndpointParser.defaultHTTPSPort

    struct Values: Equatable {
        var host: String
        var port: Int32
        var token: String
        var useHTTPS: Bool = false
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
        return RA2BridgeEndpointParser.validatePlainHost(raw)
    }

    static func load() -> Values {
        migrateLegacyTokenIfNeeded()
        let defaults = UserDefaults.standard
        let useHTTPS = defaults.bool(forKey: httpsKey)
        let storedHost = defaults.string(forKey: hostKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let host = storedHost.flatMap { $0.isEmpty ? nil : $0 } ?? defaultHost
        let storedPort = defaults.integer(forKey: portKey)
        let fallbackPort: Int32 = useHTTPS ? defaultHTTPSPort : defaultPort
        let port = (storedPort > 0 && storedPort <= 65535) ? Int32(storedPort) : fallbackPort
        return Values(
            host: host,
            port: port,
            token: RA2Keychain.readToken() ?? "",
            useHTTPS: useHTTPS
        )
    }

    static func save(_ values: Values) {
        let defaults = UserDefaults.standard
        defaults.set(values.host, forKey: hostKey)
        defaults.set(Int(values.port), forKey: portKey)
        defaults.set(values.useHTTPS, forKey: httpsKey)
        if values.token.isEmpty {
            RA2Keychain.deleteToken()
        } else {
            RA2Keychain.writeToken(values.token)
        }
        defaults.removeObject(forKey: legacyTokenKey)
    }
}
