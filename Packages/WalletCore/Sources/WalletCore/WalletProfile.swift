import Foundation

/// Unified classification for every wallet stored on this device.
public enum WalletKind: String, CaseIterable, Codable, Identifiable, Equatable, Hashable, Sendable {
    /// BIP39 recovery phrase HD signing wallet (BIP84 Native SegWit).
    case seed
    /// Single imported compressed WIF private key (BIP84 Native SegWit).
    case singleKey
    /// Watch-only HD wallet imported from an extended public key (`xpub`/`ypub`/`zpub` or `tpub`/`upub`/`vpub`).
    case watchOnly

    /// Stable identifier matching the raw string value.
    public var id: String { rawValue }

    /// `true` when this wallet holds private signing keys on device.
    public var canSign: Bool { self != .watchOnly }
    /// `true` when this wallet can construct, sign, and broadcast outgoing payments.
    public var canSend: Bool { canSign }
    /// `true` when this wallet has a BIP39 recovery phrase available for backup reveal.
    public var canExportSeed: Bool { self == .seed }
    /// `true` when this wallet has a single imported WIF private key available for backup reveal.
    public var canExportWIF: Bool { self == .singleKey }
    /// `true` when this wallet derives HD receive and change addresses across indices.
    public var supportsHDAddresses: Bool { self != .singleKey }
    /// `true` when this wallet tracks balances using public keys only.
    public var isWatchOnly: Bool { self == .watchOnly }
    /// `true` when private key material for this wallet is stored in the device Keychain.
    public var storesSecretInKeychain: Bool { self != .watchOnly }

    /// Human-readable wallet kind description for detail rows and settings.
    public var shortLabel: String {
        switch self {
        case .seed: return "Recovery Phrase"
        case .singleKey: return "Single Key"
        case .watchOnly: return "Watch-Only"
        }
    }

    /// Compact pill label shown in wallet switcher and context headers.
    public var badgeLabel: String {
        switch self {
        case .seed: return "Seed"
        case .singleKey: return "Single Key"
        case .watchOnly: return "Watch-Only"
        }
    }

    /// Default display name assigned to the first wallet created or imported of this kind.
    public var defaultFirstWalletName: String {
        switch self {
        case .seed: return "Main Wallet"
        case .singleKey: return "Imported Key"
        case .watchOnly: return "Watch-Only"
        }
    }
}

/// Explicit capability flags derived from `WalletKind` so UI and engine never infer
/// permissions from ambiguous booleans.
public struct WalletCapabilities: Equatable, Hashable, Sendable {
    /// Underlying wallet classification from which all capability flags are derived.
    public let kind: WalletKind
    /// Whether this wallet can sign PSBTs locally.
    public let canSign: Bool
    /// Whether outgoing payments are permitted.
    public let canSend: Bool
    /// Whether receiving addresses can be displayed and monitored (always `true`).
    public let canReceive: Bool
    /// Whether fresh receive addresses can be derived beyond index 0.
    public let canGenerateMultipleReceiveAddresses: Bool
    /// Whether a BIP39 recovery phrase backup flow is available.
    public let canExportSeed: Bool
    /// Whether a single-key WIF backup flow is available.
    public let canExportWIF: Bool
    /// Whether public watch-only key export is supported.
    public let canExportWatchOnlyKeys: Bool
    /// Whether the wallet is strictly watch-only.
    public let isWatchOnly: Bool
    /// Whether private key material is persisted in the local device Keychain.
    public let storesPrivateKeyInKeychain: Bool

    /// Derives the complete capability set for `kind`.
    public init(kind: WalletKind) {
        self.kind = kind
        self.canSign = kind.canSign
        self.canSend = kind.canSend
        self.canReceive = true
        self.canGenerateMultipleReceiveAddresses = kind.supportsHDAddresses
        self.canExportSeed = kind.canExportSeed
        self.canExportWIF = kind.canExportWIF
        self.canExportWatchOnlyKeys = true
        self.isWatchOnly = kind.isWatchOnly
        self.storesPrivateKeyInKeychain = kind.storesSecretInKeychain
    }
}

