import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Network)
import Network
#endif

// MARK: - 1. Keychain Session & Credential Storage

struct RA2HTStoredCredentials: Codable, Equatable {
    var username: String
    var password: String
}

struct RA2HTStoredSession: Codable, Equatable {
    var uid: Int32
    var tokenBase64: String
    var nickname: String
    var serverId: String
}

protocol RA2HTKeychainStore: AnyObject {
    func readCredentials() -> RA2HTStoredCredentials?
    @discardableResult func writeCredentials(_ credentials: RA2HTStoredCredentials) -> Bool
    @discardableResult func deleteCredentials() -> Bool

    func readSession() -> RA2HTStoredSession?
    @discardableResult func writeSession(_ session: RA2HTStoredSession) -> Bool
    @discardableResult func deleteSession() -> Bool
}

final class RA2HTInMemoryKeychainStore: RA2HTKeychainStore {
    private let lock = NSLock()
    private var credentials: RA2HTStoredCredentials?
    private var session: RA2HTStoredSession?

    func readCredentials() -> RA2HTStoredCredentials? {
        lock.lock()
        defer { lock.unlock() }
        return credentials
    }

    @discardableResult
    func writeCredentials(_ credentials: RA2HTStoredCredentials) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.credentials = credentials
        return true
    }

    @discardableResult
    func deleteCredentials() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        credentials = nil
        return true
    }

    func readSession() -> RA2HTStoredSession? {
        lock.lock()
        defer { lock.unlock() }
        return session
    }

    @discardableResult
    func writeSession(_ session: RA2HTStoredSession) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.session = session
        return true
    }

    @discardableResult
    func deleteSession() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        session = nil
        return true
    }
}

/// Pure-Foundation authenticated encrypted file vault (`SHA-256` CTR stream + `HMAC-SHA256` tag,
/// POSIX `0600` permissions, and `completeUntilFirstUserAuthentication` on iOS/iPadOS) used as an
/// automatic sandbox fallback when sideloaded IPAs lack Keychain entitlements (`errSecMissingEntitlement = -34018`).
/// Never writes plaintext secrets to disk or `UserDefaults`.
final class RA2HTEncryptedFileKeychainStore: RA2HTKeychainStore {
    private static let magicBytes: [UInt8] = [0x48, 0x54, 0x56, 0x31] // "HTV1"
    private let lock = NSLock()
    private let directoryURL: URL
    private let service: String
    private let credentialsFile = "ht_creds.vault"
    private let sessionFile = "ht_session.vault"

    init(directoryURL: URL, service: String = "com.ra2ipad.client.htplatform") {
        self.directoryURL = directoryURL
        self.service = service
    }

    func readCredentials() -> RA2HTStoredCredentials? {
        lock.lock()
        defer { lock.unlock() }
        guard let plain = readDecryptedLocked(fileName: credentialsFile, account: "htplatform_credentials") else {
            return nil
        }
        return try? JSONDecoder().decode(RA2HTStoredCredentials.self, from: plain)
    }

    @discardableResult
    func writeCredentials(_ credentials: RA2HTStoredCredentials) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let plain = try? JSONEncoder().encode(credentials) else { return false }
        return writeEncryptedLocked(plain, fileName: credentialsFile, account: "htplatform_credentials")
    }

    @discardableResult
    func deleteCredentials() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return deleteFileLocked(fileName: credentialsFile)
    }

    func readSession() -> RA2HTStoredSession? {
        lock.lock()
        defer { lock.unlock() }
        guard let plain = readDecryptedLocked(fileName: sessionFile, account: "htplatform_session") else {
            return nil
        }
        return try? JSONDecoder().decode(RA2HTStoredSession.self, from: plain)
    }

    @discardableResult
    func writeSession(_ session: RA2HTStoredSession) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let plain = try? JSONEncoder().encode(session) else { return false }
        return writeEncryptedLocked(plain, fileName: sessionFile, account: "htplatform_session")
    }

    @discardableResult
    func deleteSession() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return deleteFileLocked(fileName: sessionFile)
    }

    private func deriveKeys(account: String) -> (encKey: Data, macKey: Data) {
        let context = "RA2HTSandboxVault-v1|\(service)|\(account)|\(directoryURL.standardizedFileURL.path)"
        let master = RA2HTCrypto.sha256(Data(context.utf8))
        var encSeed = master
        encSeed.append(0x01)
        var macSeed = master
        macSeed.append(0x02)
        return (RA2HTCrypto.sha256(encSeed), RA2HTCrypto.sha256(macSeed))
    }

    private static func xorKeystream(_ input: Data, encKey: Data, nonce: Data) -> Data {
        let src = [UInt8](input)
        var out = [UInt8](repeating: 0, count: src.count)
        var blockIndex: UInt32 = 0
        var offset = 0
        while offset < src.count {
            var blockInput = encKey
            blockInput.append(nonce)
            blockInput.append(UInt8(blockIndex & 0xFF))
            blockInput.append(UInt8((blockIndex >> 8) & 0xFF))
            blockInput.append(UInt8((blockIndex >> 16) & 0xFF))
            blockInput.append(UInt8((blockIndex >> 24) & 0xFF))
            let ks = [UInt8](RA2HTCrypto.sha256(blockInput))
            let chunk = min(32, src.count - offset)
            for i in 0..<chunk {
                out[offset + i] = src[offset + i] ^ ks[i]
            }
            offset += chunk
            blockIndex &+= 1
        }
        return Data(out)
    }

    private func writeEncryptedLocked(_ plaintext: Data, fileName: String, account: String) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            _ = directoryURL.path.withCString { chmod($0, 0o700) }
        } catch {
            return false
        }

        let keys = deriveKeys(account: account)
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        let r0 = UInt64.random(in: 0...UInt64.max)
        let r1 = UInt64.random(in: 0...UInt64.max)
        for i in 0..<8 {
            nonceBytes[i] = UInt8((r0 >> (UInt64(i) * 8)) & 0xFF)
            nonceBytes[8 + i] = UInt8((r1 >> (UInt64(i) * 8)) & 0xFF)
        }
        let nonce = Data(nonceBytes)
        let ciphertext = Self.xorKeystream(plaintext, encKey: keys.encKey, nonce: nonce)

        var authenticated = Data(Self.magicBytes)
        authenticated.append(nonce)
        authenticated.append(ciphertext)
        let tag = RA2HTCrypto.hmacSHA256(key: keys.macKey, message: authenticated)

        var blob = authenticated
        blob.append(tag)

        let targetURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
        do {
            try blob.write(to: targetURL, options: [.atomic])
            #if os(iOS)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: targetURL.path
            )
            #endif
            _ = targetURL.path.withCString { chmod($0, 0o600) }
            return true
        } catch {
            return false
        }
    }

    private func readDecryptedLocked(fileName: String, account: String) -> Data? {
        let targetURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
        guard let blob = try? Data(contentsOf: targetURL),
              blob.count >= 4 + 16 + 32
        else {
            return nil
        }
        let raw = [UInt8](blob)
        guard Array(raw[0..<4]) == Self.magicBytes else {
            return nil
        }
        let tagStart = raw.count - 32
        let authenticated = Data(raw[0..<tagStart])
        let storedTag = Array(raw[tagStart..<raw.count])

        let keys = deriveKeys(account: account)
        let expectedTag = [UInt8](RA2HTCrypto.hmacSHA256(key: keys.macKey, message: authenticated))
        var diff: UInt8 = 0
        for i in 0..<32 {
            diff |= (storedTag[i] ^ expectedTag[i])
        }
        guard diff == 0 else {
            return nil
        }
        let nonce = Data(raw[4..<20])
        let ciphertext = Data(raw[20..<tagStart])
        return Self.xorKeystream(ciphertext, encKey: keys.encKey, nonce: nonce)
    }

    private func deleteFileLocked(fileName: String) -> Bool {
        let fm = FileManager.default
        let targetURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
        guard fm.fileExists(atPath: targetURL.path) else {
            return true
        }
        do {
            try fm.removeItem(at: targetURL)
            return true
        } catch {
            return false
        }
    }
}

/// Composite credential store pairing a primary Keychain backend with `RA2HTEncryptedFileKeychainStore`
/// so sideloaded real-device IPAs (`errSecMissingEntitlement = -34018`) still persist and auto-fill
/// saved credentials securely while `deleteCredentials()` wipes both stores atomically.
final class RA2HTResilientKeychainStore: RA2HTKeychainStore {
    private let primary: RA2HTKeychainStore
    private let fallback: RA2HTKeychainStore

    init(primary: RA2HTKeychainStore, fallback: RA2HTKeychainStore) {
        self.primary = primary
        self.fallback = fallback
    }

    func readCredentials() -> RA2HTStoredCredentials? {
        if let hit = primary.readCredentials() {
            return hit
        }
        return fallback.readCredentials()
    }

    @discardableResult
    func writeCredentials(_ credentials: RA2HTStoredCredentials) -> Bool {
        let primaryOK = primary.writeCredentials(credentials)
        let fallbackOK = fallback.writeCredentials(credentials)
        return primaryOK || fallbackOK
    }

    @discardableResult
    func deleteCredentials() -> Bool {
        let primaryOK = primary.deleteCredentials()
        let fallbackOK = fallback.deleteCredentials()
        return primaryOK && fallbackOK
    }

    func readSession() -> RA2HTStoredSession? {
        if let hit = primary.readSession() {
            return hit
        }
        return fallback.readSession()
    }

    @discardableResult
    func writeSession(_ session: RA2HTStoredSession) -> Bool {
        let primaryOK = primary.writeSession(session)
        let fallbackOK = fallback.writeSession(session)
        return primaryOK || fallbackOK
    }

    @discardableResult
    func deleteSession() -> Bool {
        let primaryOK = primary.deleteSession()
        let fallbackOK = fallback.deleteSession()
        return primaryOK && fallbackOK
    }
}

#if canImport(Security)
final class RA2HTSystemKeychainStore: RA2HTKeychainStore {
    private let service: String
    private let credentialsAccount = "htplatform_credentials"
    private let sessionAccount = "htplatform_session"

    init(service: String = "com.ra2ipad.client.htplatform") {
        self.service = service
    }

    func readCredentials() -> RA2HTStoredCredentials? {
        guard let raw = readData(account: credentialsAccount) else { return nil }
        return try? JSONDecoder().decode(RA2HTStoredCredentials.self, from: raw)
    }

    @discardableResult
    func writeCredentials(_ credentials: RA2HTStoredCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        return writeData(data, account: credentialsAccount)
    }

    @discardableResult
    func deleteCredentials() -> Bool {
        deleteData(account: credentialsAccount)
    }

    func readSession() -> RA2HTStoredSession? {
        guard let raw = readData(account: sessionAccount) else { return nil }
        return try? JSONDecoder().decode(RA2HTStoredSession.self, from: raw)
    }

    @discardableResult
    func writeSession(_ session: RA2HTStoredSession) -> Bool {
        guard let data = try? JSONEncoder().encode(session) else { return false }
        return writeData(data, account: sessionAccount)
    }

    @discardableResult
    func deleteSession() -> Bool {
        deleteData(account: sessionAccount)
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private func readData(account: String) -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return data
    }

    private func writeData(_ data: Data, account: String) -> Bool {
        let query = baseQuery(account: account)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess {
            return true
        }
        guard status == errSecItemNotFound else {
            return false
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    private func deleteData(account: String) -> Bool {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
#endif

// MARK: - 2. Authentic HTPlatform .ra2mp / .7z / .zip Map Package Unpacker & Packer

enum RA2HTRA2MPArchiveCodec {
    private static let legacyMagicHeader = Data([0x52, 0x41, 0x32, 0x4D, 0x50, 0x31, 0x00, 0x00]) // "RA2MP1\0\0"

    static func isArchivePayload(_ data: Data) -> Bool {
        guard data.count >= 6 else { return false }
        let s = data.startIndex
        let b0 = data[s]
        let b1 = data[data.index(s, offsetBy: 1)]
        let b2 = data[data.index(s, offsetBy: 2)]
        let b3 = data[data.index(s, offsetBy: 3)]
        if b0 == 0x50 && b1 == 0x4B && (b2 == 0x03 || b2 == 0x05) && (b3 == 0x04 || b3 == 0x06) {
            return true
        }
        if RA2HTSevenZipExtractor.isSevenZipArchive(data) {
            return true
        }
        if data.count >= legacyMagicHeader.count && data.prefix(legacyMagicHeader.count) == legacyMagicHeader {
            return true
        }
        return false
    }

    static func innerDecryptPassword(for version: String) -> String {
        switch version.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "V4":
            return "!qP6)93z"   // DES key 84 8E 0A 6C 94 9C CC 5E (Binkw64.dll 0x10044441)
        case "V5":
            return "9-Pm6!pQ"   // DES key 9C B4 0A B6 6C 84 0E 8A
        case "V6":
            return "!W5]j0Um"   // DES key 84 EA AC BA 56 0C AA B6
        default:
            return RA2HTProtocolDefaults.ra2mpInnerDecryptPassword
        }
    }

    static func deriveInnerDESKey(password: String = RA2HTProtocolDefaults.ra2mpInnerDecryptPassword) -> [UInt8] {
        RA2HTCrypto.deriveRa2mpDESKey(password: password)
    }

    /// Decrypts `.ra2mp` inner `1.txt` across `V2`/`V3` (`HTEsport.Client.exe` `0x522bf4`/`0x522d70`, `"Ra2mpMAP!"`)
    /// and `V4`/`V5`/`V6` (`Binkw64.dll` `0x1001f7b0..0x1001f890`, `"!qP6)93z"` / `"9-Pm6!pQ"` / `"!W5]j0Um"` + `0x033e0f0d` header):
    /// - DES-ECB decrypts `cipherData` using the 8-byte bit-reversed XOR-folded password key.
    /// - Strips the 4-byte little-endian `L1` header (`stage1 = dec[4 ..< 4 + L1]`).
    /// - For `"V3"`, reads `uncompLen = stage1[4..<8]` and inflates `stage1[8...]`.
    /// - For `"V4"` / `"V5"` / `"V6"`, verifies `magic = stage1[0..<4] == 0x033e0f0d`, reads `uncompLen = stage1[4..<8]`, and inflates `stage1[8...]`.
    static func decryptInnerMapPayload(
        _ cipherData: Data,
        version: String = "V2",
        password: String? = nil
    ) throws -> Data {
        let verUpper = version.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let isBinkV456 = (verUpper == "V4" || verUpper == "V5" || verUpper == "V6")
        guard verUpper == "V2" || verUpper == "V3" || isBinkV456 else {
            return cipherData
        }
        let resolvedPassword = password ?? innerDecryptPassword(for: verUpper)
        let key8 = deriveInnerDESKey(password: resolvedPassword)
        guard let dec = RA2HTCrypto.desECBDecrypt(cipherData, key: key8), dec.count > 4 else {
            throw RA2LobbyError.assetsUnavailable("Failed to DES-ECB decrypt .ra2mp inner map stream.")
        }
        let decBytes = [UInt8](dec)
        let l1 = Int(UInt32(decBytes[0])
            | (UInt32(decBytes[1]) << 8)
            | (UInt32(decBytes[2]) << 16)
            | (UInt32(decBytes[3]) << 24))
        guard l1 > 0, 4 + l1 <= decBytes.count else {
            throw RA2LobbyError.assetsUnavailable("Corrupt length header inside DES-ECB decrypted .ra2mp payload.")
        }
        let stage1 = Array(decBytes[4..<(4 + l1)])

        if verUpper == "V2" {
            return Data(stage1)
        }

        // V3 (`[crc32][uncompLen][zlib]`) & V4/V5/V6 (`[0x033e0f0d][uncompLen][zlib]`) ZLIB decompression
        guard stage1.count >= 8 else {
            throw RA2LobbyError.assetsUnavailable("Truncated \(verUpper) compression header inside .ra2mp payload.")
        }
        if isBinkV456 {
            let magic = UInt32(stage1[0])
                | (UInt32(stage1[1]) << 8)
                | (UInt32(stage1[2]) << 16)
                | (UInt32(stage1[3]) << 24)
            guard magic == 0x033E_0F0D else {
                throw RA2LobbyError.assetsUnavailable("Invalid \(verUpper) Binkw64 compression magic 0x\(String(magic, radix: 16)) inside .ra2mp payload.")
            }
        }
        let uncompLen = Int(UInt32(stage1[4])
            | (UInt32(stage1[5]) << 8)
            | (UInt32(stage1[6]) << 16)
            | (UInt32(stage1[7]) << 24))
        guard uncompLen > 0 && uncompLen <= 64 * 1024 * 1024 else {
            throw RA2LobbyError.assetsUnavailable("Invalid \(verUpper) uncompressed length \(uncompLen) inside .ra2mp payload.")
        }
        let zstream = Data(stage1[8..<stage1.count])
        let inflated: Data
        if zstream.count >= 2
            && zstream[zstream.startIndex] == 0x78
            && (zstream[zstream.index(after: zstream.startIndex)] == 0x9C
                || zstream[zstream.index(after: zstream.startIndex)] == 0xDA
                || RA2HTZlibDecompressor.isRFC1950ZlibHeader(zstream))
        {
            do {
                inflated = try RA2HTZlibDecompressor.inflateZlibOrHeaderPrefixedDeflate(
                    zstream,
                    maxOutputBytes: 64 * 1024 * 1024
                )
            } catch {
                throw RA2LobbyError.assetsUnavailable("Failed to inflate \(verUpper) ZLIB map stream in .ra2mp package.")
            }
        } else {
            inflated = zstream
        }
        guard inflated.count == uncompLen else {
            throw RA2LobbyError.assetsUnavailable(
                "\(verUpper) .ra2mp inflated length mismatch (\(inflated.count) != \(uncompLen))."
            )
        }
        return inflated
    }

    /// Encrypts plaintext map bytes into `.ra2mp` `1.txt` format (`V2` DES-ECB, `V3` ZLIB+DES-ECB, `V4`/`V5`/`V6` `0x033e0f0d`+ZLIB+DES-ECB, or `V1` plaintext).
    static func encryptInnerMapPayload(
        _ plainData: Data,
        version: String = "V2",
        password: String? = nil
    ) -> Data {
        let verUpper = version.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let isBinkV456 = (verUpper == "V4" || verUpper == "V5" || verUpper == "V6")
        guard verUpper == "V2" || verUpper == "V3" || isBinkV456 else {
            return plainData
        }

        let stage1: Data
        if verUpper == "V3" || isBinkV456 {
            let zstream = RA2HTZlibDecompressor.compressZlibStored(plainData)
            var inner = Data(capacity: 8 + zstream.count)
            let hdr0: UInt32 = isBinkV456 ? 0x033E_0F0D : RA2HTCrypto.crc32(plainData)
            let uLen = UInt32(plainData.count)
            inner.append(UInt8(hdr0 & 0xFF))
            inner.append(UInt8((hdr0 >> 8) & 0xFF))
            inner.append(UInt8((hdr0 >> 16) & 0xFF))
            inner.append(UInt8((hdr0 >> 24) & 0xFF))
            inner.append(UInt8(uLen & 0xFF))
            inner.append(UInt8((uLen >> 8) & 0xFF))
            inner.append(UInt8((uLen >> 16) & 0xFF))
            inner.append(UInt8((uLen >> 24) & 0xFF))
            inner.append(zstream)
            stage1 = inner
        } else {
            stage1 = plainData
        }

        var framed = Data(capacity: 4 + stage1.count)
        let l1 = UInt32(stage1.count)
        framed.append(UInt8(l1 & 0xFF))
        framed.append(UInt8((l1 >> 8) & 0xFF))
        framed.append(UInt8((l1 >> 16) & 0xFF))
        framed.append(UInt8((l1 >> 24) & 0xFF))
        framed.append(stage1)

        let resolvedPassword = password ?? innerDecryptPassword(for: verUpper)
        let key8 = deriveInnerDESKey(password: resolvedPassword)
        return RA2HTCrypto.desECBEncrypt(framed, key: key8) ?? framed
    }

    static func unpackArchive(mapId: String, archiveData: Data) throws -> [String: Data] {
        if RA2HTSevenZipExtractor.isSevenZipArchive(archiveData) {
            do {
                return try RA2HTSevenZipExtractor.extractEntries(archiveData)
            } catch {
                throw RA2LobbyError.assetsUnavailable("Failed to unpack 7z map archive (\(mapId)): \(error.localizedDescription)")
            }
        }
        if archiveData.count >= legacyMagicHeader.count && archiveData.prefix(legacyMagicHeader.count) == legacyMagicHeader {
            let seed = Data((RA2HTProtocolDefaults.ra2mpKeyPrefix + mapId).utf8)
            let key = [UInt8](RA2HTCrypto.sha256(seed))
            let encBytes = [UInt8](archiveData.dropFirst(legacyMagicHeader.count))
            var plain = [UInt8](repeating: 0, count: encBytes.count)
            for idx in 0..<encBytes.count {
                plain[idx] = encBytes[idx] ^ key[idx % key.count]
            }
            return try parseZipEntries(Data(plain))
        }
        return try parseZipEntries(archiveData)
    }

    /// Unpacks an authentic HTPlatform `.ra2mp`, `.7z`, or `.zip` map archive into validated plaintext Red Alert 2 INI bytes:
    /// - Parses `3.txt` (`[basic]` -> `Ra2mpVer` default `"V2"`, and `Ares` -> rejects Ares DLL maps in clear English).
    /// - Decrypts `1.txt` via DES-ECB (`"Ra2mpMAP!"` -> `CE 86 4C B6 0E B2 82 0A`) and optional `V3` ZLIB.
    /// - Strips `FF FE` / UTF-8 BOMs (`RA2HTMapValidator.normalizeMapData`).
    /// - Merges active optional rule INI overlays when requested (`ck1i.txt` when `params[18] % 2 == 1`,
    ///   `ck2i.txt` when `params[19] % 2 == 1`, and `i<params[29]+1>.ini` @ `0x5271f4` / `0x528b36` when `i1.ini` is present).
    static func unpackMapData(
        mapId: String,
        archiveData: Data,
        matchParams: [Int32] = [],
        mergePackageRuleFragments: Bool = true
    ) throws -> Data {
        let entries = try unpackArchive(mapId: mapId, archiveData: archiveData)
        guard !entries.isEmpty else {
            throw RA2LobbyError.assetsUnavailable("Map archive \(mapId) contains no files.")
        }

        var byLowerBasename: [String: Data] = [:]
        for (rawPath, content) in entries {
            let norm = rawPath.replacingOccurrences(of: "\\", with: "/")
            guard !norm.hasSuffix("/") else { continue }
            let base = ((norm as NSString).lastPathComponent).lowercased()
            if !base.isEmpty {
                byLowerBasename[base] = content
            }
        }

        var ra2mpVersion = "V2"
        if let threeTxt = byLowerBasename["3.txt"] {
            let infoText = RA2HTGB18030Codec.decode(RA2HTMapValidator.normalizeMapData(threeTxt))
            let basicValues = parseINISectionValues(text: infoText, targetSectionLower: "basic")
            if let rawAres = basicValues["ares"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawAres.isEmpty
            {
                let lowAres = rawAres.lowercased()
                let aresInt = Int(rawAres) ?? 0
                if aresInt != 0 || lowAres == "yes" || lowAres == "true" {
                    throw RA2LobbyError.invalidConfiguration(
                        "Unsupported mod map: this .ra2mp package requires the Ares DLL mod, which is not supported on the native iPadOS Yuri's Revenge 1.001 engine."
                    )
                }
            }
            if let rawVer = basicValues["ra2mpver"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawVer.isEmpty
            {
                ra2mpVersion = rawVer
            }
        }

        let rawMapBytes: Data
        if let oneTxt = byLowerBasename["1.txt"], !oneTxt.isEmpty {
            let verUpper = ra2mpVersion.uppercased()
            if verUpper == "V2" || verUpper == "V3" {
                rawMapBytes = try decryptInnerMapPayload(oneTxt, version: verUpper)
            } else if verUpper == "V4" || verUpper == "V5" || verUpper == "V6" {
                if let decrypted = try? decryptInnerMapPayload(oneTxt, version: verUpper) {
                    rawMapBytes = decrypted
                } else {
                    let candidate = RA2HTMapValidator.normalizeMapData(oneTxt)
                    guard RA2HTMapValidator.isValidRA2MapINI(candidate) else {
                        throw RA2LobbyError.assetsUnavailable(
                            "Failed to decrypt .ra2mp \(verUpper) map stream."
                        )
                    }
                    rawMapBytes = oneTxt
                }
            } else {
                rawMapBytes = oneTxt
            }
        } else if let namedMap = entries.first(where: {
            let low = $0.key.lowercased()
            return (low.hasSuffix(".map") || low.hasSuffix(".yrm")) && !$0.value.isEmpty
        })?.value {
            rawMapBytes = namedMap
        } else if byLowerBasename.count == 1, let singleEntry = byLowerBasename.values.first, !singleEntry.isEmpty {
            // Official 40-char SHA-1 `.7z` archives store a single extensionless `<sha1>` map file.
            rawMapBytes = singleEntry
        } else if let validCandidate = byLowerBasename.values.first(where: { RA2HTMapValidator.isValidRA2MapINI($0) }) {
            rawMapBytes = validCandidate
        } else {
            throw RA2LobbyError.assetsUnavailable("Archive \(mapId) does not contain a recognizable Red Alert 2 map entry.")
        }

        var normalized = RA2HTMapValidator.normalizeMapData(rawMapBytes)
        guard mergePackageRuleFragments else {
            return normalized
        }

        // Optional `.ra2mp` rule INI overlays (`0x5270a2..0x527302` & `0x528a34..0x528c0f`, `params[29]` @ `[ecx+0x7c]`)
        var overlays: [Data] = []
        if matchParams.count > 18 && ((matchParams[18] % 2) == 1),
           let ck1 = byLowerBasename["ck1i.txt"], !ck1.isEmpty
        {
            overlays.append(ck1)
        }
        if matchParams.count > 19 && ((matchParams[19] % 2) == 1),
           let ck2 = byLowerBasename["ck2i.txt"], !ck2.isEmpty
        {
            overlays.append(ck2)
        }
        if byLowerBasename["i1.ini"] != nil {
            let modeOffset = (matchParams.count > 29 && matchParams[29] >= 0) ? Int(matchParams[29]) : 0
            let modeFile = "i\(modeOffset + 1).ini"
            if let modeINI = byLowerBasename[modeFile], !modeINI.isEmpty {
                overlays.append(modeINI)
            }
        }

        if !overlays.isEmpty {
            let verUpper = ra2mpVersion.uppercased()
            if verUpper == "V4" || verUpper == "V5" || verUpper == "V6" {
                normalized = RA2HTBinkw64IniMerger.merge(baseMapData: normalized, overlays: overlays)
            } else {
                for ov in overlays {
                    normalized = mergeINISections(baseData: normalized, overlayData: ov)
                }
            }
        }
        return normalized
    }

    /// Synthesizes byte-exact `Binkw64.dll` `CINI=` `mp.dat` when `archiveData` is a `.ra2mp` `V4`/`V5`/`V6` package
    /// (`0x1001f7b0..0x1001fc50`: decrypt `1.txt`, then merge `[ck1i.txt, ck2i.txt, i<params[29]+1>.ini, ...RA2/INI2/*.ini]`
    /// with single `\r\n`, no blank line between sections, empty sections skipped, and `val` spaces preserved).
    /// Returns `nil` when `archiveData` is not a `V4`/`V5`/`V6` `.ra2mp` package.
    static func synthesizeV456LaunchMpDatIfApplicable(
        mapId: String,
        archiveData: Data,
        decryptedBaseMap: Data? = nil,
        params: [Int32],
        mode: Int32,
        ini2Directory: URL? = nil,
        ini2Overrides: [String: Data]? = nil
    ) throws -> Data? {
        guard isArchivePayload(archiveData),
              let entries = try? unpackArchive(mapId: mapId, archiveData: archiveData)
        else {
            return nil
        }
        var byLowerBasename: [String: Data] = [:]
        for (rawPath, content) in entries {
            let norm = rawPath.replacingOccurrences(of: "\\", with: "/")
            guard !norm.hasSuffix("/") else { continue }
            let base = ((norm as NSString).lastPathComponent).lowercased()
            if !base.isEmpty {
                byLowerBasename[base] = content
            }
        }
        guard let threeTxt = byLowerBasename["3.txt"],
              let oneTxt = byLowerBasename["1.txt"],
              !oneTxt.isEmpty
        else {
            return nil
        }
        let infoText = RA2HTGB18030Codec.decode(RA2HTMapValidator.normalizeMapData(threeTxt))
        let basicValues = parseINISectionValues(text: infoText, targetSectionLower: "basic")
        let verUpper = (basicValues["ra2mpver"] ?? "V2").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard verUpper == "V4" || verUpper == "V5" || verUpper == "V6" else {
            return nil
        }
        let rawBase: Data
        if let preDecrypted = decryptedBaseMap, !preDecrypted.isEmpty {
            rawBase = RA2HTMapValidator.normalizeMapData(preDecrypted)
        } else if let decrypted = try? decryptInnerMapPayload(oneTxt, version: verUpper) {
            rawBase = RA2HTMapValidator.normalizeMapData(decrypted)
        } else {
            let candidate = RA2HTMapValidator.normalizeMapData(oneTxt)
            guard RA2HTMapValidator.isValidRA2MapINI(candidate) else {
                throw RA2LobbyError.assetsUnavailable("Failed to decrypt .ra2mp \(verUpper) map stream.")
            }
            rawBase = candidate
        }

        var ciniOverlays: [Data] = []
        if params.count > 18 && ((params[18] % 2) == 1),
           let ck1 = byLowerBasename["ck1i.txt"], !ck1.isEmpty
        {
            ciniOverlays.append(ck1)
        }
        if params.count > 19 && ((params[19] % 2) == 1),
           let ck2 = byLowerBasename["ck2i.txt"], !ck2.isEmpty
        {
            ciniOverlays.append(ck2)
        }
        if byLowerBasename["i1.ini"] != nil {
            let modeOffset = (params.count > 29 && params[29] >= 0) ? Int(params[29]) : 0
            let modeFile = "i\(modeOffset + 1).ini"
            if let modeINI = byLowerBasename[modeFile], !modeINI.isEmpty {
                ciniOverlays.append(modeINI)
            }
        }
        let fm = FileManager.default
        for iniName in RA2HTMakeMapSynthesizer.buildIniList(params: params, mode: mode) {
            if let ov = ini2Overrides?[iniName], !ov.isEmpty {
                ciniOverlays.append(ov)
            } else if let ini2Dir = ini2Directory {
                let fURL = ini2Dir.appendingPathComponent(iniName)
                if fm.fileExists(atPath: fURL.path),
                   let diskRule = try? Data(contentsOf: fURL),
                   !diskRule.isEmpty
                {
                    ciniOverlays.append(diskRule)
                }
            }
        }
        return RA2HTBinkw64IniMerger.merge(baseMapData: rawBase, overlays: ciniOverlays)
    }

    static func packArchive(
        mapId: String,
        mapData: Data,
        mapTitle: String,
        version: String = "V2",
        ares: Int = 0,
        extraEntries: [(name: String, data: Data)] = []
    ) -> Data {
        _ = mapId
        let verClean = version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "V2" : version
        var threeLines = [
            "[basic]",
            "Name=\(mapTitle)",
            "MaxPlayer=8",
            "Ra2mpVer=\(verClean)"
        ]
        if ares != 0 {
            threeLines.append("Ares=\(ares)")
        }
        let threeTxt = Data((threeLines.joined(separator: "\r\n") + "\r\n").utf8)
        let oneTxt = encryptInnerMapPayload(mapData, version: verClean)
        var entries: [(name: String, data: Data)] = [
            ("1.txt", oneTxt),
            ("3.txt", threeTxt)
        ]
        entries.append(contentsOf: extraEntries)
        return buildStoredZip(entries: entries)
    }

    static func parseINISectionValues(text: String, targetSectionLower: String) -> [String: String] {
        var result: [String: String] = [:]
        var activeSection = ""
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix(";") {
                continue
            }
            if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
                let secName = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                activeSection = secName
                continue
            }
            guard activeSection == targetSectionLower,
                  let eqIdx = trimmed.firstIndex(of: "=")
            else {
                continue
            }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces).lowercased()
            var val = String(trimmed[trimmed.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            if let semi = val.firstIndex(of: ";") {
                val = String(val[..<semi]).trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty {
                result[key] = val
            }
        }
        return result
    }

    static func mergeINISections(baseData: Data, overlayData: Data) -> Data {
        let baseText = RA2HTGB18030Codec.decode(RA2HTMapValidator.normalizeMapData(baseData))
        let overlayText = RA2HTGB18030Codec.decode(RA2HTMapValidator.normalizeMapData(overlayData))

        struct OverlaySection {
            var name: String
            var lowerName: String
            var entries: [(lowerKey: String, line: String)]
        }

        var overlaySections: [OverlaySection] = []
        var overlayIndexByLower: [String: Int] = [:]
        var currentOvIdx: Int?

        for rawLine in overlayText.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix(";") {
                continue
            }
            if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
                let sec = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
                    .trimmingCharacters(in: .whitespaces)
                let low = sec.lowercased()
                if let existing = overlayIndexByLower[low] {
                    currentOvIdx = existing
                } else {
                    let idx = overlaySections.count
                    overlaySections.append(OverlaySection(name: sec, lowerName: low, entries: []))
                    overlayIndexByLower[low] = idx
                    currentOvIdx = idx
                }
                continue
            }
            guard let sIdx = currentOvIdx, let eqIdx = trimmed.firstIndex(of: "=") else {
                continue
            }
            let keyLow = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces).lowercased()
            guard !keyLow.isEmpty else { continue }
            if let kPos = overlaySections[sIdx].entries.firstIndex(where: { $0.lowerKey == keyLow }) {
                overlaySections[sIdx].entries[kPos] = (keyLow, trimmed)
            } else {
                overlaySections[sIdx].entries.append((keyLow, trimmed))
            }
        }

        guard !overlaySections.isEmpty else { return baseData }

        struct BaseBlock {
            var headerLine: String?
            var lowerName: String
            var lines: [String]
        }

        let normalizedBaseLines = baseText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var blocks: [BaseBlock] = [BaseBlock(headerLine: nil, lowerName: "", lines: [])]
        var blockIdxByLower: [String: Int] = [:]

        for line in normalizedBaseLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["),
               !trimmed.hasPrefix("[;"),
               let closeIdx = trimmed.firstIndex(of: "]")
            {
                let sec = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
                    .trimmingCharacters(in: .whitespaces)
                let low = sec.lowercased()
                let bIdx = blocks.count
                blocks.append(BaseBlock(headerLine: line, lowerName: low, lines: []))
                if blockIdxByLower[low] == nil {
                    blockIdxByLower[low] = bIdx
                }
            } else {
                blocks[blocks.count - 1].lines.append(line)
            }
        }

        for ovSec in overlaySections where !ovSec.entries.isEmpty {
            if let bIdx = blockIdxByLower[ovSec.lowerName] {
                for (keyLow, newLine) in ovSec.entries {
                    var replaced = false
                    for lIdx in 0..<blocks[bIdx].lines.count {
                        let candidate = blocks[bIdx].lines[lIdx].trimmingCharacters(in: .whitespaces)
                        if candidate.isEmpty || candidate.hasPrefix(";") { continue }
                        if let eqIdx = candidate.firstIndex(of: "=") {
                            let existingKey = candidate[..<eqIdx].trimmingCharacters(in: .whitespaces).lowercased()
                            if existingKey == keyLow {
                                blocks[bIdx].lines[lIdx] = newLine
                                replaced = true
                                break
                            }
                        }
                    }
                    if !replaced {
                        var insertPos = blocks[bIdx].lines.count
                        while insertPos > 0
                            && blocks[bIdx].lines[insertPos - 1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        {
                            insertPos -= 1
                        }
                        blocks[bIdx].lines.insert(newLine, at: insertPos)
                    }
                }
            } else {
                let newIdx = blocks.count
                var secLines = ovSec.entries.map { $0.line }
                secLines.append("")
                blocks.append(BaseBlock(headerLine: "[\(ovSec.name)]", lowerName: ovSec.lowerName, lines: secLines))
                blockIdxByLower[ovSec.lowerName] = newIdx
            }
        }

        var outLines: [String] = []
        for blk in blocks {
            if let hdr = blk.headerLine {
                outLines.append(hdr)
            }
            outLines.append(contentsOf: blk.lines)
        }
        let joined = outLines.joined(separator: "\r\n")
        return Data(joined.utf8)
    }

    private static func parseZipEntries(_ zipData: Data) throws -> [String: Data] {
        let bytes = [UInt8](zipData)
        guard bytes.count >= 22 else {
            throw RA2LobbyError.assetsUnavailable("Truncated .ra2mp ZIP archive.")
        }

        @inline(__always) func u16(_ off: Int) -> UInt16 {
            UInt16(bytes[off]) | (UInt16(bytes[off + 1]) << 8)
        }
        @inline(__always) func u32(_ off: Int) -> UInt32 {
            UInt32(bytes[off])
                | (UInt32(bytes[off + 1]) << 8)
                | (UInt32(bytes[off + 2]) << 16)
                | (UInt32(bytes[off + 3]) << 24)
        }

        let minEOCD = max(0, bytes.count - 65_557)
        var eocdOffset = -1
        for pos in stride(from: bytes.count - 22, through: minEOCD, by: -1) {
            if bytes[pos] == 0x50 && bytes[pos + 1] == 0x4B && bytes[pos + 2] == 0x05 && bytes[pos + 3] == 0x06 {
                eocdOffset = pos
                break
            }
        }
        guard eocdOffset >= 0 else {
            throw RA2LobbyError.assetsUnavailable("Missing ZIP End-of-Central-Directory in .ra2mp package.")
        }

        let entryCount = Int(u16(eocdOffset + 10))
        let cdOffset = Int(u32(eocdOffset + 16))
        guard cdOffset >= 0 && cdOffset <= bytes.count else {
            throw RA2LobbyError.assetsUnavailable("Corrupt Central Directory offset in .ra2mp package.")
        }

        var result: [String: Data] = [:]
        var cursor = cdOffset
        for _ in 0..<entryCount {
            guard cursor + 46 <= bytes.count, u32(cursor) == 0x0201_4B50 else {
                throw RA2LobbyError.assetsUnavailable("Invalid Central Directory entry in .ra2mp package.")
            }
            let method = u16(cursor + 10)
            let compSize = Int(u32(cursor + 20))
            let uncompSize = Int(u32(cursor + 24))
            let nameLen = Int(u16(cursor + 28))
            let extraLen = Int(u16(cursor + 30))
            let commentLen = Int(u16(cursor + 32))
            let localHeaderOff = Int(u32(cursor + 42))

            guard cursor + 46 + nameLen + extraLen + commentLen <= bytes.count else {
                throw RA2LobbyError.assetsUnavailable("Truncated filename in .ra2mp Central Directory.")
            }
            let nameData = zipData.subdata(in: (cursor + 46)..<(cursor + 46 + nameLen))
            let entryName = String(data: nameData, encoding: .utf8) ?? RA2HTGB18030Codec.decode(nameData)
            cursor += 46 + nameLen + extraLen + commentLen

            guard localHeaderOff + 30 <= bytes.count, u32(localHeaderOff) == 0x0403_4B50 else {
                throw RA2LobbyError.assetsUnavailable("Invalid Local File Header in .ra2mp package.")
            }
            let localNameLen = Int(u16(localHeaderOff + 26))
            let localExtraLen = Int(u16(localHeaderOff + 28))
            let dataStart = localHeaderOff + 30 + localNameLen + localExtraLen
            guard compSize >= 0, dataStart + compSize <= bytes.count else {
                throw RA2LobbyError.assetsUnavailable("Truncated compressed data in .ra2mp package.")
            }
            if uncompSize > 64 * 1024 * 1024 {
                throw RA2LobbyError.assetsUnavailable("Map entry in .ra2mp exceeds 64 MiB safety limit.")
            }

            let compSlice = zipData.subdata(in: dataStart..<(dataStart + compSize))
            switch method {
            case 0:
                result[entryName] = compSlice
            case 8:
                if uncompSize == 0 && compSize == 0 {
                    result[entryName] = Data()
                } else {
                    do {
                        result[entryName] = try RA2HTZlibDecompressor.inflateRawDeflate(
                            compSlice,
                            maxOutputBytes: 64 * 1024 * 1024
                        )
                    } catch {
                        throw RA2LobbyError.assetsUnavailable("Failed to decompress DEFLATE entry in .ra2mp package.")
                    }
                }
            default:
                throw RA2LobbyError.assetsUnavailable("Unsupported ZIP compression method \(method) in .ra2mp package.")
            }
        }
        return result
    }

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            let idx = Int((crc ^ UInt32(b)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func buildStoredZip(entries: [(name: String, data: Data)]) -> Data {
        var localSection = Data()
        var centralSection = Data()

        func put16(_ dst: inout Data, _ v: UInt16) {
            dst.append(UInt8(v & 0xFF))
            dst.append(UInt8((v >> 8) & 0xFF))
        }
        func put32(_ dst: inout Data, _ v: UInt32) {
            dst.append(UInt8(v & 0xFF))
            dst.append(UInt8((v >> 8) & 0xFF))
            dst.append(UInt8((v >> 16) & 0xFF))
            dst.append(UInt8((v >> 24) & 0xFF))
        }

        for entry in entries {
            let localOffset = UInt32(localSection.count)
            let nameBytes = Data(entry.name.utf8)
            let crc = crc32(entry.data)
            let size32 = UInt32(entry.data.count)

            put32(&localSection, 0x0403_4B50)
            put16(&localSection, 20)
            put16(&localSection, 0)
            put16(&localSection, 0) // Stored
            put16(&localSection, 0)
            put16(&localSection, 0)
            put32(&localSection, crc)
            put32(&localSection, size32)
            put32(&localSection, size32)
            put16(&localSection, UInt16(nameBytes.count))
            put16(&localSection, 0)
            localSection.append(nameBytes)
            localSection.append(entry.data)

            put32(&centralSection, 0x0201_4B50)
            put16(&centralSection, 20)
            put16(&centralSection, 20)
            put16(&centralSection, 0)
            put16(&centralSection, 0)
            put16(&centralSection, 0)
            put16(&centralSection, 0)
            put32(&centralSection, crc)
            put32(&centralSection, size32)
            put32(&centralSection, size32)
            put16(&centralSection, UInt16(nameBytes.count))
            put16(&centralSection, 0)
            put16(&centralSection, 0)
            put16(&centralSection, 0)
            put16(&centralSection, 0)
            put32(&centralSection, 0)
            put32(&centralSection, localOffset)
            centralSection.append(nameBytes)
        }

        let cdOffset = UInt32(localSection.count)
        let cdSize = UInt32(centralSection.count)
        var out = localSection
        out.append(centralSection)
        put32(&out, 0x0605_4B50)
        put16(&out, 0)
        put16(&out, 0)
        put16(&out, UInt16(entries.count))
        put16(&out, UInt16(entries.count))
        put32(&out, cdSize)
        put32(&out, cdOffset)
        put16(&out, 0)
        return out
    }
}

// MARK: - 2B. Byte-Exact HTEsport.Client IniFile (0x5ed740..0x5eecc0) & MakeMap (0x526f4c..0x528f03)

/// Byte-exact replica of `HTEsport.Client.exe` `IniFile` (`0x5ed740..0x5eecc0`) so `mp.dat`
/// generated on iOS/iPadOS/Linux matches Windows PC `CRC32_IEEE(mp.dat)` bit-for-bit,
/// guaranteeing CnCNet `[Tunnel]` payload XOR key parity (`gamemd-spawn.exe` `0x00b7ba6c..0x00b7bb8f`).
final class RA2HTIniFile {
    enum DefaultEncoding {
        case cp936
        case utf8
    }

    struct Section {
        var name: String
        var keys: [(key: String, value: String)]
        fileprivate var keyIndexByOrdinal: [Data: Int]
    }

    private(set) var sections: [Section] = []
    private var sectionIndexByOrdinal: [Data: Int] = [:]
    private var baCounter: Int = 10_000_000

    init() {}

    @discardableResult
    private func ensureSectionIndex(_ sectionName: String) -> Int {
        let ord = Data(sectionName.utf8)
        if let existing = sectionIndexByOrdinal[ord] {
            return existing
        }
        let idx = sections.count
        sections.append(Section(name: sectionName, keys: [], keyIndexByOrdinal: [:]))
        sectionIndexByOrdinal[ord] = idx
        return idx
    }

    private func setStringValueAtSection(_ sIdx: Int, key: String, value: String) {
        guard !key.isEmpty else { return }
        let keyOrd = Data(key.utf8)
        if let kIdx = sections[sIdx].keyIndexByOrdinal[keyOrd] {
            sections[sIdx].keys[kIdx] = (key: key, value: value)
        } else {
            let newIdx = sections[sIdx].keys.count
            sections[sIdx].keys.append((key: key, value: value))
            sections[sIdx].keyIndexByOrdinal[keyOrd] = newIdx
        }
    }

    func setStringValue(sectionName: String, key: String, value: String) {
        guard !key.isEmpty else { return }
        let sIdx = ensureSectionIndex(sectionName)
        setStringValueAtSection(sIdx, key: key, value: value)
    }

    @discardableResult
    func parseBytes(
        _ rawData: Data,
        defaultEncoding: DefaultEncoding = .cp936,
        baseDirectory: URL? = nil
    ) -> RA2HTIniFile {
        let rawBytes = [UInt8](rawData)
        let text: String
        if rawBytes.count >= 3 && rawBytes[0] == 0xEF && rawBytes[1] == 0xBB && rawBytes[2] == 0xBF {
            text = String(decoding: rawBytes.dropFirst(3), as: UTF8.self)
        } else if rawBytes.count >= 2 && rawBytes[0] == 0xFF && rawBytes[1] == 0xFE {
            text = Self.decodeUTF16(Array(rawBytes.dropFirst(2)), littleEndian: true)
        } else if rawBytes.count >= 2 && rawBytes[0] == 0xFE && rawBytes[1] == 0xFF {
            text = Self.decodeUTF16(Array(rawBytes.dropFirst(2)), littleEndian: false)
        } else {
            switch defaultEncoding {
            case .cp936:
                text = RA2HTGB18030Codec.decodeCP936(rawData)
            case .utf8:
                text = String(decoding: rawBytes, as: UTF8.self)
            }
        }

        let utf8 = Array(text.utf8)
        let lineRanges = Self.dotnetReadLineRanges(utf8)
        var curSIdx = -1
        var li = 0

        while li < lineRanges.count {
            let r = lineRanges[li]
            li += 1
            var slice = utf8[r]

            // 0x5edab4..0x5edaf4: strip comment at first ';' BEFORE any trimming.
            if let semiIdx = slice.firstIndex(of: 0x3B) {
                slice = slice[slice.startIndex..<semiIdx]
            }
            if Self.dotnetIsNullOrWhitespace(slice) {
                continue
            }

            // 0x5edaf5..0x5edd0e: section header checked on UNTRIMMED line[0] == '['.
            if slice[slice.startIndex] == 0x5B {
                let afterOpen = slice.index(after: slice.startIndex)
                guard let closeIdx = slice[afterOpen...].firstIndex(of: 0x5D) else {
                    continue
                }
                let secName = String(decoding: slice[afterOpen..<closeIdx], as: UTF8.self)
                curSIdx = ensureSectionIndex(secName)
                continue
            }

            if curSIdx < 0 {
                continue
            }

            // 0x5edb00..0x5edc25: key=value or bare key (serialized as key=).
            if let eqIdx = slice.firstIndex(of: 0x3D) {
                var key = Self.dotnetTrim(slice[slice.startIndex..<eqIdx])
                var val = Self.dotnetTrim(slice[slice.index(after: eqIdx)...])
                guard !key.isEmpty else { continue }
                if key == "+" {
                    key = String(format: "$BA$%08d", baCounter)
                    baCounter += 1
                }
                if val == "$$$TextBlockBegin$$$" {
                    var tbLines: [String] = []
                    while li < lineRanges.count {
                        let tr = lineRanges[li]
                        li += 1
                        let tline = Self.dotnetTrim(utf8[tr])
                        if tline == "$$$TextBlockEnd$$$" {
                            break
                        }
                        tbLines.append(tline)
                    }
                    val = tbLines.joined(separator: "\r\n")
                }
                setStringValueAtSection(curSIdx, key: key, value: val)
            } else {
                let key = Self.dotnetTrim(slice)
                if !key.isEmpty {
                    setStringValueAtSection(curSIdx, key: key, value: "")
                }
            }
        }

        // 0x5ede30: optional [INISystem] BasedOn=<filename> inheritance.
        if let baseDir = baseDirectory,
           let sysIdx = sectionIndexByOrdinal[Data("INISystem".utf8)],
           let basedOn = sections[sysIdx].keys.first(where: { $0.key == "BasedOn" })?.value,
           !basedOn.isEmpty
        {
            let parentURL = baseDir.appendingPathComponent(basedOn)
            if let parentData = try? Data(contentsOf: parentURL) {
                let parent = RA2HTIniFile().parseBytes(
                    parentData,
                    defaultEncoding: .utf8,
                    baseDirectory: parentURL.deletingLastPathComponent()
                )
                parent.mergeWith(self)
                self.sections = parent.sections
                self.sectionIndexByOrdinal = parent.sectionIndexByOrdinal
            }
        }
        return self
    }

    @discardableResult
    func mergeWith(_ overlay: RA2HTIniFile) -> RA2HTIniFile {
        for sec in overlay.sections {
            for (k, v) in sec.keys {
                setStringValue(sectionName: sec.name, key: k, value: v)
            }
        }
        return self
    }

    /// Replicates `IniFile.WriteToStream` (`0x5edf00..0x5edfae`):
    /// writes CP936 (GB2312, no BOM) with `\r\n` after every section PLUS an extra final `\r\n` at EOF.
    func toCP936Data() -> Data {
        var totalCap = 4
        for sec in sections {
            totalCap += sec.name.utf8.count + 6
            for (k, v) in sec.keys {
                totalCap += k.utf8.count + v.utf8.count + 3
            }
        }
        var out = ""
        out.reserveCapacity(totalCap)
        for sec in sections {
            out.append("[")
            out.append(sec.name)
            out.append("]\r\n")
            for (k, v) in sec.keys {
                let outKey = (k.utf8.count == 12 && k.hasPrefix("$BA$")) ? "+" : k
                out.append(outKey)
                out.append("=")
                out.append(v)
                out.append("\r\n")
            }
            out.append("\r\n")
        }
        out.append("\r\n")
        return RA2HTGB18030Codec.encodeCP936(out)
    }

    private static func decodeUTF16(_ body: [UInt8], littleEndian: Bool) -> String {
        var u16 = [UInt16]()
        u16.reserveCapacity((body.count + 1) / 2)
        var i = 0
        while i + 1 < body.count {
            let word = littleEndian
                ? (UInt16(body[i]) | (UInt16(body[i + 1]) << 8))
                : ((UInt16(body[i]) << 8) | UInt16(body[i + 1]))
            u16.append(word)
            i += 2
        }
        if i < body.count {
            u16.append(0xFFFD)
        }
        return String(decoding: u16, as: UTF16.self)
    }

    private static func dotnetReadLineRanges(_ utf8: [UInt8]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(max(16, utf8.count / 24))
        var i = 0
        let n = utf8.count
        var start = 0
        while i < n {
            let b = utf8[i]
            if b == 0x0D || b == 0x0A {
                ranges.append(start..<i)
                if b == 0x0D && i + 1 < n && utf8[i + 1] == 0x0A {
                    i += 2
                } else {
                    i += 1
                }
                start = i
            } else {
                i += 1
            }
        }
        if start < n {
            ranges.append(start..<n)
        }
        return ranges
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always)
    private static func isDotNetWhitespaceScalar(_ v: UInt32) -> Bool {
        switch v {
        case 0x0009...0x000D, 0x0020, 0x0085, 0x00A0, 0x1680,
             0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
            return true
        default:
            return false
        }
    }

    private static func dotnetIsNullOrWhitespace(_ slice: ArraySlice<UInt8>) -> Bool {
        if slice.isEmpty { return true }
        var hasHighByte = false
        for b in slice {
            if b >= 0x80 {
                hasHighByte = true
                break
            }
            if !isASCIIWhitespace(b) {
                return false
            }
        }
        if !hasHighByte {
            return true
        }
        let s = String(decoding: slice, as: UTF8.self)
        return s.unicodeScalars.allSatisfy { isDotNetWhitespaceScalar($0.value) }
    }

    private static func dotnetTrim(_ slice: ArraySlice<UInt8>) -> String {
        if slice.isEmpty { return "" }
        var lo = slice.startIndex
        var hi = slice.endIndex
        while lo < hi && slice[lo] < 0x80 && isASCIIWhitespace(slice[lo]) {
            lo += 1
        }
        while hi > lo && slice[hi - 1] < 0x80 && isASCIIWhitespace(slice[hi - 1]) {
            hi -= 1
        }
        if lo == hi { return "" }
        if slice[lo] < 0x80 && slice[hi - 1] < 0x80 {
            return String(decoding: slice[lo..<hi], as: UTF8.self)
        }
        let s = String(decoding: slice[lo..<hi], as: UTF8.self)
        let scalars = Array(s.unicodeScalars)
        var sLo = 0
        var sHi = scalars.count
        while sLo < sHi && isDotNetWhitespaceScalar(scalars[sLo].value) {
            sLo += 1
        }
        while sHi > sLo && isDotNetWhitespaceScalar(scalars[sHi - 1].value) {
            sHi -= 1
        }
        if sLo == 0 && sHi == scalars.count {
            return s
        }
        var trimmed = String.UnicodeScalarView()
        trimmed.append(contentsOf: scalars[sLo..<sHi])
        return String(trimmed)
    }
}

/// Replicates `Binkw64.dll` (`0x1001f8a0..0x1001fc50`) `CINI=` rule serializer used for `.ra2mp` `V4`/`V5`/`V6`:
/// 1. Single `\r\n` line endings with NO blank line between sections and a single `\r\n` at EOF.
/// 2. Empty sections (0 valid `key=val` entries) are skipped completely.
/// 3. Strips `;` comments first, trims only `key` (left of `=`), and preserves raw leading/trailing spaces on `val` (right of `=`).
/// 4. Anonymous `+=` entries remain independent; section names are case-sensitive order-preserving; normal duplicate keys overwrite in-place; output is CP936.
enum RA2HTBinkw64IniMerger {
    private struct Section {
        var name: String
        var entries: [(id: String, outKey: String, value: String)]
        var indexById: [String: Int]
    }

    @inline(__always)
    private static func isWS(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    private static func trimASCII(_ buf: [UInt8], _ loIn: Int, _ hiIn: Int) -> Range<Int> {
        var lo = loIn
        var hi = hiIn
        while lo < hi && isWS(buf[lo]) { lo += 1 }
        while hi > lo && isWS(buf[hi - 1]) { hi -= 1 }
        return lo..<hi
    }

    static func merge(baseMapData: Data, overlays: [Data]) -> Data {
        var sections: [Section] = []
        var sectionIndexByName: [String: Int] = [:]
        var anonCounter = 0

        func decodeStream(_ data: Data) -> String {
            let bytes = [UInt8](data)
            if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
                return String(decoding: bytes.dropFirst(3), as: UTF8.self)
            }
            return RA2HTGB18030Codec.decodeCP936(data)
        }

        func ingest(_ raw: Data) {
            guard !raw.isEmpty else { return }
            let utf8 = Array(decodeStream(raw).utf8)
            let n = utf8.count
            var currentSecIdx: Int?
            var i = 0

            while i < n {
                let lineStart = i
                while i < n && utf8[i] != 0x0D && utf8[i] != 0x0A {
                    i += 1
                }
                let lineEnd = i
                if i < n {
                    if utf8[i] == 0x0D && i + 1 < n && utf8[i + 1] == 0x0A {
                        i += 2
                    } else {
                        i += 1
                    }
                }

                var contentEnd = lineEnd
                var p = lineStart
                while p < lineEnd {
                    if utf8[p] == 0x3B { // ';'
                        contentEnd = p
                        break
                    }
                    p += 1
                }

                let tr = trimASCII(utf8, lineStart, contentEnd)
                if tr.isEmpty {
                    continue
                }
                if utf8[tr.lowerBound] == 0x5B { // '['
                    var closePos = -1
                    var q = tr.lowerBound + 1
                    while q < tr.upperBound {
                        if utf8[q] == 0x5D { // ']'
                            closePos = q
                            break
                        }
                        q += 1
                    }
                    if closePos > tr.lowerBound {
                        let secName = String(decoding: utf8[(tr.lowerBound + 1)..<closePos], as: UTF8.self)
                        if let existing = sectionIndexByName[secName] {
                            currentSecIdx = existing
                        } else {
                            let idx = sections.count
                            sections.append(Section(name: secName, entries: [], indexById: [:]))
                            sectionIndexByName[secName] = idx
                            currentSecIdx = idx
                        }
                        continue
                    }
                }

                guard let sIdx = currentSecIdx else { continue }
                var eqPos = -1
                var q = lineStart
                while q < contentEnd {
                    if utf8[q] == 0x3D { // '='
                        eqPos = q
                        break
                    }
                    q += 1
                }
                guard eqPos >= lineStart else { continue }
                let keyRange = trimASCII(utf8, lineStart, eqPos)
                guard !keyRange.isEmpty else { continue }
                let key = String(decoding: utf8[keyRange], as: UTF8.self)
                let val = String(decoding: utf8[(eqPos + 1)..<contentEnd], as: UTF8.self)
                if key == "+" {
                    let uid = "$ANON$\(anonCounter)"
                    anonCounter += 1
                    sections[sIdx].entries.append((id: uid, outKey: "+", value: val))
                } else if let pos = sections[sIdx].indexById[key] {
                    sections[sIdx].entries[pos].value = val
                } else {
                    let pos = sections[sIdx].entries.count
                    sections[sIdx].entries.append((id: key, outKey: key, value: val))
                    sections[sIdx].indexById[key] = pos
                }
            }
        }

        ingest(baseMapData)
        for ov in overlays {
            ingest(ov)
        }

        var totalCap = 64
        for sec in sections where !sec.entries.isEmpty {
            totalCap += sec.name.utf8.count + 4
            for ent in sec.entries {
                totalCap += ent.outKey.utf8.count + ent.value.utf8.count + 3
            }
        }
        var out = ""
        out.reserveCapacity(totalCap)
        for sec in sections where !sec.entries.isEmpty {
            out.append("[")
            out.append(sec.name)
            out.append("]\r\n")
            for ent in sec.entries {
                out.append(ent.outKey)
                out.append("=")
                out.append(ent.value)
                out.append("\r\n")
            }
        }
        return RA2HTGB18030Codec.encodeCP936(out)
    }
}

/// Replicates `HTEsport.Client.exe` `MakeMap` (`0x526f4c..0x528f03`, `BuildIniList` @ `0x52871c`,
/// `MapModeGetFileName` @ `0x528e28`, `ParamsGetIniFileName` @ `0x528e8c`).
enum RA2HTMakeMapSynthesizer {
    static let paramIniChecks: [(index: Int, fileName: String)] = [
        (15, "Standard.ini"),
        (20, "Standard.ini"),
        (16, "Standard.ini"),
        (9, "No Spawn Previews.ini"),
        (4, "Brutal AI.ini"),
        (8, "Allies Allowed.ini"),
        (10, "No Dog Engi Eat.ini"),
        (17, "No_France.ini")
    ]

    static func modeIniFileName(for mode: Int32) -> String {
        switch mode {
        case 1, 2, 10: return "Standard.ini"
        case 3: return "Cooperative.ini"
        case 4: return "Unholy Alliance.ini"
        case 5: return "Megawealth.ini"
        case 6: return "Land Rush.ini"
        case 7: return "Meat Grinder.ini"
        case 8: return "Naval War.ini"
        case 9: return "Team Alliance.ini"
        case 11: return "PickBox.ini"
        case 12: return "Weeder.ini"
        default: return "Standard.ini"
        }
    }

    static func buildIniList(params: [Int32], mode: Int32) -> [String] {
        var selected: [String] = []
        for item in paramIniChecks where item.index < params.count {
            if (params[item.index] % 2) == 1 {
                selected.append(item.fileName)
            }
        }
        selected.append(modeIniFileName(for: mode))
        return selected
    }

    static func prioritizedAssetDirectories(_ assetDirectories: [URL], userDirectory: URL? = nil) -> [URL] {
        var ordered: [URL] = []
        var seen = Set<String>()
        func appendUnique(_ url: URL) {
            let key = url.standardizedFileURL.path
            if seen.insert(key).inserted {
                ordered.append(url)
            }
        }
        if let userDir = userDirectory {
            appendUnique(userDir)
        }
        for dir in assetDirectories {
            appendUnique(dir)
        }
        return ordered
    }

    static func resolveINI2Directory(userDirectory: URL? = nil, in assetDirectories: [URL]) -> URL? {
        let fm = FileManager.default
        func hasINI2RuleFiles(_ candidate: URL) -> Bool {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
            return fm.fileExists(atPath: candidate.appendingPathComponent("PickBox.ini").path)
                || fm.fileExists(atPath: candidate.appendingPathComponent("Allies Allowed.ini").path)
                || fm.fileExists(atPath: candidate.appendingPathComponent("Standard.ini").path)
        }

        if let userDir = userDirectory {
            let dynamicCandidates = [
                userDir.appendingPathComponent("HTUpdate/RA2/INI2", isDirectory: true),
                userDir.appendingPathComponent("INI2", isDirectory: true),
                userDir.appendingPathComponent("RA2/INI2", isDirectory: true)
            ]
            for cand in dynamicCandidates where hasINI2RuleFiles(cand) {
                return cand
            }
        }

        for dir in prioritizedAssetDirectories(assetDirectories) {
            let candidates = [
                dir.appendingPathComponent("HTUpdate/RA2/INI2", isDirectory: true),
                dir.appendingPathComponent("INI2", isDirectory: true),
                dir.appendingPathComponent("RA2/INI2", isDirectory: true),
                dir,
                dir.deletingLastPathComponent().appendingPathComponent("INI2", isDirectory: true)
            ]
            for cand in candidates where hasINI2RuleFiles(cand) {
                return cand
            }
        }
        return nil
    }

    static func synthesizeMpDat(
        baseMapData: Data,
        params: [Int32],
        mode: Int32 = 1,
        ini2Directory: URL? = nil,
        ini2Overrides: [String: Data]? = nil
    ) -> Data {
        var src = baseMapData
        if src.count > 2 {
            let prefix2 = [UInt8](src.prefix(2))
            if prefix2[0] == 0xFF && prefix2[1] == 0xFE {
                let sample = [UInt8](src.dropFirst(2).prefix(64))
                if !sample.contains(0x00) {
                    src = RA2HTMapValidator.stripRa2mpFakeFFFEAndComments(src)
                }
            }
        }

        let baseIni = RA2HTIniFile().parseBytes(src, defaultEncoding: .cp936)
        let fm = FileManager.default

        for iniName in buildIniList(params: params, mode: mode) {
            var rawRule: Data?
            var ruleBaseDir: URL?
            if let overrideData = ini2Overrides?[iniName] {
                rawRule = overrideData
            } else if let ini2Dir = ini2Directory {
                let candidateURL = ini2Dir.appendingPathComponent(iniName)
                if fm.fileExists(atPath: candidateURL.path),
                   let diskRule = try? Data(contentsOf: candidateURL)
                {
                    rawRule = diskRule
                    ruleBaseDir = ini2Dir
                }
            }
            if let ruleData = rawRule {
                let overlayIni = RA2HTIniFile().parseBytes(
                    ruleData,
                    defaultEncoding: .utf8,
                    baseDirectory: ruleBaseDir
                )
                baseIni.mergeWith(overlayIni)
            }
        }
        return baseIni.toCP936Data()
    }
}

// MARK: - 3. Perspective-Rotated spawn.ini Synthesizer (Dotted-Quad [Tunnel] Ip)

enum RA2HTSpawnSynthesizer {
    static let allyKeys: [String] = [
        "HouseAllyOne",
        "HouseAllyTwo",
        "HouseAllyThree",
        "HouseAllyFour",
        "HouseAllyFive",
        "HouseAllySix",
        "HouseAllySeven"
    ]

    /// Normalizes a CnCNet `[Tunnel]` virtual port from `r2g_gameStart` where live HTPlatform `:17411`
    /// sign-extends 16-bit ports `32768..65535` into negative `Int32` values (`-32768..-1`, e.g. `-190 -> 65346`).
    static func normalizeTunnelVirtualPort(_ rawPort: Int32, fallback: Int32) -> Int32 {
        let u16 = UInt16(truncatingIfNeeded: rawPort)
        return u16 != 0 ? Int32(u16) : fallback
    }

    /// Normalizes a tunnel address into dotted-quad IPv4 (`a.b.c.d`) required by Darwin/POSIX `aot/runtime`.
    static func normalizeDottedTunnelIPv4(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if RA2LANInterfaceEnumerator.parseIPv4Octets(trimmed) != nil {
            return trimmed
        }
        // If an integer Binkw64 representation ever appears, convert back to dotted IPv4.
        if let signed32 = Int32(trimmed) {
            let be = UInt32(bitPattern: signed32).bigEndian
            return RA2LANInterfaceEnumerator.uint32ToDotted(be)
        }
        if let unsigned32 = UInt32(trimmed) {
            return RA2LANInterfaceEnumerator.uint32ToDotted(unsigned32)
        }
        return nil
    }

    static func synthesizeSpawnIni(
        gameStart: RA2HTWireGameStart,
        localUid: Int32,
        roomPlayersHint: [RA2HTWireRoomPlayerInfo]? = nil
    ) throws -> String {
        // Disassembled in CopySpawner (0x5283d9): tag 3 gameMode == 4 selects GongHui MODGH.dat;
        // tag 11 ares != 0 requires Ares DLL. tag 4 mapMode (1..12) is the gameplay rules mode!
        if gameStart.ares != 0 || gameStart.gameMode == 4 {
            throw RA2LobbyError.invalidConfiguration(
                "Unsupported mod room: Ares and GongHui DLL mods are not supported on the native iPadOS Yuri's Revenge 1.001 engine."
            )
        }

        struct NormalizedHTHouse {
            let originalIndex: Int
            let player: RA2HTWireGameStartPlayer
            let isHuman: Bool
            let isSpectator: Bool
            let resolvedSide: Int32
            let resolvedColor: Int
            let explicitLocation: Int?
            let team: Int32
        }

        // Partition and bound `gameStart.players` against top-level `playerCount` (tag 8) and
        // `aiPlayers` (tag 9) + `_302RoomInfo.occupied` hints so unoccupied/closed Protobuf v3
        // default entries (`uid == 0, isai == 0`) are NEVER misclassified as an extra Hard AI.
        let rawPlayers = gameStart.players
        let hasTopLevelCounts = (gameStart.playerCount > 0 || gameStart.aiPlayers > 0)
        let maxHumanCount = (gameStart.playerCount > 0) ? Int(gameStart.playerCount) : 8
        let maxAICount = hasTopLevelCounts ? max(0, Int(gameStart.aiPlayers)) : 8
        let hintMatchesRaw = (roomPlayersHint?.count == rawPlayers.count)

        var humanEntries: [(idx: Int, player: RA2HTWireGameStartPlayer)] = []
        var aiCandidates: [(idx: Int, player: RA2HTWireGameStartPlayer, isAllZeroDefault: Bool)] = []

        for (rawIdx, p) in rawPlayers.enumerated() {
            if hintMatchesRaw, let hintSlot = roomPlayersHint?[rawIdx] {
                if hintSlot.occupied != RA2HTWireSlotState.occupiedActive && p.uid <= 0 {
                    continue
                }
            }
            let isHuman = (p.uid > 0 || p.isai < 0)
            if isHuman {
                if p.uid <= 0 && p.nick.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
                humanEntries.append((rawIdx, p))
            } else if p.uid == 0 && p.isai >= 0 && p.isai <= 2 {
                let isDefaultZero = p.nick.isEmpty
                    && p.side == 0
                    && p.color == 0
                    && p.location <= 0
                    && p.team == 0
                    && p.isai == 0
                    && p.port == 0
                    && p.acco.isEmpty
                aiCandidates.append((rawIdx, p, isDefaultZero))
            }
        }

        if humanEntries.count > maxHumanCount {
            var keptHumans: [(idx: Int, player: RA2HTWireGameStartPlayer)] = []
            for h in humanEntries {
                if keptHumans.count < maxHumanCount || h.player.uid == localUid {
                    if keptHumans.count == maxHumanCount,
                       let dropIdx = keptHumans.lastIndex(where: { $0.player.uid != localUid })
                    {
                        keptHumans.remove(at: dropIdx)
                    }
                    keptHumans.append(h)
                }
            }
            humanEntries = keptHumans
        }

        if aiCandidates.count > maxAICount {
            // Drop unconfigured all-zero Protobuf3 default trailing/middle slots first before truncating.
            while aiCandidates.count > maxAICount,
                  let defaultIdx = aiCandidates.lastIndex(where: { $0.isAllZeroDefault })
            {
                aiCandidates.remove(at: defaultIdx)
            }
            if aiCandidates.count > maxAICount {
                aiCandidates = Array(aiCandidates.prefix(maxAICount))
            }
        }

        let mergedActive: [(idx: Int, player: RA2HTWireGameStartPlayer)] = (
            humanEntries + aiCandidates.map { ($0.idx, $0.player) }
        ).sorted { $0.idx < $1.idx }

        let players = mergedActive.map { $0.player }
        guard let localIdx = players.firstIndex(where: { ($0.uid > 0 || $0.isai < 0) && $0.uid == localUid }) else {
            throw RA2LobbyError.invalidConfiguration(
                "Local player UID \(localUid) is missing from the match launch roster."
            )
        }

        let aiRequestedColors = Set(
            players
                .filter { $0.uid == 0 && $0.isai >= 0 && $0.color >= 0 && $0.color <= 7 }
                .map { Int($0.color) }
        )
        var usedHumanColors: Set<Int> = []
        var seenExplicitLocations: Set<Int> = []
        var normHumans: [NormalizedHTHouse] = []
        var normAIs: [NormalizedHTHouse] = []

        for (idx, p) in players.enumerated() {
            let isHuman = (p.uid > 0 || p.isai < 0)
            let isSpec = (isHuman && p.side == RA2HTWireSlotState.sideSpectator)
            let resolvedSide: Int32
            if isSpec {
                resolvedSide = 0
            } else if p.side >= 0 && p.side <= 9 {
                resolvedSide = p.side
            } else if p.side == RA2HTWireSlotState.sideRandomAllies {
                resolvedSide = Int32(abs(Int(gameStart.seed) &+ idx) % 5)
            } else if p.side == RA2HTWireSlotState.sideRandomSoviet {
                resolvedSide = Int32(5 + (abs(Int(gameStart.seed) &+ idx) % 4))
            } else {
                resolvedSide = Int32(abs(Int(gameStart.seed) &+ idx) % 10)
            }

            let candidateColor: Int = (p.color >= 0 && p.color <= 7)
                ? Int(p.color)
                : (abs(Int(gameStart.seed) &+ idx) % 8)
            let resolvedColor: Int
            if isHuman {
                if !usedHumanColors.contains(candidateColor) {
                    resolvedColor = candidateColor
                } else if let freeNonAIColor = (0..<8).first(where: { !usedHumanColors.contains($0) && !aiRequestedColors.contains($0) }) {
                    resolvedColor = freeNonAIColor
                } else if let freeHumanColor = (0..<8).first(where: { !usedHumanColors.contains($0) }) {
                    resolvedColor = freeHumanColor
                } else {
                    resolvedColor = candidateColor
                }
                usedHumanColors.insert(resolvedColor)
            } else {
                resolvedColor = candidateColor
            }

            // Verified in MakeSpawn (0x529cf5): random location remains Location = 20 in _305GameStart
            // and MUST omit its MultiX key in [SpawnLocations] without throwing an error.
            let explicitLoc: Int?
            if !isSpec && p.location >= 0 && p.location <= 7 {
                let loc = Int(p.location)
                if seenExplicitLocations.contains(loc) {
                    throw RA2LobbyError.invalidConfiguration(
                        "Duplicate starting position \(loc + 1) selected by multiple participants."
                    )
                }
                seenExplicitLocations.insert(loc)
                explicitLoc = loc
            } else {
                explicitLoc = nil
            }

            let entry = NormalizedHTHouse(
                originalIndex: idx,
                player: p,
                isHuman: isHuman,
                isSpectator: isSpec,
                resolvedSide: resolvedSide,
                resolvedColor: resolvedColor,
                explicitLocation: explicitLoc,
                team: p.team
            )
            if isHuman {
                normHumans.append(entry)
            } else {
                normAIs.append(entry)
            }
        }

        guard let localHouse = normHumans.first(where: { $0.originalIndex == localIdx }) else {
            throw RA2LobbyError.invalidConfiguration(
                "Local player UID \(localUid) is missing from the match launch roster."
            )
        }
        let localPlayer = localHouse.player
        var params = gameStart.params
        while params.count < 29 {
            params.append(RA2HTProtocolDefaults.defaultParams29[params.count])
        }
        while params.count < 30 {
            params.append(0)
        }

        // Verified in MakeSpawn (0x52972c..0x52974a): boolean rules are active only for 1 (on) or 3 (locked-on);
        // value 2 means map-locked off and MUST render "No", never "Yes".
        func isRuleOn(_ v: Int32) -> Bool { v == 1 || v == 3 }
        func yn(_ v: Int32) -> String { isRuleOn(v) ? "Yes" : "No" }
        func tfPascal(_ v: Int32) -> String { v == 1 ? "True" : "False" }

        let isSingle = gameStart.isSinglePlayer || normHumans.count <= 1
        let sanitizedLocalName = sanitizeIniPlayerName(localPlayer.nick, fallback: "Player\(localIdx + 1)")
        // Verified in MakeSpawn (0x529128..0x529152):
        // - tag 3 `gameMode` is the engine variant (`1` = Classic RA2 -> `Ra2Mode=Yes`, `2`/`0` = Yuri's Revenge -> `Ra2Mode=No`).
        // - tag 4 `mapMode` is the gameplay rules mode (`1..12`, e.g. `9` = Team Alliance) -> `[Settings] GameMode=<mapMode>`.
        let resolvedGameMode: Int32 = gameStart.mapMode > 0 ? gameStart.mapMode : 1
        let resolvedGameVersion: Int32 = (params[24] == 1) ? 1 : 0

        var lines: [String] = [
            "[Settings]",
            "Name=\(sanitizedLocalName)",
            "Scenario=mp.dat",
            "Side=\(localHouse.resolvedSide)",
            "IsSpectator=\(localHouse.isSpectator ? "True" : "False")",
            "Color=\(localHouse.resolvedColor)",
            "CustomLoadScreen=",
            "AIPlayers=\(normAIs.count)",
            "PlayerCount=\(normHumans.count)",
            "Seed=\(gameStart.seed)",
            "Ra2Mode=\(gameStart.gameMode == 1 ? "Yes" : "No")",
            "GameMode=\(resolvedGameMode)",
            "Bases=Yes",
            "FogOfWar=No",
            "SidebarHack=Yes",
            "AttackNeutralUnits=Yes",
            "ConnTimeout=600",
            "ReconnectTimeout=400",
            "disable_reconn=\(tfPascal(params[12]))",
            "clicks=10",
            "quick_match=\(tfPascal(params[21]))",
            "fix_bug=\(tfPascal(params[17]))",
            "AST=\(tfPascal(params[17]))",
            "UU=\(localUid)",
            "block_t=false"
        ]
        // Verified in MakeSpawn (0x52944a..0x529490) + gamemd-spawn.exe (0x00b7d353..0x00b7d473):
        // When `!isSingle && params[23] == 1`, Windows emits `Protocol=1` (classic lockstep `FrameSendRate=4, MaxAhead=24`,
        // rejecting `0x2f PACKETTIMING` / `0x21 MEGAFRAMEINFO`). Omitting `Protocol=1` runs v2 dynamic protocol (`[0x00bb3340]=1`)
        // and causes an immediate Frame-0 protocol mismatch disconnect against Windows peers when `params[23] == 1`!
        if !isSingle && params[23] == 1 {
            lines.append("Protocol=1")
        }
        lines += [
            "DisableChat=\(tfPascal(params[14]))",
            "ShortGame=\(yn(params[0]))",
            "Crates=\(yn(params[1]))",
            "BuildOffAlly=\(yn(params[2]))",
            "Superweapons=\(yn(params[3]))",
            "MCVRedeploy=\(yn(params[5]))",
            "MultiEngineer=\(yn(params[6]))",
            "BridgeDestroy=\(yn(params[7]))",
            "AlliesAllowed=\(yn(params[8]))",
            "ally_repair=\(params[25] == 1 ? "true" : "false")",
            "UnitCount=\(params[26])",
            "Credits=\(params[27])",
            "GameSpeed=\(params[28])",
            "Port=\(normalizeTunnelVirtualPort(localPlayer.port, fallback: 28581))",
            "GameID=\(gameStart.gameID)",
            "game_version=\(resolvedGameVersion)",
            ""
        ]

        if !isSingle {
            let rawTunnel = gameStart.tunnel.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTunnelPort = normalizeTunnelVirtualPort(gameStart.tunnelPort, fallback: 0)
            if !rawTunnel.isEmpty && resolvedTunnelPort > 0 {
                guard let dottedIP = normalizeDottedTunnelIPv4(rawTunnel) else {
                    throw RA2LobbyError.invalidConfiguration(
                        "Invalid UDP tunnel relay IPv4 address: \(rawTunnel)."
                    )
                }
                lines += [
                    "[Tunnel]",
                    "Ip=\(dottedIP)",
                    "Port=\(resolvedTunnelPort)",
                    ""
                ]
            }
        }

        var otherIndex = 1
        for peerHouse in normHumans where peerHouse.originalIndex != localIdx {
            let peer = peerHouse.player
            let peerName = sanitizeIniPlayerName(peer.nick, fallback: "Peer\(otherIndex)")
            let peerPort = normalizeTunnelVirtualPort(peer.port, fallback: Int32(28581 + otherIndex))
            lines += [
                "[Other\(otherIndex)]",
                "Name=\(peerName)",
                "Side=\(peerHouse.resolvedSide)",
                "IsSpectator=\(peerHouse.isSpectator ? "True" : "False")",
                "Color=\(peerHouse.resolvedColor)",
                "Ip=0.0.0.0",
                "Port=\(peerPort)",
                ""
            ]
            otherIndex += 1
        }

        // Global perspective-independent engine House order (gamemd-spawn.exe Assign_Houses 0x00687f10):
        // Houses[0..<nHumans] = all humans sorted strictly ascending by resolved Color (0..7)
        // Houses[nHumans..<nHumans+nAIs] = all AIs in [HouseCountries] Multi<nHumans+1>.. order
        let orderedHumans = normHumans.sorted { $0.resolvedColor < $1.resolvedColor }
        let orderedHouses = orderedHumans + normAIs

        var spawnLocs: [String] = []
        for (hidx, house) in orderedHouses.enumerated() {
            if let loc = house.explicitLocation {
                spawnLocs.append("Multi\(hidx + 1)=\(loc)")
            }
        }

        var handicaps: [String] = []
        var countries: [String] = []
        var colors: [String] = []
        for (aiOffset, aiHouse) in normAIs.enumerated() {
            let multiIdx = orderedHumans.count + 1 + aiOffset
            // HTPlatform AI wire code (0x528fa0): 0=Hard(0), 1=Normal(1), 2=Easy(2)
            let handicap = max(0, min(2, Int(aiHouse.player.isai)))
            handicaps.append("Multi\(multiIdx)=\(handicap)")
            countries.append("Multi\(multiIdx)=\(aiHouse.resolvedSide)")
            colors.append("Multi\(multiIdx)=\(aiHouse.resolvedColor)")
        }

        // Verified in MakeSpawn (0x529c75..0x529cce): any spectator slot (Side == 10) must also emit
        // Multi<k>=Yes under a dedicated [IsSpectator] section using the global orderedHouses index.
        var spectatorEntries: [String] = []
        for (hidx, house) in orderedHouses.enumerated() where house.isSpectator {
            spectatorEntries.append("Multi\(hidx + 1)=Yes")
        }

        if !spectatorEntries.isEmpty {
            lines += ["[IsSpectator]"] + spectatorEntries + [""]
        }
        if !spawnLocs.isEmpty {
            lines += ["[SpawnLocations]"] + spawnLocs + [""]
        }
        if !handicaps.isEmpty {
            lines += ["[HouseHandicaps]"] + handicaps + [""]
        }
        if !countries.isEmpty {
            lines += ["[HouseCountries]"] + countries + [""]
        }
        if !colors.isEmpty {
            lines += ["[HouseColors]"] + colors + [""]
        }

        for (hidx, house) in orderedHouses.enumerated() where !house.isSpectator && house.team > 0 {
            let allies = orderedHouses.enumerated().compactMap { (oidx, other) -> Int? in
                (oidx != hidx && !other.isSpectator && other.team == house.team) ? oidx : nil
            }
            if !allies.isEmpty {
                lines.append("[Multi\(hidx + 1)_Alliances]")
                for (k, zeroBasedHouse) in allies.prefix(allyKeys.count).enumerated() {
                    lines.append("\(allyKeys[k])=\(zeroBasedHouse)")
                }
                lines.append("")
            }
        }

        while lines.last == "" {
            lines.removeLast()
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func sanitizeIniPlayerName(_ raw: String, fallback: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : String(trimmed.prefix(24))
    }
}

// MARK: - 4. Section 5.4 Massive Room Directory Anti-Jitter Store

final class RA2HTRoomDirectoryStore {
    struct StoredEntry: Equatable {
        var summary: RA2HTRoomSummary
        var firstSeenSeq: UInt64
    }

    private var shards: [Int32: [Int32: StoredEntry]] = [:]
    private var shardDtime: [Int32: Int64] = [:]
    private var firstSeenSeqByKey: [String: UInt64] = [:]
    private var nextSeq: UInt64 = 1
    private(set) var fakeToRealRoomId: [Int32: Int32] = [:]

    private(set) var query = RA2HTRoomQuery()
    private(set) var isFrozen: Bool = false
    private(set) var pendingBufferedUpdatesCount: Int = 0
    private(set) var revision: UInt64 = 0
    private var frozenBaseEntries: [StoredEntry] = []

    private(set) var currentSnapshot = RA2HTRoomDirectorySnapshot(
        revision: 0,
        rooms: [],
        totalOnlineRoomsCount: 0,
        availablePartitions: [],
        isFrozen: false,
        pendingBufferedUpdatesCount: 0,
        updatedAt: Date()
    )

    func clear(now: Date = Date()) -> RA2HTRoomDirectorySnapshot {
        shards.removeAll()
        shardDtime.removeAll()
        firstSeenSeqByKey.removeAll()
        fakeToRealRoomId.removeAll()
        nextSeq = 1
        isFrozen = false
        pendingBufferedUpdatesCount = 0
        frozenBaseEntries.removeAll()
        revision &+= 1
        currentSnapshot = RA2HTRoomDirectorySnapshot(
            revision: revision,
            rooms: [],
            totalOnlineRoomsCount: 0,
            availablePartitions: [],
            isFrozen: false,
            pendingBufferedUpdatesCount: 0,
            updatedAt: now
        )
        return currentSnapshot
    }

    func resolveWireRoomId(forRoomNumber roomNumber: Int32) -> Int32 {
        fakeToRealRoomId[roomNumber] ?? roomNumber
    }

    func knownSummary(forRoomNumberOrId id: Int32) -> RA2HTRoomSummary? {
        let resolved = resolveWireRoomId(forRoomNumber: id)
        for shardMap in shards.values {
            if let hit = shardMap[resolved] {
                return hit.summary
            }
        }
        return nil
    }

    /// Ingests an `r2g_roomlist` packet. Returns `false` if dropped due to stale `dtime`.
    func ingest(_ packet: RA2HTWireRoomList, now: Date = Date()) -> Bool {
        let shardId = packet.roomsvrid
        let dtime = packet.dtime
        if dtime > 0, let prev = shardDtime[shardId], prev > 0, dtime < prev {
            return false
        }
        if dtime > 0 {
            shardDtime[shardId] = dtime
        }

        var shardEntries: [Int32: StoredEntry] = [:]
        shardEntries.reserveCapacity(packet.rooms.count)

        for item in packet.rooms {
            let rid = item.roomid
            let dispNum = item.fakeroomid > 0 ? item.fakeroomid : rid
            let compKey = "\(shardId):\(rid)"
            let seq: UInt64
            if let existingSeq = firstSeenSeqByKey[compKey] {
                seq = existingSeq
            } else {
                seq = nextSeq
                nextSeq &+= 1
                firstSeenSeqByKey[compKey] = seq
            }

            fakeToRealRoomId[dispNum] = rid
            fakeToRealRoomId[rid] = rid

            let isStarted = (item.roomtype & 0x100) != 0
            let isLocked = (item.roomtype & 0x200) != 0
            let category = Self.classifyCategory(roomtype: item.roomtype)
            let variant = Self.classifyVariant(
                maptype: item.maptype,
                gamemode: item.gamemode,
                roomtype: item.roomtype
            )

            let summary = RA2HTRoomSummary(
                internalRoomId: rid,
                displayRoomNumber: dispNum,
                shardId: shardId,
                roomName: item.roomname,
                mapName: item.mapname,
                variant: variant,
                category: category,
                currentPlayers: max(0, Int(item.playersNum)),
                maxPlayers: max(1, Int(item.maxPlayersNum)),
                isPasswordProtected: isLocked,
                isStarted: isStarted,
                isClassic1006Style: item.oldstyle == 1
            )
            shardEntries[rid] = StoredEntry(summary: summary, firstSeenSeq: seq)
        }

        shards[shardId] = shardEntries

        if isFrozen {
            pendingBufferedUpdatesCount += 1
            // Never mutate visible `rooms` while frozen; only update buffered counter metadata.
            currentSnapshot = RA2HTRoomDirectorySnapshot(
                revision: currentSnapshot.revision,
                rooms: currentSnapshot.rooms,
                totalOnlineRoomsCount: totalLiveRoomsCount(),
                availablePartitions: shards.keys.sorted(),
                isFrozen: true,
                pendingBufferedUpdatesCount: pendingBufferedUpdatesCount,
                updatedAt: currentSnapshot.updatedAt
            )
        }
        return true
    }

    func emitLiveSnapshot(now: Date = Date()) -> RA2HTRoomDirectorySnapshot {
        revision &+= 1
        let snap = buildSnapshot(from: collectLiveEntries(), now: now)
        currentSnapshot = snap
        return snap
    }

    func setFrozen(_ frozen: Bool, now: Date = Date()) -> RA2HTRoomDirectorySnapshot {
        if frozen && !isFrozen {
            isFrozen = true
            frozenBaseEntries = collectLiveEntries()
            revision &+= 1
            currentSnapshot = buildSnapshot(from: frozenBaseEntries, now: now)
        } else if !frozen && isFrozen {
            isFrozen = false
            pendingBufferedUpdatesCount = 0
            frozenBaseEntries.removeAll()
            revision &+= 1
            currentSnapshot = buildSnapshot(from: collectLiveEntries(), now: now)
        }
        return currentSnapshot
    }

    func updateQuery(_ newQuery: RA2HTRoomQuery, now: Date = Date()) -> RA2HTRoomDirectorySnapshot {
        query = newQuery
        let source = isFrozen ? frozenBaseEntries : collectLiveEntries()
        revision &+= 1
        currentSnapshot = buildSnapshot(from: source, now: now)
        return currentSnapshot
    }

    private func collectLiveEntries() -> [StoredEntry] {
        var all: [StoredEntry] = []
        for shardId in shards.keys.sorted() {
            if let map = shards[shardId] {
                all.append(contentsOf: map.values)
            }
        }
        return all
    }

    private func totalLiveRoomsCount() -> Int {
        shards.values.reduce(0) { $0 + $1.count }
    }

    private func buildSnapshot(from entries: [StoredEntry], now: Date) -> RA2HTRoomDirectorySnapshot {
        let needle = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var filtered: [StoredEntry] = []
        filtered.reserveCapacity(entries.count)

        for entry in entries {
            let r = entry.summary
            if query.onlyWaiting && r.isStarted {
                continue
            }
            if query.hideUnsupportedMods && r.variant == .unsupportedMod {
                continue
            }
            if query.variant != .all && r.variant != query.variant {
                continue
            }
            if query.category != .all && r.category != query.category {
                continue
            }
            if let pid = query.partitionId, r.shardId != pid {
                continue
            }
            if !needle.isEmpty {
                let numStr = String(r.displayRoomNumber)
                let matchNum = numStr.lowercased().contains(needle)
                let matchRoom = r.roomName.lowercased().contains(needle)
                let matchMap = r.mapName.lowercased().contains(needle)
                if !(matchNum || matchRoom || matchMap) {
                    continue
                }
            }
            filtered.append(entry)
        }

        // Deterministic anti-jumping sort:
        // 1. Waiting (!isStarted) before In-Game (isStarted)
        // 2. Monotonic firstSeenSeq ascending (never reorders when currentPlayers changes!)
        // 3. displayRoomNumber ascending
        filtered.sort { lhs, rhs in
            if lhs.summary.isStarted != rhs.summary.isStarted {
                return !lhs.summary.isStarted
            }
            if lhs.firstSeenSeq != rhs.firstSeenSeq {
                return lhs.firstSeenSeq < rhs.firstSeenSeq
            }
            if lhs.summary.displayRoomNumber != rhs.summary.displayRoomNumber {
                return lhs.summary.displayRoomNumber < rhs.summary.displayRoomNumber
            }
            return lhs.summary.internalRoomId < rhs.summary.internalRoomId
        }

        return RA2HTRoomDirectorySnapshot(
            revision: revision,
            rooms: filtered.map { $0.summary },
            totalOnlineRoomsCount: totalLiveRoomsCount(),
            availablePartitions: shards.keys.sorted(),
            isFrozen: isFrozen,
            pendingBufferedUpdatesCount: pendingBufferedUpdatesCount,
            updatedAt: now
        )
    }

    static func classifyCategory(roomtype: Int32) -> RA2HTRoomCategory {
        switch roomtype & 0x0F {
        case 1: return .coop
        case 2: return .defense
        case 3: return .casual
        default: return .pvp
        }
    }

    static func classifyVariant(maptype: Int32, gamemode: Int32, roomtype: Int32) -> RA2HTGameVariant {
        _ = maptype
        if gamemode == 4 || (roomtype & 0x400) != 0 || gamemode >= 99 {
            return .unsupportedMod
        }
        if gamemode == 1 || (roomtype & 0x40) != 0 || gamemode == 98 {
            return .classicRA2
        }
        return .yurisRevenge
    }
}

// MARK: - 5. POSIX Duplex TCP Client with 60s/20s Keep-Alive & RTT Probing

final class RA2HTTCPConnection {
    private let fd: Int32
    private let sendLock = NSLock()
    private let closeLock = NSLock()
    private var isClosedFlag = false
    let handshakeRTTMs: Int

    var onPacket: ((RA2HTWireNetBagReturn) -> Void)?
    var onDisconnected: ((Bool, String?) -> Void)?

    private init(fd: Int32, handshakeRTTMs: Int) {
        self.fd = fd
        self.handshakeRTTMs = handshakeRTTMs
    }

    static func connect(
        host: String,
        port: UInt16,
        timeoutMs: Int = 4000
    ) -> Result<RA2HTTCPConnection, RA2LobbyError> {
        switch openConnectedSocket(host: host, port: port, timeoutMs: timeoutMs) {
        case .failure(let err):
            return .failure(err)
        case .success(let (sockFD, rttMs)):
            configureKeepAliveAndOptions(fd: sockFD)
            return .success(RA2HTTCPConnection(fd: sockFD, handshakeRTTMs: rttMs))
        }
    }

    static func probeConnectRTT(host: String, port: UInt16, timeoutMs: Int = 900) -> Int? {
        switch openConnectedSocket(host: host, port: port, timeoutMs: timeoutMs) {
        case .failure:
            return nil
        case .success(let (sockFD, rttMs)):
            _ = DarwinOrGlibcClose(sockFD)
            return rttMs
        }
    }

    func startReading() {
        let sockFD = self.fd
        let thread = Thread { [weak self] in
            let decoder = RA2HTFrameStreamDecoder()
            var buf = [UInt8](repeating: 0, count: 16_384)
            var remoteError: String?

            while true {
                let n = recv(sockFD, &buf, buf.count, 0)
                if n < 0 {
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                        continue
                    }
                    remoteError = "TCP connection dropped (errno \(err))."
                    break
                }
                if n == 0 {
                    remoteError = "Server closed the TCP connection."
                    break
                }
                guard let strongSelf = self else { break }
                do {
                    let frames = try decoder.feed(Data(buf[0..<n]))
                    for payload in frames {
                        let bagRet = try RA2HTWireNetBagReturn.decode(payload)
                        strongSelf.onPacket?(bagRet)
                    }
                } catch {
                    remoteError = error.localizedDescription
                    break
                }
            }

            guard let strongSelf = self else { return }
            let wasIntentional = strongSelf.markClosedAndShutdown()
            strongSelf.onDisconnected?(wasIntentional, remoteError)
        }
        thread.name = "com.ra2ipad.htplatform.tcp"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    @discardableResult
    func sendBag(_ bag: RA2HTWireNetBag) -> Bool {
        closeLock.lock()
        let alreadyClosed = isClosedFlag
        closeLock.unlock()
        if alreadyClosed {
            return false
        }

        let framed: Data
        do {
            framed = try RA2HTPackFrameCodec.encodeFrame(bag.encode())
        } catch {
            return false
        }

        sendLock.lock()
        defer { sendLock.unlock() }

        return framed.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
            }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }

    func closeGracefully() {
        _ = markClosedAndShutdown(markIntentional: true)
    }

    @discardableResult
    private func markClosedAndShutdown(markIntentional: Bool = false) -> Bool {
        closeLock.lock()
        let previouslyClosed = isClosedFlag
        if !isClosedFlag {
            isClosedFlag = true
            _ = shutdown(fd, Int32(SHUT_RDWR))
            _ = Self.DarwinOrGlibcClose(fd)
        }
        closeLock.unlock()
        return markIntentional || previouslyClosed
    }

    private static func DarwinOrGlibcClose(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #else
        return Glibc.close(fd)
        #endif
    }

    #if canImport(Network)
    /// Builds `NWParameters.tcp` matching `HPSocket4C.dll` (`0x1000b512`) OS-level TCP keepalive
    /// (`enableKeepalive = true`, `idle = 60s`, `interval = 20s`, `count = 3`, `noDelay = true`).
    static func makeKeepAliveNWParameters(
        idleSeconds: Int = 60,
        intervalSeconds: Int = 20,
        count: Int = 3
    ) -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = max(1, idleSeconds)
        tcpOptions.keepaliveInterval = max(1, intervalSeconds)
        tcpOptions.keepaliveCount = max(1, count)
        return NWParameters(tls: nil, tcp: tcpOptions)
    }
    #endif

    private static func configureKeepAliveAndOptions(fd: Int32) {
        var one: Int32 = 1
        #if canImport(Darwin)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))

        var keepIdle: Int32 = 60
        var keepIntvl: Int32 = 20
        var keepCnt: Int32 = 3
        #if canImport(Darwin)
        _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_KEEPALIVE, &keepIdle, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_KEEPINTVL, &keepIntvl, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_KEEPCNT, &keepCnt, socklen_t(MemoryLayout<Int32>.size))
        #elseif canImport(Glibc)
        _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_KEEPIDLE, &keepIdle, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_KEEPINTVL, &keepIntvl, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_KEEPCNT, &keepCnt, socklen_t(MemoryLayout<Int32>.size))
        #endif

        var sndTimeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func openConnectedSocket(
        host: String,
        port: UInt16,
        timeoutMs: Int
    ) -> Result<(Int32, Int), RA2LobbyError> {
        let cleanHost: String
        if host.hasPrefix("[") && host.hasSuffix("]") {
            cleanHost = String(host.dropFirst().dropLast())
        } else {
            cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleanHost.isEmpty, port > 0 else {
            return .failure(.invalidEndpoint("Invalid HTPlatform server address or port."))
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        hints.ai_protocol = Int32(IPPROTO_TCP)

        var resPtr: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let gaiRC = cleanHost.withCString { hPtr in
            portStr.withCString { pPtr in
                getaddrinfo(hPtr, pPtr, &hints, &resPtr)
            }
        }
        guard gaiRC == 0, let head = resPtr else {
            return .failure(.networkError("Could not resolve HTPlatform gateway \(cleanHost):\(port)."))
        }
        defer { freeaddrinfo(head) }

        let clampedTimeoutMs = max(100, timeoutMs)
        var cur: UnsafeMutablePointer<addrinfo>? = head

        while let ai = cur {
            let info = ai.pointee
            cur = info.ai_next

            let fd = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            if fd < 0 { continue }

            let origFlags = fcntl(fd, F_GETFL, 0)
            if origFlags >= 0 {
                _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
            }

            let t0 = DispatchTime.now().uptimeNanoseconds
            #if canImport(Darwin)
            let rc = Darwin.connect(fd, info.ai_addr, info.ai_addrlen)
            #else
            let rc = Glibc.connect(fd, info.ai_addr, info.ai_addrlen)
            #endif
            var connected = false

            if rc == 0 {
                connected = true
            } else if errno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let prc = poll(&pfd, 1, Int32(clampedTimeoutMs))
                if prc > 0 && (pfd.revents & Int16(POLLOUT | POLLERR | POLLHUP)) != 0 {
                    var soErr: Int32 = 0
                    var soLen = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 && soErr == 0 {
                        connected = true
                    }
                }
            }

            if connected {
                let t1 = DispatchTime.now().uptimeNanoseconds
                if origFlags >= 0 {
                    _ = fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK)
                }
                let rttMs = max(0, Int((t1 >= t0 ? (t1 - t0) : 0) / 1_000_000))
                return .success((fd, rttMs))
            }

            _ = DarwinOrGlibcClose(fd)
        }

        return .failure(.networkError("Timed out connecting to HTPlatform gateway \(cleanHost):\(port)."))
    }
}

// MARK: - 6. Native HTPlatform Lobby Protocol Adapter

final class RA2HTPlatformLobbyAdapter: RA2HTPlatformLobbyService {
    static let defaultInstallerArchiveURLs: [String] = [
        "https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe",
        "http://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe"
    ]
    static let defaultInstallerRangeHeader = "bytes=845824-21359999"
    static let bundledOfficialInstallerMapSlices: [String: RA2HTSevenZipExtractor.InnoRangeSliceSpec] = [
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": RA2HTSevenZipExtractor.InnoRangeSliceSpec(
            key: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            offset: 47_903_472,
            length: 116_383,
            expectedCRC32: 0xbc48_3ab8
        ),
        "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde": RA2HTSevenZipExtractor.InnoRangeSliceSpec(
            key: "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde",
            offset: 48_019_855,
            length: 246_957,
            expectedCRC32: 0x1d78_194a
        )
    ]

    struct Configuration {
        var clientId: String
        var initialServerNodes: [RA2HTServerNode]
        var initialActiveServerId: String
        var keychainStore: RA2HTKeychainStore
        var userDefaults: UserDefaults
        var assetDirectoriesProvider: () -> [URL]
        var userDirectoryProvider: () -> URL
        var mapCacheDirectoryProvider: () -> URL
        var mapMirrorBaseURLs: [String]
        var updateMirrorBaseURLs: [String]
        var installerArchiveURLs: [String]
        var installerRangeHeader: String
        var installerSliceSpecs: [String: RA2HTSevenZipExtractor.InnoRangeSliceSpec]
        var roomListCoalesceInterval: TimeInterval
        var roomChatCooldownSec: TimeInterval
        var connectTimeoutMs: Int
        var probeTimeoutMs: Int
        var rpcTimeoutSec: TimeInterval
        var autoReconnectEnabled: Bool
        var maxReconnectAttempts: Int
        var reconnectBaseDelaySec: TimeInterval
        var allowSyntheticSpawnerXDPFallback: Bool
        var httpFetcher: ((URL) -> Result<(Int, Data), RA2LobbyError>)?
        var httpRangeFetcher: ((URL, String?) -> Result<(Int, Data), RA2LobbyError>)?

        init(
            clientId: String = RA2LobbyPreferences.clientId,
            initialServerNodes: [RA2HTServerNode] = RA2HTPlatformLobbyAdapter.defaultServerNodes(),
            initialActiveServerId: String = "official-main",
            keychainStore: RA2HTKeychainStore? = nil,
            userDefaults: UserDefaults = .standard,
            assetDirectoriesProvider: @escaping () -> [URL] = RA2HTPlatformLobbyAdapter.defaultAssetDirectories,
            userDirectoryProvider: @escaping () -> URL = RA2HTPlatformLobbyAdapter.defaultUserDirectory,
            mapCacheDirectoryProvider: @escaping () -> URL = RA2HTPlatformLobbyAdapter.defaultMapCacheDirectory,
            mapMirrorBaseURLs: [String] = [
                "https://mapdown.htplat.com/",
                "http://8.140.28.142:91/",
                "http://nmap.ra2ol.com/"
            ],
            updateMirrorBaseURLs: [String] = [
                "http://update.htplat.com/",
                "http://8.140.28.142:90/"
            ],
            installerArchiveURLs: [String] = RA2HTPlatformLobbyAdapter.defaultInstallerArchiveURLs,
            installerRangeHeader: String = RA2HTPlatformLobbyAdapter.defaultInstallerRangeHeader,
            installerSliceSpecs: [String: RA2HTSevenZipExtractor.InnoRangeSliceSpec] = RA2HTPlatformLobbyAdapter.bundledOfficialInstallerMapSlices,
            roomListCoalesceInterval: TimeInterval = 0.5,
            roomChatCooldownSec: TimeInterval = 2.0,
            connectTimeoutMs: Int = 4000,
            probeTimeoutMs: Int = 800,
            rpcTimeoutSec: TimeInterval = 8.0,
            autoReconnectEnabled: Bool = true,
            maxReconnectAttempts: Int = 3,
            reconnectBaseDelaySec: TimeInterval = 0.25,
            allowSyntheticSpawnerXDPFallback: Bool = false,
            httpFetcher: ((URL) -> Result<(Int, Data), RA2LobbyError>)? = nil,
            httpRangeFetcher: ((URL, String?) -> Result<(Int, Data), RA2LobbyError>)? = nil
        ) {
            self.clientId = clientId
            self.initialServerNodes = initialServerNodes
            self.initialActiveServerId = initialActiveServerId
            #if canImport(Security)
            if let providedStore = keychainStore {
                self.keychainStore = providedStore
            } else {
                let vaultDir = userDirectoryProvider().appendingPathComponent(".ht_vault", isDirectory: true)
                self.keychainStore = RA2HTResilientKeychainStore(
                    primary: RA2HTSystemKeychainStore(),
                    fallback: RA2HTEncryptedFileKeychainStore(directoryURL: vaultDir)
                )
            }
            #else
            self.keychainStore = keychainStore ?? RA2HTInMemoryKeychainStore()
            #endif
            self.userDefaults = userDefaults
            self.assetDirectoriesProvider = assetDirectoriesProvider
            self.userDirectoryProvider = userDirectoryProvider
            self.mapCacheDirectoryProvider = mapCacheDirectoryProvider
            self.mapMirrorBaseURLs = mapMirrorBaseURLs
            self.updateMirrorBaseURLs = updateMirrorBaseURLs
            self.installerArchiveURLs = installerArchiveURLs
            self.installerRangeHeader = installerRangeHeader
            self.installerSliceSpecs = installerSliceSpecs
            self.roomListCoalesceInterval = max(0.05, roomListCoalesceInterval)
            self.roomChatCooldownSec = max(0.0, roomChatCooldownSec)
            self.connectTimeoutMs = max(200, connectTimeoutMs)
            self.probeTimeoutMs = max(100, probeTimeoutMs)
            self.rpcTimeoutSec = max(1.0, rpcTimeoutSec)
            self.autoReconnectEnabled = autoReconnectEnabled
            self.maxReconnectAttempts = max(0, maxReconnectAttempts)
            self.reconnectBaseDelaySec = max(0.05, reconnectBaseDelaySec)
            self.allowSyntheticSpawnerXDPFallback = allowSyntheticSpawnerXDPFallback
            self.httpFetcher = httpFetcher
            self.httpRangeFetcher = httpRangeFetcher
        }
    }

    private struct InviteMetadata {
        var passwordHint: String?
        var isPublic: Bool
        var isStarted: Bool = false
    }

    private struct PendingRoomUpdateWaiter {
        let id: UUID
        let predicate: ((RA2HTWireRoomInfo) -> Bool)?
        let completion: (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    }

    let descriptor = RA2LobbyAdapterDescriptor(
        id: "htplatform",
        displayName: "HTPlatform",
        subtitle: "HTPlatform Native Online Lobby",
        isAvailable: true,
        supportsHosting: true,
        supportsDiscovery: true,
        supportsDirectJoin: true
    )

    let clientId: String
    private let config: Configuration
    private let stateQueue = DispatchQueue(label: "com.ra2ipad.htplatform.state", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.ra2ipad.htplatform.io", qos: .userInitiated, attributes: .concurrent)
    private let snapshotLock = NSLock()
    private let urlSession: URLSession

    // MARK: - Observable Backing State (Thread-Safe via snapshotLock)

    private var _connectionPhase: RA2HTConnectionPhase = .disconnected(reason: nil)
    private var _serverNodes: [RA2HTServerNode]
    private var _activeServerId: String
    private var _roomQuery = RA2HTRoomQuery()
    private var _roomDirectorySnapshot: RA2HTRoomDirectorySnapshot
    private var _friends: [RA2HTFriend] = []
    private var _pendingInvites: [RA2HTRoomInvite] = []
    private var _chatThreads: [Int32: [RA2HTChatMessage]] = [:]
    private var _currentRoomSnapshot: RA2RoomStateSnapshot?
    private var _isHosting: Bool = false
    private var _lastInstallerRangeMetrics: InstallerRangeExtractionMetrics?

    struct InstallerRangeExtractionMetrics: Equatable {
        let sourceURL: String
        let payloadBytes: Int
        let chunkCount: Int
        let workerCount: Int
        let retriedChunks: Int
        let downloadElapsedMs: Int
        let lzmaDecodeElapsedMs: Int
        let totalElapsedMs: Int
    }

    final class RangeChunkGroupController {
        private let lock = NSLock()
        private var aborted = false
        private var handlers: [UUID: () -> Void] = [:]

        var isAborted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return aborted
        }

        func register(onAbort: @escaping () -> Void) -> UUID? {
            lock.lock()
            if aborted {
                lock.unlock()
                onAbort()
                return nil
            }
            let id = UUID()
            handlers[id] = onAbort
            lock.unlock()
            return id
        }

        func unregister(_ id: UUID?) {
            guard let id = id else { return }
            lock.lock()
            handlers.removeValue(forKey: id)
            lock.unlock()
        }

        func abortAll() {
            lock.lock()
            if aborted {
                lock.unlock()
                return
            }
            aborted = true
            let callbacks = Array(handlers.values)
            handlers.removeAll()
            lock.unlock()
            for cb in callbacks {
                cb()
            }
        }
    }

    var lastInstallerRangeMetrics: InstallerRangeExtractionMetrics? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _lastInstallerRangeMetrics
    }

    // MARK: - Internal Session & Room State (stateQueue)

    private var activeConnection: RA2HTTCPConnection?
    private var connectionGeneration: UInt64 = 0
    private var sessionUid: Int32 = 0
    private var sessionTokenBytes = Data()
    private var activeUserProfile: RA2HTUserProfile?
    private var cachedLoginCredentials: RA2HTCredentials?
    private var dynamicMapBaseURL: String?
    private var dynamicUpdateBaseURL: String?
    private var latestWireUpdateData: RA2HTWireUpdateData?
    private var syncedUpdateSignature: String?
    private var updateSyncInFlight = false
    private var pendingUpdateSyncWaiters: [(Result<Void, RA2LobbyError>) -> Void] = []
    private var pendingGatewayUpdateWaiters: [(Result<RA2HTWireUpdateData, RA2LobbyError>) -> Void] = []
    private var activeProtocolVersionInt: Int32 = RA2HTProtocolDefaults.clientProtocolVersion
    private var activeClientVersionString: String = RA2HTProtocolDefaults.clientVersionString

    private let roomDirectoryStore = RA2HTRoomDirectoryStore()
    private var lastRoomDirectoryEmitUptime: TimeInterval = -1_000_000
    private var roomDirectoryFlushScheduled = false

    private var friendsByUid: [Int32: RA2HTFriend] = [:]
    private var inviteMetaById: [String: InviteMetadata] = [:]
    private var nextMessageSeq: UInt64 = 1

    private var latestWireRoomInfo: RA2HTWireRoomInfo?
    private var roomSnapshotRev: Int = 0
    private var activeRoomIdForChat: Int32 = 0
    private var activeRoomAnnouncement: String?
    private var activeRoomChatMessages: [RA2RoomChatMessage] = []
    private var lastRoomChatSentUptimeNs: UInt64 = 0
    private var pendingRoomEntryIsHost: Bool?
    private var pendingRoomEntryPassword: String = ""
    private var pendingRoomEntryIsPublic: Bool?
    private var pendingRoomEntryFallbackJoinRequest: RA2HTWireJoinRoomRequest?
    private var pendingRoomEntryInviteId: String?
    private var pendingRoomEntryGeneration: UInt64 = 0
    private var localMapSHA1Index: [String: Data] = [:]
    private var localMapItemsCache: [RA2LobbyMapItem] = []
    private var vanillaMixMapSHA1s: Set<String> = []
    private var remoteCatalogMapItems: [RA2LobbyMapItem] = []
    private var localMapsIndexed = false
    private var inFlightMapResolutions: [String: [(Result<Data, RA2LobbyError>) -> Void]] = [:]
    private let installerRangeExtractLock = NSLock()

    #if !canImport(Darwin)
    private static let sharedLinuxURLSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: cfg)
    }()
    #endif

    // Pending RPC completions (stateQueue)
    private var pendingLoginCompletion: ((Result<RA2HTUserProfile, RA2LobbyError>) -> Void)?
    private var pendingLoginFallbackNodes: [RA2HTServerNode] = []
    private var activeConnectionReceivedPacket = false
    private var pendingNicknameCandidate: String?
    private var pendingNicknameCompletion: ((Result<RA2HTUserProfile, RA2LobbyError>) -> Void)?
    private var pendingRebindCompletion: ((Bool) -> Void)?
    private var pendingRoomEntryCompletion: ((Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void)?
    private var pendingRoomUpdateWaiters: [PendingRoomUpdateWaiter] = []
    private var pendingStartMatchCompletion: ((Result<Void, RA2LobbyError>) -> Void)?
    private var pendingStartMatchGeneration: UInt64 = 0
    private var reconnectInFlight = false

    // MARK: - Public Callbacks

    var onDiscoveredRoomsChanged: (([RA2DiscoveredRoom]) -> Void)?
    var onRoomStateChanged: ((RA2RoomStateSnapshot?) -> Void)?
    var onRoomError: ((String) -> Void)?
    var onMatchLaunch: ((RA2LobbyLaunchContext) -> Void)?

    var onConnectionPhaseChanged: ((RA2HTConnectionPhase) -> Void)?
    var onServerNodesChanged: (([RA2HTServerNode], String) -> Void)?
    var onRoomDirectoryChanged: ((RA2HTRoomDirectorySnapshot) -> Void)?
    var onFriendsChanged: (([RA2HTFriend]) -> Void)?
    var onChatThreadUpdated: ((Int32, [RA2HTChatMessage]) -> Void)?
    var onRoomInviteReceived: ((RA2HTRoomInvite) -> Void)?

    // MARK: - Initialization

    init(configuration: Configuration = Configuration()) {
        self.config = configuration
        self.clientId = configuration.clientId

        var nodes = configuration.initialServerNodes
        if nodes.isEmpty {
            nodes = Self.defaultServerNodes()
        }
        let persistedCustom = Self.loadPersistedCustomServers(from: configuration.userDefaults)
        for custom in persistedCustom {
            if let idx = nodes.firstIndex(where: { $0.id == custom.id }) {
                nodes[idx] = custom
            } else {
                nodes.append(custom)
            }
        }
        self._serverNodes = nodes
        if nodes.contains(where: { $0.id == configuration.initialActiveServerId }) {
            self._activeServerId = configuration.initialActiveServerId
        } else {
            self._activeServerId = nodes[0].id
        }
        self._roomDirectorySnapshot = RA2HTRoomDirectorySnapshot(
            revision: 0,
            rooms: [],
            totalOnlineRoomsCount: 0,
            availablePartitions: [],
            isFrozen: false,
            pendingBufferedUpdatesCount: 0,
            updatedAt: Date()
        )

        #if canImport(Darwin)
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.urlCache = nil
        sessionCfg.httpCookieStorage = nil
        sessionCfg.httpShouldSetCookies = false
        sessionCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionCfg.httpMaximumConnectionsPerHost = 8
        self.urlSession = URLSession(configuration: sessionCfg)
        #else
        self.urlSession = Self.sharedLinuxURLSession
        #endif

        if let storedCreds = configuration.keychainStore.readCredentials() {
            self.cachedLoginCredentials = RA2HTCredentials(
                username: storedCreds.username,
                password: storedCreds.password,
                verificationCode: nil,
                rememberInKeychain: true
            )
        }
    }

    convenience init(clientId: String) {
        self.init(configuration: Configuration(clientId: clientId))
    }

    deinit {
        activeConnection?.closeGracefully()
        #if canImport(Darwin)
        urlSession.finishTasksAndInvalidate()
        #endif
    }

    // MARK: - Synchronous Thread-Safe State Getters

    var connectionPhase: RA2HTConnectionPhase {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _connectionPhase
    }

    var serverNodes: [RA2HTServerNode] {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _serverNodes
    }

    var activeServerId: String {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _activeServerId
    }

    var roomQuery: RA2HTRoomQuery {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _roomQuery
    }

    var roomDirectorySnapshot: RA2HTRoomDirectorySnapshot {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _roomDirectorySnapshot
    }

    var friends: [RA2HTFriend] {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _friends
    }

    var pendingInvites: [RA2HTRoomInvite] {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _pendingInvites
    }

    var isHosting: Bool {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _isHosting
    }

    var isInRoom: Bool {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _currentRoomSnapshot != nil
    }

    var currentRoomSnapshot: RA2RoomStateSnapshot? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _currentRoomSnapshot
    }

    /// Exposes remembered Keychain username (if saved) so login forms can pre-populate safely.
    var rememberedCredentials: RA2HTStoredCredentials? {
        config.keychainStore.readCredentials()
    }

    func readSavedCredentials() -> RA2HTCredentials? {
        guard let stored = config.keychainStore.readCredentials() else {
            return nil
        }
        let cleanUser = stored.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !stored.password.isEmpty else {
            return nil
        }
        return RA2HTCredentials(
            username: cleanUser,
            password: stored.password,
            verificationCode: nil,
            rememberInKeychain: true
        )
    }

    var remoteCatalogMapKeys: [String] {
        if Thread.isMainThread {
            return stateQueue.sync { remoteCatalogMapItems.map { $0.id } }
        }
        var keys: [String] = []
        stateQueue.sync { keys = remoteCatalogMapItems.map { $0.id } }
        return keys
    }

    func fetchAndValidateMapData(
        mapKey: String,
        allowRemoteDownload: Bool = true,
        completion: @escaping (Result<Data, RA2LobbyError>) -> Void
    ) {
        resolveMapDataAsync(
            mapKey: mapKey,
            matchParams: [],
            allowRemoteDownload: allowRemoteDownload,
            mergePackageRuleFragments: false,
            completion: completion
        )
    }

    // MARK: - 1. Account Login, Nickname Setup, Reconnect Re-Bind & Logout

    func login(
        with credentials: RA2HTCredentials,
        completion: @escaping (Result<RA2HTUserProfile, RA2LobbyError>) -> Void
    ) {
        let username = credentials.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = credentials.password
        guard !username.isEmpty, !password.isEmpty else {
            deliverMain {
                completion(.failure(.invalidConfiguration("Enter both your HTPlatform username and password.")))
            }
            return
        }

        stateQueue.async { [weak self] in
            guard let self = self else { return }
            self.cachedLoginCredentials = credentials
            if !credentials.rememberInKeychain {
                self.config.keychainStore.deleteCredentials()
            }

            if let prev = self.pendingLoginCompletion {
                self.pendingLoginCompletion = nil
                self.pendingLoginFallbackNodes.removeAll()
                self.deliverMain {
                    prev(.failure(.networkError("Superseded by a newer sign-in request.")))
                }
            }

            guard let targetNode = self.currentActiveServerNodeOnQueue() else {
                self.deliverMain {
                    completion(.failure(.invalidEndpoint("No active HTPlatform gateway is selected.")))
                }
                return
            }

            if targetNode.isCustom {
                self.pendingLoginFallbackNodes = []
            } else {
                self.snapshotLock.lock()
                let allBuiltIn = self._serverNodes.filter { !$0.isCustom && $0.id != targetNode.id }
                self.snapshotLock.unlock()
                self.pendingLoginFallbackNodes = allBuiltIn.sorted { lhs, rhs in
                    let lHealthy = (lhs.latencyMs ?? 9999) >= 0 ? (lhs.latencyMs ?? 9999) : 99999
                    let rHealthy = (rhs.latencyMs ?? 9999) >= 0 ? (rhs.latencyMs ?? 9999) : 99999
                    if lHealthy != rHealthy { return lHealthy < rHealthy }
                    if lhs.id == "direct-cn-2" { return true }
                    if rhs.id == "direct-cn-2" { return false }
                    return false
                }
            }

            self.attemptLoginToNodeOnQueue(
                node: targetNode,
                username: username,
                password: password,
                verificationCode: credentials.verificationCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                completion: completion
            )
        }
    }

    private func selectFallbackServerOnQueue(_ nextNode: RA2HTServerNode) {
        snapshotLock.lock()
        _activeServerId = nextNode.id
        let nodesCopy = _serverNodes
        snapshotLock.unlock()
        deliverMain {
            self.onServerNodesChanged?(nodesCopy, nextNode.id)
        }
    }

    private func attemptLoginToNodeOnQueue(
        node targetNode: RA2HTServerNode,
        username: String,
        password: String,
        verificationCode: String,
        completion: @escaping (Result<RA2HTUserProfile, RA2LobbyError>) -> Void
    ) {
        ensureConnectedOnQueue(to: targetNode) { [weak self] connResult in
            guard let self = self else { return }
            switch connResult {
            case .failure(let err):
                if !self.pendingLoginFallbackNodes.isEmpty {
                    let nextNode = self.pendingLoginFallbackNodes.removeFirst()
                    self.teardownActiveConnectionOnQueue()
                    self.selectFallbackServerOnQueue(nextNode)
                    self.attemptLoginToNodeOnQueue(
                        node: nextNode,
                        username: username,
                        password: password,
                        verificationCode: verificationCode,
                        completion: completion
                    )
                    return
                }
                self.updateConnectionPhaseOnQueue(.disconnected(reason: err.localizedDescription))
                self.deliverMain { completion(.failure(err)) }
            case .success(let conn):
                self.pendingLoginCompletion = completion
                self.updateConnectionPhaseOnQueue(.authenticating(serverId: targetNode.id))

                let machineHash = RA2HTCrypto.md5Hex(Data(self.clientId.utf8))
                let passwordDigestHex = RA2HTCrypto.passwordWireMD5Hex(password)
                let req = RA2HTWireLoginRequest(
                    username: username,
                    password: passwordDigestHex,
                    verifycode: verificationCode,
                    machinecode: machineHash
                )
                let bag = RA2HTWireNetBag(
                    mtype: RA2HTOpcode.c2gLogin,
                    uid: 0,
                    token: Data(),
                    anyTypeName: "c2g_Login",
                    anyPayload: req.encode(),
                    clientVersion: self.activeClientVersionString
                )
                if !conn.sendBag(bag) {
                    self.pendingLoginCompletion = nil
                    if !self.pendingLoginFallbackNodes.isEmpty {
                        let nextNode = self.pendingLoginFallbackNodes.removeFirst()
                        self.teardownActiveConnectionOnQueue()
                        self.selectFallbackServerOnQueue(nextNode)
                        self.attemptLoginToNodeOnQueue(
                            node: nextNode,
                            username: username,
                            password: password,
                            verificationCode: verificationCode,
                            completion: completion
                        )
                        return
                    }
                    self.updateConnectionPhaseOnQueue(.disconnected(reason: "Failed to transmit login packet."))
                    self.deliverMain {
                        completion(.failure(.networkError("Failed to transmit login request to HTPlatform.")))
                    }
                    return
                }
                self.scheduleLoginTimeoutOnQueue()
            }
        }
    }

    func submitInitialNickname(
        _ nickname: String,
        completion: @escaping (Result<RA2HTUserProfile, RA2LobbyError>) -> Void
    ) {
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidHTNickname(trimmed) else {
            deliverMain {
                completion(.failure(.invalidConfiguration(
                    "Nickname must be 2-16 characters without spaces or control characters."
                )))
            }
            return
        }

        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.sessionUid > 0, !self.sessionTokenBytes.isEmpty, let conn = self.activeConnection else {
                self.deliverMain {
                    completion(.failure(.unauthorized))
                }
                return
            }

            if let prev = self.pendingNicknameCompletion {
                self.pendingNicknameCompletion = nil
                self.deliverMain {
                    prev(.failure(.networkError("Superseded by a newer nickname submission.")))
                }
            }
            self.pendingNicknameCandidate = trimmed
            self.pendingNicknameCompletion = completion

            // Step 1: Pre-check availability (mtype = 110, key = 1), followed by commit (mtype = 106, key = 1).
            let checkParam = RA2HTWireChangeParam(key: RA2HTGlobalOpKey.setNickname, valstr: trimmed)
            _ = self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gPreloginOp,
                anyType: "c2g_ChangeParam",
                payload: checkParam.encode()
            )
            let setParam = RA2HTWireChangeParam(key: RA2HTGlobalOpKey.setNickname, valstr: trimmed)
            if !self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gGlobalOp,
                anyType: "c2g_ChangeParam",
                payload: setParam.encode()
            ) {
                self.pendingNicknameCompletion = nil
                self.pendingNicknameCandidate = nil
                self.deliverMain {
                    completion(.failure(.networkError("Failed to send nickname setup packet.")))
                }
                return
            }

            let expectedCandidate = trimmed
            self.stateQueue.asyncAfter(deadline: .now() + self.config.rpcTimeoutSec) { [weak self] in
                guard let self = self,
                      self.pendingNicknameCandidate == expectedCandidate,
                      let cb = self.pendingNicknameCompletion
                else { return }
                self.pendingNicknameCompletion = nil
                self.pendingNicknameCandidate = nil
                self.deliverMain {
                    cb(.failure(.networkError("Timed out waiting for nickname confirmation.")))
                }
            }
        }
    }

    func logout(completion: (() -> Void)?) {
        stateQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion?() }
                return
            }
            if let conn = self.activeConnection, self.sessionUid > 0 {
                if let room = self.latestWireRoomInfo {
                    let quitMsg = RA2HTWireNotifyMessage(
                        datatype: 1,
                        isPublic: room.isPublic,
                        isStarted: room.isStarted
                    )
                    _ = self.sendAuthenticatedBagOnQueue(
                        conn: conn,
                        mtype: RA2HTOpcode.c2gNotifyMessage,
                        anyType: "c2g_NotifyMessage",
                        payload: quitMsg.encode()
                    )
                }
                let closeParam = RA2HTWireChangeParam(key: RA2HTGlobalOpKey.logout)
                _ = self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gGlobalOp,
                    anyType: "c2g_ChangeParam",
                    payload: closeParam.encode()
                )
            }

            self.teardownActiveConnectionOnQueue()
            self.sessionUid = 0
            self.sessionTokenBytes = Data()
            self.activeUserProfile = nil
            self.reconnectInFlight = false
            self.config.keychainStore.deleteSession()

            self.resetLobbyAndSocialStateOnQueue()
            self.updateConnectionPhaseOnQueue(.disconnected(reason: nil))
            self.deliverMain {
                completion?()
            }
        }
    }

    // MARK: - 2. Multi-Server Latency Probing & Server Switching

    func probeServerLatencies() {
        let nodesToProbe = self.serverNodes
        let timeoutMs = config.probeTimeoutMs

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let lock = NSLock()
            var measuredById: [String: Int] = [:]
            let group = DispatchGroup()

            for node in nodesToProbe {
                group.enter()
                self.ioQueue.async {
                    // 3-sample concurrent TCP handshake RTT probe per Section 2.3
                    let sampleGroup = DispatchGroup()
                    let sampleLock = NSLock()
                    var samples: [Int] = []

                    for _ in 0..<3 {
                        sampleGroup.enter()
                        self.ioQueue.async {
                            if let ms = RA2HTTCPConnection.probeConnectRTT(
                                host: node.host,
                                port: node.port,
                                timeoutMs: timeoutMs
                            ) {
                                sampleLock.lock()
                                samples.append(ms)
                                sampleLock.unlock()
                            }
                            sampleGroup.leave()
                        }
                    }
                    sampleGroup.wait()

                    let rttResult: Int
                    if samples.isEmpty {
                        rttResult = -1
                    } else {
                        let sorted = samples.sorted()
                        rttResult = sorted[sorted.count / 2]
                    }

                    lock.lock()
                    measuredById[node.id] = rttResult
                    lock.unlock()
                    group.leave()
                }
            }

            group.wait()
            self.stateQueue.async { [weak self] in
                guard let self = self else { return }
                self.snapshotLock.lock()
                var updated = self._serverNodes
                for idx in updated.indices {
                    if let rtt = measuredById[updated[idx].id] {
                        updated[idx].latencyMs = rtt
                    }
                }
                self._serverNodes = updated
                let activeId = self._activeServerId
                self.snapshotLock.unlock()

                self.deliverMain {
                    self.onServerNodesChanged?(updated, activeId)
                }
            }
        }
    }

    func upsertCustomServer(_ node: RA2HTServerNode) {
        let trimmedHost = node.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, node.port > 0 else { return }
        var normalized = node
        normalized.host = trimmedHost
        if normalized.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            normalized.displayName = "\(trimmedHost):\(node.port)"
        }

        snapshotLock.lock()
        if let idx = _serverNodes.firstIndex(where: { $0.id == normalized.id }) {
            _serverNodes[idx] = normalized
        } else {
            _serverNodes.append(normalized)
        }
        let nodesSnapshot = _serverNodes
        let activeId = _activeServerId
        snapshotLock.unlock()

        Self.persistCustomServers(nodesSnapshot.filter { $0.isCustom }, to: config.userDefaults)
        deliverMain {
            self.onServerNodesChanged?(nodesSnapshot, activeId)
        }
    }

    func switchServer(
        serverId: String,
        completion: @escaping (Result<RA2HTServerNode, RA2LobbyError>) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.latestWireRoomInfo == nil && !self.isInRoom else {
                self.deliverMain {
                    completion(.failure(.invalidConfiguration(
                        "Leave your current room before switching lobby gateways."
                    )))
                }
                return
            }
            self.snapshotLock.lock()
            guard let targetIdx = self._serverNodes.firstIndex(where: { $0.id == serverId }) else {
                self.snapshotLock.unlock()
                self.deliverMain {
                    completion(.failure(.invalidEndpoint("Unknown HTPlatform server ID: \(serverId).")))
                }
                return
            }
            let targetNode = self._serverNodes[targetIdx]
            self.snapshotLock.unlock()

            // 1. Leave active room cleanly if currently inside a room (Section 2.4).
            if let conn = self.activeConnection, self.sessionUid > 0 {
                if let room = self.latestWireRoomInfo {
                    let quit = RA2HTWireNotifyMessage(
                        datatype: 1,
                        isPublic: room.isPublic,
                        isStarted: room.isStarted
                    )
                    _ = self.sendAuthenticatedBagOnQueue(
                        conn: conn,
                        mtype: RA2HTOpcode.c2gNotifyMessage,
                        anyType: "c2g_NotifyMessage",
                        payload: quit.encode()
                    )
                }
                // 2. Graceful close (mtype = 106, key = 22) on old server.
                let closeOp = RA2HTWireChangeParam(key: RA2HTGlobalOpKey.logout)
                _ = self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gGlobalOp,
                    anyType: "c2g_ChangeParam",
                    payload: closeOp.encode()
                )
            }

            self.teardownActiveConnectionOnQueue()
            self.clearActiveRoomOnQueue()
            let emptySnap = self.roomDirectoryStore.clear()
            self.publishRoomDirectorySnapshotOnQueue(emptySnap)

            self.snapshotLock.lock()
            self._activeServerId = serverId
            let nodesCopy = self._serverNodes
            self.snapshotLock.unlock()
            self.deliverMain {
                self.onServerNodesChanged?(nodesCopy, serverId)
            }

            // 3. Connect to new gateway and measure handshake RTT.
            self.ensureConnectedOnQueue(to: targetNode) { [weak self] connRes in
                guard let self = self else { return }
                switch connRes {
                case .failure(let err):
                    self.updateConnectionPhaseOnQueue(.disconnected(reason: err.localizedDescription))
                    self.deliverMain { completion(.failure(err)) }
                case .success(let newConn):
                    var updatedNode = targetNode
                    updatedNode.latencyMs = newConn.handshakeRTTMs
                    self.updateServerLatencyOnQueue(serverId: serverId, latencyMs: newConn.handshakeRTTMs)

                    // 4. Re-authenticate seamlessly if we hold cached credentials or session token.
                    if let creds = self.cachedLoginCredentials {
                        self.login(with: creds) { loginRes in
                            switch loginRes {
                            case .success:
                                completion(.success(updatedNode))
                            case .failure(let err):
                                completion(.failure(err))
                            }
                        }
                    } else if self.sessionUid > 0 && !self.sessionTokenBytes.isEmpty {
                        self.performSessionRebindOnQueue(conn: newConn) { ok in
                            if ok {
                                self.deliverMain { completion(.success(updatedNode)) }
                            } else {
                                self.deliverMain { completion(.failure(.unauthorized)) }
                            }
                        }
                    } else {
                        self.updateConnectionPhaseOnQueue(
                            .connectedUnauthenticated(serverId: serverId, pingMs: newConn.handshakeRTTMs)
                        )
                        self.deliverMain { completion(.success(updatedNode)) }
                    }
                }
            }
        }
    }

    // MARK: - 3. Massive Room Directory, Freeze-on-Scroll & Room-Number Direct Join

    func startDiscovery() {
        refreshDiscovery()
    }

    func refreshDiscovery() {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            if self.roomDirectoryStore.isFrozen {
                let unfrozen = self.roomDirectoryStore.setFrozen(false)
                self.publishRoomDirectorySnapshotOnQueue(unfrozen)
            } else {
                let snap = self.roomDirectoryStore.emitLiveSnapshot()
                self.publishRoomDirectorySnapshotOnQueue(snap)
            }
        }
    }

    func stopDiscovery() {
        // Stateful TCP session stays alive across tab switches until explicit logout.
    }

    func updateRoomQuery(_ query: RA2HTRoomQuery) {
        if Thread.isMainThread {
            stateQueue.sync {
                let snap = self.roomDirectoryStore.updateQuery(query)
                self.snapshotLock.lock()
                self._roomQuery = query
                self._roomDirectorySnapshot = snap
                self.snapshotLock.unlock()
                let discovered = Self.mapToDiscoveredRooms(snap.rooms, host: self.activeGatewayHostOnQueue())
                self.onRoomDirectoryChanged?(snap)
                self.onDiscoveredRoomsChanged?(discovered)
            }
        } else {
            stateQueue.async { [weak self] in
                guard let self = self else { return }
                let snap = self.roomDirectoryStore.updateQuery(query)
                self.snapshotLock.lock()
                self._roomQuery = query
                self.snapshotLock.unlock()
                self.publishRoomDirectorySnapshotOnQueue(snap)
            }
        }
    }

    func setRoomDirectoryFrozen(_ frozen: Bool) {
        if Thread.isMainThread {
            stateQueue.sync {
                let snap = self.roomDirectoryStore.setFrozen(frozen)
                self.snapshotLock.lock()
                self._roomDirectorySnapshot = snap
                self.snapshotLock.unlock()
                let discovered = Self.mapToDiscoveredRooms(snap.rooms, host: self.activeGatewayHostOnQueue())
                self.onRoomDirectoryChanged?(snap)
                if !frozen {
                    self.onDiscoveredRoomsChanged?(discovered)
                }
            }
        } else {
            stateQueue.async { [weak self] in
                guard let self = self else { return }
                let snap = self.roomDirectoryStore.setFrozen(frozen)
                self.publishRoomDirectorySnapshotOnQueue(snap)
            }
        }
    }

    func joinRoomByNumber(
        _ roomNumber: Int32,
        password: String?,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        guard roomNumber > 0 else {
            deliverMain {
                completion(.failure(.invalidEndpoint("Room number must be a positive integer.")))
            }
            return
        }

        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection, self.sessionUid > 0 else {
                self.deliverMain {
                    completion(.failure(.unauthorized))
                }
                return
            }

            let wireRoomId = self.roomDirectoryStore.resolveWireRoomId(forRoomNumber: roomNumber)
            let known = self.roomDirectoryStore.knownSummary(forRoomNumberOrId: roomNumber)
            if known?.variant == .unsupportedMod {
                self.deliverMain {
                    completion(.failure(.invalidConfiguration(
                        "This room requires Ares or GongHui DLL mods, which are not supported on the native iPadOS Yuri's Revenge 1.001 engine."
                    )))
                }
                return
            }
            let pwd = password ?? ""
            // A room listed in the public room directory (`known != nil`) belongs to HTPlatform's
            // public room shard (`isPublic == true`) even when password-protected (`isLocked == true`);
            // only unlisted private rooms joined by secret room number with a password default to `false`.
            let isPublicHint = (known != nil) ? true : pwd.isEmpty
            let delayMs = Int32(max(1, self.currentActiveServerNodeOnQueue()?.latencyMs ?? 15))

            let req = RA2HTWireJoinRoomRequest(
                roomID: wireRoomId,
                password: pwd,
                isStarted: known?.isStarted ?? false,
                isPublic: isPublicHint,
                myVer: self.activeProtocolVersionInt,
                delay: delayMs,
                mystyle: 0
            )
            self.pendingRoomEntryIsHost = false
            self.pendingRoomEntryPassword = pwd
            self.pendingRoomEntryIsPublic = isPublicHint
            self.pendingRoomEntryInviteId = nil
            if known == nil {
                var altReq = req
                altReq.isPublic = !isPublicHint
                self.pendingRoomEntryFallbackJoinRequest = altReq
            } else {
                self.pendingRoomEntryFallbackJoinRequest = nil
            }
            self.registerPendingRoomEntryOnQueue(completion)
            if !self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gJoinRoom,
                anyType: "c2g_JoinRoom",
                payload: req.encode()
            ) {
                self.failPendingRoomEntryOnQueue(.networkError("Failed to send join room request."))
            }
        }
    }

    // MARK: - 4. RA2LobbyProtocolAdapter Room & Launch Operations

    static func isDefaultClassicRA2OfficialMapKey(_ key: String) -> Bool {
        key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde"
    }

    func createRoom(
        _ params: RA2LobbyCreateRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        createHTRoom(params, isPublic: nil, mapOverride: nil, paramsOverride: nil, gameModeOverride: nil, completion: completion)
    }

    func createHTRoom(
        _ params: RA2LobbyCreateRoomParams,
        isPublic: Bool? = nil,
        mapOverride: String? = nil,
        paramsOverride: [Int32]? = nil,
        gameModeOverride: Int32? = nil,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.activeConnection != nil, self.sessionUid > 0 else {
                self.deliverMain {
                    completion(.failure(.unauthorized))
                }
                return
            }

            let proceedCreate = { [weak self] in
                guard let self = self else { return }
                guard let conn = self.activeConnection, self.sessionUid > 0 else {
                    self.deliverMain {
                        completion(.failure(.unauthorized))
                    }
                    return
                }

                self.ensureLocalMapsIndexedOnQueue()
                let trimmedOverride = mapOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let selectedMapItem: RA2LobbyMapItem?
                let selectedMapKey: String
                if !trimmedOverride.isEmpty {
                    selectedMapKey = trimmedOverride
                    selectedMapItem = self.localMapItemsCache.first(where: {
                        $0.id.caseInsensitiveCompare(trimmedOverride) == .orderedSame
                    }) ?? self.remoteCatalogMapItems.first(where: {
                        $0.id.caseInsensitiveCompare(trimmedOverride) == .orderedSame
                    })
                } else {
                    let defaultItem = self.defaultCreateRoomMapItemOnQueue()
                    selectedMapItem = defaultItem
                    selectedMapKey = defaultItem?.id ?? ""
                }
                let trimmedTitle = params.roomName.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveTitle = trimmedTitle.isEmpty
                    ? "\((self.activeUserProfile?.nickname ?? "Commander"))'s Room"
                    : trimmedTitle
                let pwd = params.token.trimmingCharacters(in: .whitespacesAndNewlines)
                let isPublicRoom = isPublic ?? pwd.isEmpty
                // Verified at 0x50e8d1: playerOpen combo index 0 = auto-adjust open slots to map maxPlayers.
                let openSlotComboIndex: Int32 = 0
                let isClassic = Self.isDefaultClassicRA2OfficialMapKey(selectedMapKey)
                    || (selectedMapItem?.isClassicRA2 ?? false)
                let createGameMode: Int32 = gameModeOverride ?? (isClassic ? 1 : 2)
                let createMapMode: Int32 = 1
                let delayMs = Int32(max(1, self.currentActiveServerNodeOnQueue()?.latencyMs ?? 12))

                let createParams = (paramsOverride?.count ?? 0) >= 29
                    ? paramsOverride!
                    : RA2HTProtocolDefaults.defaultParams29

                let createReq = RA2HTWireCreateRoomRequest(
                    roomname: effectiveTitle,
                    password: pwd,
                    map: selectedMapKey,
                    params: createParams,
                    gamemode: createGameMode,
                    mapmode: createMapMode,
                    roomtype: 0,
                    ispublic: isPublicRoom,
                    ares: 0,
                    sideonly: 0,
                    hostVer: self.activeProtocolVersionInt,
                    expLimit: 0,
                    playerOpen: openSlotComboIndex,
                    delay: delayMs,
                    oldstyle: 0
                )

                self.pendingRoomEntryIsHost = true
                self.pendingRoomEntryPassword = pwd
                self.pendingRoomEntryIsPublic = isPublicRoom
                self.pendingRoomEntryFallbackJoinRequest = nil
                self.pendingRoomEntryInviteId = nil
                self.registerPendingRoomEntryOnQueue(completion)
                if !self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gCreateRoom,
                    anyType: "c2g_CreateRoom",
                    payload: createReq.encode()
                ) {
                    self.failPendingRoomEntryOnQueue(.networkError("Failed to send create room request."))
                }
            }

            if self.updateSyncInFlight || (self.latestWireUpdateData != nil && self.syncedUpdateSignature == nil) {
                self.ensureDynamicUpdateSyncedOnQueue { _ in
                    proceedCreate()
                }
            } else {
                proceedCreate()
            }
        }
    }

    func joinRoom(
        _ params: RA2LobbyJoinRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        let trimmedHost = params.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateNumber: Int32?
        if let parsed = Int32(trimmedHost), parsed > 0 {
            candidateNumber = parsed
        } else if params.port > 0 {
            candidateNumber = params.port
        } else {
            candidateNumber = nil
        }
        guard let roomNumber = candidateNumber else {
            deliverMain {
                completion(.failure(.invalidEndpoint("Enter a valid numeric HTPlatform Room Number.")))
            }
            return
        }
        let pwd = params.token.isEmpty ? nil : params.token
        joinRoomByNumber(roomNumber, password: pwd, completion: completion)
    }

    func updateRoom(
        _ mutation: RA2LobbyRoomUpdateMutation,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection,
                  self.sessionUid > 0,
                  let currentInfo = self.latestWireRoomInfo,
                  let currentSnap = self.currentRoomSnapshot
            else {
                self.deliverMain {
                    completion(.failure(.notReady("Not currently inside an HTPlatform room.")))
                }
                return
            }

            let commands = self.buildRoomMutationCommandsOnQueue(
                mutation: mutation,
                wireInfo: currentInfo,
                snapshot: currentSnap
            )
            if commands.isEmpty {
                self.deliverMain {
                    completion(.success(currentSnap))
                }
                return
            }

            let waiterId = UUID()
            self.pendingRoomUpdateWaiters.append(PendingRoomUpdateWaiter(
                id: waiterId,
                predicate: nil,
                completion: completion
            ))
            for cmd in commands {
                if !self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gChangeParamRoom,
                    anyType: "c2g_ChangeParam",
                    payload: cmd.encode()
                ) {
                    let waiters = self.pendingRoomUpdateWaiters
                    self.pendingRoomUpdateWaiters.removeAll()
                    self.deliverMain {
                        for w in waiters {
                            w.completion(.failure(.networkError("Failed to send room parameter mutation.")))
                        }
                    }
                    return
                }
            }

            self.stateQueue.asyncAfter(deadline: .now() + self.config.rpcTimeoutSec) { [weak self] in
                guard let self = self,
                      let idx = self.pendingRoomUpdateWaiters.firstIndex(where: { $0.id == waiterId })
                else { return }
                let waiter = self.pendingRoomUpdateWaiters.remove(at: idx)
                self.deliverMain {
                    waiter.completion(.failure(.networkError("Timed out waiting for room update confirmation.")))
                }
            }
        }
    }

    func setReady(
        _ ready: Bool,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.activeConnection != nil,
                  self.sessionUid > 0,
                  let info = self.latestWireRoomInfo
            else {
                self.deliverMain {
                    completion(.failure(.notReady("Not currently inside an HTPlatform room.")))
                }
                return
            }

            let finishToggle = { [weak self] in
                guard let self = self,
                      let liveConn = self.activeConnection,
                      let liveInfo = self.latestWireRoomInfo
                else {
                    self?.deliverMain {
                        completion(.failure(.networkError("Disconnected from room before toggling ready.")))
                    }
                    return
                }
                let mySlotIdx = liveInfo.players.firstIndex(where: {
                    $0.occupied == RA2HTWireSlotState.occupiedActive && $0.uid == self.sessionUid
                }) ?? 0
                let alreadyMatches = (mySlotIdx < liveInfo.players.count)
                    && ((liveInfo.players[mySlotIdx].isready == 1) == ready)
                if alreadyMatches, let snap = self.currentRoomSnapshot {
                    self.deliverMain {
                        completion(.success(snap))
                    }
                    return
                }
                let waiterId = UUID()
                let expectedUid = self.sessionUid
                self.pendingRoomUpdateWaiters.append(PendingRoomUpdateWaiter(
                    id: waiterId,
                    predicate: { mergedInfo in
                        guard let idx = mergedInfo.players.firstIndex(where: {
                            $0.occupied == RA2HTWireSlotState.occupiedActive && $0.uid == expectedUid
                        }) else {
                            return false
                        }
                        return (mergedInfo.players[idx].isready == 1) == ready
                    },
                    completion: completion
                ))
                // Live-verified on HTPlatform gateway `:17411`: `key = 35` uses explicit target state
                // `valint2 = 1` (Set Ready -> `_302 isready = 1`) and `valint2 = 0` (Cancel Ready -> `_302 isready = 0`).
                let targetReadyValue: Int32 = ready ? 1 : 0
                let cmd = RA2HTWireChangeParam(
                    key: RA2HTRoomMutationKey.guestReady,
                    valint1: Int32(mySlotIdx),
                    valint2: targetReadyValue,
                    isPublic: liveInfo.isPublic,
                    isStarted: liveInfo.isStarted
                )
                if !self.sendAuthenticatedBagOnQueue(
                    conn: liveConn,
                    mtype: RA2HTOpcode.c2gChangeParamRoom,
                    anyType: "c2g_ChangeParam",
                    payload: cmd.encode()
                ) {
                    if let idx = self.pendingRoomUpdateWaiters.firstIndex(where: { $0.id == waiterId }) {
                        let waiter = self.pendingRoomUpdateWaiters.remove(at: idx)
                        self.deliverMain {
                            waiter.completion(.failure(.networkError("Failed to transmit Ready command.")))
                        }
                    }
                    return
                }
                if self.config.rpcTimeoutSec >= 4.0 {
                    for retryDelay in [2.5, 5.5] {
                        self.stateQueue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
                            guard let self = self,
                                  self.pendingRoomUpdateWaiters.contains(where: { $0.id == waiterId }),
                                  let retryConn = self.activeConnection,
                                  let retryInfo = self.latestWireRoomInfo,
                                  let retryIdx = retryInfo.players.firstIndex(where: {
                                      $0.occupied == RA2HTWireSlotState.occupiedActive && $0.uid == expectedUid
                                  }),
                                  ((retryInfo.players[retryIdx].isready == 1) != ready)
                            else { return }
                            let retryCmd = RA2HTWireChangeParam(
                                key: RA2HTRoomMutationKey.guestReady,
                                valint1: Int32(retryIdx),
                                valint2: targetReadyValue,
                                isPublic: retryInfo.isPublic,
                                isStarted: retryInfo.isStarted
                            )
                            _ = self.sendAuthenticatedBagOnQueue(
                                conn: retryConn,
                                mtype: RA2HTOpcode.c2gChangeParamRoom,
                                anyType: "c2g_ChangeParam",
                                payload: retryCmd.encode()
                            )
                        }
                    }
                }
                self.stateQueue.asyncAfter(deadline: .now() + self.config.rpcTimeoutSec) { [weak self] in
                    guard let self = self,
                          let idx = self.pendingRoomUpdateWaiters.firstIndex(where: { $0.id == waiterId })
                    else { return }
                    let waiter = self.pendingRoomUpdateWaiters.remove(at: idx)
                    if let infoNow = self.latestWireRoomInfo,
                       let myNowIdx = infoNow.players.firstIndex(where: {
                           $0.occupied == RA2HTWireSlotState.occupiedActive && $0.uid == self.sessionUid
                       }),
                       ((infoNow.players[myNowIdx].isready == 1) == ready),
                       let snap = self.currentRoomSnapshot
                    {
                        self.deliverMain {
                            waiter.completion(.success(snap))
                        }
                    } else {
                        let err = RA2LobbyError.networkError("Timed out waiting for HTPlatform Ready state confirmation.")
                        self.deliverMain {
                            waiter.completion(.failure(err))
                            self.onRoomError?(err.localizedDescription)
                        }
                    }
                }
            }

            if ready && !info.map.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.resolveMapDataAsync(mapKey: info.map, matchParams: info.params, allowRemoteDownload: true) { res in
                    switch res {
                    case .success:
                        self.stateQueue.async { finishToggle() }
                    case .failure(let err):
                        self.stateQueue.async {
                            self.deliverMain {
                                completion(.failure(err))
                                self.onRoomError?(err.localizedDescription)
                            }
                        }
                    }
                }
            } else {
                finishToggle()
            }
        }
    }

    func startMatch(completion: @escaping (Result<Void, RA2LobbyError>) -> Void) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection,
                  self.sessionUid > 0,
                  let info = self.latestWireRoomInfo
            else {
                self.deliverMain {
                    completion(.failure(.notReady("Not currently inside an HTPlatform room.")))
                }
                return
            }
            guard self.isHosting else {
                self.deliverMain {
                    completion(.failure(.notReady("Only the room host can start the match.")))
                }
                return
            }

            if let prev = self.pendingStartMatchCompletion {
                self.pendingStartMatchCompletion = nil
                self.deliverMain {
                    prev(.failure(.networkError("Superseded by a newer Start Match command.")))
                }
            }
            self.pendingStartMatchCompletion = completion

            // Verified at 0x51bb34: Host Start Match uses key = 43 (0x2B), valint1 = isAres(0), valint2 = 0.
            let startCmd = RA2HTWireChangeParam(
                key: RA2HTRoomMutationKey.startMatch,
                valint1: 0,
                valint2: 0,
                isPublic: info.isPublic,
                isStarted: info.isStarted
            )
            if !self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gChangeParamRoom,
                anyType: "c2g_ChangeParam",
                payload: startCmd.encode()
            ) {
                self.pendingStartMatchCompletion = nil
                self.deliverMain {
                    completion(.failure(.networkError("Failed to transmit Start Match command.")))
                }
                return
            }

            self.scheduleStartMatchTimeoutOnQueue(duration: self.config.rpcTimeoutSec)
        }
    }

    private func scheduleStartMatchTimeoutOnQueue(duration: TimeInterval) {
        pendingStartMatchGeneration &+= 1
        let expectedGen = pendingStartMatchGeneration
        stateQueue.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self = self,
                  self.pendingStartMatchGeneration == expectedGen,
                  let cb = self.pendingStartMatchCompletion
            else { return }
            self.pendingStartMatchCompletion = nil
            self.deliverMain {
                cb(.failure(.networkError("Timed out waiting for server match launch broadcast.")))
            }
        }
    }

    func reportMatchDone(
        jobId: String,
        exitCode: Int32,
        completion: @escaping (Bool) -> Void
    ) {
        _ = jobId
        _ = exitCode
        stateQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            guard let conn = self.activeConnection, self.sessionUid > 0 else {
                self.deliverMain { completion(false) }
                return
            }

            let roomId = self.latestWireRoomInfo?.roomid ?? 0
            let isPublic = self.latestWireRoomInfo?.isPublic ?? true
            if roomId > 0 {
                let endParam = RA2HTWireChangeParam(
                    key: RA2HTRoomMutationKey.gameEnd,
                    valint1: 0,
                    isPublic: isPublic,
                    isStarted: false
                )
                _ = self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gChangeParamRoom,
                    anyType: "c2g_ChangeParam",
                    payload: endParam.encode()
                )
                let status = RA2HTWireStatusChanged(status: 1, inGaming: false, roomid: roomId)
                _ = self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gStatusChanged,
                    anyType: "c2g_StatusChanged",
                    payload: status.encode()
                )
            } else {
                let status = RA2HTWireStatusChanged(status: 0, inGaming: false, roomid: 0)
                _ = self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gStatusChanged,
                    anyType: "c2g_StatusChanged",
                    payload: status.encode()
                )
            }
            self.deliverMain { completion(true) }
        }
    }

    func loadMapPreview(
        mapName: String,
        allowRemoteFallback: Bool,
        completion: @escaping (RA2DecodedMapPreview?) -> Void
    ) {
        resolveMapDataAsync(mapKey: mapName, allowRemoteDownload: allowRemoteFallback) { [weak self] result in
            let preview: RA2DecodedMapPreview?
            switch result {
            case .success(let mapBytes):
                preview = RA2MapPreviewExtractor.decodePreview(fromMapData: mapBytes)
            case .failure:
                preview = nil
            }
            self?.deliverMain {
                completion(preview)
            }
        }
    }

    func sendRoomChatMessage(
        _ text: String,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        let cleaned = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            deliverMain {
                completion(.failure(.invalidConfiguration("Message cannot be empty.")))
            }
            return
        }
        // Verified at 0x5181e7..0x51827c: HTPlatform room chat truncates at 30 characters with a 2.0s anti-flood cooldown.
        let clipped = String(cleaned.prefix(30))

        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection,
                  self.sessionUid > 0,
                  let info = self.latestWireRoomInfo
            else {
                self.deliverMain {
                    completion(.failure(.notReady("Not currently inside an HTPlatform room.")))
                }
                return
            }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            let cooldownNs = UInt64(self.config.roomChatCooldownSec * 1_000_000_000)
            if cooldownNs > 0 && self.lastRoomChatSentUptimeNs > 0 && nowNs > self.lastRoomChatSentUptimeNs {
                let elapsedNs = nowNs - self.lastRoomChatSentUptimeNs
                if elapsedNs < cooldownNs {
                    self.deliverMain {
                        completion(.failure(.notReady("Please wait a moment before sending another room chat message.")))
                    }
                    return
                }
            }

            let chatCmd = RA2HTWireChangeParam(
                key: RA2HTRoomMutationKey.chat,
                valstr: clipped,
                isPublic: info.isPublic,
                isStarted: info.isStarted
            )
            guard self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gChangeParamRoom,
                anyType: "c2g_ChangeParam",
                payload: chatCmd.encode()
            ) else {
                self.deliverMain {
                    completion(.failure(.networkError("Failed to transmit room chat message.")))
                }
                return
            }

            self.lastRoomChatSentUptimeNs = nowNs
            self.deliverMain {
                completion(.success(()))
            }
        }
    }

    func leaveOrCloseRoom(completion: (() -> Void)?) {
        stateQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion?() }
                return
            }
            if let conn = self.activeConnection, self.sessionUid > 0 {
                if let room = self.latestWireRoomInfo {
                    let quit = RA2HTWireNotifyMessage(
                        datatype: 1,
                        isPublic: room.isPublic,
                        isStarted: room.isStarted
                    )
                    _ = self.sendAuthenticatedBagOnQueue(
                        conn: conn,
                        mtype: RA2HTOpcode.c2gNotifyMessage,
                        anyType: "c2g_NotifyMessage",
                        payload: quit.encode()
                    )
                }
                let inLobby = RA2HTWireStatusChanged(status: 0, inGaming: false, roomid: 0)
                _ = self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gStatusChanged,
                    anyType: "c2g_StatusChanged",
                    payload: inLobby.encode()
                )
                let pullList = RA2HTWireNotifyMessage(datatype: 0, isPublic: false, isStarted: false)
                _ = self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gNotifyMessage,
                    anyType: "c2g_NotifyMessage",
                    payload: pullList.encode()
                )
            }
            self.clearActiveRoomOnQueue()
            self.deliverMain {
                completion?()
            }
        }
    }

    // MARK: - 5. Friends, Presence, Private Chat & Room Invites

    func chatMessages(forFriendUid uid: Int32) -> [RA2HTChatMessage] {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _chatThreads[uid] ?? []
    }

    func markChatThreadRead(friendUid: Int32) {
        let applyBlock = {
            guard var friend = self.friendsByUid[friendUid], friend.unreadMessageCount > 0 else {
                return
            }
            friend.unreadMessageCount = 0
            self.friendsByUid[friendUid] = friend
            let sorted = Self.sortFriends(Array(self.friendsByUid.values))
            self.snapshotLock.lock()
            self._friends = sorted
            self.snapshotLock.unlock()
            self.deliverMain {
                self.onFriendsChanged?(sorted)
            }
        }

        if Thread.isMainThread {
            stateQueue.sync(execute: applyBlock)
        } else {
            stateQueue.async(execute: applyBlock)
        }
    }

    func sendPrivateMessage(
        toFriendUid uid: Int32,
        text: String,
        completion: @escaping (Result<RA2HTChatMessage, RA2LobbyError>) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard uid > 0, !trimmed.isEmpty else {
            deliverMain {
                completion(.failure(.invalidConfiguration("Message text cannot be empty.")))
            }
            return
        }

        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection, self.sessionUid > 0 else {
                self.deliverMain { completion(.failure(.unauthorized)) }
                return
            }

            let param = RA2HTWireChangeParam(
                key: RA2HTFriendOpKey.sendChat,
                valint1: uid,
                valstr: trimmed
            )
            guard self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gFriendOp,
                anyType: "c2g_ChangeParam",
                payload: param.encode()
            ) else {
                self.deliverMain {
                    completion(.failure(.networkError("Failed to transmit private message.")))
                }
                return
            }

            let msgId = "out-\(uid)-\(self.nextMessageSeq)"
            self.nextMessageSeq &+= 1
            let msg = RA2HTChatMessage(
                id: msgId,
                peerUid: uid,
                isOutgoing: true,
                text: trimmed,
                sentAt: Date()
            )

            self.snapshotLock.lock()
            var thread = self._chatThreads[uid] ?? []
            thread.append(msg)
            self._chatThreads[uid] = thread
            self.snapshotLock.unlock()

            self.deliverMain {
                self.onChatThreadUpdated?(uid, thread)
                completion(.success(msg))
            }
        }
    }

    func sendFriendRequest(
        nickname: String,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            deliverMain {
                completion(.failure(.invalidConfiguration("Enter a player nickname to add as a friend.")))
            }
            return
        }

        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection, self.sessionUid > 0 else {
                self.deliverMain { completion(.failure(.unauthorized)) }
                return
            }
            if let myNick = self.activeUserProfile?.nickname,
               myNick.caseInsensitiveCompare(trimmed) == .orderedSame
            {
                self.deliverMain {
                    completion(.failure(.invalidConfiguration("You cannot send a friend request to yourself.")))
                }
                return
            }
            if self.friendsByUid.values.contains(where: { $0.nickname.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                self.deliverMain {
                    completion(.failure(.invalidConfiguration("\(trimmed) is already in your friend list.")))
                }
                return
            }

            let param = RA2HTWireChangeParam(key: RA2HTFriendOpKey.addFriend, valstr: trimmed)
            guard self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gFriendOp,
                anyType: "c2g_ChangeParam",
                payload: param.encode()
            ) else {
                self.deliverMain {
                    completion(.failure(.networkError("Failed to send friend request.")))
                }
                return
            }
            self.deliverMain { completion(.success(())) }
        }
    }

    func respondToFriendRequest(
        requesterUid: Int32,
        accept: Bool,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection, self.sessionUid > 0 else {
                self.deliverMain { completion(.failure(.unauthorized)) }
                return
            }

            if accept {
                let param = RA2HTWireChangeParam(
                    key: RA2HTFriendOpKey.acceptFriend,
                    valint1: requesterUid
                )
                guard self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gFriendOp,
                    anyType: "c2g_ChangeParam",
                    payload: param.encode()
                ) else {
                    self.deliverMain {
                        completion(.failure(.networkError("Failed to accept friend request.")))
                    }
                    return
                }
            } else {
                self.friendsByUid.removeValue(forKey: requesterUid)
                self.publishFriendsOnQueue()
            }
            self.deliverMain { completion(.success(())) }
        }
    }

    func deleteFriend(uid: Int32, completion: @escaping (Result<Void, RA2LobbyError>) -> Void) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection, self.sessionUid > 0 else {
                self.deliverMain { completion(.failure(.unauthorized)) }
                return
            }

            let param = RA2HTWireChangeParam(key: RA2HTFriendOpKey.deleteFriend, valint1: uid)
            guard self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gFriendOp,
                anyType: "c2g_ChangeParam",
                payload: param.encode()
            ) else {
                self.deliverMain {
                    completion(.failure(.networkError("Failed to send delete friend command.")))
                }
                return
            }

            self.friendsByUid.removeValue(forKey: uid)
            self.snapshotLock.lock()
            self._chatThreads.removeValue(forKey: uid)
            self.snapshotLock.unlock()
            self.publishFriendsOnQueue()
            self.deliverMain { completion(.success(())) }
        }
    }

    func sendRoomInvite(
        toFriendUid uid: Int32,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection, self.sessionUid > 0 else {
                self.deliverMain { completion(.failure(.unauthorized)) }
                return
            }
            guard let room = self.latestWireRoomInfo, !room.isStarted else {
                self.deliverMain {
                    completion(.failure(.notReady("You must be inside a waiting room to invite a friend.")))
                }
                return
            }

            // Verified in SendFriendRoomInvite (0x50cfc8..0x50d0a5):
            // mtype=108 key=7 populates valint1=friendUid, valint2=roomid, valstr=mapname,
            // valint3=(isPublic ? 1 : 0), valint4=(isStarted ? 1 : 0), valstr2=password.
            let param = RA2HTWireChangeParam(
                key: RA2HTFriendOpKey.roomInvite,
                valint1: uid,
                valint2: room.roomid,
                valstr: room.mapname.isEmpty ? room.map : room.mapname,
                valint3: room.isPublic ? 1 : 0,
                valint4: room.isStarted ? 1 : 0,
                valstr2: room.password
            )
            guard self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gFriendOp,
                anyType: "c2g_ChangeParam",
                payload: param.encode()
            ) else {
                self.deliverMain {
                    completion(.failure(.networkError("Failed to transmit room invitation.")))
                }
                return
            }
            self.deliverMain { completion(.success(())) }
        }
    }

    func broadcastHallRoomInvite(completion: @escaping (Result<Void, RA2LobbyError>) -> Void) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection, self.sessionUid > 0 else {
                self.deliverMain { completion(.failure(.unauthorized)) }
                return
            }
            guard let room = self.latestWireRoomInfo, !room.isStarted, room.isPublic else {
                self.deliverMain {
                    completion(.failure(.notReady("Only public waiting rooms can broadcast a hall invite.")))
                }
                return
            }
            let param = RA2HTWireChangeParam(
                key: RA2HTGlobalOpKey.hallInvite,
                valstr: room.roomname,
                isPublic: true
            )
            guard self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gGlobalOp,
                anyType: "c2g_ChangeParam",
                payload: param.encode()
            ) else {
                self.deliverMain {
                    completion(.failure(.networkError("Failed to broadcast hall room invitation.")))
                }
                return
            }
            self.deliverMain { completion(.success(())) }
        }
    }

    func acceptRoomInvite(
        _ invite: RA2HTRoomInvite,
        password: String?,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let conn = self.activeConnection, self.sessionUid > 0 else {
                self.deliverMain { completion(.failure(.unauthorized)) }
                return
            }

            let meta = self.inviteMetaById[invite.id]
            self.removePendingInviteOnQueue(id: invite.id)

            if let activeRoom = self.latestWireRoomInfo, activeRoom.roomid != invite.internalRoomId {
                let quit = RA2HTWireNotifyMessage(
                    datatype: 1,
                    isPublic: activeRoom.isPublic,
                    isStarted: activeRoom.isStarted
                )
                _ = self.sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gNotifyMessage,
                    anyType: "c2g_NotifyMessage",
                    payload: quit.encode()
                )
                self.clearActiveRoomOnQueue()
            }

            let suppliedPwd = password ?? ""
            let effectivePwd = !suppliedPwd.isEmpty ? suppliedPwd : (meta?.passwordHint ?? "")
            let known = self.roomDirectoryStore.knownSummary(forRoomNumberOrId: invite.internalRoomId)
            let isPublic: Bool
            if let metaPub = meta?.isPublic {
                isPublic = metaPub
            } else if known != nil {
                isPublic = true
            } else {
                isPublic = effectivePwd.isEmpty
            }
            let isStarted = meta?.isStarted ?? known?.isStarted ?? false
            let delayMs = Int32(max(1, self.currentActiveServerNodeOnQueue()?.latencyMs ?? 15))
            let req = RA2HTWireJoinRoomRequest(
                roomID: invite.internalRoomId,
                password: effectivePwd,
                isStarted: isStarted,
                isPublic: isPublic,
                myVer: self.activeProtocolVersionInt,
                delay: delayMs,
                mystyle: 0
            )
            var altReq = req
            altReq.isPublic = !isPublic
            self.pendingRoomEntryIsHost = false
            self.pendingRoomEntryPassword = effectivePwd
            self.pendingRoomEntryIsPublic = isPublic
            self.pendingRoomEntryFallbackJoinRequest = altReq
            self.pendingRoomEntryInviteId = invite.id
            self.registerPendingRoomEntryOnQueue(completion)
            if !self.sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gJoinRoom,
                anyType: "c2g_JoinRoom",
                payload: req.encode()
            ) {
                self.failPendingRoomEntryOnQueue(.networkError("Failed to join invited room."))
            }
        }
    }

    func dismissRoomInvite(id: String) {
        if Thread.isMainThread {
            stateQueue.sync {
                self.inviteMetaById.removeValue(forKey: id)
                self.removePendingInviteOnQueue(id: id)
            }
        } else {
            stateQueue.async { [weak self] in
                self?.inviteMetaById.removeValue(forKey: id)
                self?.removePendingInviteOnQueue(id: id)
            }
        }
    }

    // MARK: - 6. Incoming NetBagReturn Dispatch & State Reducers (stateQueue)

    private func handleIncomingPacketOnQueue(_ bagRet: RA2HTWireNetBagReturn, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        activeConnectionReceivedPacket = true

        do {
            switch bagRet.mtype {
            case RA2HTOpcode.g2cLoginReturn:
                pendingLoginFallbackNodes.removeAll()
                let loginRet = try RA2HTWireLoginReturn.decode(bagRet.anyPayload)
                handleLoginReturnOnQueue(loginRet, extra: bagRet.extra)

            case RA2HTOpcode.r2gRoomInfo:
                let roomInfo = try RA2HTWireRoomInfo.decode(bagRet.anyPayload)
                handleRoomInfoOnQueue(roomInfo)

            case RA2HTOpcode.r2gRoomEvent:
                let roomEvt = try RA2HTWireRoomEvent.decode(bagRet.anyPayload)
                handleRoomEventOnQueue(roomEvt)

            case RA2HTOpcode.r2gRoomList:
                let roomList = try RA2HTWireRoomList.decodeFromBagReturn(bagRet)
                handleRoomListOnQueue(roomList)

            case RA2HTOpcode.r2gGameStart:
                let gameStart = try RA2HTWireGameStart.decode(bagRet.anyPayload)
                handleGameStartOnQueue(gameStart)

            case RA2HTOpcode.g2cUpdateData:
                let upd = try RA2HTWireUpdateData.decode(bagRet.anyPayload)
                handleUpdateDataOnQueue(upd)

            case RA2HTOpcode.g2cGenericReturn:
                let gen = try RA2HTWireGenericReturn.decode(bagRet.anyPayload)
                handleGenericReturnOnQueue(gen)

            case RA2HTOpcode.g2cFriendLists:
                let fl = try RA2HTWireFriendLists.decode(bagRet.anyPayload)
                handleFriendListsOnQueue(fl)

            case RA2HTOpcode.g2cDynamicData:
                let dyn = try RA2HTWireDynamicData.decode(bagRet.anyPayload)
                ingestDynamicDataOnQueue(dyn)

            case RA2HTOpcode.g2cMapData:
                let mapData = try RA2HTWireMapData.decode(bagRet.anyPayload)
                var catalogItems: [RA2LobbyMapItem] = []
                for entry in mapData.mapLists {
                    let key = entry.mapFile.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty else { continue }
                    let label = entry.mapName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let maxP = Self.inferMapMaxPlayers(fromIdentifierOrTitle: label)
                        ?? Self.inferMapMaxPlayers(fromIdentifierOrTitle: key)
                        ?? 8
                    catalogItems.append(RA2LobbyMapItem(
                        id: key,
                        label: label.isEmpty ? key : label,
                        minPlayers: 2,
                        maxPlayers: min(max(maxP, 2), 8),
                        gameMode: "HTPlatform",
                        isClassicRA2: false
                    ))
                }
                if !catalogItems.isEmpty {
                    remoteCatalogMapItems = catalogItems
                    if latestWireRoomInfo != nil {
                        publishActiveRoomSnapshotOnQueue()
                    }
                }

            case RA2HTOpcode.g2cMyInfo:
                let info = try RA2HTWireMyInfo.decode(bagRet.anyPayload)
                if var prof = activeUserProfile {
                    if !info.nick.isEmpty { prof.nickname = info.nick }
                    prof.experience = info.experience
                    prof.avatarId = info.headimg
                    prof.titleId = info.extratitle
                    prof.vipExpiresAt = info.vipexpire > 0 ? Date(timeIntervalSince1970: TimeInterval(info.vipexpire)) : nil
                    prof.svipExpiresAt = info.svipexpire > 0 ? Date(timeIntervalSince1970: TimeInterval(info.svipexpire)) : nil
                    activeUserProfile = prof
                    updateConnectionPhaseOnQueue(.authenticated(prof))
                }

            case RA2HTOpcode.g2cBagsReturn:
                let batchReader = try RA2HTProtobufReader(data: bagRet.anyPayload)
                for subRaw in batchReader.repeatedBytes(1) {
                    if let subBag = try? RA2HTWireNetBagReturn.decode(subRaw),
                       subBag.mtype != RA2HTOpcode.g2cBagsReturn
                    {
                        handleIncomingPacketOnQueue(subBag, generation: generation)
                    }
                }

            default:
                break
            }
        } catch {
            deliverMain {
                self.onRoomError?("Protocol decode error (mtype \(bagRet.mtype)): \(error.localizedDescription)")
            }
        }
    }

    private func handleLoginReturnOnQueue(_ ret: RA2HTWireLoginReturn, extra: Int32) {
        let cb = pendingLoginCompletion
        pendingLoginCompletion = nil

        switch ret.loginres {
        case RA2HTWireLoginReturn.resultSuccess:
            sessionUid = ret.uid
            sessionTokenBytes = ret.tokenBytes
            ingestDynamicDataOnQueue(ret.dynamicData)

            if let creds = cachedLoginCredentials {
                if creds.rememberInKeychain {
                    config.keychainStore.writeCredentials(
                        RA2HTStoredCredentials(username: creds.username, password: creds.password)
                    )
                } else {
                    config.keychainStore.deleteCredentials()
                }
            }
            let trimmedNick = ret.nick.trimmingCharacters(in: .whitespacesAndNewlines)
            let isMuted = ret.muteRemainMatch > 0
                || (ret.muteRemainTime > Int64(Date().timeIntervalSince1970))
            let warning = ret.inRoomWarningReason.trimmingCharacters(in: .whitespacesAndNewlines)

            let profile = RA2HTUserProfile(
                uid: ret.uid,
                nickname: trimmedNick,
                experience: ret.experience,
                vipExpiresAt: ret.vipexpire > 0 ? Date(timeIntervalSince1970: TimeInterval(ret.vipexpire)) : nil,
                svipExpiresAt: ret.svipexpire > 0 ? Date(timeIntervalSince1970: TimeInterval(ret.svipexpire)) : nil,
                avatarId: ret.headimg,
                titleId: ret.extratitle,
                isMuted: isMuted,
                warningBanner: warning.isEmpty ? nil : Self.sanitizeServerNoticeToEnglish(warning, fallback: "Conduct warning active on account.")
            )
            activeUserProfile = profile

            config.keychainStore.writeSession(RA2HTStoredSession(
                uid: ret.uid,
                tokenBase64: ret.tokenBytes.base64EncodedString(),
                nickname: trimmedNick,
                serverId: activeServerId
            ))

            if trimmedNick.isEmpty || extra == 2 {
                updateConnectionPhaseOnQueue(.nicknameSetupRequired(uid: ret.uid))
                deliverMain {
                    cb?(.failure(.notReady("Initial nickname setup is required for this account.")))
                }
                return
            }

            completePostAuthHydrationOnQueue(profile: profile)
            deliverMain {
                cb?(.success(profile))
            }

        case RA2HTWireLoginReturn.resultPasswordError:
            let serverId = activeServerId
            let ping = currentActiveServerNodeOnQueue()?.latencyMs
            updateConnectionPhaseOnQueue(.connectedUnauthenticated(serverId: serverId, pingMs: ping))
            let detail = Self.translateLoginRejectionToEnglish(
                code: ret.loginres,
                rawRestext: ret.restext,
                fallback: "Sign-in failed: incorrect HTPlatform username or password."
            )
            deliverMain {
                cb?(.failure(.invalidConfiguration(detail)))
            }

        case RA2HTWireLoginReturn.resultBanned:
            let serverId = activeServerId
            let ping = currentActiveServerNodeOnQueue()?.latencyMs
            updateConnectionPhaseOnQueue(.connectedUnauthenticated(serverId: serverId, pingMs: ping))
            let detail = Self.translateLoginRejectionToEnglish(
                code: ret.loginres,
                rawRestext: ret.restext,
                fallback: "Sign-in rejected: this HTPlatform account has been suspended."
            )
            deliverMain {
                cb?(.failure(.invalidConfiguration(detail)))
            }

        case RA2HTWireLoginReturn.resultNeedVerify:
            let serverId = activeServerId
            let ping = currentActiveServerNodeOnQueue()?.latencyMs
            updateConnectionPhaseOnQueue(.connectedUnauthenticated(serverId: serverId, pingMs: ping))
            let detail = Self.translateLoginRejectionToEnglish(
                code: ret.loginres,
                rawRestext: ret.restext,
                fallback: "Secondary verification code is required to sign in."
            )
            deliverMain {
                cb?(.failure(.notReady(detail)))
            }

        default:
            let detail = Self.translateLoginRejectionToEnglish(
                code: ret.loginres,
                rawRestext: ret.restext,
                fallback: "Sign-in rejected by HTPlatform (code \(ret.loginres))."
            )
            updateConnectionPhaseOnQueue(.disconnected(reason: detail))
            deliverMain {
                cb?(.failure(.invalidConfiguration(detail)))
            }
        }
    }

    private func completePostAuthHydrationOnQueue(profile: RA2HTUserProfile) {
        updateConnectionPhaseOnQueue(.authenticated(profile))
        guard let conn = activeConnection else { return }
        let statusMsg = RA2HTWireStatusChanged(status: 0, inGaming: false, roomid: 0)
        _ = sendAuthenticatedBagOnQueue(
            conn: conn,
            mtype: RA2HTOpcode.c2gStatusChanged,
            anyType: "c2g_StatusChanged",
            payload: statusMsg.encode()
        )
    }

    private func handleGenericReturnOnQueue(_ gen: RA2HTWireGenericReturn) {
        // 1. Fast reconnect re-bind (flag == 21, or generic OK while re-bind is in flight)
        if let rebindCB = pendingRebindCompletion,
           (gen.flag == RA2HTGlobalOpKey.reconnectRebind || (gen.flag == 0 && gen.returncode == 0))
        {
            pendingRebindCompletion = nil
            rebindCB(gen.returncode == 0)
            return
        }

        // 2. Initial nickname setup response (flag == 1)
        if gen.flag == RA2HTGlobalOpKey.setNickname,
           let candidate = pendingNicknameCandidate,
           let nickCB = pendingNicknameCompletion
        {
            if gen.returncode != 0 {
                pendingNicknameCandidate = nil
                pendingNicknameCompletion = nil
                let msg = Self.sanitizeServerNoticeToEnglish(
                    gen.returntext,
                    fallback: "That nickname is unavailable or invalid."
                )
                deliverMain {
                    nickCB(.failure(.invalidConfiguration(msg)))
                }
                return
            }
            // Wait for the commit echo (where returntext == candidate or profile is ready).
            if gen.returntext == candidate {
                pendingNicknameCandidate = nil
                pendingNicknameCompletion = nil
                var profile = activeUserProfile ?? RA2HTUserProfile(
                    uid: sessionUid,
                    nickname: candidate,
                    experience: 0,
                    vipExpiresAt: nil,
                    svipExpiresAt: nil,
                    avatarId: 0,
                    titleId: 0,
                    isMuted: false,
                    warningBanner: nil
                )
                profile.nickname = candidate
                activeUserProfile = profile
                config.keychainStore.writeSession(RA2HTStoredSession(
                    uid: sessionUid,
                    tokenBase64: sessionTokenBytes.base64EncodedString(),
                    nickname: candidate,
                    serverId: activeServerId
                ))
                completePostAuthHydrationOnQueue(profile: profile)
                deliverMain {
                    nickCB(.success(profile))
                }
            }
            return
        }

        // Live HTPlatform broadcasts unsolicited hall room invites via `mtype = 307`
        // with `returncode = 4, flag = <roomid> (> 0), returntext = <mapname>`.
        // Never misclassify these global hall broadcasts as join/room RPC errors!
        if gen.returncode == 4 && gen.flag > 0 {
            return
        }

        // 3. Create-room failure (flag == 0, returncode != 0) or generic RPC failure
        if gen.returncode != 0 {
            let cleanErr = Self.sanitizeServerNoticeToEnglish(
                gen.returntext,
                fallback: "Request rejected by HTPlatform (code \(gen.returncode))."
            )
            if pendingRoomEntryCompletion != nil && (gen.flag == 0 || gen.returncode == 401) {
                if gen.returncode == 401 {
                    failPendingRoomEntryOnQueue(.unauthorized)
                } else {
                    failPendingRoomEntryOnQueue(.invalidConfiguration(cleanErr))
                }
                return
            }
            deliverMain {
                self.onRoomError?(cleanErr)
            }
        }
    }

    private func handleRoomListOnQueue(_ packet: RA2HTWireRoomList) {
        guard roomDirectoryStore.ingest(packet) else {
            return // Dropped stale out-of-order dtime packet
        }

        if roomDirectoryStore.isFrozen {
            // Update buffered count metadata while keeping frozen rooms untouched.
            let frozenMetaSnap = roomDirectoryStore.currentSnapshot
            snapshotLock.lock()
            _roomDirectorySnapshot = frozenMetaSnap
            snapshotLock.unlock()
            scheduleCoalescedRoomDirectoryFlushOnQueue(frozenMetadataOnly: true)
            return
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let elapsed = nowUptime - lastRoomDirectoryEmitUptime
        if elapsed >= config.roomListCoalesceInterval {
            lastRoomDirectoryEmitUptime = nowUptime
            let snap = roomDirectoryStore.emitLiveSnapshot()
            publishRoomDirectorySnapshotOnQueue(snap)
        } else {
            scheduleCoalescedRoomDirectoryFlushOnQueue(frozenMetadataOnly: false)
        }
    }

    private func scheduleCoalescedRoomDirectoryFlushOnQueue(frozenMetadataOnly: Bool) {
        guard !roomDirectoryFlushScheduled else { return }
        roomDirectoryFlushScheduled = true

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let remaining = max(0.01, config.roomListCoalesceInterval - (nowUptime - lastRoomDirectoryEmitUptime))
        stateQueue.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self = self else { return }
            self.roomDirectoryFlushScheduled = false
            self.lastRoomDirectoryEmitUptime = ProcessInfo.processInfo.systemUptime

            if self.roomDirectoryStore.isFrozen {
                let snap = self.roomDirectoryStore.currentSnapshot
                self.snapshotLock.lock()
                self._roomDirectorySnapshot = snap
                self.snapshotLock.unlock()
                self.deliverMain {
                    self.onRoomDirectoryChanged?(snap)
                }
            } else if !frozenMetadataOnly {
                let snap = self.roomDirectoryStore.emitLiveSnapshot()
                self.publishRoomDirectorySnapshotOnQueue(snap)
            }
        }
    }

    private func publishRoomDirectorySnapshotOnQueue(_ snap: RA2HTRoomDirectorySnapshot) {
        snapshotLock.lock()
        _roomDirectorySnapshot = snap
        snapshotLock.unlock()

        let gwHost = activeGatewayHostOnQueue()
        let discovered = Self.mapToDiscoveredRooms(snap.rooms, host: gwHost)
        deliverMain {
            self.onRoomDirectoryChanged?(snap)
            self.onDiscoveredRoomsChanged?(discovered)
        }
    }

    private func handleRoomInfoOnQueue(_ incoming: RA2HTWireRoomInfo) {
        ensureLocalMapsIndexedOnQueue()

        let isNewRoomEntry = incoming.isInit
            || latestWireRoomInfo == nil
            || (incoming.roomid > 0 && latestWireRoomInfo?.roomid != nil && latestWireRoomInfo?.roomid != incoming.roomid)

        let hostFlag: Bool
        if let entryHost = pendingRoomEntryIsHost {
            hostFlag = entryHost
            pendingRoomEntryIsHost = nil
        } else if !isNewRoomEntry {
            // Verified at 0x50e90e / 0x521c81: incremental _302RoomInfo packets (isInit == false)
            // MUST NEVER reset or overwrite the active room host flag.
            hostFlag = self.isHosting
        } else {
            let detectedHost = incoming.players.first(where: {
                $0.occupied == RA2HTWireSlotState.occupiedActive
                    && ($0.uid > 0 || $0.isai < 0)
                    && $0.extraint != 0
            }) ?? incoming.players.first(where: {
                $0.occupied == RA2HTWireSlotState.occupiedActive
                    && ($0.uid > 0 || $0.isai < 0)
            })
            hostFlag = (sessionUid > 0 && detectedHost?.uid == sessionUid)
        }

        var merged = mergeIncomingRoomInfoOnQueue(incoming, isNewRoomEntry: isNewRoomEntry)
        if isNewRoomEntry && merged.roomid != activeRoomIdForChat {
            activeRoomIdForChat = merged.roomid
            activeRoomChatMessages.removeAll()
            activeRoomAnnouncement = nil
            lastRoomChatSentUptimeNs = 0
        }
        let trimmedAnnounce = merged.announce.trimmingCharacters(in: .whitespacesAndNewlines)
        activeRoomAnnouncement = trimmedAnnounce.isEmpty ? nil : trimmedAnnounce

        if incoming.isInit, let conn = activeConnection, sessionUid > 0 {
            let inRoomStatus = RA2HTWireStatusChanged(
                status: 1,
                inGaming: merged.isStarted,
                roomid: merged.roomid
            )
            _ = sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gStatusChanged,
                anyType: "c2g_StatusChanged",
                payload: inRoomStatus.encode()
            )
        }

        // Enforce map max-player slot cap on initial room entry and full/map snapshots by issuing
        // authoritative key=38 (closeSlot) mutations for any excess open slots >= mapMaxPlayers.
        // Do NOT send key=44 with valint1=maxPlayers/valint3=0: in HTEsport.Client (0x51f234 -> 0x52fd90),
        // valint1 is isAres (non-zero marks the room Ares-modded) and valint3=0 resets live slots open.
        if hostFlag,
           let conn = activeConnection,
           sessionUid > 0,
           (isNewRoomEntry || incoming.datatype == RA2HTRoomInfoDataType.fullSnapshot || incoming.datatype == RA2HTRoomInfoDataType.mapAndModeOnly)
        {
            let cap = max(2, min(8, Int(merged.mapmaxplayers)))
            for idx in cap..<min(8, merged.players.count)
                where merged.players[idx].occupied == RA2HTWireSlotState.occupiedOpen
            {
                let closeCmd = RA2HTWireChangeParam(
                    key: RA2HTRoomMutationKey.slotAdmin,
                    valint1: Int32(idx),
                    valint2: RA2HTSlotAdminAction.closeSlot,
                    isPublic: merged.isPublic,
                    isStarted: merged.isStarted
                )
                _ = sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gChangeParamRoom,
                    anyType: "c2g_ChangeParam",
                    payload: closeCmd.encode()
                )
                merged.players[idx].occupied = RA2HTWireSlotState.occupiedClosed
            }
        }

        latestWireRoomInfo = merged
        roomSnapshotRev += 1

        let snapshot = buildRoomStateSnapshotOnQueue(
            from: merged,
            rev: roomSnapshotRev,
            isLocalHost: hostFlag
        )

        snapshotLock.lock()
        _currentRoomSnapshot = snapshot
        _isHosting = hostFlag
        snapshotLock.unlock()

        // Warm map cache in background whenever entering or switching maps in a room.
        if !merged.map.isEmpty && (isNewRoomEntry || incoming.datatype == RA2HTRoomInfoDataType.mapAndModeOnly || incoming.datatype == RA2HTRoomInfoDataType.fullSnapshot) {
            resolveMapDataAsync(mapKey: merged.map, matchParams: merged.params, allowRemoteDownload: true) { _ in }
        }

        if let entryCB = pendingRoomEntryCompletion {
            pendingRoomEntryCompletion = nil
            pendingRoomEntryFallbackJoinRequest = nil
            if let acceptedInviteId = pendingRoomEntryInviteId {
                inviteMetaById.removeValue(forKey: acceptedInviteId)
                pendingRoomEntryInviteId = nil
            }
            deliverMain {
                self.onRoomStateChanged?(snapshot)
                entryCB(.success(snapshot))
            }
            return
        }

        var matchedWaiters: [PendingRoomUpdateWaiter] = []
        var remainingWaiters: [PendingRoomUpdateWaiter] = []
        for w in pendingRoomUpdateWaiters {
            if w.predicate?(merged) ?? true {
                matchedWaiters.append(w)
            } else {
                remainingWaiters.append(w)
            }
        }
        pendingRoomUpdateWaiters = remainingWaiters
        deliverMain {
            self.onRoomStateChanged?(snapshot)
            for w in matchedWaiters {
                w.completion(.success(snapshot))
            }
        }
    }

    /// Implements `HTEsport.Client.exe` `_302RoomInfo` (`0x52a940 -> 0x51d008..0x51d2a4`) incremental state machine:
    /// - `datatype == 0..7`: single-slot incremental update (`incoming.players[0]` -> `cached.players[datatype]`)
    /// - `datatype == 20` (or `isInit == true`): full 8-slot snapshot
    /// - `datatype == 21`: 29-item `params` rule vector update only
    /// - `datatype == 22`: `map` / `mapname` / `maptype` / `gamemode` update only
    private func mergeIncomingRoomInfoOnQueue(
        _ incoming: RA2HTWireRoomInfo,
        isNewRoomEntry: Bool
    ) -> RA2HTWireRoomInfo {
        func makeDefaultWireSlot(occupied: Int32) -> RA2HTWireRoomPlayerInfo {
            RA2HTWireRoomPlayerInfo(
                uid: 0,
                nick: "",
                delay: 0,
                card: "",
                side: RA2HTWireSlotState.sideRandom,
                color: RA2HTWireSlotState.colorRandom,
                location: RA2HTWireSlotState.locationRandom,
                team: 0,
                isready: 0,
                isai: RA2HTWireSlotState.isaiHuman,
                occupied: occupied
            )
        }

        func padToEightSlots(_ rawPlayers: [RA2HTWireRoomPlayerInfo], maxPlayers: Int) -> [RA2HTWireRoomPlayerInfo] {
            var out: [RA2HTWireRoomPlayerInfo] = Array(rawPlayers.prefix(8))
            while out.count < 8 {
                let occ: Int32 = (out.count < maxPlayers)
                    ? RA2HTWireSlotState.occupiedOpen
                    : RA2HTWireSlotState.occupiedClosed
                out.append(makeDefaultWireSlot(occupied: occ))
            }
            return out
        }

        if isNewRoomEntry || incoming.datatype == RA2HTRoomInfoDataType.fullSnapshot || latestWireRoomInfo == nil {
            var next = incoming
            if !isNewRoomEntry, let prev = latestWireRoomInfo {
                if next.roomid == 0 { next.roomid = prev.roomid }
                if next.fakeroomid == 0 { next.fakeroomid = prev.fakeroomid }
                if next.roomname.isEmpty { next.roomname = prev.roomname }
                if next.password.isEmpty { next.password = prev.password }
                if next.map.isEmpty { next.map = prev.map }
                if next.mapname.isEmpty { next.mapname = prev.mapname }
                if next.params.isEmpty { next.params = prev.params }
                if next.mapmaxplayers <= 0 { next.mapmaxplayers = prev.mapmaxplayers }
                if !incoming.isInit && incoming.datatype != RA2HTRoomInfoDataType.fullSnapshot {
                    next.isPublic = prev.isPublic
                }
                if next.announce.isEmpty {
                    next.announce = prev.announce
                }
            } else if isNewRoomEntry {
                if next.password.isEmpty && !pendingRoomEntryPassword.isEmpty {
                    next.password = pendingRoomEntryPassword
                }
                // Never overwrite `next.isPublic` from client join hints: on `isInit == true`,
                // `incoming.isPublic` (tag 14) is authoritative (`true` for public rooms even with
                // a password, `false` only for private rooms). Overwriting it causes HTPlatform
                // to silently drop subsequent `mtype = 102` mutations such as Guest Unready (`key = 35`).
                pendingRoomEntryPassword = ""
                pendingRoomEntryIsPublic = nil
            }

            let resolvedMaxP = resolveEffectiveMapMaxPlayersOnQueue(for: next)
            next.mapmaxplayers = Int32(resolvedMaxP)
            if !next.players.isEmpty {
                next.players = padToEightSlots(next.players, maxPlayers: resolvedMaxP)
            } else if let prev = latestWireRoomInfo, prev.players.count == 8 {
                next.players = prev.players
            } else {
                next.players = padToEightSlots([], maxPlayers: resolvedMaxP)
            }
            return next
        }

        var next = latestWireRoomInfo!
        let currentMaxP = max(2, min(8, Int(next.mapmaxplayers > 0 ? next.mapmaxplayers : 8)))
        if next.players.count < 8 {
            next.players = padToEightSlots(next.players, maxPlayers: currentMaxP)
        }
        if incoming.fakeroomid != 0 {
            next.fakeroomid = incoming.fakeroomid
        }

        switch incoming.datatype {
        case 0...9:
            let slotIdx = Int(incoming.datatype)
            guard slotIdx < next.players.count else { break }
            if let first = incoming.players.first {
                next.players[slotIdx] = first
            } else if slotIdx < incoming.players.count {
                next.players[slotIdx] = incoming.players[slotIdx]
            }

        case RA2HTRoomInfoDataType.paramsOnly:
            if !incoming.params.isEmpty {
                next.params = incoming.params
            }

        case RA2HTRoomInfoDataType.mapAndModeOnly:
            if !incoming.map.isEmpty { next.map = incoming.map }
            if !incoming.mapname.isEmpty { next.mapname = incoming.mapname }
            next.maptype = incoming.maptype
            next.gamemode = incoming.gamemode
            let newMaxP = resolveEffectiveMapMaxPlayersOnQueue(for: next, explicitHint: incoming.mapmaxplayers)
            next.mapmaxplayers = Int32(newMaxP)

        default:
            if incoming.players.count == 8 {
                next.players = incoming.players
            }
            if !incoming.params.isEmpty {
                next.params = incoming.params
            }
            if !incoming.map.isEmpty {
                next.map = incoming.map
            }
            if !incoming.mapname.isEmpty {
                next.mapname = incoming.mapname
            }
            if incoming.mapmaxplayers > 0 {
                next.mapmaxplayers = incoming.mapmaxplayers
            }
            if !incoming.announce.isEmpty {
                next.announce = incoming.announce
            }
        }
        return next
    }

    private func resolveEffectiveMapMaxPlayersOnQueue(
        for info: RA2HTWireRoomInfo,
        explicitHint: Int32 = 0
    ) -> Int {
        let highestActiveSlotCap: Int = {
            var hi = 2
            for (idx, p) in info.players.prefix(8).enumerated()
                where p.occupied == RA2HTWireSlotState.occupiedActive
            {
                hi = max(hi, idx + 1)
            }
            return hi
        }()

        func clampCap(_ n: Int) -> Int {
            min(max(max(n, highestActiveSlotCap), 2), 8)
        }

        if explicitHint >= 2 && explicitHint <= 8 {
            return clampCap(Int(explicitHint))
        }
        if !info.map.isEmpty,
           let exactSHA1Match = localMapItemsCache.first(where: {
               $0.id.caseInsensitiveCompare(info.map) == .orderedSame
           })
        {
            return clampCap(exactSHA1Match.maxPlayers)
        }
        if info.mapmaxplayers >= 2 && info.mapmaxplayers <= 8 {
            return clampCap(Int(info.mapmaxplayers))
        }
        if !info.mapname.isEmpty,
           let titleMatch = localMapItemsCache.first(where: {
               $0.label.caseInsensitiveCompare(info.mapname) == .orderedSame
           })
        {
            return clampCap(titleMatch.maxPlayers)
        }
        if let inferred = Self.inferMapMaxPlayers(fromIdentifierOrTitle: info.mapname)
            ?? Self.inferMapMaxPlayers(fromIdentifierOrTitle: info.map)
        {
            return clampCap(inferred)
        }
        if info.players.count == 8 && info.players.contains(where: { $0.occupied == RA2HTWireSlotState.occupiedClosed }) {
            let nonClosed = info.players.filter {
                $0.occupied != RA2HTWireSlotState.occupiedClosed && $0.occupied >= 0
            }.count
            if nonClosed >= 2 && nonClosed <= 8 {
                return clampCap(nonClosed)
            }
        }
        return clampCap(8)
    }

    private static func inferMapMaxPlayers(fromIdentifierOrTitle raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let chars = Array(trimmed)
        if chars.count >= 3 {
            if (chars[0] == "(" && chars[2] == ")") || (chars[0] == "[" && chars[2] == "]"),
               let n = chars[1].wholeNumberValue,
               (2...8).contains(n)
            {
                return n
            }
            let tail0 = chars[chars.count - 3]
            let tail1 = chars[chars.count - 2]
            let tail2 = chars[chars.count - 1]
            if ((tail0 == "[" && tail2 == "]") || (tail0 == "(" && tail2 == ")")),
               let n = tail1.wholeNumberValue,
               (2...8).contains(n)
            {
                return n
            }
        }
        let stem = ((trimmed as NSString).lastPathComponent as NSString).deletingPathExtension
        let bytes = Array(stem.utf8)
        if bytes.count >= 4 {
            let lastB = bytes[bytes.count - 1]
            let prevB = bytes[bytes.count - 2]
            let prev2B = bytes[bytes.count - 3]
            let isT = (prevB == 0x54 || prevB == 0x74)
            if isT && (prev2B >= 0x30 && prev2B <= 0x39) && (lastB >= 0x32 && lastB <= 0x38) {
                return Int(lastB - 0x30)
            }
        }
        return nil
    }

    private func handleRoomEventOnQueue(_ evt: RA2HTWireRoomEvent) {
        switch evt.eventid {
        case RA2HTRoomEventCode.hostDisbanded:
            clearActiveRoomOnQueue()
            deliverMain {
                self.onRoomError?("The host closed the room.")
            }

        case RA2HTRoomEventCode.kicked:
            clearActiveRoomOnQueue()
            deliverMain {
                self.onRoomError?("You were removed from the room by the host.")
            }

        case RA2HTRoomEventCode.fullOrStarted:
            if pendingRoomEntryCompletion != nil {
                failPendingRoomEntryOnQueue(.roomFull)
            } else {
                deliverMain { self.onRoomError?("The room is full or the match has already started.") }
            }

        case RA2HTRoomEventCode.notFound:
            if pendingRoomEntryCompletion != nil,
               let fallbackReq = pendingRoomEntryFallbackJoinRequest,
               let conn = activeConnection,
               sessionUid > 0
            {
                pendingRoomEntryFallbackJoinRequest = nil
                pendingRoomEntryIsPublic = fallbackReq.isPublic
                if sendAuthenticatedBagOnQueue(
                    conn: conn,
                    mtype: RA2HTOpcode.c2gJoinRoom,
                    anyType: "c2g_JoinRoom",
                    payload: fallbackReq.encode()
                ) {
                    return
                }
            }
            if pendingRoomEntryCompletion != nil {
                failPendingRoomEntryOnQueue(.invalidEndpoint("Room not found."))
            } else {
                deliverMain { self.onRoomError?("Room not found.") }
            }

        case RA2HTRoomEventCode.wrongPassword:
            if pendingRoomEntryCompletion != nil {
                failPendingRoomEntryOnQueue(.unauthorized)
            } else {
                deliverMain { self.onRoomError?("Incorrect room password.") }
            }

        case RA2HTRoomEventCode.blacklistedOrKicked:
            if pendingRoomEntryCompletion != nil {
                failPendingRoomEntryOnQueue(.invalidConfiguration("Unable to join: blocked or previously kicked by the host."))
            } else {
                deliverMain { self.onRoomError?("Unable to join: blocked by the room host.") }
            }

        case RA2HTRoomEventCode.expLimit:
            if pendingRoomEntryCompletion != nil {
                failPendingRoomEntryOnQueue(.invalidConfiguration("Your account EXP does not meet this room's requirement."))
            } else {
                deliverMain { self.onRoomError?("Your account EXP does not meet this room's requirement.") }
            }

        case RA2HTRoomEventCode.mapDisabled:
            let err = RA2LobbyError.invalidConfiguration(Self.englishRoomEventMessage(evt))
            if pendingRoomEntryCompletion != nil {
                failPendingRoomEntryOnQueue(err)
            } else if let startCB = pendingStartMatchCompletion {
                pendingStartMatchCompletion = nil
                deliverMain { startCB(.failure(err)) }
            } else {
                deliverMain { self.onRoomError?(err.localizedDescription) }
            }

        case RA2HTRoomEventCode.notReady,
             RA2HTRoomEventCode.duplicateLocation,
             RA2HTRoomEventCode.duplicateColor,
             RA2HTRoomEventCode.duplicateSide,
             RA2HTRoomEventCode.tooManyPlayers,
             RA2HTRoomEventCode.factionConflict:
            let reason = Self.englishRoomEventMessage(evt)
            if let startCB = pendingStartMatchCompletion {
                pendingStartMatchCompletion = nil
                deliverMain { startCB(.failure(.notReady(reason))) }
            } else {
                deliverMain { self.onRoomError?(reason) }
            }

        case RA2HTRoomEventCode.disbandExtended,
             RA2HTRoomEventCode.disbandExtendFailed,
             RA2HTRoomEventCode.disbandWarning,
             RA2HTRoomEventCode.antiAfkCaptcha:
            if latestWireRoomInfo != nil {
                let notice = Self.englishRoomEventMessage(evt)
                let msg = RA2RoomChatMessage(
                    id: "ht-revt-\(nextMessageSeq)",
                    senderName: "System",
                    text: notice,
                    sentAt: Date(),
                    isSystem: true
                )
                nextMessageSeq &+= 1
                activeRoomChatMessages.append(msg)
                if activeRoomChatMessages.count > 200 {
                    activeRoomChatMessages.removeFirst(activeRoomChatMessages.count - 200)
                }
                publishActiveRoomSnapshotOnQueue()
            }

        case RA2HTRoomEventCode.experienceRefresh:
            if evt.eventint > 0, var prof = activeUserProfile {
                prof.experience = evt.eventint
                activeUserProfile = prof
                updateConnectionPhaseOnQueue(.authenticated(prof))
            }

        case RA2HTRoomEventCode.noop4,
             RA2HTRoomEventCode.noop5,
             RA2HTRoomEventCode.noop6,
             RA2HTRoomEventCode.uiDelegate22,
             RA2HTRoomEventCode.createRoomCompliance,
             RA2HTRoomEventCode.uiDelegate27:
            break

        case RA2HTRoomEventCode.startHandshake:
            handleStartHandshakeEventOnQueue(evt)

        case RA2HTRoomEventCode.starting:
            if let startCB = pendingStartMatchCompletion {
                pendingStartMatchCompletion = nil
                deliverMain { startCB(.success(())) }
            }

        case RA2HTRoomEventCode.announcement:
            guard var info = latestWireRoomInfo else { break }
            info.announce = evt.eventtext
            latestWireRoomInfo = info
            let trimmedAnnounce = evt.eventtext.trimmingCharacters(in: .whitespacesAndNewlines)
            activeRoomAnnouncement = trimmedAnnounce.isEmpty ? nil : trimmedAnnounce
            publishActiveRoomSnapshotOnQueue()

        case RA2HTRoomEventCode.chat:
            // Verified at 0x52b289..0x52b2fc -> AddChatMessage (0x51c6c0):
            // Inside an active room, eventid = 16 delivers room chat where `eventtext` (tag 2)
            // is the UTF-8 message body and `eventtext2` (tag 4) is the sender nickname
            // (empty `eventtext2` indicates an in-room system notice).
            if latestWireRoomInfo != nil {
                let rawSender = evt.eventtext2.trimmingCharacters(in: .whitespacesAndNewlines)
                var body = evt.eventtext.trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawSender.isEmpty {
                    let colonPrefix = rawSender + ":"
                    if body.hasPrefix(colonPrefix) {
                        let stripped = String(body.dropFirst(colonPrefix.count))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !stripped.isEmpty {
                            body = stripped
                        }
                    }
                }
                guard !body.isEmpty else { break }
                let isSys = rawSender.isEmpty
                let msg = RA2RoomChatMessage(
                    id: "ht-rchat-\(nextMessageSeq)",
                    senderName: isSys ? "System" : rawSender,
                    text: body,
                    sentAt: Date(),
                    isSystem: isSys
                )
                nextMessageSeq &+= 1
                activeRoomChatMessages.append(msg)
                if activeRoomChatMessages.count > 200 {
                    activeRoomChatMessages.removeFirst(activeRoomChatMessages.count - 200)
                }
                publishActiveRoomSnapshotOnQueue()
            } else if !isInRoom && evt.eventint > 0 && evt.eventint3 > 0 {
                // Detect public hall broadcast invites (`eventint > 0 && eventint3 > 0`)
                let invite = RA2HTRoomInvite(
                    id: "hall-\(evt.eventint)-\(nextMessageSeq)",
                    senderUid: 0,
                    senderNickname: evt.eventtext2.isEmpty ? "Hall Host" : evt.eventtext2,
                    internalRoomId: evt.eventint,
                    displayRoomNumber: evt.eventint3,
                    mapName: evt.eventtext,
                    modeSummary: "Hall Broadcast Invite",
                    receivedAt: Date()
                )
                nextMessageSeq &+= 1
                inviteMetaById[invite.id] = InviteMetadata(passwordHint: nil, isPublic: true)
                appendPendingInviteOnQueue(invite)
            }

        default:
            break
        }
    }

    /// Handles `mtype = 303, eventid = 11` (`_303RoomEvent` @ `0x52b48c..0x52b75e`) sent by live HTPlatform
    /// in response to the host's `key = 43` (`StartMatch`):
    /// - Branch A (`eventint <= 1`, single-player / `1P vs AI` @ `0x562f24..0x562f86`):
    ///   Automatically replies with `mtype = 102, key = 42, valint1 = 0, valint2 = 0, valstr = "0"`.
    /// - Branch B (`eventint > 1`, 2..8 human multiplayer @ `0x52b4fe..0x52b75e -> 0x5124a0`):
    ///   Requests tunnel port allocation via HTTP GET `/request?clients=...` against primary (`tag 2`, `valint2 = 0`)
    ///   or backup (`tag 5`, `valint2 = 1`) tunnel endpoint and replies with `key = 42, valstr = trimmedBody`.
    private func handleStartHandshakeEventOnQueue(_ evt: RA2HTWireRoomEvent) {
        guard isInRoom && isHosting,
              let info = latestWireRoomInfo,
              let conn = activeConnection,
              sessionUid > 0
        else { return }

        if evt.eventint <= 1 {
            scheduleStartMatchTimeoutOnQueue(duration: config.rpcTimeoutSec)
            let confirmCmd = RA2HTWireChangeParam(
                key: RA2HTRoomMutationKey.startConfirmOrTunnel,
                valint1: 0,
                valint2: 0,
                valstr: "0",
                isPublic: info.isPublic,
                isStarted: info.isStarted
            )
            if !sendAuthenticatedBagOnQueue(
                conn: conn,
                mtype: RA2HTOpcode.c2gChangeParamRoom,
                anyType: "c2g_ChangeParam",
                payload: confirmCmd.encode()
            ) {
                let err = RA2LobbyError.networkError("Failed to transmit match start confirmation.")
                if let startCB = pendingStartMatchCompletion {
                    pendingStartMatchCompletion = nil
                    deliverMain { startCB(.failure(err)) }
                } else {
                    deliverMain { self.onRoomError?(err.localizedDescription) }
                }
            }
            return
        }

        // Multiplayer (`eventint > 1`) tunnel HTTP allocation handshake.
        scheduleStartMatchTimeoutOnQueue(duration: max(config.rpcTimeoutSec, 14.0))
        let targetRoomId = info.roomid
        let clients = evt.eventint
        let primaryEndpoint = evt.eventtext
        let backupEndpoint = evt.eventint2
        let token = evt.eventtext2
        let timestamp = evt.eventlong1
        let uid = evt.eventint3
        let r = evt.eventint4
        let u = evt.eventtext3

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            var selectedTunnelIndex: Int32 = -1
            var allocatedPayload = ""

            if let primaryReply = self.requestMultiplayerTunnelAllocationSync(
                endpoint: primaryEndpoint,
                clients: clients,
                token: token,
                timestamp: timestamp,
                uid: uid,
                r: r,
                u: u
            ) {
                selectedTunnelIndex = 0
                allocatedPayload = primaryReply
            } else if let backupReply = self.requestMultiplayerTunnelAllocationSync(
                endpoint: backupEndpoint,
                clients: clients,
                token: token,
                timestamp: timestamp,
                uid: uid,
                r: r,
                u: u
            ) {
                selectedTunnelIndex = 1
                allocatedPayload = backupReply
            }

            self.stateQueue.async { [weak self] in
                guard let self = self else { return }
                guard self.isInRoom && self.isHosting,
                      let curInfo = self.latestWireRoomInfo,
                      curInfo.roomid == targetRoomId,
                      let curConn = self.activeConnection,
                      self.sessionUid > 0
                else { return }

                guard selectedTunnelIndex >= 0 && !allocatedPayload.isEmpty else {
                    let err = RA2LobbyError.networkError(
                        "Unable to allocate an HTPlatform multiplayer relay tunnel. Please try starting the match again."
                    )
                    if let startCB = self.pendingStartMatchCompletion {
                        self.pendingStartMatchCompletion = nil
                        self.deliverMain { startCB(.failure(err)) }
                    } else {
                        self.deliverMain { self.onRoomError?(err.localizedDescription) }
                    }
                    return
                }

                let tunnelCmd = RA2HTWireChangeParam(
                    key: RA2HTRoomMutationKey.startConfirmOrTunnel,
                    valint1: 0,
                    valint2: selectedTunnelIndex,
                    valstr: allocatedPayload,
                    isPublic: curInfo.isPublic,
                    isStarted: curInfo.isStarted
                )
                if !self.sendAuthenticatedBagOnQueue(
                    conn: curConn,
                    mtype: RA2HTOpcode.c2gChangeParamRoom,
                    anyType: "c2g_ChangeParam",
                    payload: tunnelCmd.encode()
                ) {
                    let err = RA2LobbyError.networkError("Failed to transmit multiplayer tunnel handshake.")
                    if let startCB = self.pendingStartMatchCompletion {
                        self.pendingStartMatchCompletion = nil
                        self.deliverMain { startCB(.failure(err)) }
                    } else {
                        self.deliverMain { self.onRoomError?(err.localizedDescription) }
                    }
                }
            }
        }
    }

    private func requestMultiplayerTunnelAllocationSync(
        endpoint: String,
        clients: Int32,
        token: String,
        timestamp: Int64,
        uid: Int32,
        r: Int32,
        u: String
    ) -> String? {
        guard let url = Self.buildMultiplayerTunnelRequestURL(
            endpoint: endpoint,
            clients: clients,
            token: token,
            timestamp: timestamp,
            uid: uid,
            r: r,
            u: u
        ) else {
            return nil
        }
        switch fetchHTTPResourceSync(url: url, timeoutSec: 5) {
        case .success(let (statusCode, body)):
            guard statusCode >= 200 && statusCode < 300, !body.isEmpty else {
                return nil
            }
            let text = RA2HTGB18030Codec.decode(body).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        case .failure:
            return nil
        }
    }

    static func buildMultiplayerTunnelRequestURL(
        endpoint: String,
        clients: Int32,
        token: String,
        timestamp: Int64,
        uid: Int32,
        r: Int32,
        u: String
    ) -> URL? {
        var cleaned = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.lowercased().hasPrefix("http://") {
            cleaned.removeFirst("http://".count)
        } else if cleaned.lowercased().hasPrefix("https://") {
            cleaned.removeFirst("https://".count)
        }
        if let slashIdx = cleaned.firstIndex(of: "/") {
            cleaned = String(cleaned[..<slashIdx])
        }
        guard let colonIdx = cleaned.lastIndex(of: ":") else { return nil }
        let host = String(cleaned[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let portStr = String(cleaned[cleaned.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let port = Int(portStr), port > 0 && port <= 65535 else {
            return nil
        }

        let encToken = percentEncodeURIQueryValue(token)
        let encU = percentEncodeURIQueryValue(u)
        let urlStr = "http://\(host):\(port)/request?clients=\(clients)&token=\(encToken)&timestamp=\(timestamp)&uid=\(uid)&r=\(r)&u=\(encU)"
        return URL(string: urlStr)
    }

    private static func percentEncodeURIQueryValue(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private func handleGameStartOnQueue(_ gameStart: RA2HTWireGameStart) {
        // 1. Mod compatibility guard (Ares / GongHui unsupported on iPadOS AOT)
        let spawnIniText: String
        do {
            spawnIniText = try RA2HTSpawnSynthesizer.synthesizeSpawnIni(
                gameStart: gameStart,
                localUid: sessionUid,
                roomPlayersHint: latestWireRoomInfo?.players
            )
        } catch let lobbyErr as RA2LobbyError {
            if let startCB = pendingStartMatchCompletion {
                pendingStartMatchCompletion = nil
                deliverMain { startCB(.failure(lobbyErr)) }
            }
            deliverMain { self.onRoomError?(lobbyErr.localizedDescription) }
            return
        } catch {
            let err = RA2LobbyError.invalidConfiguration(error.localizedDescription)
            if let startCB = pendingStartMatchCompletion {
                pendingStartMatchCompletion = nil
                deliverMain { startCB(.failure(err)) }
            }
            deliverMain { self.onRoomError?(err.localizedDescription) }
            return
        }

        let startCB = pendingStartMatchCompletion
        pendingStartMatchCompletion = nil
        let isHostFlag = self.isHosting
        let displayRoomId = self.currentRoomSnapshot?.roomId ?? String(latestWireRoomInfo?.roomid ?? 0)
        let wireRoomId = latestWireRoomInfo?.roomid ?? 0

        // 2. Ensure `mtype=306 (UpdateData)` runtime dynamic hot-update (`Application Support/RA2/INI2/`
        //    and `spawner.xdp`) has completed before resolving map & running 1:1 `MakeMap` synthesis.
        ensureDynamicUpdateSyncedOnQueue { [weak self] syncResult in
            guard let self = self else { return }
            if case .failure(let syncErr) = syncResult {
                self.deliverMain {
                    startCB?(.failure(syncErr))
                    self.onRoomError?(syncErr.localizedDescription)
                }
                return
            }

            self.resolveMapDataAsync(
                mapKey: gameStart.map,
                matchParams: gameStart.params,
                allowRemoteDownload: true,
                mergePackageRuleFragments: false
            ) { [weak self] mapResult in
                guard let self = self else { return }
                let rawBaseMapBytes: Data
                switch mapResult {
                case .success(let bytes):
                    rawBaseMapBytes = bytes
                case .failure(let err):
                    self.deliverMain {
                        startCB?(.failure(err))
                        self.onRoomError?(err.localizedDescription)
                    }
                    return
                }

                // Disassembled at 0x5243fe -> 0x528c0f -> MapModeGetFileName (0x528e28):
                // r2g_gameStart tag 4 `mapMode` (1..12) drives INI2/<Mode>.ini selection; tag 3 `gameMode`
                // is the engine variant (1=RA2, 2=YR, 4=GH) and MUST NEVER override `mapMode`!
                let effectiveModeId: Int32 = (gameStart.mapMode > 0) ? gameStart.mapMode : 1
                let ini2Dir = RA2HTMakeMapSynthesizer.resolveINI2Directory(
                    userDirectory: self.config.userDirectoryProvider(),
                    in: self.config.assetDirectoriesProvider()
                )
                let mpDatBytes: Data
                if let rawArchive = self.findRawMapArchiveIfPresent(mapKey: gameStart.map),
                   let v456Bytes = try? RA2HTRA2MPArchiveCodec.synthesizeV456LaunchMpDatIfApplicable(
                       mapId: gameStart.map,
                       archiveData: rawArchive,
                       decryptedBaseMap: rawBaseMapBytes,
                       params: gameStart.params,
                       mode: effectiveModeId,
                       ini2Directory: ini2Dir
                   )
                {
                    mpDatBytes = v456Bytes
                } else {
                    mpDatBytes = RA2HTMakeMapSynthesizer.synthesizeMpDat(
                        baseMapData: rawBaseMapBytes,
                        params: gameStart.params,
                        mode: effectiveModeId,
                        ini2Directory: ini2Dir
                    )
                }

                guard RA2HTMapValidator.isValidRA2MapINI(mpDatBytes) else {
                    let err = RA2LobbyError.assetsUnavailable(
                        "Downloaded map \(gameStart.map) is corrupt or missing required Red Alert 2 scenario sections."
                    )
                    self.deliverMain {
                        startCB?(.failure(err))
                        self.onRoomError?(err.localizedDescription)
                    }
                    return
                }

                guard let xdpBytes = self.resolveSpawnerXDPData(mapMode: gameStart.mapMode) else {
                    let err = RA2LobbyError.assetsUnavailable(
                        "Missing Yuri's Revenge rules archive (ra2md.mix / spawner.xdp) in the game assets directory."
                    )
                    self.deliverMain {
                        startCB?(.failure(err))
                        self.onRoomError?(err.localizedDescription)
                    }
                    return
                }

                let launchFiles: [String: Data] = [
                    "spawn.ini": Data(spawnIniText.utf8),
                    "mp.dat": mpDatBytes,
                    "spawner.xdp": xdpBytes
                ]
                let userDirURL = self.config.userDirectoryProvider()
                let userDir = userDirURL.path
                guard RA2BridgeWireContract.commitLaunchFiles(launchFiles, userDir: userDir) else {
                    let err = RA2LobbyError.assetsUnavailable("Failed to write HTPlatform match files into \(userDir).")
                    self.deliverMain {
                        startCB?(.failure(err))
                        self.onRoomError?(err.localizedDescription)
                    }
                    return
                }

                // Disassembled in CopySpawner (0x5283d0) + gamemd-spawn.exe (0x00b7bb56 & 0x00b7b250):
                // Classic RA2 (`gameMode == 1`, `Ra2Mode=Yes`, default for Ice-and-Snow [8] rooms) requires BOTH:
                //   1) `userDir/spawner.xdp` = `743,207 B` (`0xc3f6b9bb`, hashed at `0x00b7bb56` for `[0x00bb3440]` Tunnel XOR key), AND
                //   2) `userDir/spawner2.xdp` = `542,708 B` (`0xde17de47`, opened at `0x00b7b250` for Classic RA2 Rules)
                // side-by-side without overwriting `spawner.xdp`.
                if gameStart.gameMode == 1 {
                    let allowSynthetic2 = self.config.allowSyntheticSpawnerXDPFallback || (xdpBytes.count < 65_536)
                    guard let spawner2Bytes = self.resolveClassicRA2Spawner2XDPData(allowSyntheticFallback: allowSynthetic2) else {
                        let err = RA2LobbyError.assetsUnavailable(
                            "Missing Classic Red Alert 2 rules archive (spawner2.xdp / expandspawn06.mix) in Documents/RA2."
                        )
                        self.deliverMain {
                            startCB?(.failure(err))
                            self.onRoomError?(err.localizedDescription)
                        }
                        return
                    }
                    let spawner2TargetURL = userDirURL.appendingPathComponent("spawner2.xdp")
                    let existingSpawner2 = try? Data(contentsOf: spawner2TargetURL)
                    if existingSpawner2 != spawner2Bytes {
                        do {
                            try spawner2Bytes.write(to: spawner2TargetURL, options: .atomic)
                        } catch {
                            let err = RA2LobbyError.assetsUnavailable("Failed to write Classic Red Alert 2 spawner2.xdp into \(userDir).")
                            self.deliverMain {
                                startCB?(.failure(err))
                                self.onRoomError?(err.localizedDescription)
                            }
                            return
                        }
                    }
                }

                self.stateQueue.async { [weak self] in
                    guard let self = self else { return }
                    if let conn = self.activeConnection, self.sessionUid > 0 {
                        let inGame = RA2HTWireStatusChanged(status: 1, inGaming: true, roomid: wireRoomId)
                        _ = self.sendAuthenticatedBagOnQueue(
                            conn: conn,
                            mtype: RA2HTOpcode.c2gStatusChanged,
                            anyType: "c2g_StatusChanged",
                            payload: inGame.encode()
                        )
                    }
                    let jobId = "ht-\(max(1, gameStart.gameID))"
                    let ctx = RA2LobbyLaunchContext(
                        job: RA2BridgeSession.LaunchJob(
                            jobId: jobId,
                            commandLine: "-SPAWN",
                            filesWritten: 3
                        ),
                        adapterId: self.descriptor.id,
                        isHost: isHostFlag,
                        roomId: displayRoomId
                    )
                    self.deliverMain {
                        startCB?(.success(()))
                        self.onMatchLaunch?(ctx)
                    }
                }
            }
        }
    }

    private func handleFriendListsOnQueue(_ fl: RA2HTWireFriendLists) {
        switch fl.msgType {
        case RA2HTFriendMessageType.setList:
            friendsByUid.removeAll()
            var updatedThreads: [Int32: [RA2HTChatMessage]] = [:]
            snapshotLock.lock()
            updatedThreads = _chatThreads
            snapshotLock.unlock()

            for item in fl.friends where item.uid > 0 {
                let presence = Self.parsePresence(item.status)
                var thread = updatedThreads[item.uid] ?? []
                var newUnread = 0
                for ch in item.chats where !ch.chatdata.isEmpty {
                    let msg = RA2HTChatMessage(
                        id: "in-\(item.uid)-\(nextMessageSeq)",
                        peerUid: item.uid,
                        isOutgoing: false,
                        text: ch.chatdata,
                        sentAt: ch.senddate > 0 ? Date(timeIntervalSince1970: TimeInterval(ch.senddate)) : Date()
                    )
                    nextMessageSeq &+= 1
                    thread.append(msg)
                    newUnread += 1
                }
                if !thread.isEmpty {
                    updatedThreads[item.uid] = thread
                }

                friendsByUid[item.uid] = RA2HTFriend(
                    uid: item.uid,
                    nickname: item.nick,
                    remark: item.remark,
                    avatarId: item.headimg,
                    presence: presence,
                    currentRoomId: (presence == .inRoom && item.roomid > 0) ? item.roomid : nil,
                    lastLoginAt: item.lastlogin > 0 ? Date(timeIntervalSince1970: TimeInterval(item.lastlogin)) : nil,
                    unreadMessageCount: newUnread
                )
            }

            snapshotLock.lock()
            _chatThreads = updatedThreads
            snapshotLock.unlock()
            publishFriendsOnQueue()

        case RA2HTFriendMessageType.addFriend,
             RA2HTFriendMessageType.updateFriend:
            for item in fl.friends where item.uid > 0 {
                let presence = Self.parsePresence(item.status)
                var entry = friendsByUid[item.uid] ?? RA2HTFriend(
                    uid: item.uid,
                    nickname: item.nick,
                    remark: item.remark,
                    avatarId: item.headimg,
                    presence: presence,
                    currentRoomId: nil,
                    lastLoginAt: nil,
                    unreadMessageCount: 0
                )
                if !item.nick.isEmpty { entry.nickname = item.nick }
                if !item.remark.isEmpty || fl.msgType == RA2HTFriendMessageType.updateFriend {
                    entry.remark = item.remark
                }
                if item.headimg > 0 { entry.avatarId = item.headimg }
                entry.presence = presence
                entry.currentRoomId = (presence == .inRoom && item.roomid > 0) ? item.roomid : nil
                if item.lastlogin > 0 {
                    entry.lastLoginAt = Date(timeIntervalSince1970: TimeInterval(item.lastlogin))
                }
                friendsByUid[item.uid] = entry
            }
            publishFriendsOnQueue()

        case RA2HTFriendMessageType.remarkUpdated:
            for item in fl.friends where item.uid > 0 {
                if var entry = friendsByUid[item.uid] {
                    entry.remark = item.remark
                    friendsByUid[item.uid] = entry
                }
            }
            publishFriendsOnQueue()

        case RA2HTFriendMessageType.removeFriend:
            for item in fl.friends where item.uid > 0 {
                friendsByUid.removeValue(forKey: item.uid)
                snapshotLock.lock()
                _chatThreads.removeValue(forKey: item.uid)
                snapshotLock.unlock()
            }
            publishFriendsOnQueue()

        case RA2HTFriendMessageType.newChat:
            for item in fl.friends where item.uid > 0 {
                var addedCount = 0
                var updatedThread: [RA2HTChatMessage] = []
                snapshotLock.lock()
                updatedThread = _chatThreads[item.uid] ?? []
                for ch in item.chats where !ch.chatdata.isEmpty {
                    let msg = RA2HTChatMessage(
                        id: "in-\(item.uid)-\(nextMessageSeq)",
                        peerUid: item.uid,
                        isOutgoing: false,
                        text: ch.chatdata,
                        sentAt: ch.senddate > 0 ? Date(timeIntervalSince1970: TimeInterval(ch.senddate)) : Date()
                    )
                    nextMessageSeq &+= 1
                    updatedThread.append(msg)
                    addedCount += 1
                }
                _chatThreads[item.uid] = updatedThread
                snapshotLock.unlock()

                guard addedCount > 0 else { continue }
                let presence = Self.parsePresence(item.status)
                var friend = friendsByUid[item.uid] ?? RA2HTFriend(
                    uid: item.uid,
                    nickname: item.nick.isEmpty ? "Player \(item.uid)" : item.nick,
                    remark: item.remark,
                    avatarId: item.headimg,
                    presence: presence,
                    currentRoomId: (presence == .inRoom && item.roomid > 0) ? item.roomid : nil,
                    lastLoginAt: nil,
                    unreadMessageCount: 0
                )
                friend.unreadMessageCount += addedCount
                friendsByUid[item.uid] = friend

                let peerUid = item.uid
                let threadSnapshot = updatedThread
                deliverMain {
                    self.onChatThreadUpdated?(peerUid, threadSnapshot)
                }
            }
            publishFriendsOnQueue()

        case RA2HTFriendMessageType.invited:
            // Verified in _308FriendInfo (0x52c9cc -> 0x52ca77 -> AddInvite @ 0x50d918..0x50d975):
            // - Friends[i].roomid (tag 8) = internal roomid
            // - Friends[i].remark (tag 3) = "<mapName><isPublic:'0'|'1'><isStarted:'0'|'1'>"
            // - Friends[i].chats[0].chatdata (tag 7 -> tag 2) = plaintext room password (empty when unpassworded)
            for item in fl.friends where item.uid > 0 {
                let rawMeta = item.chats.last?.chatdata ?? ""
                let trimmedMeta = rawMeta.trimmingCharacters(in: .whitespacesAndNewlines)
                var internalId = item.roomid
                var displayNum = item.roomid
                var mapTitle = "Multiplayer Map"
                var modeSummary = "Private Room"
                var pwdHint: String?
                var isPublic = false
                var isStarted = false

                if trimmedMeta.hasPrefix("{"),
                   let data = trimmedMeta.data(using: .utf8),
                   let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   (json["roomId"] != nil || json["passwordHint"] != nil || json["displayRoomNumber"] != nil)
                {
                    if let rid = (json["roomId"] as? NSNumber)?.int32Value, rid > 0 {
                        internalId = rid
                    }
                    if let disp = (json["displayRoomNumber"] as? NSNumber)?.int32Value, disp > 0 {
                        displayNum = disp
                    } else {
                        displayNum = internalId
                    }
                    if let m = json["mapName"] as? String, !m.isEmpty {
                        mapTitle = m
                    }
                    if let rname = json["roomName"] as? String, !rname.isEmpty {
                        modeSummary = rname
                    }
                    if let ph = json["passwordHint"] as? String, !ph.isEmpty {
                        pwdHint = ph
                    }
                    if let pub = json["isPublic"] as? Bool {
                        isPublic = pub
                    }
                    if let st = json["isStarted"] as? Bool {
                        isStarted = st
                    }
                } else {
                    // Never assign `rawMeta` (`chats[0].chatdata`) to `mapTitle`: on HTPlatform wire
                    // it is strictly the plaintext room password!
                    pwdHint = rawMeta.isEmpty ? nil : rawMeta
                    let parsedRemark = Self.parseFriendInviteRemark(item.remark)
                    let resolvedRemarkMap = resolveKnownMapTitleOnQueue(from: parsedRemark.mapName)
                    let known = roomDirectoryStore.knownSummary(forRoomNumberOrId: internalId)
                    if let known = known {
                        displayNum = known.displayRoomNumber > 0 ? known.displayRoomNumber : internalId
                        isPublic = parsedRemark.isPublic ?? true
                        isStarted = parsedRemark.isStarted ?? known.isStarted
                        let candidateMap = !resolvedRemarkMap.isEmpty ? resolvedRemarkMap : known.mapName
                        mapTitle = candidateMap.isEmpty ? "Multiplayer Map" : candidateMap
                        let fallbackMode: String
                        switch known.variant {
                        case .classicRA2: fallbackMode = "Classic RA2"
                        case .unsupportedMod: fallbackMode = "Mod"
                        default: fallbackMode = "Yuri's Revenge"
                        }
                        modeSummary = !known.roomName.isEmpty ? known.roomName : fallbackMode
                    } else {
                        displayNum = internalId
                        isPublic = parsedRemark.isPublic ?? false
                        isStarted = parsedRemark.isStarted ?? false
                        mapTitle = resolvedRemarkMap.isEmpty ? "Multiplayer Map" : resolvedRemarkMap
                        modeSummary = isPublic ? "Public Room" : "Private Room"
                    }
                }
                if displayNum <= 0 {
                    displayNum = internalId
                }
                guard internalId > 0 else { continue }

                let invId = "inv-\(item.uid)-\(internalId)-\(nextMessageSeq)"
                nextMessageSeq &+= 1
                let invite = RA2HTRoomInvite(
                    id: invId,
                    senderUid: item.uid,
                    senderNickname: item.nick.isEmpty ? "Friend \(item.uid)" : item.nick,
                    internalRoomId: internalId,
                    displayRoomNumber: displayNum,
                    mapName: mapTitle,
                    modeSummary: modeSummary,
                    receivedAt: Date()
                )
                inviteMetaById[invId] = InviteMetadata(
                    passwordHint: pwdHint,
                    isPublic: isPublic,
                    isStarted: isStarted
                )
                appendPendingInviteOnQueue(invite)
            }

        default:
            break
        }
    }

    // MARK: - 7. Connection Management & Automatic Fast Reconnect (mtype=106, key=21)

    private func ensureConnectedOnQueue(
        to node: RA2HTServerNode,
        completion: @escaping (Result<RA2HTTCPConnection, RA2LobbyError>) -> Void
    ) {
        if let existing = activeConnection {
            completion(.success(existing))
            return
        }

        updateConnectionPhaseOnQueue(.connecting(serverId: node.id))
        let timeoutMs = config.connectTimeoutMs
        ioQueue.async { [weak self] in
            let res = RA2HTTCPConnection.connect(host: node.host, port: node.port, timeoutMs: timeoutMs)
            self?.stateQueue.async { [weak self] in
                guard let self = self else { return }
                switch res {
                case .failure(let err):
                    completion(.failure(err))
                case .success(let conn):
                    self.connectionGeneration &+= 1
                    let gen = self.connectionGeneration
                    self.activeConnection = conn
                    self.activeConnectionReceivedPacket = false
                    self.updateServerLatencyOnQueue(serverId: node.id, latencyMs: conn.handshakeRTTMs)

                    conn.onPacket = { [weak self] bagRet in
                        self?.stateQueue.async { [weak self] in
                            self?.handleIncomingPacketOnQueue(bagRet, generation: gen)
                        }
                    }
                    conn.onDisconnected = { [weak self] wasIntentional, reason in
                        self?.stateQueue.async { [weak self] in
                            self?.handleSocketDisconnectedOnQueue(
                                generation: gen,
                                wasIntentional: wasIntentional,
                                reason: reason
                            )
                        }
                    }
                    conn.startReading()
                    completion(.success(conn))
                }
            }
        }
    }

    private func teardownActiveConnectionOnQueue() {
        connectionGeneration &+= 1
        let old = activeConnection
        activeConnection = nil
        old?.closeGracefully()
    }

    private func handleSocketDisconnectedOnQueue(
        generation: UInt64,
        wasIntentional: Bool,
        reason: String?
    ) {
        guard generation == connectionGeneration else { return }
        activeConnection = nil

        if !wasIntentional,
           !activeConnectionReceivedPacket,
           let loginCB = pendingLoginCompletion,
           let creds = cachedLoginCredentials,
           !pendingLoginFallbackNodes.isEmpty
        {
            pendingLoginCompletion = nil
            let nextNode = pendingLoginFallbackNodes.removeFirst()
            selectFallbackServerOnQueue(nextNode)
            attemptLoginToNodeOnQueue(
                node: nextNode,
                username: creds.username.trimmingCharacters(in: .whitespacesAndNewlines),
                password: creds.password,
                verificationCode: creds.verificationCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                completion: loginCB
            )
            return
        }

        if let loginCB = pendingLoginCompletion {
            pendingLoginCompletion = nil
            pendingLoginFallbackNodes.removeAll()
            deliverMain {
                loginCB(.failure(.networkError(reason ?? "Disconnected during sign-in.")))
            }
        }
        if pendingRoomEntryCompletion != nil {
            failPendingRoomEntryOnQueue(.networkError(reason ?? "Connection closed while entering room."))
        }
        if !pendingGatewayUpdateWaiters.isEmpty && latestWireUpdateData == nil {
            let waiters = pendingGatewayUpdateWaiters
            pendingGatewayUpdateWaiters.removeAll()
            let err = RA2LobbyError.networkError(reason ?? "Connection closed before receiving UpdateData.")
            deliverMain {
                for cb in waiters {
                    cb(.failure(err))
                }
            }
        }

        if wasIntentional {
            return
        }

        // Attempt automatic fast session re-bind (`mtype = 106, key = 21`) when authenticated!
        if config.autoReconnectEnabled,
           config.maxReconnectAttempts > 0,
           sessionUid > 0,
           !sessionTokenBytes.isEmpty,
           !reconnectInFlight
        {
            reconnectInFlight = true
            attemptFastReconnectOnQueue(attempt: 1)
            return
        }

        clearActiveRoomOnQueue()
        updateConnectionPhaseOnQueue(.disconnected(reason: reason ?? "Disconnected from HTPlatform."))
    }

    private func attemptFastReconnectOnQueue(attempt: Int) {
        guard reconnectInFlight,
              attempt <= config.maxReconnectAttempts,
              sessionUid > 0,
              !sessionTokenBytes.isEmpty,
              let node = currentActiveServerNodeOnQueue()
        else {
            reconnectInFlight = false
            sessionTokenBytes = Data()
            clearActiveRoomOnQueue()
            updateConnectionPhaseOnQueue(.disconnected(reason: "Connection lost. Please sign in again."))
            return
        }

        updateConnectionPhaseOnQueue(.reconnecting(attempt: attempt))
        let delay = config.reconnectBaseDelaySec * Double(attempt)

        stateQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.reconnectInFlight else { return }
            self.ensureConnectedOnQueue(to: node) { [weak self] res in
                guard let self = self, self.reconnectInFlight else { return }
                switch res {
                case .failure:
                    self.attemptFastReconnectOnQueue(attempt: attempt + 1)
                case .success(let conn):
                    self.performSessionRebindOnQueue(conn: conn) { [weak self] ok in
                        guard let self = self else { return }
                        if ok {
                            self.reconnectInFlight = false
                            if let prof = self.activeUserProfile {
                                self.updateConnectionPhaseOnQueue(.authenticated(prof))
                            }
                            let curRoomId = self.latestWireRoomInfo?.roomid ?? 0
                            let inGaming = self.latestWireRoomInfo?.isStarted ?? false
                            let st = RA2HTWireStatusChanged(
                                status: curRoomId > 0 ? 1 : 0,
                                inGaming: inGaming,
                                roomid: curRoomId
                            )
                            _ = self.sendAuthenticatedBagOnQueue(
                                conn: conn,
                                mtype: RA2HTOpcode.c2gStatusChanged,
                                anyType: "c2g_StatusChanged",
                                payload: st.encode()
                            )
                        } else {
                            self.teardownActiveConnectionOnQueue()
                            self.attemptFastReconnectOnQueue(attempt: attempt + 1)
                        }
                    }
                }
            }
        }
    }

    private func performSessionRebindOnQueue(
        conn: RA2HTTCPConnection,
        completion: @escaping (Bool) -> Void
    ) {
        pendingRebindCompletion = completion
        let rebindParam = RA2HTWireChangeParam(
            key: RA2HTGlobalOpKey.reconnectRebind,
            valint1: sessionUid,
            valstrBytes: sessionTokenBytes
        )
        if !sendAuthenticatedBagOnQueue(
            conn: conn,
            mtype: RA2HTOpcode.c2gGlobalOp,
            anyType: "c2g_ChangeParam",
            payload: rebindParam.encode()
        ) {
            pendingRebindCompletion = nil
            completion(false)
            return
        }

        stateQueue.asyncAfter(deadline: .now() + min(3.0, config.rpcTimeoutSec)) { [weak self] in
            guard let self = self, let cb = self.pendingRebindCompletion else { return }
            self.pendingRebindCompletion = nil
            cb(false)
        }
    }

    private func sendAuthenticatedBagOnQueue(
        conn: RA2HTTCPConnection,
        mtype: Int32,
        anyType: String,
        payload: Data
    ) -> Bool {
        let bag = RA2HTWireNetBag(
            mtype: mtype,
            uid: sessionUid,
            token: sessionTokenBytes,
            anyTypeName: anyType,
            anyPayload: payload,
            clientVersion: activeClientVersionString
        )
        return conn.sendBag(bag)
    }

    // MARK: - 8. Dynamic Update (`mtype=306`) & Map Resolution

    private static let authoritativeSpawnerXDPSize = 743_207
    private static let authoritativeSpawnerXDPCRC32: UInt32 = 0xc3f6_b9bb
    private static let legacySpawner2XDPSize = 542_708
    private static let authoritativeSpawner2XDPCRC32: UInt32 = 0xde17_de47
    private static let baselineInstallNDatCRC32: UInt32 = 3_018_711_040
    private static let requiredDynamicINI2RuleFiles = [
        "PickBox.ini",
        "Allies Allowed.ini",
        "Brutal AI.ini",
        "Team Alliance.ini",
        "nmap.ini"
    ]

    static func normalizeUpdateRelativePath(_ rawPath: String) -> String {
        var cleaned = rawPath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("/") {
            cleaned.removeFirst()
        }
        return cleaned
    }

    static func buildUpdateDownloadURLs(
        downPath: String,
        primaryBase: String?,
        mirrorBases: [String]
    ) -> [URL] {
        var trimmedDown = downPath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDown.isEmpty else { return [] }

        var urls: [URL] = []
        var seen = Set<String>()
        func appendURL(_ candidate: String) {
            guard let u = URL(string: candidate), seen.insert(u.absoluteString).inserted else { return }
            urls.append(u)
        }

        if trimmedDown.lowercased().hasPrefix("http://") || trimmedDown.lowercased().hasPrefix("https://") {
            appendURL(trimmedDown)
            if let directURL = URL(string: trimmedDown) {
                var rel = directURL.path
                while rel.hasPrefix("/") { rel.removeFirst() }
                trimmedDown = rel
            }
        }
        while trimmedDown.hasPrefix("/") {
            trimmedDown.removeFirst()
        }
        guard !trimmedDown.isEmpty else { return urls }

        var bases: [String] = []
        if let primary = primaryBase?.trimmingCharacters(in: .whitespacesAndNewlines), !primary.isEmpty {
            bases.append(primary)
        }
        bases.append(contentsOf: mirrorBases)

        for rawBase in bases {
            var base = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { continue }
            if !base.hasSuffix("/") {
                base.append("/")
            }
            appendURL(base + trimmedDown)
        }
        return urls
    }

    /// Connects to the active HTPlatform `:17411` gateway (falling back across built-in nodes on TCP failure),
    /// awaits the server's initial `mtype=306 (UpdateData)` packet, and synchronizes `Application Support/RA2/INI2/`
    /// (and `InstallN.dat -> spawner.xdp` when updated/needed) before completing.
    func syncDynamicUpdatesFromGateway(
        timeoutSec: TimeInterval = 25.0,
        completion: @escaping (Result<RA2HTWireUpdateData, RA2LobbyError>) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            if let existingUpd = self.latestWireUpdateData {
                self.ensureDynamicUpdateSyncedOnQueue { res in
                    switch res {
                    case .success:
                        self.deliverMain { completion(.success(existingUpd)) }
                    case .failure(let err):
                        self.deliverMain { completion(.failure(err)) }
                    }
                }
                return
            }

            guard let targetNode = self.currentActiveServerNodeOnQueue() else {
                self.deliverMain {
                    completion(.failure(.invalidEndpoint("No active HTPlatform gateway is selected.")))
                }
                return
            }

            self.pendingGatewayUpdateWaiters.append(completion)
            var fallbacks: [RA2HTServerNode] = []
            if !targetNode.isCustom {
                self.snapshotLock.lock()
                fallbacks = self._serverNodes.filter { !$0.isCustom && $0.id != targetNode.id }
                self.snapshotLock.unlock()
            }

            func connectWithFallbacks(_ node: RA2HTServerNode, remaining: [RA2HTServerNode]) {
                self.ensureConnectedOnQueue(to: node) { [weak self] connRes in
                    guard let self = self else { return }
                    if case .failure(let err) = connRes {
                        if let next = remaining.first {
                            self.teardownActiveConnectionOnQueue()
                            self.selectFallbackServerOnQueue(next)
                            connectWithFallbacks(next, remaining: Array(remaining.dropFirst()))
                            return
                        }
                        let waiters = self.pendingGatewayUpdateWaiters
                        self.pendingGatewayUpdateWaiters.removeAll()
                        self.deliverMain {
                            for cb in waiters { cb(.failure(err)) }
                        }
                    }
                }
            }

            connectWithFallbacks(targetNode, remaining: fallbacks)

            let effectiveTimeout = max(2.0, timeoutSec)
            self.stateQueue.asyncAfter(deadline: .now() + effectiveTimeout) { [weak self] in
                guard let self = self, !self.pendingGatewayUpdateWaiters.isEmpty else { return }
                let waiters = self.pendingGatewayUpdateWaiters
                self.pendingGatewayUpdateWaiters.removeAll()
                let err = RA2LobbyError.networkError("Timed out waiting for HTPlatform mtype=306 UpdateData synchronization.")
                self.deliverMain {
                    for cb in waiters { cb(.failure(err)) }
                }
            }
        }
    }

    private func handleUpdateDataOnQueue(_ upd: RA2HTWireUpdateData) {
        if upd.version > 0 {
            activeProtocolVersionInt = upd.version
            activeClientVersionString = String(upd.version)
        }
        let mapURL = upd.mapURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mapURL.isEmpty {
            dynamicMapBaseURL = mapURL
        }
        let dlURL = upd.downloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if dlURL.isEmpty == false {
            dynamicUpdateBaseURL = dlURL
        }
        // Replicates `_306UpdateDataRecv` (`0x52c2bc..0x52c2d3`): skip redundant hot-update checks
        // if an authenticated session token is already active and the initial UpdateData has synced.
        if !sessionTokenBytes.isEmpty && syncedUpdateSignature != nil {
            if !pendingGatewayUpdateWaiters.isEmpty {
                let waiters = pendingGatewayUpdateWaiters
                pendingGatewayUpdateWaiters.removeAll()
                deliverMain {
                    for cb in waiters { cb(.success(upd)) }
                }
            }
            return
        }
        latestWireUpdateData = upd

        ensureDynamicUpdateSyncedOnQueue { [weak self] res in
            guard let self = self, !self.pendingGatewayUpdateWaiters.isEmpty else { return }
            let waiters = self.pendingGatewayUpdateWaiters
            self.pendingGatewayUpdateWaiters.removeAll()
            self.deliverMain {
                for cb in waiters {
                    switch res {
                    case .success:
                        cb(.success(upd))
                    case .failure(let err):
                        cb(.failure(err))
                    }
                }
            }
        }
    }

    private static func updateManifestSignature(_ upd: RA2HTWireUpdateData) -> String {
        let relevant = upd.files
            .map { spec -> String in
                let norm = normalizeUpdateRelativePath(spec.path).lowercased()
                return "\(norm):\(spec.crc):\(spec.down):\(spec.ifExistThenUpdate ? 1 : 0)"
            }
            .sorted()
            .joined(separator: "|")
        return "v\(upd.version)|dl=\(upd.downloadURL)|\(relevant)"
    }

    private func ensureDynamicUpdateSyncedOnQueue(
        completion: ((Result<Void, RA2LobbyError>) -> Void)?
    ) {
        guard let upd = latestWireUpdateData else {
            completion?(.success(()))
            return
        }

        let pickBoxSpec = upd.files.first { spec in
            let norm = Self.normalizeUpdateRelativePath(spec.path).lowercased()
            return norm == "ra2/ini2/pickbox.ini" || norm.hasSuffix("/ini2/pickbox.ini")
        }
        let installNSpec = upd.files.first { spec in
            let norm = Self.normalizeUpdateRelativePath(spec.path).lowercased()
            return norm == "ra2/res/installn.dat" || norm.hasSuffix("/res/installn.dat")
        }

        if pickBoxSpec == nil && installNSpec == nil {
            syncedUpdateSignature = Self.updateManifestSignature(upd)
            completion?(.success(()))
            return
        }

        let targetSignature = Self.updateManifestSignature(upd)
        let userDir = config.userDirectoryProvider()
        let assetDirs = config.assetDirectoriesProvider()
        let fm = FileManager.default

        if !updateSyncInFlight, syncedUpdateSignature == targetSignature {
            let pickBoxReady: Bool = {
                guard let spec = pickBoxSpec else { return true }
                let ini2Dir = userDir.appendingPathComponent("HTUpdate/RA2/INI2", isDirectory: true)
                let pickBoxURL = ini2Dir.appendingPathComponent("PickBox.ini")
                if spec.ifExistThenUpdate && !fm.fileExists(atPath: pickBoxURL.path) {
                    return true
                }
                guard let data = try? Data(contentsOf: pickBoxURL),
                      RA2HTCrypto.crc32(data) == spec.crc
                else {
                    return false
                }
                return Self.requiredDynamicINI2RuleFiles.allSatisfy {
                    fm.fileExists(atPath: ini2Dir.appendingPathComponent($0).path)
                }
            }()
            if pickBoxReady {
                completion?(.success(()))
                return
            }
        }

        if let completion = completion {
            pendingUpdateSyncWaiters.append(completion)
        }
        guard !updateSyncInFlight else { return }
        updateSyncInFlight = true

        let primaryBase = dynamicUpdateBaseURL ?? upd.downloadURL
        let mirrorBases = config.updateMirrorBaseURLs
        let allowSyntheticSpawner = config.allowSyntheticSpawnerXDPFallback

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let syncOutcome = self.performDynamicUpdateSyncIO(
                pickBoxSpec: pickBoxSpec,
                installNSpec: installNSpec,
                primaryBase: primaryBase,
                mirrorBases: mirrorBases,
                userDir: userDir,
                assetDirs: assetDirs,
                allowSyntheticSpawner: allowSyntheticSpawner
            )

            self.stateQueue.async { [weak self] in
                guard let self = self else { return }
                self.updateSyncInFlight = false
                let finalResult: Result<Void, RA2LobbyError>
                switch syncOutcome {
                case .success(let didMutate):
                    self.syncedUpdateSignature = targetSignature
                    if didMutate || !self.localMapsIndexed || self.localMapItemsCache.isEmpty {
                        self.localMapsIndexed = false
                        self.ensureLocalMapsIndexedOnQueue()
                        if self.latestWireRoomInfo != nil {
                            self.publishActiveRoomSnapshotOnQueue()
                        }
                    }
                    finalResult = .success(())
                case .failure(let err):
                    finalResult = .failure(err)
                }

                let waiters = self.pendingUpdateSyncWaiters
                self.pendingUpdateSyncWaiters.removeAll()
                for waiter in waiters {
                    waiter(finalResult)
                }
            }
        }
    }

    private func performDynamicUpdateSyncIO(
        pickBoxSpec: RA2HTWireUpdateFile?,
        installNSpec: RA2HTWireUpdateFile?,
        primaryBase: String?,
        mirrorBases: [String],
        userDir: URL,
        assetDirs: [URL],
        allowSyntheticSpawner: Bool
    ) -> Result<Bool, RA2LobbyError> {
        let fm = FileManager.default
        var didMutate = false

        // 1. Synchronize `\RA2\INI2\PickBox.ini` -> `PickBox<ver>.7z` into
        //    `Application Support/RA2/HTUpdate/RA2/INI2/` (with per-file `:90` fallback).
        if let spec = pickBoxSpec, !spec.down.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ini2Dir = userDir.appendingPathComponent("HTUpdate/RA2/INI2", isDirectory: true)
            let pickBoxURL = ini2Dir.appendingPathComponent("PickBox.ini")
            let pickBoxExists = fm.fileExists(atPath: pickBoxURL.path)

            if !(spec.ifExistThenUpdate && !pickBoxExists) {
                let companionsPresent = Self.requiredDynamicINI2RuleFiles.allSatisfy {
                    fm.fileExists(atPath: ini2Dir.appendingPathComponent($0).path)
                }
                let currentCRCMatches: Bool = {
                    guard pickBoxExists,
                          companionsPresent,
                          let existing = try? Data(contentsOf: pickBoxURL)
                    else {
                        return false
                    }
                    return RA2HTCrypto.crc32(existing) == spec.crc
                }()

                if !currentCRCMatches {
                    let candidateURLs = Self.buildUpdateDownloadURLs(
                        downPath: spec.down,
                        primaryBase: primaryBase,
                        mirrorBases: mirrorBases
                    )
                    var updatedINI2 = false
                    for url in candidateURLs {
                        guard case .success(let (code, body)) = fetchHTTPResourceSync(url: url, timeoutSec: 6),
                              (code == 200 || code == 206),
                              !body.isEmpty,
                              let entries = try? RA2HTSevenZipExtractor.extractEntries(body)
                        else {
                            continue
                        }

                        var stagedFiles: [String: Data] = [:]
                        for (rawEntryName, entryBytes) in entries {
                            let norm = Self.normalizeUpdateRelativePath(rawEntryName)
                            guard !norm.isEmpty, !norm.hasSuffix("/"), !norm.contains("..") else { continue }
                            let lower = norm.lowercased()
                            let fileName: String
                            if lower.hasPrefix("ra2/ini2/") {
                                fileName = String(norm.dropFirst("ra2/ini2/".count))
                            } else if lower.hasPrefix("ini2/") {
                                fileName = String(norm.dropFirst("ini2/".count))
                            } else if !norm.contains("/") && lower.hasSuffix(".ini") {
                                fileName = norm
                            } else {
                                continue
                            }
                            guard !fileName.isEmpty, !fileName.contains("/") else { continue }
                            stagedFiles[fileName] = entryBytes
                        }

                        guard let newPickBox = stagedFiles.first(where: {
                            $0.key.caseInsensitiveCompare("PickBox.ini") == .orderedSame
                        })?.value,
                              RA2HTCrypto.crc32(newPickBox) == spec.crc
                        else {
                            continue
                        }

                        do {
                            try fm.createDirectory(at: ini2Dir, withIntermediateDirectories: true)
                            for (fileName, fileBytes) in stagedFiles {
                                try fileBytes.write(
                                    to: ini2Dir.appendingPathComponent(fileName),
                                    options: .atomic
                                )
                            }
                            updatedINI2 = true
                            didMutate = true
                            break
                        } catch {
                            continue
                        }
                    }

                    if !updatedINI2 {
                        return .failure(.assetsUnavailable(
                            "Failed to download or verify HTPlatform dynamic rule pack (\(spec.down))."
                        ))
                    }
                }
            }
        }

        // 2. Synchronize `\RA2\Res\InstallN.dat` -> `InstallN<ver>.7z` -> `spawner.xdp` into
        //    `Application Support/RA2/HTUpdate/RA2/Res/` when server CRC advances beyond baseline
        //    `InstallN89.7z` (`0xb3ede000` = `3018711040`) or when local MIX synthesis is unavailable.
        if let spec = installNSpec, !spec.down.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let resDir = userDir.appendingPathComponent("HTUpdate/RA2/Res", isDirectory: true)
            let syncedSpawnerURL = resDir.appendingPathComponent("spawner.xdp")
            let crcStampURL = resDir.appendingPathComponent("InstallN.crc32")
            let stampMatches: Bool = {
                guard fm.fileExists(atPath: syncedSpawnerURL.path),
                      let stampText = try? String(contentsOf: crcStampURL, encoding: .utf8)
                else {
                    return false
                }
                return stampText.trimmingCharacters(in: .whitespacesAndNewlines) == String(spec.crc)
            }()

            if !stampMatches {
                let hasBaselineLocalSpawner = Self.hasAuthoritativeBaselineSpawnerXDP(
                    userDir: userDir,
                    assetDirs: assetDirs
                )
                let shouldFetchInstallN: Bool
                if spec.ifExistThenUpdate && !fm.fileExists(atPath: crcStampURL.path) && !fm.fileExists(atPath: syncedSpawnerURL.path) {
                    shouldFetchInstallN = false
                } else if spec.crc == Self.baselineInstallNDatCRC32 && (hasBaselineLocalSpawner || allowSyntheticSpawner) {
                    shouldFetchInstallN = false
                } else if spec.crc != Self.baselineInstallNDatCRC32 {
                    shouldFetchInstallN = true
                } else {
                    shouldFetchInstallN = !hasBaselineLocalSpawner && !allowSyntheticSpawner
                }

                if shouldFetchInstallN {
                    let candidateURLs = Self.buildUpdateDownloadURLs(
                        downPath: spec.down,
                        primaryBase: primaryBase,
                        mirrorBases: mirrorBases
                    )
                    var updatedSpawner = false
                    for url in candidateURLs {
                        guard case .success(let (code, body)) = fetchHTTPResourceSync(url: url, timeoutSec: 12),
                              (code == 200 || code == 206),
                              !body.isEmpty,
                              let outerEntries = try? RA2HTSevenZipExtractor.extractEntries(body)
                        else {
                            continue
                        }

                        guard let installNDat = outerEntries.first(where: { entry in
                            let low = Self.normalizeUpdateRelativePath(entry.key).lowercased()
                            return low == "ra2/res/installn.dat" || low.hasSuffix("/installn.dat") || low == "installn.dat"
                        })?.value,
                              RA2HTCrypto.crc32(installNDat) == spec.crc,
                              let innerEntries = try? RA2HTSevenZipExtractor.extractEntries(installNDat)
                        else {
                            continue
                        }

                        guard let spawnerBytes = innerEntries.first(where: { entry in
                            Self.normalizeUpdateRelativePath(entry.key).lowercased() == "spawner.xdp"
                        })?.value,
                              !spawnerBytes.isEmpty
                        else {
                            continue
                        }

                        do {
                            try fm.createDirectory(at: resDir, withIntermediateDirectories: true)
                            try spawnerBytes.write(to: syncedSpawnerURL, options: .atomic)
                            if let spawner2Bytes = innerEntries.first(where: { entry in
                                Self.normalizeUpdateRelativePath(entry.key).lowercased() == "spawner2.xdp"
                            })?.value, !spawner2Bytes.isEmpty {
                                try spawner2Bytes.write(
                                    to: resDir.appendingPathComponent("spawner2.xdp"),
                                    options: .atomic
                                )
                            }
                            try Data(String(spec.crc).utf8).write(to: crcStampURL, options: .atomic)
                            updatedSpawner = true
                            didMutate = true
                            break
                        } catch {
                            continue
                        }
                    }

                    if !updatedSpawner && !hasBaselineLocalSpawner && !allowSyntheticSpawner {
                        return .failure(.assetsUnavailable(
                            "Failed to download or verify HTPlatform spawner rules pack (\(spec.down))."
                        ))
                    }
                }
            }
        }

        return .success(didMutate)
    }

    private static func hasAuthoritativeBaselineSpawnerXDP(userDir: URL, assetDirs: [URL]) -> Bool {
        let searchDirs = RA2HTMakeMapSynthesizer.prioritizedAssetDirectories(assetDirs, userDirectory: userDir)
        for dir in searchDirs {
            for rel in ["HTUpdate/RA2/Res/spawner.xdp", "Res/spawner.xdp", "spawner.xdp"] {
                let url = dir.appendingPathComponent(rel)
                if let raw = try? Data(contentsOf: url),
                   raw.count == authoritativeSpawnerXDPSize,
                   RA2HTCrypto.crc32(raw) == authoritativeSpawnerXDPCRC32
                {
                    return true
                }
            }
        }
        if let assembled = RA2MixCatalog.shared.assembledSpawnerXDP(in: searchDirs),
           assembled.count == authoritativeSpawnerXDPSize,
           RA2HTCrypto.crc32(assembled) == authoritativeSpawnerXDPCRC32
        {
            return true
        }
        return false
    }

    private static func findUserOfficialMapFile(
        key: String,
        userDirectory: URL? = nil,
        in assetDirectories: [URL]
    ) -> Data? {
        let fm = FileManager.default
        // User-imported game directory (`Documents/RA2`) first, followed by sandbox userDirectory.
        var searchDirs = RA2HTMakeMapSynthesizer.prioritizedAssetDirectories(assetDirectories)
        if let userDir = userDirectory {
            let p = userDir.standardizedFileURL.path
            if !searchDirs.contains(where: { $0.standardizedFileURL.path == p }) {
                searchDirs.append(userDir)
            }
        }
        for dir in searchDirs {
            for rel in ["Map/Official/\(key)", "RA2/Map/Official/\(key)"] {
                let fileURL = dir.appendingPathComponent(rel)
                guard fm.fileExists(atPath: fileURL.path),
                      let raw = try? Data(contentsOf: fileURL),
                      !raw.isEmpty
                else {
                    continue
                }
                let norm = RA2HTMapValidator.normalizeMapData(raw)
                if RA2HTMapValidator.isValidRA2MapINI(norm) {
                    return norm
                }
            }
        }
        return nil
    }

    private func ensureLocalMapsIndexedOnQueue() {
        guard !localMapsIndexed else { return }
        localMapsIndexed = true

        let fm = FileManager.default
        let userDir = config.userDirectoryProvider()
        let assetDirs = config.assetDirectoriesProvider()
        let cacheDir = config.mapCacheDirectoryProvider()
        let orderedDirs = RA2HTMakeMapSynthesizer.prioritizedAssetDirectories(assetDirs, userDirectory: userDir)
        var items: [RA2LobbyMapItem] = []
        var shaIndex: [String: Data] = [:]
        var seenIds = Set<String>()

        // 1. Pre-index any local extensionless official maps (`Map/Official/<40-char>` or `RA2/Map/Official/<40-char>`
        //    under user Application Support / Documents directories) by their 40-char filename key,
        //    purging any stale/poisoned disk cache entry for those keys immediately.
        var bundledOfficialByKey: [String: Data] = [:]
        for dir in orderedDirs {
            for relDir in ["Map/Official", "RA2/Map/Official"] {
                let officialDir = dir.appendingPathComponent(relDir, isDirectory: true)
                guard let entries = try? fm.contentsOfDirectory(atPath: officialDir.path) else { continue }
                for entry in entries.sorted() {
                    let low = entry.lowercased()
                    if low.hasPrefix("thumb_") || low.hasSuffix(".jpg") || low.hasSuffix(".jpeg") || low.hasSuffix(".png") {
                        continue
                    }
                    guard RA2HTCrypto.is40CharHexSHA1(low), bundledOfficialByKey[low] == nil else { continue }
                    let fURL = officialDir.appendingPathComponent(entry)
                    guard let raw = try? Data(contentsOf: fURL), !raw.isEmpty else { continue }
                    let norm = RA2HTMapValidator.normalizeMapData(raw)
                    if RA2HTMapValidator.isValidRA2MapINI(norm) {
                        bundledOfficialByKey[low] = norm
                        shaIndex[low] = norm
                        let staleCacheURL = cacheDir.appendingPathComponent("\(low).map")
                        if fm.fileExists(atPath: staleCacheURL.path),
                           (try? Data(contentsOf: staleCacheURL)) != norm
                        {
                            try? fm.removeItem(at: staleCacheURL)
                        }
                    }
                }
            }
        }

        // 2. Authoritative HTPlatform official map catalog (`Application Support/RA2/INI2/nmap.ini` dynamically
        //    hot-updated via `mtype=306` `PickBox<ver>.7z`), ensuring `c2g_CreateRoom.map` and the room map
        //    selector use genuine 40-char HTPlatform map IDs without bundling any assets into the IPA.
        if let ini2Dir = RA2HTMakeMapSynthesizer.resolveINI2Directory(userDirectory: userDir, in: assetDirs) {
            let nmapURL = ini2Dir.appendingPathComponent("nmap.ini")
            if let nmapBytes = try? Data(contentsOf: nmapURL), !nmapBytes.isEmpty {
                let parsed = RA2HTIniFile().parseBytes(nmapBytes, defaultEncoding: .cp936)
                for sec in parsed.sections where RA2HTCrypto.is40CharHexSHA1(sec.name) {
                    let mapId = sec.name.lowercased()
                    guard !seenIds.contains(mapId) else { continue }
                    var maxP = 4
                    var desc = ""
                    var modes = "Standard"
                    for (k, v) in sec.keys {
                        if k.caseInsensitiveCompare("MaxPlayers") == .orderedSame, let n = Int(v) {
                            maxP = min(max(n, 2), 8)
                        } else if k.caseInsensitiveCompare("Description") == .orderedSame {
                            desc = v
                        } else if k.caseInsensitiveCompare("GameModes") == .orderedSame && !v.isEmpty {
                            modes = v
                        }
                    }
                    seenIds.insert(mapId)
                    items.append(RA2LobbyMapItem(
                        id: mapId,
                        label: desc.isEmpty ? mapId : desc,
                        minPlayers: 2,
                        maxPlayers: maxP,
                        gameMode: modes,
                        isClassicRA2: Self.isDefaultClassicRA2OfficialMapKey(mapId)
                    ))
                }
            }
        }

        for (bundledKey, _) in bundledOfficialByKey.sorted(by: { $0.key < $1.key }) where !seenIds.contains(bundledKey) {
            seenIds.insert(bundledKey)
            items.append(RA2LobbyMapItem(
                id: bundledKey,
                label: bundledKey,
                minPlayers: 2,
                maxPlayers: Self.isDefaultClassicRA2OfficialMapKey(bundledKey) ? 8 : 4,
                gameMode: "Standard",
                isClassicRA2: Self.isDefaultClassicRA2OfficialMapKey(bundledKey)
            ))
        }

        // 3. Record vanilla `multimd.mix` / `multi.mix` map SHA-1 digests ONLY as a poison-eviction set
        //    so vanilla Westwood MIX maps can NEVER masquerade as HTPlatform 40-char official maps or linger in HTMaps cache.
        var vanillaSHA1Set = Set<String>()
        let mixMaps = RA2MixCatalog.shared.officialMaps(in: assetDirs)
        for item in mixMaps {
            if let raw = RA2MixCatalog.shared.extractMapData(named: item.id, in: assetDirs), !raw.isEmpty {
                vanillaSHA1Set.insert(RA2HTCrypto.sha1Hex(raw))
                let norm = RA2HTMapValidator.normalizeMapData(raw)
                vanillaSHA1Set.insert(RA2HTCrypto.sha1Hex(norm))
            }
        }

        vanillaMixMapSHA1s = vanillaSHA1Set
        localMapSHA1Index = shaIndex
        localMapItemsCache = items
    }

    private func defaultCreateRoomMapItemOnQueue() -> RA2LobbyMapItem? {
        localMapItemsCache.first(where: {
            !$0.isClassicRA2 && $0.maxPlayers == 2 && $0.label.localizedCaseInsensitiveContains("Alamo")
        })
            ?? localMapItemsCache.first(where: { !$0.isClassicRA2 && $0.maxPlayers == 2 })
            ?? localMapItemsCache.first(where: { !$0.isClassicRA2 })
            ?? localMapItemsCache.first
    }

    private func defaultCreateRoomMapKeyOnQueue() -> String {
        if let item = defaultCreateRoomMapItemOnQueue(), !item.id.isEmpty {
            return item.id
        }
        return "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }

    private static func mapOverlayCacheSuffix(for matchParams: [Int32]) -> String {
        let ck1 = (matchParams.count > 18 && ((matchParams[18] % 2) == 1)) ? 1 : 0
        let ck2 = (matchParams.count > 19 && ((matchParams[19] % 2) == 1)) ? 1 : 0
        let modeIdx = (matchParams.count > 29 && matchParams[29] > 0) ? Int(matchParams[29]) : 0
        if ck1 == 0 && ck2 == 0 && modeIdx == 0 {
            return ""
        }
        return "_ov\(ck1)_\(ck2)_\(modeIdx)"
    }

    private func resolveMapDataAsync(
        mapKey: String,
        matchParams: [Int32] = [],
        allowRemoteDownload: Bool,
        mergePackageRuleFragments: Bool = false,
        completion: @escaping (Result<Data, RA2LobbyError>) -> Void
    ) {
        let trimmedKey = mapKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            completion(.failure(.assetsUnavailable("Room has no map key assigned.")))
            return
        }

        let isSHA1Key = RA2HTCrypto.is40CharHexSHA1(trimmedKey)
        let overlaySuffix = (!mergePackageRuleFragments || isSHA1Key) ? "" : Self.mapOverlayCacheSuffix(for: matchParams)

        stateQueue.async { [weak self] in
            guard let self = self else { return }
            self.ensureLocalMapsIndexedOnQueue()
            let lowerBaseKey = trimmedKey.lowercased()
            let lowerKey = lowerBaseKey + overlaySuffix
            let remoteInflightKey = isSHA1Key
                ? "\(lowerBaseKey)|dl=1"
                : "\(lowerKey)|dl=1|mrg=\(mergePackageRuleFragments ? 1 : 0)"
            let inflightKey = allowRemoteDownload
                ? remoteInflightKey
                : (isSHA1Key
                    ? "\(lowerBaseKey)|dl=0"
                    : "\(lowerKey)|dl=0|mrg=\(mergePackageRuleFragments ? 1 : 0)")
            let userDir = self.config.userDirectoryProvider()
            let assetDirs = self.config.assetDirectoriesProvider()
            let cacheDir = self.config.mapCacheDirectoryProvider()
            let dynBase = self.dynamicMapBaseURL
            let mirrors = self.config.mapMirrorBaseURLs
            let vanillaSHA1s = self.vanillaMixMapSHA1s

            if let memHit = self.localMapSHA1Index[lowerKey],
               RA2HTMapValidator.isValidRA2MapINI(memHit)
            {
                completion(.success(memHit))
                return
            }

            // Coalesce concurrent requests on `stateQueue`: if a remote download (`dl=1`) is already
            // in flight (e.g. `_302` room-entry warm-up), attach `_305GameStart`, `setReady(true)`,
            // and `loadMapPreview` directly to that active resolution so zero duplicate HTTP/Range
            // downloads or disk cache write races can occur.
            if allowRemoteDownload, self.inFlightMapResolutions[remoteInflightKey] != nil {
                self.inFlightMapResolutions[remoteInflightKey]?.append(completion)
                return
            }
            if self.inFlightMapResolutions[inflightKey] != nil {
                self.inFlightMapResolutions[inflightKey]?.append(completion)
                return
            }
            self.inFlightMapResolutions[inflightKey] = [completion]

            let finishResolution: (Result<Data, RA2LobbyError>) -> Void = { [weak self] result in
                guard let self = self else {
                    completion(result)
                    return
                }
                self.stateQueue.async {
                    if case .success(let resolvedBytes) = result,
                       RA2HTMapValidator.isValidRA2MapINI(resolvedBytes)
                    {
                        self.localMapSHA1Index[lowerKey] = resolvedBytes
                    }
                    let waiters = self.inFlightMapResolutions.removeValue(forKey: inflightKey) ?? [completion]
                    for cb in waiters {
                        cb(result)
                    }
                }
            }

            self.ioQueue.async { [weak self] in
                guard let self = self else {
                    finishResolution(.failure(.networkError("HTPlatform adapter deallocated during map resolution.")))
                    return
                }
                let fm = FileManager.default
                let safeStem = Self.sanitizeCacheFileStem(trimmedKey)
                let baseCachedMapURL = cacheDir.appendingPathComponent("\(safeStem).map")
                let targetCachedMapURL = overlaySuffix.isEmpty
                    ? baseCachedMapURL
                    : cacheDir.appendingPathComponent("\(safeStem)\(overlaySuffix).map")

                // 1. Priority 1: Direct lookup in `<gameDir>/Map/Official/<key>` / `<gameDir>/RA2/Map/Official/<key>`
                //    under user-imported Documents/RA2 directory (zero bundled IPA assets), healing any stale disk cache entry.
                if isSHA1Key,
                   let officialBytes = Self.findUserOfficialMapFile(
                       key: lowerBaseKey,
                       userDirectory: userDir,
                       in: assetDirs
                   )
                {
                    if fm.fileExists(atPath: baseCachedMapURL.path),
                       (try? Data(contentsOf: baseCachedMapURL)) != officialBytes
                    {
                        try? fm.removeItem(at: baseCachedMapURL)
                    }
                    self.cacheResolvedMapInMemory(key: lowerKey, data: officialBytes, indexBySHA1: false)
                    finishResolution(.success(officialBytes))
                    return
                }

                let orderedDirs = RA2HTMakeMapSynthesizer.prioritizedAssetDirectories(
                    assetDirs,
                    userDirectory: userDir
                )
                for dir in orderedDirs {
                    let candidates: [String] = isSHA1Key
                        ? ["Map/Official/\(trimmedKey)", "RA2/Map/Official/\(trimmedKey)", trimmedKey, "\(trimmedKey).map"]
                        : [trimmedKey, "\(trimmedKey).map", "\(trimmedKey).yrm", "Map/Official/\(trimmedKey)", "RA2/Map/Official/\(trimmedKey)"]
                    for candidate in candidates {
                        let fileURL = dir.appendingPathComponent(candidate)
                        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { continue }
                        let resolved: Data
                        if RA2HTRA2MPArchiveCodec.isArchivePayload(data) || candidate.lowercased().hasSuffix(".ra2mp") {
                            do {
                                resolved = try RA2HTRA2MPArchiveCodec.unpackMapData(
                                    mapId: trimmedKey,
                                    archiveData: data,
                                    matchParams: matchParams,
                                    mergePackageRuleFragments: mergePackageRuleFragments
                                )
                            } catch let lobbyErr as RA2LobbyError {
                                if case .invalidConfiguration = lobbyErr {
                                    finishResolution(.failure(lobbyErr))
                                    return
                                }
                                continue
                            } catch {
                                continue
                            }
                        } else {
                            resolved = RA2HTMapValidator.normalizeMapData(data)
                        }
                        if RA2HTMapValidator.isValidRA2MapINI(resolved) {
                            self.cacheResolvedMapInMemory(key: lowerKey, data: resolved, indexBySHA1: false)
                            finishResolution(.success(resolved))
                            return
                        }
                    }
                }

                // 2. Priority 2: Disk cache (`Library/Caches/RA2/HTMaps/<key>.map`).
                //    Automatically evicts non-INI files (e.g. historical 3,647 B Map.aspx HTML) AND
                //    any vanilla `multimd.mix` / `multi.mix` map bytes cached by older builds.
                //    Does NOT require `SHA1(raw) == 40-char key` for non-MIX maps because CDN `.7z`
                //    official maps use historical CnCNet catalog IDs whose modified bytes differ from the key.
                func isVanillaMixPoisonedCache(raw: Data, normalized: Data) -> Bool {
                    guard isSHA1Key, !vanillaSHA1s.isEmpty else { return false }
                    let rawSHA = RA2HTCrypto.sha1Hex(raw)
                    let normSHA = RA2HTCrypto.sha1Hex(normalized)
                    guard rawSHA != lowerBaseKey && normSHA != lowerBaseKey else { return false }
                    return vanillaSHA1s.contains(rawSHA) || vanillaSHA1s.contains(normSHA)
                }

                if !overlaySuffix.isEmpty && fm.fileExists(atPath: baseCachedMapURL.path) {
                    if let rawBase = try? Data(contentsOf: baseCachedMapURL) {
                        let normBase = RA2HTMapValidator.normalizeMapData(rawBase)
                        if !RA2HTMapValidator.isValidRA2MapINI(normBase)
                            || isVanillaMixPoisonedCache(raw: rawBase, normalized: normBase)
                        {
                            try? fm.removeItem(at: baseCachedMapURL)
                        }
                    } else {
                        try? fm.removeItem(at: baseCachedMapURL)
                    }
                }

                if fm.fileExists(atPath: targetCachedMapURL.path) {
                    if let diskData = try? Data(contentsOf: targetCachedMapURL), !diskData.isEmpty {
                        let normalizedDisk = RA2HTMapValidator.normalizeMapData(diskData)
                        if RA2HTMapValidator.isValidRA2MapINI(normalizedDisk)
                            && !isVanillaMixPoisonedCache(raw: diskData, normalized: normalizedDisk)
                        {
                            self.cacheResolvedMapInMemory(key: lowerKey, data: normalizedDisk, indexBySHA1: false)
                            finishResolution(.success(normalizedDisk))
                            return
                        }
                    }
                    // Self-heal dirty or vanilla-MIX-polluted disk cache before falling through to CDN download.
                    try? fm.removeItem(at: targetCachedMapURL)
                }

                guard allowRemoteDownload else {
                    finishResolution(.failure(.assetsUnavailable("Map \(trimmedKey) is not cached locally.")))
                    return
                }

                // 3. Priority 3: For the 2 whitelisted CDN-404 installer-bundled official maps (`aaaa...` & `e9536a6e...`),
                //    go directly to on-demand HTTP 206 Range + 8 MiB ring-buffer LZMA1 extraction (avoiding wasted 404 TLS timeouts on mapdown.htplat.com).
                var attemptedInstallerRange = false
                if isSHA1Key,
                   self.config.httpFetcher == nil,
                   let rangeSpec = self.config.installerSliceSpecs[lowerBaseKey]
                {
                    attemptedInstallerRange = true
                    if case .success(let extractedBytes) = self.extractOfficialMapViaInstallerRangeSync(
                        requestedSpec: rangeSpec,
                        cacheDirectory: cacheDir
                    ) {
                        finishResolution(.success(extractedBytes))
                        return
                    }
                }

                // 4. Priority 4: Download from dynamic MapURL / official HTPlatform CDN mirrors (.7z, .ra2mp, .yrm, or .map)
                var baseList: [String] = []
                if let dyn = dynBase, !dyn.isEmpty {
                    baseList.append(dyn)
                }
                baseList.append(contentsOf: mirrors)

                let candidateURLs = Self.buildMapDownloadURLs(mapKey: trimmedKey, bases: baseList)
                for url in candidateURLs {
                    guard case .success(let (code, body)) = self.fetchHTTPResourceSync(url: url),
                          (code == 200 || code == 206),
                          !body.isEmpty
                    else {
                        continue
                    }

                    let lowerPath = url.path.lowercased()
                    let shouldUnpackArchive = RA2HTRA2MPArchiveCodec.isArchivePayload(body)
                        || lowerPath.hasSuffix(".ra2mp")
                        || lowerPath.hasSuffix(".7z")
                        || lowerPath.hasSuffix(".zip")

                    let resolvedMapBytes: Data
                    if shouldUnpackArchive {
                        do {
                            resolvedMapBytes = try RA2HTRA2MPArchiveCodec.unpackMapData(
                                mapId: trimmedKey,
                                archiveData: body,
                                matchParams: matchParams,
                                mergePackageRuleFragments: mergePackageRuleFragments
                            )
                        } catch let lobbyErr as RA2LobbyError {
                            if case .invalidConfiguration = lobbyErr {
                                finishResolution(.failure(lobbyErr))
                                return
                            }
                            continue
                        } catch {
                            continue
                        }
                    } else {
                        resolvedMapBytes = RA2HTMapValidator.normalizeMapData(body)
                    }

                    guard RA2HTMapValidator.isValidRA2MapINI(resolvedMapBytes)
                        && !isVanillaMixPoisonedCache(raw: resolvedMapBytes, normalized: resolvedMapBytes)
                    else {
                        continue
                    }

                    try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                    if shouldUnpackArchive && lowerBaseKey.hasSuffix(".ra2mp") {
                        let pkgCacheURL = cacheDir.appendingPathComponent("\(safeStem).ra2mp.pkg")
                        try? body.write(to: pkgCacheURL, options: .atomic)
                    }
                    try? resolvedMapBytes.write(to: targetCachedMapURL, options: .atomic)
                    self.cacheResolvedMapInMemory(
                        key: lowerKey,
                        data: resolvedMapBytes,
                        indexBySHA1: false
                    )
                    finishResolution(.success(resolvedMapBytes))
                    return
                }

                // 5. Fallback for custom-fetcher tests (`httpFetcher != nil`) where `.7z` mirrors were checked first.
                if isSHA1Key,
                   !attemptedInstallerRange,
                   let rangeSpec = self.config.installerSliceSpecs[lowerBaseKey],
                   case .success(let extractedBytes) = self.extractOfficialMapViaInstallerRangeSync(
                       requestedSpec: rangeSpec,
                       cacheDirectory: cacheDir
                   )
                {
                    finishResolution(.success(extractedBytes))
                    return
                }

                if isSHA1Key {
                    finishResolution(.failure(.assetsUnavailable(
                        "Official map \(lowerBaseKey) is unavailable on HTPlatform CDN mirrors and was not found locally. Copy RA2/Map/Official/\(lowerBaseKey) from a PC HTEsport client into Documents/RA2/Map/Official/ and try again."
                    )))
                } else {
                    finishResolution(.failure(.assetsUnavailable(
                        "Could not download a valid Red Alert 2 map (\(trimmedKey)) from HTPlatform map servers."
                    )))
                }
            }
        }
    }

    private func findRawMapArchiveIfPresent(mapKey: String) -> Data? {
        let trimmed = mapKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasSuffix(".ra2mp") else { return nil }
        let orderedDirs = RA2HTMakeMapSynthesizer.prioritizedAssetDirectories(
            config.assetDirectoriesProvider(),
            userDirectory: config.userDirectoryProvider()
        )
        for dir in orderedDirs {
            let fURL = dir.appendingPathComponent(trimmed)
            if let data = try? Data(contentsOf: fURL), RA2HTRA2MPArchiveCodec.isArchivePayload(data) {
                return data
            }
        }
        let safeStem = Self.sanitizeCacheFileStem(trimmed)
        let pkgURL = config.mapCacheDirectoryProvider().appendingPathComponent("\(safeStem).ra2mp.pkg")
        if let data = try? Data(contentsOf: pkgURL), RA2HTRA2MPArchiveCodec.isArchivePayload(data) {
            return data
        }
        return nil
    }

    private func cacheResolvedMapInMemory(key: String, data: Data, indexBySHA1: Bool = false) {
        guard RA2HTMapValidator.isValidRA2MapINI(data) else { return }
        let sha = RA2HTCrypto.sha1Hex(data)
        stateQueue.async { [weak self] in
            self?.localMapSHA1Index[key] = data
            if indexBySHA1 {
                self?.localMapSHA1Index[sha] = data
            }
        }
    }

    private func extractOfficialMapViaInstallerRangeSync(
        requestedSpec: RA2HTSevenZipExtractor.InnoRangeSliceSpec,
        cacheDirectory: URL
    ) -> Result<Data, RA2LobbyError> {
        installerRangeExtractLock.lock()
        defer { installerRangeExtractLock.unlock() }

        let fm = FileManager.default
        let targetURL = cacheDirectory.appendingPathComponent("\(requestedSpec.key).map")
        if let existing = try? Data(contentsOf: targetURL),
           existing.count == requestedSpec.length,
           RA2HTCrypto.crc32(existing) == requestedSpec.expectedCRC32,
           RA2HTMapValidator.isValidRA2MapINI(existing)
        {
            cacheResolvedMapInMemory(key: requestedSpec.key, data: existing, indexBySHA1: false)
            return .success(existing)
        }

        let rangeHdr = config.installerRangeHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rangeHdr.isEmpty else {
            return .failure(.assetsUnavailable("Installer HTTP Range specification is empty."))
        }
        let allSpecs = Array(config.installerSliceSpecs.values).sorted { $0.offset < $1.offset }
        guard !allSpecs.isEmpty else {
            return .failure(.assetsUnavailable("No installer slice specifications configured."))
        }

        for rawURL in config.installerArchiveURLs {
            let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let url = URL(string: trimmed) else { continue }
            let totalStartNs = DispatchTime.now().uptimeNanoseconds
            let dlStartNs = totalStartNs
            guard case .success(let dlOutcome) = fetchInstallerRangePayloadSync(
                url: url,
                rangeHeader: rangeHdr
            ),
                  dlOutcome.statusCode == 206,
                  !dlOutcome.data.isEmpty
            else {
                continue
            }
            let dlDoneNs = DispatchTime.now().uptimeNanoseconds
            let downloadMs = Int((dlDoneNs - dlStartNs) / 1_000_000)

            let lzmaStartNs = dlDoneNs
            guard let extractedAll = try? RA2HTSevenZipExtractor.extractInnoLZMA1RangeSlices(
                payload: dlOutcome.data,
                slices: allSpecs
            ),
                  let requestedRaw = extractedAll[requestedSpec.key],
                  RA2HTMapValidator.isValidRA2MapINI(requestedRaw)
            else {
                continue
            }
            let lzmaDoneNs = DispatchTime.now().uptimeNanoseconds
            let lzmaMs = Int((lzmaDoneNs - lzmaStartNs) / 1_000_000)

            try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            for (k, mapBytes) in extractedAll where RA2HTMapValidator.isValidRA2MapINI(mapBytes) {
                let dstURL = cacheDirectory.appendingPathComponent("\(k).map")
                try? mapBytes.write(to: dstURL, options: .atomic)
                cacheResolvedMapInMemory(key: k, data: mapBytes, indexBySHA1: false)
            }
            let totalMs = Int((DispatchTime.now().uptimeNanoseconds - totalStartNs) / 1_000_000)
            let metrics = InstallerRangeExtractionMetrics(
                sourceURL: trimmed,
                payloadBytes: dlOutcome.data.count,
                chunkCount: dlOutcome.chunkCount,
                workerCount: dlOutcome.workerCount,
                retriedChunks: dlOutcome.retriedChunks,
                downloadElapsedMs: downloadMs,
                lzmaDecodeElapsedMs: lzmaMs,
                totalElapsedMs: totalMs
            )
            snapshotLock.lock()
            _lastInstallerRangeMetrics = metrics
            snapshotLock.unlock()
            return .success(requestedRaw)
        }

        return .failure(.assetsUnavailable("Failed to extract official map \(requestedSpec.key) via installer HTTP 206 Range."))
    }

    private struct InstallerRangeDownloadOutcome {
        let statusCode: Int
        let data: Data
        let chunkCount: Int
        let workerCount: Int
        let retriedChunks: Int
    }

    private final class URLSessionRangeWorkStealer {
        private let session: URLSession
        private let url: URL
        private let subRanges: [(idx: Int, lo: Int, hi: Int)]
        private let totalBytes: Int
        private let actualWorkers: Int
        private let staggerSec: TimeInterval

        private let lock = NSLock()
        private let doneSem = DispatchSemaphore(value: 0)
        private var nextCursor = 0
        private var completedCount = 0
        private var retriedChunks = 0
        private var aborted = false
        private var doneSignaled = false
        private var chunks: [Data?]
        private var activeTasks: [UUID: URLSessionDataTask] = [:]

        init(
            session: URLSession,
            url: URL,
            subRanges: [(idx: Int, lo: Int, hi: Int)],
            totalBytes: Int,
            actualWorkers: Int,
            staggerSec: TimeInterval
        ) {
            self.session = session
            self.url = url
            self.subRanges = subRanges
            self.totalBytes = totalBytes
            self.actualWorkers = actualWorkers
            self.staggerSec = staggerSec
            self.chunks = [Data?](repeating: nil, count: subRanges.count)
        }

        func run() -> Result<InstallerRangeDownloadOutcome, RA2LobbyError> {
            lock.lock()
            var initialItems: [(idx: Int, lo: Int, hi: Int)] = []
            while nextCursor < subRanges.count && initialItems.count < actualWorkers {
                initialItems.append(subRanges[nextCursor])
                nextCursor += 1
            }
            lock.unlock()

            for (wIdx, item) in initialItems.enumerated() {
                if staggerSec > 0 && wIdx > 0 {
                    let delay = staggerSec * Double(wIdx)
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.launchChunk(item: item, attempt: 0)
                    }
                } else {
                    launchChunk(item: item, attempt: 0)
                }
            }

            if doneSem.wait(timeout: .now() + 240.0) == .timedOut {
                abortAllAndFinish()
            }

            lock.lock()
            let wasAborted = aborted
            let doneAll = (completedCount == subRanges.count)
            let finalRetries = retriedChunks
            let snapshotChunks = chunks
            lock.unlock()

            if !wasAborted && doneAll {
                var assembled = Data(capacity: totalBytes)
                for ch in snapshotChunks {
                    if let ch = ch { assembled.append(ch) }
                }
                if assembled.count == totalBytes {
                    return .success(InstallerRangeDownloadOutcome(
                        statusCode: 206,
                        data: assembled,
                        chunkCount: subRanges.count,
                        workerCount: actualWorkers,
                        retriedChunks: finalRetries
                    ))
                }
            }
            return .failure(.networkError("Chunked HTTP 206 Range transfer incomplete from \(url.host ?? "installer CDN")."))
        }

        private func launchChunk(item: (idx: Int, lo: Int, hi: Int), attempt: Int) {
            lock.lock()
            if aborted || doneSignaled {
                lock.unlock()
                return
            }
            lock.unlock()

            let wallTimeoutSec = (attempt == 0) ? 45 : 60
            let idleTimeoutSec = min(wallTimeoutSec, 20)
            var req = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: TimeInterval(idleTimeoutSec)
            )
            req.httpMethod = "GET"
            req.setValue("bytes=\(item.lo)-\(item.hi)", forHTTPHeaderField: "Range")

            let taskId = UUID()
            let expectedLen = item.hi - item.lo + 1
            let task = session.dataTask(with: req) { [weak self] data, resp, err in
                self?.handleChunkCompletion(
                    taskId: taskId,
                    item: item,
                    attempt: attempt,
                    expectedLen: expectedLen,
                    data: data,
                    resp: resp,
                    err: err
                )
            }

            lock.lock()
            if aborted || doneSignaled {
                lock.unlock()
                task.cancel()
                return
            }
            activeTasks[taskId] = task
            lock.unlock()

            task.resume()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + TimeInterval(wallTimeoutSec)) { [weak self] in
                self?.cancelTaskIfStillActive(taskId: taskId)
            }
        }

        private func cancelTaskIfStillActive(taskId: UUID) {
            lock.lock()
            let active = activeTasks[taskId]
            lock.unlock()
            active?.cancel()
        }

        private func handleChunkCompletion(
            taskId: UUID,
            item: (idx: Int, lo: Int, hi: Int),
            attempt: Int,
            expectedLen: Int,
            data: Data?,
            resp: URLResponse?,
            err: Error?
        ) {
            lock.lock()
            guard activeTasks.removeValue(forKey: taskId) != nil else {
                lock.unlock()
                return
            }
            if aborted || doneSignaled {
                lock.unlock()
                return
            }

            if err == nil,
               let http = resp as? HTTPURLResponse,
               http.statusCode == 206,
               let body = data,
               body.count == expectedLen
            {
                chunks[item.idx] = body
                completedCount += 1
                if completedCount == subRanges.count {
                    doneSignaled = true
                    lock.unlock()
                    doneSem.signal()
                    return
                }
                if nextCursor < subRanges.count {
                    let nextItem = subRanges[nextCursor]
                    nextCursor += 1
                    lock.unlock()
                    launchChunk(item: nextItem, attempt: 0)
                    return
                }
                lock.unlock()
                return
            }

            if attempt + 1 < 3 {
                retriedChunks += 1
                let nextAttempt = attempt + 1
                lock.unlock()
                let backoff = 0.12 * Double(nextAttempt)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + backoff) { [weak self] in
                    self?.launchChunk(item: item, attempt: nextAttempt)
                }
                return
            }

            lock.unlock()
            abortAllAndFinish()
        }

        private func abortAllAndFinish() {
            lock.lock()
            aborted = true
            let tasksToCancel = Array(activeTasks.values)
            activeTasks.removeAll()
            let shouldSignal = !doneSignaled
            doneSignaled = true
            lock.unlock()

            for t in tasksToCancel {
                t.cancel()
            }
            if shouldSignal {
                doneSem.signal()
            }
        }
    }

    /// Fetches `bytes=<start>-<end>` using an 8-worker, 256 KiB/chunk work-stealing `HTTP 206` Range queue
    /// over persistent HTTP/1.1 keep-alive connections with decoupled idle-stall vs transfer deadlines and
    /// immediate cancellation of all in-flight sibling tasks upon terminal chunk failure.
    private func fetchInstallerRangePayloadSync(
        url: URL,
        rangeHeader: String
    ) -> Result<InstallerRangeDownloadOutcome, RA2LobbyError> {
        if config.httpRangeFetcher != nil || config.httpFetcher != nil {
            switch fetchHTTPResourceSync(url: url, rangeHeader: rangeHeader, timeoutSec: 45) {
            case .success(let (code, body)):
                return .success(InstallerRangeDownloadOutcome(
                    statusCode: code,
                    data: body,
                    chunkCount: 1,
                    workerCount: 1,
                    retriedChunks: 0
                ))
            case .failure(let err):
                return .failure(err)
            }
        }
        if let parsed = Self.parseByteRangeBounds(rangeHeader) {
            let totalBytes = parsed.end - parsed.start + 1
            if totalBytes >= 2 * 1024 * 1024 && totalBytes <= 25 * 1024 * 1024 {
                let maxWorkers = 8
                let targetChunkBytes = 262_144 // 256 KiB per chunk (79 chunks for 20.51 MB; stays below 512 KiB CDN burst threshold)
                var subRanges: [(idx: Int, lo: Int, hi: Int)] = []
                var pos = parsed.start
                var idx = 0
                while pos <= parsed.end {
                    let hi = min(parsed.end, pos + targetChunkBytes - 1)
                    subRanges.append((idx, pos, hi))
                    pos = hi + 1
                    idx += 1
                }
                let actualWorkers = min(maxWorkers, subRanges.count)
                let staggerSec = Self.isLoopbackHost(url.host) ? 0.0 : 0.025
                let scheme = (url.scheme ?? "http").lowercased()
                if scheme == "https" || Self.isLoopbackHost(url.host) {
                    let stealer = URLSessionRangeWorkStealer(
                        session: self.urlSession,
                        url: url,
                        subRanges: subRanges,
                        totalBytes: totalBytes,
                        actualWorkers: actualWorkers,
                        staggerSec: staggerSec
                    )
                    return stealer.run()
                }

                let sharedSession = self.urlSession
                let groupController = RangeChunkGroupController()
                let queueLock = NSLock()
                var nextCursor = 0
                var retriedChunks = 0
                var chunks = [Data?](repeating: nil, count: subRanges.count)
                let group = DispatchGroup()

                for workerIdx in 0..<actualWorkers {
                    group.enter()
                    Thread.detachNewThread {
                        defer { group.leave() }
                        if staggerSec > 0 && workerIdx > 0 {
                            let steps = workerIdx
                            for _ in 0..<steps {
                                if groupController.isAborted { return }
                                Thread.sleep(forTimeInterval: staggerSec)
                            }
                        }
                        while true {
                            queueLock.lock()
                            if groupController.isAborted || nextCursor >= subRanges.count {
                                queueLock.unlock()
                                break
                            }
                            let item = subRanges[nextCursor]
                            nextCursor += 1
                            queueLock.unlock()

                            let subHdr = "bytes=\(item.lo)-\(item.hi)"
                            let expectedLen = item.hi - item.lo + 1
                            var fetchedChunk: Data?
                            for attempt in 0..<3 where fetchedChunk == nil {
                                if groupController.isAborted { break }
                                if attempt > 0 {
                                    queueLock.lock()
                                    retriedChunks += 1
                                    queueLock.unlock()
                                    let backoffSlices = attempt * 6
                                    for _ in 0..<backoffSlices {
                                        if groupController.isAborted { break }
                                        Thread.sleep(forTimeInterval: 0.02)
                                    }
                                    if groupController.isAborted { break }
                                }
                                let chunkWallTimeout = (attempt == 0) ? 45 : 60
                                let chunkIdleTimeout = 20
                                let res = Self.fetchHTTPSOrPlainRangeSync(
                                    session: sharedSession,
                                    url: url,
                                    rangeHeader: subHdr,
                                    wallTimeoutSec: chunkWallTimeout,
                                    idleTimeoutSec: chunkIdleTimeout,
                                    groupController: groupController
                                )
                                if case .success(let (code, data)) = res,
                                   code == 206,
                                   data.count == expectedLen
                                {
                                    fetchedChunk = data
                                }
                            }

                            if let data = fetchedChunk {
                                queueLock.lock()
                                chunks[item.idx] = data
                                queueLock.unlock()
                            } else {
                                groupController.abortAll()
                                break
                            }
                        }
                    }
                }
                group.wait()

                if !groupController.isAborted {
                    var assembled = Data(capacity: totalBytes)
                    for ch in chunks {
                        if let ch = ch { assembled.append(ch) }
                    }
                    if assembled.count == totalBytes {
                        queueLock.lock()
                        let finalRetries = retriedChunks
                        queueLock.unlock()
                        return .success(InstallerRangeDownloadOutcome(
                            statusCode: 206,
                            data: assembled,
                            chunkCount: subRanges.count,
                            workerCount: actualWorkers,
                            retriedChunks: finalRetries
                        ))
                    }
                }
                return .failure(.networkError("Chunked HTTP 206 Range transfer incomplete from \(url.host ?? "installer CDN")."))
            }
        }
        switch Self.fetchHTTPSOrPlainRangeSync(
            session: self.urlSession,
            url: url,
            rangeHeader: rangeHeader,
            wallTimeoutSec: 90,
            idleTimeoutSec: 25,
            groupController: nil
        ) {
        case .success(let (code, body)):
            return .success(InstallerRangeDownloadOutcome(
                statusCode: code,
                data: body,
                chunkCount: 1,
                workerCount: 1,
                retriedChunks: 0
            ))
        case .failure(let err):
            return .failure(err)
        }
    }

    private static func parseByteRangeBounds(_ header: String) -> (start: Int, end: Int)? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = trimmed.dropFirst("bytes=".count)
        let parts = spec.split(separator: "-", maxSplits: 1)
        guard parts.count == 2,
              let s = Int(parts[0]),
              let e = Int(parts[1]),
              s >= 0,
              e >= s
        else {
            return nil
        }
        return (s, e)
    }

    private final class LockedHTTPOutcomeBox {
        private let lock = NSLock()
        private var finished = false
        private var value: Result<(Int, Data), RA2LobbyError>

        init(defaultError: String) {
            self.value = .failure(.networkError(defaultError))
        }

        func completeOnce(_ newValue: Result<(Int, Data), RA2LobbyError>) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return false }
            finished = true
            value = newValue
            return true
        }

        func read() -> Result<(Int, Data), RA2LobbyError> {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private static func isLoopbackHost(_ host: String?) -> Bool {
        guard let raw = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else {
            return false
        }
        let clean = (raw.hasPrefix("[") && raw.hasSuffix("]"))
            ? String(raw.dropFirst().dropLast())
            : raw
        return clean == "127.0.0.1" || clean == "localhost" || clean == "::1"
    }

    private static func performHTTPSDataTaskSync(
        session: URLSession,
        request: URLRequest,
        waitTimeoutSec: TimeInterval,
        defaultErrorMessage: String,
        groupController: RangeChunkGroupController? = nil
    ) -> Result<(Int, Data), RA2LobbyError> {
        if groupController?.isAborted == true {
            return .failure(.networkError("Range chunk cancelled after sibling failure."))
        }
        let box = LockedHTTPOutcomeBox(defaultError: defaultErrorMessage)
        let sem = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, resp, err in
            let next: Result<(Int, Data), RA2LobbyError>
            if let err = err {
                next = .failure(.networkError(err.localizedDescription))
            } else if let http = resp as? HTTPURLResponse {
                next = .success((http.statusCode, data ?? Data()))
            } else {
                next = .failure(.networkError(defaultErrorMessage))
            }
            if box.completeOnce(next) {
                sem.signal()
            }
        }
        var registrationId: UUID?
        if let groupController = groupController {
            registrationId = groupController.register {
                if box.completeOnce(.failure(.networkError("Range chunk cancelled after sibling failure."))) {
                    sem.signal()
                }
                task.cancel()
            }
            if registrationId == nil {
                return box.read()
            }
        }
        defer {
            groupController?.unregister(registrationId)
        }
        task.resume()
        if sem.wait(timeout: .now() + waitTimeoutSec) == .timedOut {
            _ = box.completeOnce(.failure(.networkError("\(defaultErrorMessage) (timed out)")))
            task.cancel()
        }
        return box.read()
    }

    private static func fetchHTTPSOrPlainRangeSync(
        session: URLSession,
        url: URL,
        rangeHeader: String,
        wallTimeoutSec: Int,
        idleTimeoutSec: Int,
        groupController: RangeChunkGroupController? = nil
    ) -> Result<(Int, Data), RA2LobbyError> {
        let scheme = (url.scheme ?? "http").lowercased()
        let clampedWall = max(2, wallTimeoutSec)
        let clampedIdle = max(2, min(clampedWall, idleTimeoutSec))
        if scheme == "https" || isLoopbackHost(url.host) {
            var req = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: TimeInterval(clampedIdle)
            )
            req.httpMethod = "GET"
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
            return performHTTPSDataTaskSync(
                session: session,
                request: req,
                waitTimeoutSec: TimeInterval(clampedWall) + 2.0,
                defaultErrorMessage: "URLSession Range request failed.",
                groupController: groupController
            )
        } else {
            guard let host = url.host, !host.isEmpty else {
                return .failure(.invalidEndpoint("Invalid Range URL host."))
            }
            let port = Int32(url.port ?? 80)
            var pathAndQuery = url.path.isEmpty ? "/" : url.path
            if let q = url.query, !q.isEmpty {
                pathAndQuery += "?\(q)"
            }
            return fetchPlainHTTPWithRangeSync(
                host: host,
                port: port,
                pathAndQuery: pathAndQuery,
                rangeHeader: rangeHeader,
                timeoutSec: clampedWall,
                idleTimeoutSec: clampedIdle,
                groupController: groupController
            )
        }
    }

    private func fetchHTTPResourceSync(
        url: URL,
        rangeHeader: String? = nil,
        timeoutSec: Int = 6
    ) -> Result<(Int, Data), RA2LobbyError> {
        if let customRangeFetcher = config.httpRangeFetcher {
            return customRangeFetcher(url, rangeHeader)
        }
        if let customFetcher = config.httpFetcher {
            return customFetcher(url)
        }
        let scheme = (url.scheme ?? "http").lowercased()
        let timeoutInterval = TimeInterval(max(1, timeoutSec))
        if scheme == "https" {
            var req = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: timeoutInterval
            )
            req.httpMethod = "GET"
            if let rangeHeader = rangeHeader, !rangeHeader.isEmpty {
                req.setValue(rangeHeader, forHTTPHeaderField: "Range")
            }
            return Self.performHTTPSDataTaskSync(
                session: urlSession,
                request: req,
                waitTimeoutSec: timeoutInterval + 1.0,
                defaultErrorMessage: "HTTPS request failed."
            )
        } else {
            guard let host = url.host, !host.isEmpty else {
                return .failure(.invalidEndpoint("Invalid map URL host."))
            }
            let port = Int32(url.port ?? 80)
            var pathAndQuery = url.path.isEmpty ? "/" : url.path
            if let q = url.query, !q.isEmpty {
                pathAndQuery += "?\(q)"
            }
            if let rangeHeader = rangeHeader, !rangeHeader.isEmpty {
                return Self.fetchPlainHTTPWithRangeSync(
                    host: host,
                    port: port,
                    pathAndQuery: pathAndQuery,
                    rangeHeader: rangeHeader,
                    timeoutSec: timeoutSec
                )
            }
            switch RA2POSIXHTTPClient.request(
                host: host,
                port: port,
                method: "GET",
                pathAndQuery: pathAndQuery,
                timeoutSec: timeoutSec
            ) {
            case .success(let resp):
                return .success((resp.statusCode, resp.body))
            case .failure(let err):
                return .failure(err)
            }
        }
    }

    /// Plain-HTTP `GET` with `Range:` header over POSIX sockets (preserving zero-ATS-exemption posture on iOS),
    /// using `O_NONBLOCK` + `poll` for bounded TCP connect timeout and `Content-Length` early stream completion.
    static func fetchPlainHTTPWithRangeSync(
        host: String,
        port: Int32,
        pathAndQuery: String,
        rangeHeader: String,
        timeoutSec: Int,
        idleTimeoutSec: Int? = nil,
        groupController: RangeChunkGroupController? = nil
    ) -> Result<(Int, Data), RA2LobbyError> {
        if groupController?.isAborted == true {
            return .failure(.networkError("Plain HTTP Range cancelled after sibling failure."))
        }
        let cleanHost = (host.hasPrefix("[") && host.hasSuffix("]"))
            ? String(host.dropFirst().dropLast())
            : host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, port >= 1 && port <= 65535 else {
            return .failure(.invalidEndpoint("Invalid plain HTTP Range host or port."))
        }
        guard !rangeHeader.contains("\r") && !rangeHeader.contains("\n") else {
            return .failure(.invalidEndpoint("Invalid Range header value."))
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        hints.ai_protocol = Int32(IPPROTO_TCP)

        var resPtr: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let gaiRC = cleanHost.withCString { hPtr in
            portStr.withCString { pPtr in
                getaddrinfo(hPtr, pPtr, &hints, &resPtr)
            }
        }
        guard gaiRC == 0, let head = resPtr else {
            return .failure(.networkError("Could not resolve HTTP Range host \(cleanHost):\(port)."))
        }
        defer { freeaddrinfo(head) }

        var sockFD: Int32 = -1
        let clampedTimeout = max(1, timeoutSec)
        let connectTimeoutMs = min(max(1_000, clampedTimeout * 1_000), 10_000)
        var cur: UnsafeMutablePointer<addrinfo>? = head
        while let ai = cur {
            let info = ai.pointee
            cur = info.ai_next
            let fd = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            if fd < 0 { continue }
            #if canImport(Darwin)
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            #endif

            let origFlags = fcntl(fd, F_GETFL, 0)
            if origFlags >= 0 {
                _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
            }

            let connectStartNs = DispatchTime.now().uptimeNanoseconds
            let connectDeadlineNs = connectStartNs &+ UInt64(connectTimeoutMs) &* 1_000_000
            #if canImport(Darwin)
            let crc = Darwin.connect(fd, info.ai_addr, info.ai_addrlen)
            #else
            let crc = Glibc.connect(fd, info.ai_addr, info.ai_addrlen)
            #endif

            var connected = false
            if crc == 0 {
                connected = true
            } else if errno == EINPROGRESS {
                while true {
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    if nowNs >= connectDeadlineNs {
                        break
                    }
                    let remMs = Int32(max(1, min(Int64(Int32.max), Int64((connectDeadlineNs - nowNs) / 1_000_000))))
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let prc = poll(&pfd, 1, remMs)
                    if prc < 0 && errno == EINTR {
                        continue
                    }
                    if prc > 0 && (pfd.revents & Int16(POLLOUT | POLLERR | POLLHUP)) != 0 {
                        var soErr: Int32 = 0
                        var soLen = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 && soErr == 0 {
                            connected = true
                        }
                    }
                    break
                }
            }

            if connected {
                if origFlags >= 0 {
                    _ = fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK)
                }
                let socketIdleSec = max(1, min(clampedTimeout, idleTimeoutSec ?? clampedTimeout))
                var tv = timeval(tv_sec: socketIdleSec, tv_usec: 0)
                _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                sockFD = fd
                break
            }

            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #else
            _ = Glibc.close(fd)
            #endif
        }
        guard sockFD >= 0 else {
            return .failure(.networkError("Could not connect to http://\(cleanHost):\(port) within \(connectTimeoutMs) ms."))
        }
        defer {
            #if canImport(Darwin)
            _ = Darwin.close(sockFD)
            #else
            _ = Glibc.close(sockFD)
            #endif
        }

        let activeFD = sockFD
        var registrationId: UUID?
        if let groupController = groupController {
            registrationId = groupController.register {
                #if canImport(Darwin)
                _ = Darwin.shutdown(activeFD, Int32(SHUT_RDWR))
                #else
                _ = Glibc.shutdown(activeFD, Int32(SHUT_RDWR))
                #endif
            }
            if registrationId == nil {
                return .failure(.networkError("Plain HTTP Range cancelled after sibling failure."))
            }
        }
        defer {
            groupController?.unregister(registrationId)
        }

        let path = pathAndQuery.hasPrefix("/") ? pathAndQuery : "/" + pathAndQuery
        let hostAuthority = (port == 80) ? cleanHost : "\(cleanHost):\(port)"
        let reqText = "GET \(path) HTTP/1.1\r\nHost: \(hostAuthority)\r\nRange: \(rangeHeader)\r\nConnection: close\r\n\r\n"
        let reqData = Data(reqText.utf8)
        let sentOK = reqData.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            var sent = 0
            while sent < raw.count {
                let n = send(sockFD, base.advanced(by: sent), raw.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
        guard sentOK else {
            return .failure(.networkError("Failed sending HTTP Range request to \(cleanHost):\(port)."))
        }

        var rawResp = Data()
        rawResp.reserveCapacity(65_536)
        var buf = [UInt8](repeating: 0, count: 65_536)
        let maxRangeBytes = 25 * 1024 * 1024
        let crlf2 = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var parsedBodyStart: Int?
        var parsedContentLength: Int?
        let transferDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(clampedTimeout + 2) &* 1_000_000_000

        while rawResp.count <= maxRangeBytes {
            if groupController?.isAborted == true {
                return .failure(.networkError("Plain HTTP Range cancelled after sibling failure."))
            }
            if DispatchTime.now().uptimeNanoseconds > transferDeadlineNs {
                return .failure(.networkError("HTTP Range transfer timed out after \(clampedTimeout)s."))
            }
            let n = recv(sockFD, &buf, buf.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return .failure(.networkError("HTTP Range recv failed (errno \(errno))."))
            }
            if n == 0 { break }
            rawResp.append(buf, count: n)

            if parsedBodyStart == nil, let hdrRange = rawResp.range(of: crlf2) {
                parsedBodyStart = hdrRange.upperBound
                let hdrText = String(decoding: rawResp.subdata(in: 0..<hdrRange.lowerBound), as: UTF8.self)
                for line in hdrText.components(separatedBy: "\r\n").dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        if k == "content-length",
                           let v = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)),
                           v >= 0
                        {
                            parsedContentLength = v
                            break
                        }
                    }
                }
            }
            if let bStart = parsedBodyStart,
               let expectedLen = parsedContentLength,
               rawResp.count - bStart >= expectedLen
            {
                break
            }
        }
        guard rawResp.count <= maxRangeBytes else {
            return .failure(.networkError("HTTP Range response exceeded 25 MiB safety bound."))
        }

        guard let hdrRange = rawResp.range(of: crlf2) else {
            return .failure(.networkError("Malformed HTTP Range response headers."))
        }
        let headerStr = String(decoding: rawResp.subdata(in: 0..<hdrRange.lowerBound), as: UTF8.self)
        let headerLines = headerStr.components(separatedBy: "\r\n")
        guard let statusLine = headerLines.first else {
            return .failure(.networkError("Empty HTTP Range status line."))
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let statusCode = Int(parts[1]) else {
            return .failure(.networkError("Unparseable HTTP Range status line: \(statusLine)"))
        }
        var contentLength: Int?
        for line in headerLines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if k == "content-length",
                   let v = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)),
                   v >= 0
                {
                    contentLength = v
                }
            }
        }
        var body = rawResp.subdata(in: hdrRange.upperBound..<rawResp.count)
        if let expectedLen = contentLength {
            guard body.count >= expectedLen else {
                return .failure(.networkError("Truncated HTTP Range body (\(body.count) < \(expectedLen))."))
            }
            if body.count > expectedLen {
                body = body.prefix(expectedLen)
            }
        }
        return .success((statusCode, body))
    }

    /// Replicates `HTEsport.Client.exe` `CopySpawner` (`0x5283d0`) + `gamemd-spawn.exe` (`0x00b7bb56`):
    /// for all supported HTPlatform rooms (covering both Yuri's Revenge `Ra2Mode=No` and Classic RA2 `Ra2Mode=Yes`),
    /// always writes authoritative `spawner.xdp` (`743,207 B`, `CRC32_IEEE = 0xc3f6b9bb`) and automatically
    /// heals any corrupt or `542,708 B` `spawner2.xdp` loose file via `RA2MixCatalog.assembledSpawnerXDP`.
    private func resolveSpawnerXDPData(mapMode: Int32) -> Data? {
        _ = mapMode
        let userDir = config.userDirectoryProvider()
        for rel in ["HTUpdate/RA2/Res/spawner.xdp", "Res/spawner.xdp"] {
            let syncedSpawnerURL = userDir.appendingPathComponent(rel)
            if let synced = try? Data(contentsOf: syncedSpawnerURL), !synced.isEmpty {
                return synced
            }
        }
        let assetDirs = RA2HTMakeMapSynthesizer.prioritizedAssetDirectories(
            config.assetDirectoriesProvider(),
            userDirectory: userDir
        )
        var looseFallback: Data?
        for dir in assetDirs {
            let fURL = dir.appendingPathComponent("spawner.xdp")
            if let raw = try? Data(contentsOf: fURL), !raw.isEmpty {
                if raw.count == Self.authoritativeSpawnerXDPSize
                    && RA2HTCrypto.crc32(raw) == Self.authoritativeSpawnerXDPCRC32
                {
                    return raw
                }
                if looseFallback == nil && raw.count != Self.legacySpawner2XDPSize && raw.count < 65_536 {
                    looseFallback = raw
                }
            }
        }
        if let assembled = RA2MixCatalog.shared.assembledSpawnerXDP(in: assetDirs), !assembled.isEmpty {
            return assembled
        }
        if let syntheticFixture = looseFallback {
            return syntheticFixture
        }
        if config.allowSyntheticSpawnerXDPFallback {
            return Data("; Synthetic test spawner.xdp\r\n[General]\r\n".utf8)
        }
        return nil
    }

    /// Resolves Classic Red Alert 2 rules (`spawner2.xdp`, `542,708 B`, `CRC32_IEEE = 0xde17de47`)
    /// required by `gamemd-spawn.exe` (`0x00b7b250`) when `Ra2Mode=Yes` (`gameStart.gameMode == 1`),
    /// searching dynamic updates, loose `spawner2.xdp` / `SPAWNER2.XDP`, and `expandspawn06.mix` / `expand*.mix`
    /// without ever replacing `spawner.xdp` (`743,207 B`, `0xc3f6b9bb`).
    private func resolveClassicRA2Spawner2XDPData(allowSyntheticFallback: Bool) -> Data? {
        let userDir = config.userDirectoryProvider()
        for rel in ["HTUpdate/RA2/Res/spawner2.xdp", "Res/spawner2.xdp"] {
            let syncedURL = userDir.appendingPathComponent(rel)
            if let synced = try? Data(contentsOf: syncedURL), !synced.isEmpty {
                return synced
            }
        }
        let assetDirs = RA2HTMakeMapSynthesizer.prioritizedAssetDirectories(
            config.assetDirectoriesProvider(),
            userDirectory: userDir
        )
        var looseFallback: Data?
        for dir in assetDirs {
            for candidate in ["spawner2.xdp", "SPAWNER2.XDP"] {
                let fURL = dir.appendingPathComponent(candidate)
                if let raw = try? Data(contentsOf: fURL), !raw.isEmpty {
                    if raw.count == Self.legacySpawner2XDPSize
                        && RA2HTCrypto.crc32(raw) == Self.authoritativeSpawner2XDPCRC32
                    {
                        return raw
                    }
                    if looseFallback == nil && raw.count != Self.authoritativeSpawnerXDPSize {
                        looseFallback = raw
                    }
                }
            }
        }
        let fm = FileManager.default
        for dir in assetDirs {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            let expandMixes = entries.sorted { lhs, rhs in
                let lLow = lhs.lowercased()
                let rLow = rhs.lowercased()
                if lLow == "expandspawn06.mix" && rLow != "expandspawn06.mix" { return true }
                if rLow == "expandspawn06.mix" && lLow != "expandspawn06.mix" { return false }
                return lLow < rLow
            }
            for entry in expandMixes {
                let low = entry.lowercased()
                guard low.hasPrefix("expand") && low.hasSuffix(".mix") else { continue }
                if let handle = RA2MixArchiveHandle.open(fileURL: dir.appendingPathComponent(entry)),
                   let extracted = handle.extractData(forFileName: "spawner2.xdp"),
                   !extracted.isEmpty
                {
                    return extracted
                }
            }
        }
        if let loose = looseFallback {
            return loose
        }
        if allowSyntheticFallback {
            return Data("; Synthetic test spawner2.xdp\r\n[General]\r\n".utf8)
        }
        return nil
    }

    // MARK: - 9. Snapshot & Mutation Builders (stateQueue)

    /// Maps HTPlatform 0-based wire `side` (`0..9` YR countries, `10` Spectator, `20` Random,
    /// `21` Random Allies, `22` Random Soviet) to UI `RA2LobbyCatalog.htPlatformCountries` IDs.
    static func wireSideToUISide(_ wireSide: Int32) -> Int {
        switch wireSide {
        case 0: return 1   // America
        case 1: return 2   // Korea
        case 2: return 3   // France
        case 3: return 4   // Germany
        case 4: return 5   // Great Britain
        case 5: return 6   // Libya
        case 6: return 7   // Iraq
        case 7: return 9   // Cuba (YR engine index 7 -> UI id 9)
        case 8: return 8   // Russia (YR engine index 8 -> UI id 8)
        case 9: return 10  // Yuri (YR engine index 9 -> UI id 10)
        case 10: return 11 // Spectator
        case 21: return 21 // Random Allies
        case 22: return 22 // Random Soviet
        default: return 0  // 20 (Random) or unset -> Random
        }
    }

    /// Maps UI `RA2LobbyCatalog.htPlatformCountries` ID back to HTPlatform 0-based wire `side`.
    static func uiSideToWireSide(_ uiSide: Int) -> Int32 {
        switch uiSide {
        case 0, 20: return RA2HTWireSlotState.sideRandom       // 20
        case 21: return RA2HTWireSlotState.sideRandomAllies    // 21
        case 22: return RA2HTWireSlotState.sideRandomSoviet    // 22
        case 11: return RA2HTWireSlotState.sideSpectator       // 10
        case 1: return 0   // America
        case 2: return 1   // Korea
        case 3: return 2   // France
        case 4: return 3   // Germany
        case 5: return 4   // Great Britain
        case 6: return 5   // Libya
        case 7: return 6   // Iraq
        case 8: return 8   // Russia
        case 9: return 7   // Cuba
        case 10: return 9  // Yuri
        default: return RA2HTWireSlotState.sideRandom
        }
    }

    /// Maps HTPlatform wire `color` (`0..7` Yellow..Pink, `20` Random) to UI color ID (`-1` = Random).
    static func wireColorToUIColor(_ wireColor: Int32) -> Int {
        if wireColor >= 0 && wireColor <= 7 {
            return Int(wireColor)
        }
        return -1
    }

    /// Maps UI color ID (`0..7` Yellow..Pink, `-1` or `20` Random) to HTPlatform wire `color`.
    static func uiColorToWireColor(_ uiColor: Int) -> Int32 {
        if uiColor >= 0 && uiColor <= 7 {
            return Int32(uiColor)
        }
        return RA2HTWireSlotState.colorRandom // 20
    }

    /// Maps HTPlatform wire `location` (`0..7` explicit, `20` or `<0` Random) to UI `pos` string.
    static func wireLocationToUIPos(_ wireLocation: Int32) -> String {
        if wireLocation >= 0 && wireLocation <= 7 {
            return String(wireLocation)
        }
        return ""
    }

    /// Maps UI `pos` string (`"0".."7"` explicit, `""` Random) to HTPlatform wire `location`.
    static func uiPosToWireLocation(_ uiPos: String) -> Int32 {
        let trimmed = uiPos.trimmingCharacters(in: .whitespacesAndNewlines)
        if let v = Int32(trimmed), v >= 0 && v <= 7 {
            return v
        }
        return RA2HTWireSlotState.locationRandom // 20
    }

    /// Verified in `r2g_roominfo.playerinfo` (`0x51facc`): when `occupied == 1`, `uid == 0` with
    /// `isai` in `0..2` (`0=Hard, 1=Normal, 2=Easy`) is an AI slot; `uid > 0` (or `isai < 0`) is Human.
    static func isWireAISlot(_ p: RA2HTWireRoomPlayerInfo) -> Bool {
        p.occupied == RA2HTWireSlotState.occupiedActive && p.uid == 0 && p.isai >= 0 && p.isai <= 2
    }

    private func buildRoomStateSnapshotOnQueue(
        from info: RA2HTWireRoomInfo,
        rev: Int,
        isLocalHost: Bool
    ) -> RA2RoomStateSnapshot {
        ensureLocalMapsIndexedOnQueue()

        let hostUid: Int32
        let hostName: String
        let hostClientId: String
        if isLocalHost && sessionUid > 0 {
            hostUid = sessionUid
            let slotNick = info.players.first(where: {
                $0.occupied == RA2HTWireSlotState.occupiedActive && $0.uid == sessionUid
            })?.nick ?? ""
            let profNick = activeUserProfile?.nickname ?? ""
            hostName = !slotNick.isEmpty ? slotNick : (!profNick.isEmpty ? profNick : "Host")
            hostClientId = self.clientId
        } else {
            let hostPlayer = info.players.first(where: {
                $0.occupied == RA2HTWireSlotState.occupiedActive && !Self.isWireAISlot($0) && $0.extraint != 0
            }) ?? info.players.first(where: {
                $0.occupied == RA2HTWireSlotState.occupiedActive && !Self.isWireAISlot($0) && $0.uid != sessionUid
            }) ?? info.players.first(where: {
                $0.occupied == RA2HTWireSlotState.occupiedActive && !Self.isWireAISlot($0)
            })
            hostUid = hostPlayer?.uid ?? 0
            hostName = (hostPlayer?.nick.isEmpty == false) ? (hostPlayer?.nick ?? "Host") : "Host"
            if hostUid == sessionUid && sessionUid > 0 {
                hostClientId = self.clientId
            } else {
                hostClientId = hostUid > 0 ? "ht-\(hostUid)" : ""
            }
        }

        let effectiveMaxP = resolveEffectiveMapMaxPlayersOnQueue(for: info)
        var slots: [RA2RoomSlot] = (1...8).map { num in
            num <= effectiveMaxP ? RA2RoomSlot.emptySlot(number: num) : RA2RoomSlot.closedSlot(number: num)
        }

        for idx in 0..<min(8, info.players.count) {
            let p = info.players[idx]
            if p.occupied == RA2HTWireSlotState.occupiedClosed || p.occupied < 0 {
                slots[idx] = RA2RoomSlot.closedSlot(number: idx + 1)
            } else if p.occupied == RA2HTWireSlotState.occupiedOpen {
                var empty = RA2RoomSlot.emptySlot(number: idx + 1)
                empty.side = Self.wireSideToUISide(p.side)
                empty.color = Self.wireColorToUIColor(p.color)
                empty.pos = Self.wireLocationToUIPos(p.location)
                empty.team = Int(min(max(p.team, 0), 4))
                slots[idx] = empty
            } else if Self.isWireAISlot(p) {
                // Wire isai (0x51facc): 0=Hard(0), 1=Normal(1), 2=Easy(2)
                let diff = max(0, min(2, Int(p.isai)))
                var ai = RA2RoomSlot.aiSlot(
                    number: idx + 1,
                    difficulty: diff,
                    side: Self.wireSideToUISide(p.side),
                    color: Self.wireColorToUIColor(p.color)
                )
                ai.pos = Self.wireLocationToUIPos(p.location)
                ai.team = Int(min(max(p.team, 0), 4))
                slots[idx] = ai
            } else if p.uid <= 0 && p.isai < 0 && p.nick.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                slots[idx] = RA2RoomSlot.emptySlot(number: idx + 1)
            } else {
                let isLocalPlayer = (p.uid == sessionUid && sessionUid > 0)
                let isSlotHost = (p.uid == hostUid && hostUid > 0) || (isLocalPlayer && isLocalHost)
                let slotClientId = isLocalPlayer ? self.clientId : "ht-\(p.uid)"
                let platformTag = isLocalPlayer ? "ipad" : "pc"
                slots[idx] = RA2RoomSlot(
                    slot: idx + 1,
                    kind: .human,
                    clientId: slotClientId,
                    playerId: String(p.uid),
                    name: p.nick.isEmpty ? "Player\(idx + 1)" : p.nick,
                    platform: platformTag,
                    isHost: isSlotHost,
                    ready: isSlotHost ? true : (p.isready == 1),
                    autoReady: false,
                    online: true,
                    difficulty: nil,
                    side: Self.wireSideToUISide(p.side),
                    color: Self.wireColorToUIColor(p.color),
                    pos: Self.wireLocationToUIPos(p.location),
                    team: Int(min(max(p.team, 0), 4)),
                    lanIP: nil,
                    tunnelIPFormat: "dotted"
                )
            }
        }

        var params = info.params
        while params.count < 29 {
            params.append(RA2HTProtocolDefaults.defaultParams29[params.count])
        }

        var rules = RA2RoomRules()
        rules.shortGame = params[0] != 0
        rules.buildOffAlly = params[2] != 0
        rules.mcvRedeploy = params[5] != 0
        rules.multiEngineer = params[6] != 0
        rules.bridgeDestroy = params[7] != 0
        rules.alliesAllowed = params[8] != 0
        rules.ra2Mode = (info.gamemode == 1) || ((info.roomtype & 0x40) != 0)

        var settings = RA2RoomMatchSettings()
        settings.mapName = info.map.isEmpty ? "mp.dat" : info.map
        settings.crates = params[1] != 0
        settings.superweapons = params[3] != 0
        settings.unitCount = min(max(Int(params[26]), 0), 10)
        settings.credits = max(0, Int(params[27]))
        settings.gameSpeed = min(max(Int(params[28]), 0), 6)
        settings.rules = rules

        var roomMaps = localMapItemsCache
        for remoteItem in remoteCatalogMapItems where !roomMaps.contains(where: {
            $0.id.caseInsensitiveCompare(remoteItem.id) == .orderedSame
        }) {
            roomMaps.append(remoteItem)
        }
        let activeMapId = settings.mapName
        let activeMapLabel = info.mapname.isEmpty ? activeMapId : info.mapname
        if !roomMaps.contains(where: { $0.id.caseInsensitiveCompare(activeMapId) == .orderedSame }) {
            roomMaps.insert(
                RA2LobbyMapItem(
                    id: activeMapId,
                    label: activeMapLabel,
                    minPlayers: 2,
                    maxPlayers: effectiveMaxP,
                    gameMode: "HTPlatform",
                    isClassicRA2: rules.ra2Mode
                ),
                at: 0
            )
        }

        let displayId = info.fakeroomid > 0 ? info.fakeroomid : info.roomid
        let gwNode = currentActiveServerNodeOnQueue()
        return RA2RoomStateSnapshot(
            rev: rev,
            roomId: String(displayId),
            roomName: info.roomname.isEmpty ? "Room #\(displayId)" : info.roomname,
            hostName: hostName,
            hostClientId: hostClientId,
            status: info.isStarted ? .inGame : .waiting,
            networkMode: .tunnel,
            detectedLanIP: "",
            availableLanIPs: [],
            tunnelIP: gwNode?.host ?? "svr.htplat.com",
            httpPort: Int32(gwNode?.port ?? 17411),
            udpPort: 50000,
            useHTTPS: false,
            requiresToken: !info.password.isEmpty || !info.isPublic,
            maps: roomMaps,
            settings: settings,
            slots: slots,
            pendingLaunchForClient: false,
            serverHostAddress: gwNode?.host ?? "svr.htplat.com",
            isDirectBridgeMode: false,
            roomAnnouncement: activeRoomAnnouncement,
            roomChatMessages: activeRoomChatMessages
        )
    }

    private func publishActiveRoomSnapshotOnQueue() {
        guard let info = latestWireRoomInfo else { return }
        roomSnapshotRev += 1
        let hostFlag = self.isHosting
        let snapshot = buildRoomStateSnapshotOnQueue(
            from: info,
            rev: roomSnapshotRev,
            isLocalHost: hostFlag
        )
        snapshotLock.lock()
        _currentRoomSnapshot = snapshot
        snapshotLock.unlock()
        deliverMain {
            self.onRoomStateChanged?(snapshot)
        }
    }

    private func buildRoomMutationCommandsOnQueue(
        mutation: RA2LobbyRoomUpdateMutation,
        wireInfo: RA2HTWireRoomInfo,
        snapshot: RA2RoomStateSnapshot
    ) -> [RA2HTWireChangeParam] {
        var cmds: [RA2HTWireChangeParam] = []
        let isPub = wireInfo.isPublic
        let isSt = wireInfo.isStarted

        func makeCmd(
            key: Int32,
            v1: Int32 = 0,
            v2: Int32 = 0,
            v3: Int32 = 0,
            s1: String = "",
            s2: String = ""
        ) -> RA2HTWireChangeParam {
            RA2HTWireChangeParam(
                key: key,
                valint1: v1,
                valint2: v2,
                valstr: s1,
                isPublic: isPub,
                valint3: v3,
                valstr2: s2,
                isStarted: isSt
            )
        }

        func isLocalSlot(_ slot: RA2RoomSlot) -> Bool {
            if slot.clientId == self.clientId {
                return true
            }
            if sessionUid > 0 {
                let uidStr = String(sessionUid)
                if slot.playerId == uidStr || slot.clientId == "ht-\(uidStr)" {
                    return true
                }
            }
            return false
        }

        if let newSlots = mutation.slots {
            for idx in 0..<min(8, min(newSlots.count, snapshot.slots.count)) {
                let oldSlot = snapshot.slots[idx]
                let newSlot = newSlots[idx]
                let slotIdx32 = Int32(idx)

                // Verified at 0x51a636: key = 38, valint1 = slotIndex(0..7), valint2 = actionCode:
                //   1 = openSlot (also kicks human / removes AI -> occupied = 0)
                //   2 = closeSlot (also kicks human / removes AI -> occupied = 2)
                //   3 = addAIEasy (isai = 2)
                //   4 = addAINormal (isai = 1)
                //   5 = addAIHard (isai = 0)
                switch (oldSlot.kind, newSlot.kind) {
                case (.human, .empty):
                    if isHosting && !isLocalSlot(oldSlot) {
                        cmds.append(makeCmd(
                            key: RA2HTRoomMutationKey.slotAdmin,
                            v1: slotIdx32,
                            v2: RA2HTSlotAdminAction.openSlot
                        ))
                    }
                    continue

                case (.ai, .empty), (.closed, .empty):
                    if isHosting {
                        cmds.append(makeCmd(
                            key: RA2HTRoomMutationKey.slotAdmin,
                            v1: slotIdx32,
                            v2: RA2HTSlotAdminAction.openSlot
                        ))
                    }
                    continue

                case (.human, .closed):
                    if isHosting && !isLocalSlot(oldSlot) {
                        cmds.append(makeCmd(
                            key: RA2HTRoomMutationKey.slotAdmin,
                            v1: slotIdx32,
                            v2: RA2HTSlotAdminAction.closeSlot
                        ))
                    }
                    continue

                case (.empty, .closed), (.ai, .closed):
                    if isHosting {
                        cmds.append(makeCmd(
                            key: RA2HTRoomMutationKey.slotAdmin,
                            v1: slotIdx32,
                            v2: RA2HTSlotAdminAction.closeSlot
                        ))
                    }
                    continue

                case (.empty, .ai), (.closed, .ai), (.ai, .ai):
                    let newDiff = min(max(newSlot.difficulty ?? 1, 0), 2)
                    let oldDiff = oldSlot.difficulty ?? -1
                    if isHosting && (oldSlot.kind != .ai || newDiff != oldDiff) {
                        // UI difficulty 0=Hard -> action 5, 1=Normal -> action 4, 2=Easy -> action 3
                        let actionCode = Int32(5 - newDiff)
                        cmds.append(makeCmd(
                            key: RA2HTRoomMutationKey.slotAdmin,
                            v1: slotIdx32,
                            v2: actionCode
                        ))
                    }

                default:
                    break
                }

                guard newSlot.kind == .human || newSlot.kind == .ai else {
                    continue
                }
                let canEditSlot = isLocalSlot(newSlot) || (isHosting && newSlot.kind == .ai)
                guard canEditSlot else { continue }

                let oldWireSide = Self.uiSideToWireSide(oldSlot.side)
                let newWireSide = Self.uiSideToWireSide(newSlot.side)
                if newWireSide != oldWireSide
                    || (oldSlot.kind != .ai && newSlot.kind == .ai && newWireSide != RA2HTWireSlotState.sideRandom)
                {
                    cmds.append(makeCmd(
                        key: RA2HTRoomMutationKey.side,
                        v1: slotIdx32,
                        v2: newWireSide
                    ))
                }

                let oldWireColor = Self.uiColorToWireColor(oldSlot.color)
                let newWireColor = Self.uiColorToWireColor(newSlot.color)
                if newWireColor != oldWireColor
                    || (oldSlot.kind != .ai && newSlot.kind == .ai && newWireColor != RA2HTWireSlotState.colorRandom)
                {
                    cmds.append(makeCmd(
                        key: RA2HTRoomMutationKey.color,
                        v1: slotIdx32,
                        v2: newWireColor
                    ))
                }

                let oldWireLoc = Self.uiPosToWireLocation(oldSlot.pos)
                let newWireLoc = Self.uiPosToWireLocation(newSlot.pos)
                if newWireLoc != oldWireLoc
                    || (oldSlot.kind != .ai && newSlot.kind == .ai && newWireLoc != RA2HTWireSlotState.locationRandom)
                {
                    cmds.append(makeCmd(
                        key: RA2HTRoomMutationKey.location,
                        v1: slotIdx32,
                        v2: newWireLoc
                    ))
                }

                if newSlot.team != oldSlot.team
                    || (oldSlot.kind != .ai && newSlot.kind == .ai && newSlot.team != 0)
                {
                    cmds.append(makeCmd(
                        key: RA2HTRoomMutationKey.team,
                        v1: slotIdx32,
                        v2: Int32(min(max(newSlot.team, 0), 4))
                    ))
                }
            }
        }

        if isHosting, let newSettings = mutation.settings {
            let oldSettings = snapshot.settings
            if newSettings.mapName != oldSettings.mapName {
                let matchedItem = snapshot.maps.first(where: {
                    $0.id.caseInsensitiveCompare(newSettings.mapName) == .orderedSame
                })
                let maxP = Int32(min(max(matchedItem?.maxPlayers ?? 8, 2), 8))
                let title = matchedItem?.label ?? newSettings.mapName
                let activeRulesetMode: Int32 = wireInfo.maptype > 0 ? wireInfo.maptype : 1
                let activeEngineMode: Int32 = newSettings.rules.ra2Mode ? 1 : 2
                cmds.append(makeCmd(
                    key: RA2HTRoomMutationKey.changeMap,
                    v1: activeRulesetMode,
                    v2: activeEngineMode,
                    v3: maxP,
                    s1: newSettings.mapName,
                    s2: title
                ))
                cmds.append(makeCmd(
                    key: RA2HTRoomMutationKey.syncMapMaxPlayers,
                    v1: maxP,
                    v2: 0,
                    s1: title
                ))
                if mutation.slots == nil {
                    let cap = max(2, min(8, Int(maxP)))
                    for idx in cap..<min(8, wireInfo.players.count) {
                        let p = wireInfo.players[idx]
                        if p.occupied == RA2HTWireSlotState.occupiedOpen || Self.isWireAISlot(p) {
                            cmds.append(makeCmd(
                                key: RA2HTRoomMutationKey.slotAdmin,
                                v1: Int32(idx),
                                v2: RA2HTSlotAdminAction.closeSlot
                            ))
                        }
                    }
                }
            }
            if newSettings.rules.ra2Mode != oldSettings.rules.ra2Mode {
                let modeVal: Int32 = newSettings.rules.ra2Mode ? 1 : 2
                let activeRulesetMode: Int32 = wireInfo.maptype > 0 ? wireInfo.maptype : 1
                cmds.append(makeCmd(
                    key: RA2HTRoomMutationKey.changeMap,
                    v1: activeRulesetMode,
                    v2: modeVal,
                    v3: Int32(min(max(wireInfo.mapmaxplayers, 2), 8)),
                    s1: newSettings.mapName,
                    s2: wireInfo.mapname.isEmpty ? newSettings.mapName : wireInfo.mapname
                ))
            }

            // Verified at 0x5195dd: key = 39 for checkbox rule flags (0 or 1).
            let checkboxDiffs: [(Int32, Int32, Int32)] = [
                (0, oldSettings.rules.shortGame ? 1 : 0, newSettings.rules.shortGame ? 1 : 0),
                (1, oldSettings.crates ? 1 : 0, newSettings.crates ? 1 : 0),
                (2, oldSettings.rules.buildOffAlly ? 1 : 0, newSettings.rules.buildOffAlly ? 1 : 0),
                (3, oldSettings.superweapons ? 1 : 0, newSettings.superweapons ? 1 : 0),
                (5, oldSettings.rules.mcvRedeploy ? 1 : 0, newSettings.rules.mcvRedeploy ? 1 : 0),
                (6, oldSettings.rules.multiEngineer ? 1 : 0, newSettings.rules.multiEngineer ? 1 : 0),
                (7, oldSettings.rules.bridgeDestroy ? 1 : 0, newSettings.rules.bridgeDestroy ? 1 : 0),
                (8, oldSettings.rules.alliesAllowed ? 1 : 0, newSettings.rules.alliesAllowed ? 1 : 0)
            ]
            for (pIdx, oldV, newV) in checkboxDiffs where oldV != newV {
                cmds.append(makeCmd(key: RA2HTRoomMutationKey.paramRule, v1: pIdx, v2: newV))
            }

            // Verified at 0x51b7c3: key = 40 for numeric dropdown rules (unitCount=26, credits=27, gameSpeed=28).
            let numericDiffs: [(Int32, Int32, Int32)] = [
                (26, Int32(oldSettings.unitCount), Int32(newSettings.unitCount)),
                (27, Int32(oldSettings.credits), Int32(newSettings.credits)),
                (28, Int32(oldSettings.gameSpeed), Int32(newSettings.gameSpeed))
            ]
            for (pIdx, oldV, newV) in numericDiffs where oldV != newV {
                cmds.append(makeCmd(key: RA2HTRoomMutationKey.paramNumericRule, v1: pIdx, v2: newV))
            }
        }

        return cmds
    }

    // MARK: - 10. Internal Helpers

    private func updateConnectionPhaseOnQueue(_ phase: RA2HTConnectionPhase) {
        snapshotLock.lock()
        let changed = (_connectionPhase != phase)
        _connectionPhase = phase
        snapshotLock.unlock()
        if changed {
            deliverMain {
                self.onConnectionPhaseChanged?(phase)
            }
        }
    }

    private func updateServerLatencyOnQueue(serverId: String, latencyMs: Int) {
        snapshotLock.lock()
        if let idx = _serverNodes.firstIndex(where: { $0.id == serverId }) {
            _serverNodes[idx].latencyMs = latencyMs
        }
        let nodesCopy = _serverNodes
        let activeId = _activeServerId
        snapshotLock.unlock()
        deliverMain {
            self.onServerNodesChanged?(nodesCopy, activeId)
        }
    }

    private func currentActiveServerNodeOnQueue() -> RA2HTServerNode? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _serverNodes.first(where: { $0.id == _activeServerId }) ?? _serverNodes.first
    }

    private func activeGatewayHostOnQueue() -> String {
        currentActiveServerNodeOnQueue()?.host ?? "svr.htplat.com"
    }

    static func parseFriendInviteRemark(
        _ remark: String
    ) -> (mapName: String, isPublic: Bool?, isStarted: Bool?) {
        let scalars = Array(remark.unicodeScalars)
        if scalars.count >= 2 {
            let pubScalar = scalars[scalars.count - 2]
            let startScalar = scalars[scalars.count - 1]
            if (pubScalar == "0" || pubScalar == "1") && (startScalar == "0" || startScalar == "1") {
                let mapPrefix = String(String.UnicodeScalarView(scalars.dropLast(2)))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (
                    mapName: mapPrefix,
                    isPublic: pubScalar == "1",
                    isStarted: startScalar == "1"
                )
            }
        }
        return (
            mapName: remark.trimmingCharacters(in: .whitespacesAndNewlines),
            isPublic: nil,
            isStarted: nil
        )
    }

    private func resolveKnownMapTitleOnQueue(from rawRemarkMap: String) -> String {
        let trimmed = rawRemarkMap.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let isFortyHex = trimmed.utf8.count == 40 && trimmed.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || (b >= 0x41 && b <= 0x46)
        }
        if isFortyHex {
            if let hit = localMapItemsCache.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }),
               !hit.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               hit.label.caseInsensitiveCompare(trimmed) != .orderedSame
            {
                return hit.label
            }
            if let hit = remoteCatalogMapItems.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }),
               !hit.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               hit.label.caseInsensitiveCompare(trimmed) != .orderedSame
            {
                return hit.label
            }
        }
        return trimmed
    }

    private func registerPendingRoomEntryOnQueue(
        _ completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        if let prev = pendingRoomEntryCompletion {
            pendingRoomEntryCompletion = nil
            deliverMain {
                prev(.failure(.networkError("Superseded by a newer room entry request.")))
            }
        }
        pendingRoomEntryGeneration &+= 1
        let expectedGen = pendingRoomEntryGeneration
        pendingRoomEntryCompletion = completion
        stateQueue.asyncAfter(deadline: .now() + config.rpcTimeoutSec) { [weak self] in
            guard let self = self,
                  self.pendingRoomEntryGeneration == expectedGen,
                  self.pendingRoomEntryCompletion != nil
            else { return }
            self.failPendingRoomEntryOnQueue(.networkError("Timed out waiting for HTPlatform room response."))
        }
    }

    private func failPendingRoomEntryOnQueue(_ error: RA2LobbyError) {
        guard let cb = pendingRoomEntryCompletion else { return }
        pendingRoomEntryCompletion = nil
        pendingRoomEntryFallbackJoinRequest = nil
        pendingRoomEntryInviteId = nil
        deliverMain {
            cb(.failure(error))
        }
    }

    private func scheduleLoginTimeoutOnQueue() {
        stateQueue.asyncAfter(deadline: .now() + config.rpcTimeoutSec) { [weak self] in
            guard let self = self, let cb = self.pendingLoginCompletion else { return }
            self.pendingLoginCompletion = nil
            self.updateConnectionPhaseOnQueue(.disconnected(reason: "Sign-in request timed out."))
            self.deliverMain {
                cb(.failure(.networkError("Timed out waiting for HTPlatform login response.")))
            }
        }
    }

    private func clearActiveRoomOnQueue() {
        latestWireRoomInfo = nil
        activeRoomIdForChat = 0
        activeRoomAnnouncement = nil
        activeRoomChatMessages.removeAll()
        lastRoomChatSentUptimeNs = 0
        pendingRoomEntryIsHost = nil
        pendingRoomEntryPassword = ""
        pendingRoomEntryIsPublic = nil
        pendingRoomEntryFallbackJoinRequest = nil
        pendingRoomEntryInviteId = nil
        let hadRoom: Bool
        snapshotLock.lock()
        hadRoom = (_currentRoomSnapshot != nil)
        _currentRoomSnapshot = nil
        _isHosting = false
        snapshotLock.unlock()

        let waiters = pendingRoomUpdateWaiters
        pendingRoomUpdateWaiters.removeAll()
        let startWaiter = pendingStartMatchCompletion
        pendingStartMatchCompletion = nil

        deliverMain {
            if hadRoom {
                self.onRoomStateChanged?(nil)
            }
            for w in waiters {
                w.completion(.failure(.notReady("Left the room.")))
            }
            startWaiter?(.failure(.notReady("Left the room.")))
        }
    }

    private func resetLobbyAndSocialStateOnQueue() {
        clearActiveRoomOnQueue()
        let emptyDir = roomDirectoryStore.clear()
        publishRoomDirectorySnapshotOnQueue(emptyDir)

        friendsByUid.removeAll()
        inviteMetaById.removeAll()
        snapshotLock.lock()
        _friends = []
        _pendingInvites = []
        _chatThreads = [:]
        snapshotLock.unlock()

        deliverMain {
            self.onFriendsChanged?([])
        }
    }

    private func publishFriendsOnQueue() {
        let sorted = Self.sortFriends(Array(friendsByUid.values))
        snapshotLock.lock()
        _friends = sorted
        snapshotLock.unlock()
        deliverMain {
            self.onFriendsChanged?(sorted)
        }
    }

    private func appendPendingInviteOnQueue(_ invite: RA2HTRoomInvite) {
        snapshotLock.lock()
        _pendingInvites.removeAll(where: {
            $0.senderUid == invite.senderUid && $0.internalRoomId == invite.internalRoomId
        })
        _pendingInvites.insert(invite, at: 0)
        snapshotLock.unlock()
        deliverMain {
            self.onRoomInviteReceived?(invite)
        }
    }

    private func removePendingInviteOnQueue(id: String) {
        snapshotLock.lock()
        _pendingInvites.removeAll(where: { $0.id == id })
        snapshotLock.unlock()
    }

    private func ingestDynamicDataOnQueue(_ dyn: RA2HTWireDynamicData) {
        guard !dyn.jsonBytes.isEmpty,
              let obj = (try? JSONSerialization.jsonObject(with: dyn.jsonBytes)) as? [String: Any],
              let mapURL = obj["mapBaseURL"] as? String,
              !mapURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return
        }
        dynamicMapBaseURL = mapURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func deliverMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    // MARK: - Static Utilities

    static func defaultServerNodes() -> [RA2HTServerNode] {
        [
            RA2HTServerNode(
                id: "official-main",
                displayName: "Official Main Gateway",
                host: "svr.htplat.com",
                port: 17411,
                latencyMs: nil,
                isCustom: false
            ),
            RA2HTServerNode(
                id: "direct-cn-2",
                displayName: "Direct Line 2",
                host: "39.107.112.123",
                port: 17411,
                latencyMs: nil,
                isCustom: false
            ),
            RA2HTServerNode(
                id: "direct-cn-1",
                displayName: "Direct Line 1",
                host: "8.140.28.142",
                port: 17411,
                latencyMs: nil,
                isCustom: false
            )
        ]
    }

    static func defaultAssetDirectories() -> [URL] {
        let fm = FileManager.default
        var urls: [URL] = []
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            urls.append(docs.appendingPathComponent("RA2", isDirectory: true))
            urls.append(docs)
        }
        return urls
    }

    static func defaultUserDirectory() -> URL {
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent("RA2", isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/RA2", isDirectory: true)
    }

    private static func parsePresence(_ wireStatus: Int32) -> RA2HTPresenceState {
        switch wireStatus {
        case 0: return .inLobby
        case 1: return .inRoom
        case 2: return .inGame
        case 3: return .away
        default: return .offline
        }
    }

    static func defaultMapCacheDirectory() -> URL {
        let fm = FileManager.default
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            return caches.appendingPathComponent("RA2/HTMaps", isDirectory: true)
        }
        return fm.temporaryDirectory.appendingPathComponent("RA2/HTMaps", isDirectory: true)
    }

    private static let customServersDefaultsKey = "ra2_htplatform_custom_servers_v1"

    private static func persistCustomServers(_ customNodes: [RA2HTServerNode], to defaults: UserDefaults) {
        let dicts: [[String: Any]] = customNodes.map {
            [
                "id": $0.id,
                "displayName": $0.displayName,
                "host": $0.host,
                "port": Int($0.port)
            ]
        }
        defaults.set(dicts, forKey: customServersDefaultsKey)
    }

    private static func loadPersistedCustomServers(from defaults: UserDefaults) -> [RA2HTServerNode] {
        guard let arr = defaults.array(forKey: customServersDefaultsKey) as? [[String: Any]] else {
            return []
        }
        return arr.compactMap { item in
            guard let id = item["id"] as? String,
                  let name = item["displayName"] as? String,
                  let host = item["host"] as? String,
                  let portInt = (item["port"] as? NSNumber)?.intValue,
                  portInt > 0 && portInt <= 65535
            else {
                return nil
            }
            return RA2HTServerNode(
                id: id,
                displayName: name,
                host: host,
                port: UInt16(portInt),
                latencyMs: nil,
                isCustom: true
            )
        }
    }

    private static func sortFriends(_ list: [RA2HTFriend]) -> [RA2HTFriend] {
        list.sorted { lhs, rhs in
            let lhsOnline = lhs.presence != .offline
            let rhsOnline = rhs.presence != .offline
            if lhsOnline != rhsOnline {
                return lhsOnline
            }
            if lhs.presence.rawValue != rhs.presence.rawValue {
                return lhs.presence.rawValue < rhs.presence.rawValue
            }
            return lhs.uid < rhs.uid
        }
    }

    private static func mapToDiscoveredRooms(
        _ rooms: [RA2HTRoomSummary],
        host: String
    ) -> [RA2DiscoveredRoom] {
        let now = Date()
        return rooms.map { r in
            RA2DiscoveredRoom(
                uniqueKey: "htplatform:\(r.id)",
                adapterId: "htplatform",
                roomId: String(r.displayRoomNumber),
                roomName: r.roomName,
                hostName: "Shard \(r.shardId)",
                hostAddress: host,
                httpPort: r.displayRoomNumber,
                useHTTPS: false,
                requiresToken: r.isPasswordProtected,
                mapName: r.mapName,
                humanCount: r.currentPlayers,
                aiCount: 0,
                maxSlots: r.maxPlayers,
                status: r.isStarted ? .inGame : .waiting,
                rev: 1,
                discoverySource: "htplatform",
                lastSeen: now
            )
        }
    }

    private static func isValidHTNickname(_ nick: String) -> Bool {
        let scalarCount = nick.unicodeScalars.count
        guard scalarCount >= 2 && scalarCount <= 16 else { return false }
        let allowedPunctuation: Set<UInt32> = [
            0x5F, // _
            0x3D, // =
            0x21, // !
            0x2B, // +
            0x2D, // -
            0x2A, // *
            0x2F, // /
            0xFF01, // fullwidth exclamation
            0x2014  // em dash
        ]
        for s in nick.unicodeScalars {
            let v = s.value
            let isASCIIAlphaNum = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
            let isUnifiedHan = (v >= 0x4E00 && v <= 0x9FA5)
            if !(isASCIIAlphaNum || isUnifiedHan || allowedPunctuation.contains(v)) {
                return false
            }
        }
        return true
    }

    private static func sanitizeCacheFileStem(_ key: String) -> String {
        var out = [UInt8]()
        out.reserveCapacity(key.utf8.count)
        for b in key.utf8 {
            let ok = (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x5A)
                || (b >= 0x61 && b <= 0x7A)
                || b == 0x2D || b == 0x5F
            out.append(ok ? b : 0x5F)
        }
        let str = String(decoding: out, as: UTF8.self)
        return str.isEmpty ? "map" : str
    }

    private static func percentEncodeMapPathSegment(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~()")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    /// Replicates `HTEsport.Client.exe` `RA2MapDownloader` (`0x5622e0..0x562768`):
    /// - 40-char SHA-1 official maps: `<root><sha1>.7z` primary, followed by `<root><sha1>` and `<root><sha1>.map` fallbacks.
    /// - Explicit `.ra2mp`, `.yrm`, or `.map` keys: `<root><encodedMapKey>` directly without appending `.map` or doubling `.ra2mp`.
    /// - Extensionless non-SHA1 keys (e.g. offline mock catalog keys): `<root><encodedKey>.ra2mp`, `.map`, `.yrm`.
    /// - Never emits `/Map.aspx?fn=...` fallback URLs that return 3,647-byte non-INI HTML responses.
    static func buildMapDownloadURLs(mapKey: String, bases: [String]) -> [URL] {
        let trimmed = mapKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let lower = trimmed.lowercased()
        let isSHA1 = RA2HTCrypto.is40CharHexSHA1(trimmed)
        let hasExplicitExt = lower.hasSuffix(".ra2mp") || lower.hasSuffix(".yrm") || lower.hasSuffix(".map") || lower.hasSuffix(".7z")

        var urls: [URL] = []
        var seen: Set<String> = []

        func add(_ raw: String) {
            guard !seen.contains(raw), let u = URL(string: raw) else { return }
            seen.insert(raw)
            urls.append(u)
        }

        var normalizedRoots: [(root: String, hasMapsSubdir: Bool)] = []
        for base in bases {
            var root = base.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !root.isEmpty else { continue }
            if !root.hasSuffix("/") {
                root += "/"
            }
            normalizedRoots.append((root, root.lowercased().hasSuffix("/maps/")))
        }

        // Pass 1: Primary exact CDN URL across all mirrors first so an unreachable primary host
        // immediately fails over to healthy mirrors on the first attempt.
        for item in normalizedRoots {
            if isSHA1 {
                add("\(item.root)\(lower).7z")
            } else if hasExplicitExt {
                let encExact = percentEncodeMapPathSegment(trimmed)
                add("\(item.root)\(encExact)")
            } else {
                let encStem = percentEncodeMapPathSegment(trimmed)
                add("\(item.root)\(encStem).ra2mp")
            }
        }

        // Pass 2: Secondary extension / subdirectory fallbacks across all mirrors (zero Map.aspx fallback).
        for item in normalizedRoots {
            if isSHA1 {
                add("\(item.root)\(lower)")
                add("\(item.root)\(lower).map")
                if !item.hasMapsSubdir {
                    add("\(item.root)maps/\(lower).7z")
                    add("\(item.root)maps/\(lower).map")
                }
            } else if hasExplicitExt {
                let encExact = percentEncodeMapPathSegment(trimmed)
                if !item.hasMapsSubdir {
                    add("\(item.root)maps/\(encExact)")
                }
            } else {
                let encStem = percentEncodeMapPathSegment(trimmed)
                add("\(item.root)\(encStem).map")
                add("\(item.root)\(encStem).yrm")
                if !item.hasMapsSubdir {
                    add("\(item.root)maps/\(encStem).ra2mp")
                    add("\(item.root)maps/\(encStem).map")
                }
            }
        }
        return urls
    }

    /// Translates `g2c_LoginReturn.restext` (`mtype = 301`) into specific, actionable English
    /// diagnostics without ever hiding server failure reasons behind generic `.unauthorized` text
    /// or leaking raw CJK characters into the pure-English iPadOS UI.
    static func translateLoginRejectionToEnglish(
        code: Int32,
        rawRestext: String,
        fallback: String
    ) -> String {
        let trimmed = rawRestext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }

        let isASCII = trimmed.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
        if isASCII {
            let low = trimmed.lowercased()
            if low.hasPrefix("sign-in") || low.hasPrefix("authentication") || low.hasPrefix("account") || low.hasPrefix("htplatform") {
                return trimmed
            }
            return "Sign-in failed: \(trimmed)"
        }

        if trimmed.contains("\u{7248}\u{672c}")
            || trimmed.contains("\u{66f4}\u{65b0}")
            || trimmed.contains("\u{5347}\u{7ea7}")
            || trimmed.contains("\u{8fc7}\u{4f4e}")
            || trimmed.contains("\u{8fc7}\u{65e7}")
        {
            return "Sign-in rejected by HTPlatform: client protocol version is outdated (update required)."
        }
        if trimmed.contains("\u{4e0d}\u{5b58}\u{5728}")
            || trimmed.contains("\u{672a}\u{6ce8}\u{518c}")
            || trimmed.contains("\u{65e0}\u{6b64}\u{8d26}")
            || trimmed.contains("\u{65e0}\u{6b64}\u{7528}\u{6237}")
        {
            return "Sign-in failed: this HTPlatform account does not exist."
        }
        if trimmed.contains("\u{9a8c}\u{8bc1}\u{7801}")
            || trimmed.contains("\u{6821}\u{9a8c}\u{7801}")
        {
            return "Sign-in failed: invalid or missing verification code."
        }
        if trimmed.contains("\u{5c01}")
            || trimmed.contains("\u{51bb}\u{7ed3}")
            || trimmed.contains("\u{7981}\u{7528}")
            || trimmed.contains("\u{505c}\u{7528}")
            || trimmed.contains("\u{9ed1}\u{540d}\u{5355}")
            || trimmed.contains("\u{8fdd}\u{89c4}")
        {
            return "Sign-in rejected: this HTPlatform account has been suspended or frozen."
        }
        if trimmed.contains("\u{9891}\u{7e41}")
            || trimmed.contains("\u{7a0d}\u{540e}")
            || trimmed.contains("\u{7a0d}\u{5019}")
            || trimmed.contains("\u{8fc7}\u{591a}")
            || trimmed.contains("\u{592a}\u{5feb}")
        {
            return "Sign-in rate-limited by HTPlatform: too many attempts, please wait and try again."
        }
        if trimmed.contains("\u{7ef4}\u{62a4}")
            || trimmed.contains("\u{670d}\u{52a1}\u{5668}\u{7e41}\u{5fd9}")
        {
            return "Sign-in unavailable: HTPlatform server is currently under maintenance."
        }
        if trimmed.contains("\u{5df2}\u{767b}\u{5f55}")
            || trimmed.contains("\u{5df2}\u{5728}\u{7ebf}")
            || trimmed.contains("\u{5176}\u{4ed6}\u{5730}\u{65b9}")
            || trimmed.contains("\u{5f02}\u{5730}")
            || trimmed.contains("\u{91cd}\u{590d}\u{767b}\u{5f55}")
        {
            return "Sign-in rejected: this account is already active in another session."
        }
        if trimmed.contains("\u{673a}\u{5668}") || trimmed.contains("\u{8bbe}\u{5907}") {
            return "Sign-in rejected by HTPlatform device security policy."
        }
        if trimmed.contains("\u{5bc6}\u{7801}")
            || trimmed.contains("\u{8d26}\u{53f7}")
            || trimmed.contains("\u{8d26}\u{6237}")
            || trimmed.contains("\u{5e10}\u{53f7}")
            || trimmed.contains("\u{5e10}\u{6237}")
            || trimmed.contains("\u{7528}\u{6237}\u{540d}")
            || trimmed.contains("\u{767b}\u{5f55}\u{5931}\u{8d25}")
            || (
                code == RA2HTWireLoginReturn.resultPasswordError
                    && (
                        trimmed.contains("\u{9519}\u{8bef}")
                            || trimmed.contains("\u{4e0d}\u{6b63}\u{786e}")
                            || trimmed.contains("\u{6709}\u{8bef}")
                    )
            )
        {
            return "Sign-in failed: incorrect HTPlatform username or password."
        }

        let hexPreview = RA2HTCrypto.hexString(Data(trimmed.utf8.prefix(24)))
        return "Sign-in rejected by HTPlatform (code \(code), server detail 0x\(hexPreview))."
    }

    private static func sanitizeServerNoticeToEnglish(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        let isASCII = trimmed.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
        if isASCII {
            return trimmed
        }
        // Map common non-ASCII server phrases via escaped scalars to clean English diagnostics.
        if trimmed.contains("\u{8d5e}\u{52a9}") || trimmed.contains("VIP") {
            return "Custom maps require an active HTPlatform VIP membership to host."
        }
        if trimmed.contains("\u{95f2}\u{7f6e}") {
            return "Disconnected due to inactivity. Please sign in again."
        }
        if trimmed.contains("\u{9891}\u{7e41}") {
            return "Invite cooldown is active. Please wait before sending another hall invite."
        }
        if trimmed.contains("\u{5df2}\u{5b58}\u{5728}")
            || trimmed.contains("\u{88ab}\u{5360}\u{7528}")
            || trimmed.contains("\u{91cd}\u{590d}")
        {
            return "That name is already taken. Please choose a different one."
        }
        if trimmed.contains("\u{654f}\u{611f}")
            || trimmed.contains("\u{8fdd}\u{89c4}")
            || trimmed.contains("\u{975e}\u{6cd5}")
        {
            return "Rejected by HTPlatform content filter. Please choose different wording."
        }
        if trimmed.contains("\u{5df2}\u{6ee1}") {
            return "Cannot join room: room is already full."
        }
        if trimmed.contains("\u{5bc6}\u{7801}") {
            return "Authentication failed: invalid username or password."
        }
        return fallback
    }

    static func englishRoomEventMessage(_ evt: RA2HTWireRoomEvent) -> String {
        switch evt.eventid {
        case RA2HTRoomEventCode.duplicateLocation:
            return "Cannot start match: two or more players share the same starting position."
        case RA2HTRoomEventCode.duplicateColor:
            return "Cannot start match: two or more players share the same color."
        case RA2HTRoomEventCode.duplicateSide:
            return "Cannot start match: duplicate faction selection is not permitted."
        case RA2HTRoomEventCode.notReady:
            return "Cannot start match: all players must be Ready."
        case RA2HTRoomEventCode.starting:
            return "Match is starting..."
        case RA2HTRoomEventCode.tooManyPlayers:
            return "Cannot start match: occupied slots exceed this map's maximum player limit."
        case RA2HTRoomEventCode.factionConflict:
            return "Cannot start match: selected faction conflicts with this map's faction restrictions."
        case RA2HTRoomEventCode.mapDisabled:
            return "The selected map is currently disabled on HTPlatform."
        case RA2HTRoomEventCode.disbandExtended:
            return "Room inactivity lifetime has been extended."
        case RA2HTRoomEventCode.disbandExtendFailed:
            return "Unable to extend room inactivity timer."
        case RA2HTRoomEventCode.disbandWarning:
            return "Room inactivity warning: this room will close soon if no match starts."
        case RA2HTRoomEventCode.antiAfkCaptcha:
            return "HTPlatform requested an anti-idle check in this room."
        default:
            return sanitizeServerNoticeToEnglish(evt.eventtext, fallback: "Room event (\(evt.eventid)).")
        }
    }
}
