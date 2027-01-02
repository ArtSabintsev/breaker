import Foundation

/// Wallet seed material persisted exclusively in the device Keychain.
///
/// Conforms to `CustomStringConvertible`, `CustomDebugStringConvertible`, and `CustomReflectable`
/// with full redaction so string interpolation, `dump()`, Mirror-based debug tooling, crash dumps,
/// or print statements never leak secrets.
public struct SeedPayload: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Space-separated English BIP39 recovery phrase words.
    public let mnemonic: String
    /// Optional NFKD-normalized BIP39 passphrase, or `nil` when no passphrase is set.
    public let passphrase: String?
    /// Timestamp when this seed was created or imported into Keychain.
    public let createdAt: Date
    /// Optional wallet script standard stored alongside the seed payload for deterministic descriptor derivation.
    /// Legacy Keychain payloads without this field decode cleanly as `nil` (treated as `.bip84NativeSegwit`).
    public let scriptType: WatchOnlyScriptType?
    /// Optional BIP32 hardened account index stored alongside the seed payload for non-zero account wallets.
    /// Legacy Keychain payloads without this field decode cleanly as `nil` (treated as `0`).
    public let accountIndex: UInt32?

    /// Creates a payload from user input.
    ///
    /// The optional BIP39 passphrase is normalized to Unicode NFKD as required by BIP39, so a
    /// passphrase containing accented or composed characters derives the same wallet here as in
    /// other BIP39-compliant wallets regardless of how the keyboard composed the characters.
    /// (Payloads decoded from the Keychain keep their stored form so existing wallets never change.)
    public init(
        mnemonic: String,
        passphrase: String?,
        createdAt: Date = Date(),
        scriptType: WatchOnlyScriptType? = nil,
        accountIndex: UInt32? = nil
    ) {
        self.mnemonic = mnemonic
        // Preserve empty vs nil semantics cleanly: empty string treated as no passphrase.
        if let passphrase, !passphrase.isEmpty {
            self.passphrase = BIP39Validator.normalizePassphrase(passphrase)
        } else {
            self.passphrase = nil
        }
        self.createdAt = createdAt
        self.scriptType = scriptType
        self.accountIndex = accountIndex
    }

    /// `true` when this seed is protected by a non-empty BIP39 passphrase.
    public var hasPassphrase: Bool {
        passphrase != nil
    }

    /// Number of space-separated BIP39 words in `mnemonic` (12, 15, 18, 21, or 24).
    public var wordCount: Int {
        mnemonic.split(separator: " ").count
    }

    /// Redacted summary string that never exposes `mnemonic` or `passphrase`.
    public var description: String {
        "SeedPayload(wordCount: \(wordCount), hasPassphrase: \(hasPassphrase), mnemonic: <REDACTED>)"
    }

    /// Redacted debug summary string matching `description`.
    public var debugDescription: String {
        description
    }

    /// Redacted reflection mirror preventing secret leakage through `dump()` or debuggers.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: ["wordCount": wordCount, "hasPassphrase": hasPassphrase, "mnemonic": "<REDACTED>"],
            displayStyle: .struct
        )
    }
}

/// Typed errors returned by `SecretStoring` implementations during Keychain or mock operations.
public enum SecretStoreError: Error, Equatable, LocalizedError {
    /// No secret item exists for the requested account.
    case notFound
    /// An item already exists for the account (add-only save refused to overwrite).
    case alreadyExists
    /// Secret payload failed JSON serialization before persistence.
    case encodingFailed
    /// Persisted secret payload could not be decoded into a `WalletSecret`.
    case decodingFailed
    /// Underlying Apple Security framework `OSStatus` error code.
    case osStatus(Int32)

    public var errorDescription: String? {
        switch self {
        case .notFound:
            return "No wallet was found on this device."
        case .alreadyExists:
            return "A wallet is already saved on this device. To protect it, it was not replaced. Restart the app to open it, or remove it in Settings first if you really want to start over."
        case .encodingFailed:
            return "Your recovery phrase couldn't be prepared for secure storage. Nothing was saved."
        case .decodingFailed:
            return "Your saved wallet couldn't be read from secure storage. Do not delete the app. Keep your written recovery phrase safe and try again."
        case .osStatus(let status):
            return Self.message(forStatus: status)
        }
    }

    /// Plain-language explanations for the Keychain status codes users are most likely to hit.
    static func message(forStatus status: Int32) -> String {
        switch status {
        case -25308: // errSecInteractionNotAllowed
            return "Your device is locked, so the wallet can't read its secure storage yet. Unlock your device and try again."
        case -34018: // errSecMissingEntitlement
            return "This build of the app isn't allowed to use secure storage (missing Keychain entitlement). Check the app's signing settings."
        case -128: // errSecUserCanceled
            return "Authentication was cancelled."
        case -25293: // errSecAuthFailed
            return "Authentication failed, so secure storage stayed locked."
        default:
            return "Secure storage on this device returned an error (code \(status)). Try again, and keep your written recovery phrase safe."
        }
    }
}

