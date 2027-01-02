import Darwin
import Foundation
import Security
import WalletCore

/// Overwrites uniquely-owned `Data` bytes using C11 `memset_s` so the compiler cannot
/// eliminate the zeroization store (dead-store elimination).
///
/// Callers MUST drop any shared references (such as Keychain query dictionaries) before
/// calling this helper so Swift `Data` does not trigger Copy-on-Write and zero a clone.
private func secureZero(_ data: inout Data) {
    let count = data.count
    guard count > 0 else { return }
    data.withUnsafeMutableBytes { buffer in
        guard let baseAddress = buffer.baseAddress else { return }
        _ = memset_s(baseAddress, count, 0, count)
    }
    data.removeAll(keepingCapacity: false)
}

/// Presence check result for a Keychain item without loading its secret bytes.
enum KeychainItemPresence: Equatable {
    case present
    case absent
    /// Keychain could not be read (e.g. device locked / `errSecInteractionNotAllowed`);
    /// callers enforcing security policies MUST fail closed on `.unknown`.
    case unknown
}

/// Stores wallet secrets (BIP39 mnemonics or imported WIFs) exclusively in the
/// local device Keychain, supporting one or more named accounts under the same service.
///
/// Security properties & honest OS limits:
/// - `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`: unreadable while device is locked,
///   never synced off-device, and never restored to another device via backups.
/// - `kSecAttrSynchronizable = kCFBooleanFalse`: explicitly disables Keychain sync.
/// - Add-only: `saveSecret` never overwrites an existing wallet account (throws `.alreadyExists`).
///   An account can only be replaced after an explicit, user-confirmed deletion (`deleteSecret`).
/// - macOS: uses the Data Protection Keychain (`kSecUseDataProtectionKeychain`), which
///   enforces `keychain-access-groups` code-signing isolation via `secd` and honors the
///   accessibility class above. Secrets are never stored in or read from the legacy login Keychain.
/// - Access control tradeoff: We intentionally avoid `SecAccessControlCreateWithFlags(.userPresence)`
///   on the Keychain item itself so passcode-less devices, iOS Simulator, and existing App Store
///   installs continue working without destructive migration. Instead, `BDKWalletEngine` keeps
///   long-lived sessions watch-only (public descriptors only) and loads private keys ephemerally
///   solely during authenticated signing or backup reveal.
/// - Memory zeroization: Uniquely-owned serialization buffers are scrubbed with `memset_s` after
///   dropping query dictionary references. Note that Apple's `SecItemCopyMatching` returns an
///   immutable `CFData`, and `JSONDecoder` / Swift `String` / UniFFI `RustBuffer` copies cannot
///   be deterministically zeroed in place; minimizing secret residency via ephemeral signing is
///   therefore the primary memory-exposure defense.
final class KeychainSecretStore: SecretStoring, @unchecked Sendable {
    private let service: String
    private let account: String

    init(
        service: String = "com.artsabintsev.breaker.seed",
        account: String = WalletProfile.legacyKeychainAccount
    ) {
        self.service = service
        self.account = account
    }

    private func serviceQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        #endif
        return query
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query = serviceQuery()
        query[kSecAttrAccount as String] = account
        return query
    }

    func saveSecret(_ secret: WalletSecret) throws {
        try saveSecret(secret, account: account)
    }

    func loadSecret() throws -> WalletSecret? {
        try loadSecret(account: account)
    }

    func deleteSecret() throws {
        try deleteSecret(account: account)
    }

    func saveSecret(_ secret: WalletSecret, account: String) throws {
        // Refuse to overwrite: an existing wallet may control funds.
        // Use a metadata-only query so existing plaintext secret bytes are never loaded into memory.
        var existsQuery = baseQuery(account: account)
        existsQuery[kSecReturnData as String] = kCFBooleanFalse as Any
        existsQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        let existsStatus = SecItemCopyMatching(existsQuery as CFDictionary, nil)
        switch existsStatus {
        case errSecSuccess:
            throw SecretStoreError.alreadyExists
        case errSecItemNotFound:
            break
        default:
            throw SecretStoreError.osStatus(existsStatus)
        }

        var encoded: Data
        do {
            encoded = try JSONEncoder().encode(secret)
        } catch {
            throw SecretStoreError.encodingFailed
        }
        defer {
            secureZero(&encoded)
        }

        // Release the bridged CFDictionary / NSData wrapper inside an autoreleasepool
        // before `defer` runs `secureZero(&encoded)` so Swift `Data` does not CoW-clone.
        let status: OSStatus = autoreleasepool {
            var addQuery = baseQuery(account: account)
            addQuery[kSecValueData as String] = encoded
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let result = SecItemAdd(addQuery as CFDictionary, nil)
            addQuery.removeAll()
            return result
        }
        switch status {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            throw SecretStoreError.alreadyExists
        default:
            throw SecretStoreError.osStatus(status)
        }
    }

    func loadSecret(account: String) throws -> WalletSecret? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        return try autoreleasepool {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)

            if status == errSecItemNotFound {
                return nil
            }
            guard status == errSecSuccess, var data = item as? Data else {
                throw SecretStoreError.osStatus(status)
            }
            // Release the CFTypeRef handle immediately so `data` drops extra references before scrubbing.
            item = nil
            defer {
                secureZero(&data)
            }

            do {
                return try JSONDecoder().decode(WalletSecret.self, from: data)
            } catch {
                throw SecretStoreError.decodingFailed
            }
        }
    }

    /// Lists all Keychain account identifiers currently stored under this wallet service
    /// without reading any secret payload bytes.
    func listStoredAccounts() throws -> [String] {
        var query = serviceQuery()
        query[kSecReturnAttributes as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitAll

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw SecretStoreError.osStatus(status)
        }

        var accounts: [String] = []
        if let rows = result as? [[String: Any]] {
            for row in rows {
                if let account = row[kSecAttrAccount as String] as? String {
                    accounts.append(account)
                }
            }
        } else if let row = result as? [String: Any],
                  let account = row[kSecAttrAccount as String] as? String {
            accounts.append(account)
        }
        // Keep the legacy primary account first for deterministic ordering.
        return accounts.sorted { lhs, rhs in
            if lhs == rhs { return false }
            if lhs == WalletProfile.legacyKeychainAccount { return true }
            if rhs == WalletProfile.legacyKeychainAccount { return false }
            return lhs < rhs
        }
    }

    /// Metadata-only Keychain presence state for wallet secrets without reading secret bytes.
    enum StoredSecretPresence {
        case present
        case absent
        case unknown
    }

    /// Checks whether any wallet secret item exists in Keychain without loading secret bytes.
    /// Fails closed (`.unknown`) if Keychain is temporarily unavailable or locked.
    func storedSecretPresence() -> StoredSecretPresence {
        var query = serviceQuery()
        query[kSecReturnData as String] = kCFBooleanFalse as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return .present
        case errSecItemNotFound:
            return .absent
        default:
            return .unknown
        }
    }

    func deleteSecret(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        switch status {
        case errSecSuccess, errSecItemNotFound:
            return
        default:
            throw SecretStoreError.osStatus(status)
        }
    }
}

