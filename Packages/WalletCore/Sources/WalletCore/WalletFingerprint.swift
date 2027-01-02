import Foundation

/// Public, non-secret wallet identifier derived from the wallet's first receive address.
///
/// Used locally to detect duplicate wallet imports and key per-wallet scan caches.
/// Never includes a seed, passphrase, or private key.
///
/// Compatibility note: `firstAddress` is lowercased before hashing to preserve stable fingerprints
/// across existing persisted wallet profiles (Bech32/Bech32m addresses are case-insensitive; while
/// Base58 BIP44/BIP49 watch-only addresses are case-sensitive, lowercasing preserves backward
/// compatibility with negligible collision risk over 160-bit script hashes).
public enum WalletFingerprint {
    public static func recordName(firstAddress: String) -> String {
        let material = firstAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = PureSHA256.hash(Array(material.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "wallet-\(hex)"
    }
}
