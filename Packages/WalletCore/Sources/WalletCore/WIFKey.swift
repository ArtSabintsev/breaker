import Foundation

/// Wallet Import Format (WIF) private keys.
///
/// Supports **compressed** native SegWit keys for Mainnet (`K…`/`L…`) and test networks (`c…`).
/// Uncompressed keys and mismatched network keys are rejected. Error messages never echo key material.
public enum WIFKey {
    /// Bitcoin network class encoded in a WIF version byte (`0x80` mainnet vs `0xef` test).
    public enum NetworkKind: Equatable, Sendable {
        /// Bitcoin Mainnet (`0x80`).
        case mainnet
        /// Bitcoin test networks: Testnet4 / Signet (`0xef`).
        case test
    }

    /// Decoded WIF private key metadata and 32-byte secp256k1 scalar with redacted string/mirror output.
    public struct Decoded: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        /// Network encoded by the WIF version byte.
        public let network: NetworkKind
        /// `true` when the trailing `0x01` compressed-pubkey flag byte is present.
        public let compressed: Bool
        /// 32-byte secret scalar. Kept internal to WalletCore callers that must hand it to BDK;
        /// string conversions are fully redacted.
        public let secretBytes: [UInt8]

        /// Redacted summary string that never exposes `secretBytes`.
        public var description: String {
            "WIFKey.Decoded(network: \(network), compressed: \(compressed), secretBytes: <REDACTED>)"
        }

        /// Redacted debug summary string matching `description`.
        public var debugDescription: String { description }

        /// Redacted reflection mirror preventing scalar leakage via `dump()` or debuggers.
        public var customMirror: Mirror {
            Mirror(
                self,
                children: [
                    "network": network,
                    "compressed": compressed,
                    "secretBytes": "<REDACTED>",
                ],
                displayStyle: .struct
            )
        }
    }

    /// Typed validation errors returned when decoding or checking a WIF private key.
    public enum ValidationError: Error, Equatable, LocalizedError {
        /// Input was empty or whitespace-only.
        case empty
        /// Input failed length, Base58 alphabet, or version-byte checks.
        case invalidFormat
        /// Base58Check 4-byte double-SHA256 checksum mismatch.
        case invalidChecksum
        /// Mainnet WIF was supplied while targeting a test network.
        case mainnetKeyRejected
        /// Test-network WIF was supplied while targeting Mainnet.
        case testnetKeyRejected
        /// Uncompressed 33-byte WIF was supplied (Breaker requires compressed Native SegWit keys).
        case uncompressedKeyRejected
        /// Decoded 32-byte scalar was zero or `>= secp256k1` curve order `n`.
        case invalidSecret

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "Paste or type the private key."
            case .invalidFormat:
                return "That doesn't look like a private key. Copy the whole key and try again."
            case .invalidChecksum:
                return "This private key has a typo — at least one character is wrong."
            case .mainnetKeyRejected:
                return "This is a Mainnet private key, but the wallet is currently on a test network. Switch to Mainnet to import it."
            case .testnetKeyRejected:
                return "This is a test-network private key, but the wallet is currently on Mainnet. Switch to Testnet4 or Signet to import it."
            case .uncompressedKeyRejected:
                return "This wallet only accepts compressed private keys (K/L on Mainnet, c on test networks)."
            case .invalidSecret:
                return "This private key isn't a valid Bitcoin key."
            }
        }
    }

    /// Test-network WIF version byte.
    public static let testnetVersion: UInt8 = 0xef
    /// Mainnet WIF version byte.
    public static let mainnetVersion: UInt8 = 0x80

    /// Validates a compressed WIF string for the given network.
    public static func validate(_ raw: String, for network: AppNetwork) throws -> String {
        let decoded = try decode(raw)
        if network.isTestNetwork {
            guard decoded.network == .test else {
                throw ValidationError.mainnetKeyRejected
            }
        } else {
            guard decoded.network == .mainnet else {
                throw ValidationError.testnetKeyRejected
            }
        }
        guard decoded.compressed else {
            throw ValidationError.uncompressedKeyRejected
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validates a compressed test-network WIF string (legacy convenience overload).
    public static func validate(_ raw: String) throws -> String {
        try validate(raw, for: .testnet4)
    }

    /// Decodes a Base58Check WIF string, verifying checksum, version byte, compression flag,
    /// and secp256k1 scalar range (`1 ..< n`).
    public static func decode(_ raw: String) throws -> Decoded {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ValidationError.empty }
        guard trimmed.count >= 51 && trimmed.count <= 52 else {
            throw ValidationError.invalidFormat
        }
        guard let payload = Base58Check.decode(trimmed) else {
            // Distinguish checksum failures from alphabet failures when possible.
            if Base58Check.decodeRaw(trimmed) != nil {
                throw ValidationError.invalidChecksum
            }
            throw ValidationError.invalidFormat
        }

        let network: NetworkKind
        switch payload.first {
        case mainnetVersion:
            network = .mainnet
        case testnetVersion:
            network = .test
        default:
            throw ValidationError.invalidFormat
        }

        let compressed: Bool
        let secret: [UInt8]
        if payload.count == 34, payload.last == 0x01 {
            compressed = true
            secret = Array(payload[1..<33])
        } else if payload.count == 33 {
            compressed = false
            secret = Array(payload[1..<33])
        } else {
            throw ValidationError.invalidFormat
        }

        guard secret.count == 32, isValidSecret(secret) else {
            throw ValidationError.invalidSecret
        }

        return Decoded(network: network, compressed: compressed, secretBytes: secret)
    }

    /// Encodes a compressed test-network WIF. Used only by tests with public vectors.
    static func encodeCompressedTestnet(secret: [UInt8]) -> String {
        Base58Check.encode([testnetVersion] + secret + [0x01])
    }

    /// secp256k1 order `n`. Secret must be in `1 ..< n`.
    private static let curveOrder: [UInt8] = [
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe,
        0xba, 0xae, 0xdc, 0xe6, 0xaf, 0x48, 0xa0, 0x3b,
        0xbf, 0xd2, 0x5e, 0x8c, 0xd0, 0x36, 0x41, 0x41,
    ]

    private static func isValidSecret(_ secret: [UInt8]) -> Bool {
        guard secret.count == 32 else { return false }
        if secret.allSatisfy({ $0 == 0 }) { return false }
        return compare(secret, curveOrder) < 0
    }

    private static func compare(_ lhs: [UInt8], _ rhs: [UInt8]) -> Int {
        for i in 0..<min(lhs.count, rhs.count) {
            if lhs[i] < rhs[i] { return -1 }
            if lhs[i] > rhs[i] { return 1 }
        }
        return 0
    }
}