/// Local-only credentials for a user's own Bitcoin Core RPC node on loopback.
/// Stored in `ThisDeviceOnly` Keychain (never UserDefaults, never synced off-device).
struct LocalNodeRPCCredentials: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let host: String
    let port: UInt16
    let username: String
    let password: String

    var description: String {
        "LocalNodeRPCCredentials(host: \(host), port: \(port), username: \(username), password: <REDACTED>)"
    }

    var debugDescription: String { description }
}

/// Local-only Keychain store for a user's Bitcoin Core loopback RPC credentials
/// (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, never synced off-device).
final class KeychainLocalNodeAuthStore: @unchecked Sendable {
    private let inner: KeychainGenericPasswordStore

    init() {
        inner = KeychainGenericPasswordStore(
            service: "com.artsabintsev.breaker.local-node",
            account: "bitcoin-core-rpc"
        )
    }

    func save(_ credentials: LocalNodeRPCCredentials) throws {
        var data = try JSONEncoder().encode(credentials)
        defer { secureZero(&data) }
        try inner.save(data, overwrite: true)
    }

    func load() throws -> LocalNodeRPCCredentials? {
        try autoreleasepool {
            guard var data = try inner.load() else { return nil }
            defer { secureZero(&data) }
            return try JSONDecoder().decode(LocalNodeRPCCredentials.self, from: data)
        }
    }

    func delete() throws {
        try inner.delete()
    }
}

/// Minimal ThisDeviceOnly generic-password helper used for non-wallet secrets
/// that still must never leave this device.
final class KeychainGenericPasswordStore: @unchecked Sendable {
    private let service: String
    private let account: String

    init(service: String, account: String) {
        self.service = service
        self.account = account
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        #endif
        return query
    }

    func save(_ data: Data, overwrite: Bool) throws {
        if overwrite {
            let updateStatus: OSStatus = autoreleasepool {
                var attributesToUpdate: [String: Any] = [
                    kSecValueData as String: data,
                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                ]
                let status = SecItemUpdate(baseQuery() as CFDictionary, attributesToUpdate as CFDictionary)
                attributesToUpdate.removeAll()
                return status
            }
            switch updateStatus {
            case errSecSuccess:
                return
            case errSecItemNotFound:
                break
            default:
                throw SecretStoreError.osStatus(updateStatus)
            }
        }
        let status: OSStatus = autoreleasepool {
            var addQuery = baseQuery()
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let result = SecItemAdd(addQuery as CFDictionary, nil)
            addQuery.removeAll()
            return result
        }
        switch status {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            throw SecretStoreError.alreadyExists
        default:
            throw SecretStoreError.osStatus(status)
        }
    }

    /// Checks whether this item exists in Keychain without loading its secret bytes.
    /// Returns `.unknown` on transient Keychain errors so callers can fail closed.
    func itemPresence() -> KeychainItemPresence {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanFalse as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return .present
        case errSecItemNotFound:
            return .absent
        default:
            return .unknown
        }
    }

    func load() throws -> Data? {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return try autoreleasepool {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = item as? Data else {
                throw SecretStoreError.osStatus(status)
            }
            item = nil
            return data
        }
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        switch status {
        case errSecSuccess, errSecItemNotFound:
            return
        default:
            throw SecretStoreError.osStatus(status)
        }
    }
}