/// Non-secret public configuration for a watch-only HD wallet.
/// Stored alongside `WalletProfile` metadata with zero private keys in Keychain.
public struct WatchOnlyWalletConfig: Codable, Equatable, Hashable, Sendable {
    /// Original user-provided extended public key (`xpub`/`ypub`/`zpub`/`tpub`/`upub`/`vpub`).
    public let extendedPublicKey: String
    /// Canonical BIP32 form (`xpub` or `tpub`) used to construct BDK output descriptors.
    public let bip32PublicKey: String
    /// Output script type (BIP84 Native SegWit, BIP86 Taproot, BIP49 Nested SegWit, or BIP44 Legacy).
    public let scriptType: WatchOnlyScriptType
    /// `true` when the key's version bytes target Bitcoin test networks (Testnet4/Signet).
    public let isTestNetwork: Bool
    /// BIP32 derivation depth byte (e.g. `3` for account-level `m/purpose'/coin'/account'`).
    public let keyDepth: UInt8
    /// BIP32 child index encoded in the extended key header (bit 31 indicates hardened).
    public let childNumber: UInt32
    /// Lowercase 8-character hex parent key fingerprint from the extended key header.
    public let parentFingerprintHex: String
    /// Optional explicit external (receive) public descriptor when imported from an output descriptor.
    public let customExternalDescriptor: String?
    /// Optional explicit internal (change) public descriptor when imported from an output descriptor.
    public let customInternalDescriptor: String?
    /// Optional canonical BIP-389 multipath public descriptor (`.../<0;1>/*#checksum`) when imported from a descriptor.
    public let originalDescriptor: String?
    /// Optional BIP-380 key origin prefix (e.g. `"[73c5da0a/86'/0'/0']"`).
    public let keyOrigin: String?

    /// Creates a watch-only wallet configuration from pre-parsed BIP32/SLIP-132 key metadata.
    public init(
        extendedPublicKey: String,
        bip32PublicKey: String,
        scriptType: WatchOnlyScriptType,
        isTestNetwork: Bool,
        keyDepth: UInt8,
        childNumber: UInt32,
        parentFingerprintHex: String,
        customExternalDescriptor: String? = nil,
        customInternalDescriptor: String? = nil,
        originalDescriptor: String? = nil,
        keyOrigin: String? = nil
    ) {
        self.extendedPublicKey = extendedPublicKey
        self.bip32PublicKey = bip32PublicKey
        self.scriptType = scriptType
        self.isTestNetwork = isTestNetwork
        self.keyDepth = keyDepth
        self.childNumber = childNumber
        self.parentFingerprintHex = parentFingerprintHex
        self.customExternalDescriptor = customExternalDescriptor
        self.customInternalDescriptor = customInternalDescriptor
        self.originalDescriptor = originalDescriptor
        self.keyOrigin = keyOrigin
    }

    /// Creates a watch-only wallet configuration from a network-validated `ExtendedPublicKey.Validated`.
    public init(validated: ExtendedPublicKey.Validated) {
        self.init(
            extendedPublicKey: validated.original,
            bip32PublicKey: validated.bip32PublicKey,
            scriptType: validated.scriptType,
            isTestNetwork: validated.parsed.isTestNetwork,
            keyDepth: validated.parsed.depth,
            childNumber: validated.parsed.childNumber,
            parentFingerprintHex: validated.parsed.parentFingerprintHex
        )
    }

    /// Creates a watch-only wallet configuration from a validated single-sig public output descriptor.
    public init(validatedDescriptor: OutputDescriptorValidator.Validated) {
        self.init(
            extendedPublicKey: validatedDescriptor.extendedKey.original,
            bip32PublicKey: validatedDescriptor.extendedKey.bip32PublicKey,
            scriptType: validatedDescriptor.scriptType,
            isTestNetwork: validatedDescriptor.extendedKey.parsed.isTestNetwork,
            keyDepth: validatedDescriptor.extendedKey.parsed.depth,
            childNumber: validatedDescriptor.extendedKey.parsed.childNumber,
            parentFingerprintHex: validatedDescriptor.extendedKey.parsed.parentFingerprintHex,
            customExternalDescriptor: validatedDescriptor.externalDescriptor,
            customInternalDescriptor: validatedDescriptor.internalDescriptor,
            originalDescriptor: validatedDescriptor.canonicalMultipathDescriptor,
            keyOrigin: validatedDescriptor.keyOrigin
        )
    }

    /// `true` when this watch-only wallet was imported from an explicit public output descriptor.
    public var isDescriptorImport: Bool {
        customExternalDescriptor != nil && customInternalDescriptor != nil
    }

