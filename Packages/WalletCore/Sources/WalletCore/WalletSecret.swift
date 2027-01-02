import Foundation

/// A single imported WIF private key stored with the same care as a recovery phrase.
public struct WIFPayload: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Base58Check-encoded Wallet Import Format private key string.
    public let wif: String
    /// Whether the corresponding public key uses compressed 33-byte SEC encoding (always `true` for Breaker).
    public let compressed: Bool
    /// Timestamp when this private key was imported into the device Keychain.
    public let createdAt: Date

    /// Creates a WIF key payload for local Keychain persistence.
    public init(wif: String, compressed: Bool = true, createdAt: Date = Date()) {
        self.wif = wif
        self.compressed = compressed
        self.createdAt = createdAt
    }

    /// Redacted summary string that never exposes `wif`.
    public var description: String {
        "WIFPayload(compressed: \(compressed), wif: <REDACTED>)"
    }

    /// Redacted debug summary string matching `description`.
    public var debugDescription: String { description }

    /// Redacted reflection mirror so `dump()` and debug tooling never expose `wif`.
    public var customMirror: Mirror {
        Mirror(
            self,
            children: ["compressed": compressed, "wif": "<REDACTED>"],
            displayStyle: .struct
        )
    }
}

/// Secret material that can open this wallet: a BIP39 recovery phrase, or one imported WIF key.
///
/// An imported WIF is **not** a full seed backup. It can spend coins sent to that key's
/// address, but it cannot recreate a recovery-phrase wallet.
public enum WalletSecret: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// BIP39 recovery phrase with optional NFKD-normalized passphrase.
    case mnemonic(SeedPayload)
    /// Single imported compressed WIF private key.
    case importedWIF(WIFPayload)

    private enum CodingKeys: String, CodingKey {
        case kind
        case mnemonic
        case importedWIF
    }

    private enum Kind: String, Codable {
        case mnemonic
        case importedWIF
    }

    /// Decodes either the tagged `WalletSecret` envelope or a legacy bare `SeedPayload`.
    public init(from decoder: Decoder) throws {
        // New envelope format.
        if let container = try? decoder.container(keyedBy: CodingKeys.self),
           let kind = try? container.decode(Kind.self, forKey: .kind) {
            switch kind {
            case .mnemonic:
                self = .mnemonic(try container.decode(SeedPayload.self, forKey: .mnemonic))
            case .importedWIF:
                self = .importedWIF(try container.decode(WIFPayload.self, forKey: .importedWIF))
            }
            return
        }
        // Legacy Keychain payloads stored a bare `SeedPayload`.
        self = .mnemonic(try SeedPayload(from: decoder))
    }

    /// Encodes the secret inside a versioned `{ kind, mnemonic/importedWIF }` envelope.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .mnemonic(let payload):
            try container.encode(Kind.mnemonic, forKey: .kind)
            try container.encode(payload, forKey: .mnemonic)
        case .importedWIF(let payload):
            try container.encode(Kind.importedWIF, forKey: .kind)
            try container.encode(payload, forKey: .importedWIF)
        }
    }

    /// `true` when this secret is a single imported WIF private key rather than a BIP39 seed.
    public var isImportedWIF: Bool {
        if case .importedWIF = self { return true }
        return false
    }

    /// Underlying `SeedPayload` if `.mnemonic`, or `nil` for imported WIF wallets.
    public var mnemonicPayload: SeedPayload? {
        if case .mnemonic(let payload) = self { return payload }
        return nil
    }

    /// Underlying `WIFPayload` if `.importedWIF`, or `nil` for mnemonic wallets.
    public var wifPayload: WIFPayload? {
        if case .importedWIF(let payload) = self { return payload }
        return nil
    }

    /// `true` when this secret is a BIP39 mnemonic protected by a non-empty passphrase.
    public var hasPassphrase: Bool {
        mnemonicPayload?.hasPassphrase ?? false
    }

    /// Redacted summary string that never exposes private key or recovery words.
    public var description: String {
        switch self {
        case .mnemonic(let payload):
            return "WalletSecret.mnemonic(\(payload))"
        case .importedWIF(let payload):
            return "WalletSecret.importedWIF(\(payload))"
        }
    }

    /// Redacted debug summary string matching `description`.
    public var debugDescription: String { description }

    /// Redacted reflection mirror preventing secret leakage through `dump()` or debuggers.
    public var customMirror: Mirror {
        switch self {
        case .mnemonic(let payload):
            return Mirror(self, children: ["mnemonic": payload], displayStyle: .enum)
        case .importedWIF(let payload):
            return Mirror(self, children: ["importedWIF": payload], displayStyle: .enum)
        }
    }
}