/// Abstract secret storage interface so the Keychain backend can be unit-tested
/// with an in-memory store outside Apple SDKs.
///
/// `saveSecret` / `saveSeed` are add-only: implementations MUST throw
/// `SecretStoreError.alreadyExists` instead of overwriting an existing wallet.
/// Replacing a wallet is only possible after an explicit `deleteSecret()` /
/// `deleteSeed()` (the user-confirmed wipe flow), so a transient read failure can
/// never lead to a new wallet silently replacing one that still holds funds.
public protocol SecretStoring: Sendable {
    /// Saves `secret` under the legacy primary account; throws `.alreadyExists` if present.
    func saveSecret(_ secret: WalletSecret) throws
    /// Loads the secret stored under the legacy primary account, or `nil` if absent.
    func loadSecret() throws -> WalletSecret?
    /// Deletes the secret stored under the legacy primary account (no-op if absent).
    func deleteSecret() throws

    /// Saves `secret` strictly under `account`; throws `.alreadyExists` if an item already exists.
    func saveSecret(_ secret: WalletSecret, account: String) throws
    /// Loads the secret stored under `account`, or `nil` if no item exists.
    func loadSecret(account: String) throws -> WalletSecret?
    /// Deletes the secret stored under `account` (no-op if absent).
    func deleteSecret(account: String) throws
    /// Returns all stored Keychain account identifiers without reading any secret payload bytes.
    func listStoredAccounts() throws -> [String]

    /// Saves a `SeedPayload` under the legacy primary account (add-only).
    func saveSeed(_ payload: SeedPayload) throws
    /// Loads a `SeedPayload` from the legacy primary account, or `nil` if absent or WIF-only.
    func loadSeed() throws -> SeedPayload?
    /// Deletes the seed stored under the legacy primary account.
    func deleteSeed() throws
}

/// Default convenience methods for legacy single-account callers.
///
/// Security invariant: multi-account methods (`saveSecret(_:account:)`, `loadSecret(account:)`,
/// `deleteSecret(account:)`, `listStoredAccounts()`) have NO default implementations — every
/// `SecretStoring` backend MUST implement strict per-account isolation so a missing override can
/// never silently collapse or delete the wrong wallet's secret.
public extension SecretStoring {
    func saveSecret(_ secret: WalletSecret) throws {
        try saveSecret(secret, account: WalletProfile.legacyKeychainAccount)
    }

    func loadSecret() throws -> WalletSecret? {
        try loadSecret(account: WalletProfile.legacyKeychainAccount)
    }

    func deleteSecret() throws {
        try deleteSecret(account: WalletProfile.legacyKeychainAccount)
    }

    func saveSeed(_ payload: SeedPayload) throws {
        try saveSecret(.mnemonic(payload))
    }

    func loadSeed() throws -> SeedPayload? {
        try loadSecret()?.mnemonicPayload
    }

    func deleteSeed() throws {
        try deleteSecret()
    }
}

/// Thread-safe in-memory secret store for tests and SwiftUI previews.
public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storedByAccount: [String: WalletSecret] = [:]
    private let defaultAccount: String

    public init(initial: SeedPayload? = nil, defaultAccount: String = WalletProfile.legacyKeychainAccount) {
        self.defaultAccount = defaultAccount
        if let initial {
            self.storedByAccount[defaultAccount] = .mnemonic(initial)
        }
    }

    public init(secret: WalletSecret?, defaultAccount: String = WalletProfile.legacyKeychainAccount) {
        self.defaultAccount = defaultAccount
        if let secret {
            self.storedByAccount[defaultAccount] = secret
        }
    }

    public func saveSecret(_ secret: WalletSecret) throws {
        try saveSecret(secret, account: defaultAccount)
    }

    public func loadSecret() throws -> WalletSecret? {
        try loadSecret(account: defaultAccount)
    }

    public func deleteSecret() throws {
        try deleteSecret(account: defaultAccount)
    }

    public func saveSecret(_ secret: WalletSecret, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard storedByAccount[account] == nil else { throw SecretStoreError.alreadyExists }
        storedByAccount[account] = secret
    }

    public func loadSecret(account: String) throws -> WalletSecret? {
        lock.lock()
        defer { lock.unlock() }
        return storedByAccount[account]
    }

    public func deleteSecret(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storedByAccount.removeValue(forKey: account)
    }

    public func listStoredAccounts() throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(storedByAccount.keys).sorted()
    }
}