    /// Leading 4-character version prefix of the user-provided key (e.g. `"zpub"`, `"xpub"`).
    public var keyPrefix: String {
        String(extendedPublicKey.prefix(4))
    }

    /// External (receive) BDK output descriptor string.
    public var externalDescriptor: String {
        customExternalDescriptor ?? scriptType.externalDescriptor(bip32PublicKey: bip32PublicKey)
    }

    /// Internal (change) BDK output descriptor string.
    public var internalDescriptor: String {
        customInternalDescriptor ?? scriptType.internalDescriptor(bip32PublicKey: bip32PublicKey)
    }

    /// Canonical BIP-389 multipath public output descriptor with BIP-380 checksum for export/interop.
    public var publicMultipathDescriptor: String {
        if let originalDescriptor, !originalDescriptor.isEmpty {
            return originalDescriptor
        }
        let body = scriptType.multipathDescriptorBody(
            bip32PublicKey: bip32PublicKey,
            keyOrigin: keyOrigin
        )
        return OutputDescriptorValidator.appendChecksum(to: body) ?? body
    }

    /// Returns `true` when this key's network class (mainnet vs test) matches `network`.
    public func isCompatible(with network: AppNetwork) -> Bool {
        network.isTestNetwork == isTestNetwork
    }

    /// Returns `preferred` if compatible, otherwise falls back to `.testnet4` or `.mainnet`.
    public func compatibleNetwork(preferred: AppNetwork) -> AppNetwork {
        if isCompatible(with: preferred) {
            return preferred
        }
        return isTestNetwork ? .testnet4 : .mainnet
    }

    /// Standard BIP44/49/84/86 account derivation path when the key origin specifies a path
    /// or the key is at hardened account depth (depth 3), or `nil` when imported from a non-account depth.
    public func inferredAccountDerivationPath(for network: AppNetwork) -> String? {
        if let keyOrigin,
           keyOrigin.hasPrefix("["),
           keyOrigin.hasSuffix("]")
        {
            let inner = keyOrigin.dropFirst().dropLast()
            if let slash = inner.firstIndex(of: "/") {
                let pathBody = String(inner[inner.index(after: slash)...])
                if !pathBody.isEmpty {
                    return "m/\(pathBody)"
                }
            }
        }
        let hardenedMask: UInt32 = 0x8000_0000
        guard keyDepth == 3, (childNumber & hardenedMask) != 0 else {
            return nil
        }
        let accountIndex = childNumber & ~hardenedMask
        return scriptType.accountDerivationPath(for: network, account: accountIndex)
    }

    /// Human-readable derivation path for the account (used in Wallet Info and Watch-Only Keys).
    public func derivationPathLabel(for network: AppNetwork) -> String {
        inferredAccountDerivationPath(for: network) ?? "\(keyPrefix) (depth \(keyDepth))"
    }

    /// Human-readable derivation path for a specific derived address index.
    public func addressDerivationPath(
        for network: AppNetwork,
        chain: WalletAddressChain,
        index: UInt32
    ) -> String {
        if let accountPath = inferredAccountDerivationPath(for: network) {
            return WalletAddressItem.bip84DerivationPath(accountPath: accountPath, chain: chain, index: index)
        }
        return "\(keyPrefix)/\(chain.bip44ChainIndex)/\(index)"
    }
}

/// Non-secret metadata for a Bitcoin wallet stored on this device.
///
/// For signing wallets (`.seed` and `.singleKey`), secret material lives strictly in the
/// device Keychain under `secretKeychainAccount`. Watch-only wallets (`.watchOnly`) store
/// zero secrets in Keychain and keep only their public `watchOnly` configuration here.
public struct WalletProfile: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    /// Keychain account identifier within `com.artsabintsev.breaker.seed` for signing wallets.
    /// Empty string for watch-only wallets (which never store Keychain items).
    public let keychainAccount: String
    /// Legacy convenience flag (`true` only for `.singleKey` WIF wallets). Prefer `kind`.
    public let isImportedKey: Bool
    public let hasPassphrase: Bool
    public let kind: WalletKind
    public let watchOnly: WatchOnlyWalletConfig?
    /// Persisted script standard for `.seed` wallets (defaults to `.bip84NativeSegwit` on decode).
    private let seedScriptType: WatchOnlyScriptType
    /// Persisted BIP32 hardened account index (`m/purpose'/coin'/account'`) for `.seed` wallets (defaults to `0`).
    public let accountIndex: UInt32
    /// Non-secret fingerprint derived from the wallet's first address to detect duplicates.
    public var fingerprint: String?
    /// `true` once the user has explicitly completed backup verification (e.g. `BackupQuiz`)
    /// for this signing wallet. Watch-only wallets carry no secrets and default to `false`.
    public var isBackupVerified: Bool
    public let createdAt: Date

    /// Legacy Keychain account name used by single-wallet Breaker builds.
    public static let legacyKeychainAccount = "primary-bip39-seed"

    /// Maximum display length for a wallet name.
    public static let maximumNameLength = 40

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case keychainAccount
        case isImportedKey
        case hasPassphrase
        case kind
        case watchOnly
        case scriptType
        case accountIndex
        case fingerprint
        case isBackupVerified
        case createdAt
    }

    /// Initializer for signing wallets (seed or imported WIF) preserving full source compatibility.
    public init(
        id: UUID = UUID(),
        name: String,
        keychainAccount: String,
        isImportedKey: Bool,
        hasPassphrase: Bool,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        accountIndex: UInt32 = 0,
        fingerprint: String? = nil,
        isBackupVerified: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.keychainAccount = keychainAccount
        self.isImportedKey = isImportedKey
        self.hasPassphrase = isImportedKey ? false : hasPassphrase
        self.kind = isImportedKey ? .singleKey : .seed
        self.watchOnly = nil
        self.seedScriptType = isImportedKey ? .bip84NativeSegwit : scriptType
        self.accountIndex = isImportedKey ? 0 : accountIndex
        self.fingerprint = fingerprint
        self.isBackupVerified = isBackupVerified
        self.createdAt = createdAt
    }

    /// Initializer for watch-only wallets (zero Keychain account).
    public init(
        id: UUID = UUID(),
        name: String,
        watchOnly: WatchOnlyWalletConfig,
        fingerprint: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.keychainAccount = ""
        self.isImportedKey = false
        self.hasPassphrase = false
        self.kind = .watchOnly
        self.watchOnly = watchOnly
        self.seedScriptType = watchOnly.scriptType
        self.accountIndex = 0
        self.fingerprint = fingerprint
        self.isBackupVerified = false
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        keychainAccount = try container.decodeIfPresent(String.self, forKey: .keychainAccount) ?? ""
        let decodedImportedKey = try container.decodeIfPresent(Bool.self, forKey: .isImportedKey) ?? false
        let decodedPassphrase = try container.decodeIfPresent(Bool.self, forKey: .hasPassphrase) ?? false
        let decodedWatchOnly = try container.decodeIfPresent(WatchOnlyWalletConfig.self, forKey: .watchOnly)
        let inferredKind: WalletKind = decodedWatchOnly != nil
            ? .watchOnly
            : (decodedImportedKey ? .singleKey : .seed)
        let resolvedKind = try container.decodeIfPresent(WalletKind.self, forKey: .kind) ?? inferredKind

        kind = resolvedKind
        watchOnly = resolvedKind == .watchOnly ? decodedWatchOnly : nil
        isImportedKey = resolvedKind == .singleKey
        hasPassphrase = resolvedKind == .seed ? decodedPassphrase : false
        let decodedScriptType = try container.decodeIfPresent(WatchOnlyScriptType.self, forKey: .scriptType)
        switch resolvedKind {
        case .seed:
            seedScriptType = decodedScriptType ?? .bip84NativeSegwit
            accountIndex = try container.decodeIfPresent(UInt32.self, forKey: .accountIndex) ?? 0
        case .watchOnly:
            seedScriptType = decodedWatchOnly?.scriptType ?? decodedScriptType ?? .bip84NativeSegwit
            accountIndex = 0
        case .singleKey:
            seedScriptType = .bip84NativeSegwit
            accountIndex = 0
        }
        fingerprint = try container.decodeIfPresent(String.self, forKey: .fingerprint)
        isBackupVerified = resolvedKind == .watchOnly
            ? false
            : (try container.decodeIfPresent(Bool.self, forKey: .isBackupVerified) ?? false)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(keychainAccount, forKey: .keychainAccount)
        try container.encode(isImportedKey, forKey: .isImportedKey)
        try container.encode(hasPassphrase, forKey: .hasPassphrase)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(watchOnly, forKey: .watchOnly)
        if kind == .seed {
            try container.encode(seedScriptType, forKey: .scriptType)
            if accountIndex > 0 {
                try container.encode(accountIndex, forKey: .accountIndex)
            }
        }
        try container.encodeIfPresent(fingerprint, forKey: .fingerprint)
        if isBackupVerified {
            try container.encode(isBackupVerified, forKey: .isBackupVerified)
        }
        try container.encode(createdAt, forKey: .createdAt)
    }

    /// `true` when this profile tracks a watch-only wallet with no Keychain secret.
    public var isWatchOnly: Bool { kind == .watchOnly }
    /// `true` when this profile represents a BIP39 recovery-phrase HD wallet.
    public var isSeedWallet: Bool { kind == .seed }
    /// Derived capability flags for this wallet's `kind`.
    public var capabilities: WalletCapabilities { WalletCapabilities(kind: kind) }

    /// Keychain account identifier when this wallet stores a private key in Keychain, or `nil` for watch-only wallets.
    public var secretKeychainAccount: String? {
        guard kind.storesSecretInKeychain, !keychainAccount.isEmpty else { return nil }
        return keychainAccount
    }

    /// Output script type for this wallet.
    public var scriptType: WatchOnlyScriptType {
        switch kind {
        case .watchOnly:
            return watchOnly?.scriptType ?? .bip84NativeSegwit
        case .seed:
            return seedScriptType
        case .singleKey:
            return .bip84NativeSegwit
        }
    }

    /// Non-default script badge label for `.seed` wallets (e.g. `"Taproot"`, `"Nested SegWit"`, `"Legacy"`),
    /// or `nil` for default BIP84 Native SegWit account 0 wallets to keep default UI uncluttered.
    public var nonDefaultSeedScriptLabel: String? {
        guard kind == .seed else { return nil }
        if seedScriptType != .bip84NativeSegwit && accountIndex > 0 {
            return "\(seedScriptType.shortName) #\(accountIndex)"
        }
        if seedScriptType != .bip84NativeSegwit {
            return seedScriptType.shortName
        }
        if accountIndex > 0 {
            return "Account #\(accountIndex)"
        }
        return nil
    }

    /// Deterministic per-wallet Keychain account identifier derived from its `UUID`.
    public static func keychainAccount(for id: UUID) -> String {
        "wallet-\(id.uuidString.lowercased())"
    }

    /// Trims surrounding whitespace and caps `raw` to `maximumNameLength`, returning `fallback` if empty.
    public static func normalizedName(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        return String(trimmed.prefix(maximumNameLength))
    }

    /// Generates a unique default wallet name that does not collide with `existingNames` (case-insensitive).
    public static func defaultName(existingNames: [String], kind: WalletKind) -> String {
        let existing = Set(existingNames.map { $0.lowercased() })
        if existing.isEmpty {
            return kind.defaultFirstWalletName
        }
        let base: String
        switch kind {
        case .seed:
            base = "Wallet"
        case .singleKey:
            base = "Imported Key"
        case .watchOnly:
            base = "Watch-Only"
        }
        var index = max(2, existingNames.count + 1)
        while existing.contains("\(base) \(index)".lowercased()) {
            index += 1
        }
        return "\(base) \(index)"
    }

    /// Legacy convenience overload selecting `.singleKey` vs `.seed` from `isImportedKey`.
    public static func defaultName(existingNames: [String], isImportedKey: Bool) -> String {
        defaultName(existingNames: existingNames, kind: isImportedKey ? .singleKey : .seed)
    }

    /// Full human-readable wallet type label shown in Wallet Info and confirmation screens.
    public var typeLabel: String {
        switch kind {
        case .seed:
            let base = hasPassphrase ? "Recovery Phrase + Passphrase" : "Recovery Phrase"
            if let badge = nonDefaultSeedScriptLabel {
                return "\(base) \u{00B7} \(badge)"
            }
            return base
        case .singleKey:
            return "Single Private Key"
        case .watchOnly:
            if let config = watchOnly {
                return "Watch-Only \u{00B7} \(config.scriptType.shortName)"
            }
            return "Watch-Only"
        }
    }

    /// Concise wallet type label for compact badges and list subtitles.
    public var shortTypeLabel: String {
        switch kind {
        case .seed:
            return hasPassphrase ? "Seed + Passphrase" : "Seed"
        case .singleKey:
            return "Single Key"
        case .watchOnly:
            return "Watch-Only"
        }
    }
}
