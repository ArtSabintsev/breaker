import Foundation

/// Output script standard used to derive addresses from an HD seed or extended public key.
public enum WatchOnlyScriptType: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    /// BIP84 Native SegWit (`wpkh`), `bc1q…` / `tb1q…`.
    case bip84NativeSegwit = "bip84"
    /// BIP86 Taproot (`tr`), `bc1p…` / `tb1p…`.
    case bip86Taproot = "bip86"
    /// BIP49 Nested SegWit (`sh(wpkh)`), `3…` / `2…`.
    case bip49NestedSegwit = "bip49"
    /// BIP44 Legacy (`pkh`), `1…` / `m…`/`n…`.
    case bip44Legacy = "bip44"

    /// Stable identifier matching `rawValue`.
    public var id: String { rawValue }

    /// Script standards offered when creating a brand-new wallet (modern formats only: BIP84 & BIP86).
    public static let modernCreationTypes: [WatchOnlyScriptType] = [
        .bip84NativeSegwit,
        .bip86Taproot,
    ]

    /// Canonical order used when auto-probing an imported BIP39 recovery phrase across script types.
    public static let seedRecoveryProbeOrder: [WatchOnlyScriptType] = [
        .bip84NativeSegwit,
        .bip86Taproot,
        .bip49NestedSegwit,
        .bip44Legacy,
    ]

    /// `true` when this script standard is modern enough to offer in Create New Wallet (`BIP84` or `BIP86`).
    public var isModernCreationOption: Bool {
        switch self {
        case .bip84NativeSegwit, .bip86Taproot:
            return true
        case .bip49NestedSegwit, .bip44Legacy:
            return false
        }
    }

    /// BIP purpose number (`84`, `86`, `49`, or `44`).
    public var purpose: UInt32 {
        switch self {
        case .bip84NativeSegwit: return 84
        case .bip86Taproot: return 86
        case .bip49NestedSegwit: return 49
        case .bip44Legacy: return 44
        }
    }

    /// Short BIP standard identifier (`"BIP84"`, `"BIP86"`, `"BIP49"`, or `"BIP44"`).
    public var bipLabel: String {
        switch self {
        case .bip84NativeSegwit: return "BIP84"
        case .bip86Taproot: return "BIP86"
        case .bip49NestedSegwit: return "BIP49"
        case .bip44Legacy: return "BIP44"
        }
    }

    /// Short human-readable script name (`"Native SegWit"`, `"Taproot"`, `"Nested SegWit"`, or `"Legacy"`).
    public var shortName: String {
        switch self {
        case .bip84NativeSegwit: return "Native SegWit"
        case .bip86Taproot: return "Taproot"
        case .bip49NestedSegwit: return "Nested SegWit"
        case .bip44Legacy: return "Legacy"
        }
    }

    /// Combined script and BIP label (e.g. `"Native SegWit (BIP84)"`, `"Taproot (BIP86)"`).
    public var displayName: String {
        "\(shortName) (\(bipLabel))"
    }

    /// Example address prefix string for `network` (e.g. `"bc1q…"`, `"bc1p…"`).
    public func addressPrefixHint(for network: AppNetwork) -> String {
        switch self {
        case .bip84NativeSegwit:
            return network.isTestNetwork ? "tb1q\u{2026}" : "bc1q\u{2026}"
        case .bip86Taproot:
            return network.isTestNetwork ? "tb1p\u{2026}" : "bc1p\u{2026}"
        case .bip49NestedSegwit:
            return network.isTestNetwork ? "2\u{2026}" : "3\u{2026}"
        case .bip44Legacy:
            return network.isTestNetwork ? "m\u{2026} / n\u{2026}" : "1\u{2026}"
        }
    }

    /// Compact address prefix token without ellipsis (`"bc1q"`, `"bc1p"`, `"3"`, `"1"`, etc.).
    public func shortPrefixToken(for network: AppNetwork) -> String {
        switch self {
        case .bip84NativeSegwit:
            return network.isTestNetwork ? "tb1q" : "bc1q"
        case .bip86Taproot:
            return network.isTestNetwork ? "tb1p" : "bc1p"
        case .bip49NestedSegwit:
            return network.isTestNetwork ? "2" : "3"
        case .bip44Legacy:
            return network.isTestNetwork ? "m/n" : "1"
        }
    }

    /// Standard hardened account derivation path (`m/<purpose>'/<coinType>'/<account>'`).
    public func accountDerivationPath(for network: AppNetwork, account: UInt32 = 0) -> String {
        let coinType: UInt32 = network.isTestNetwork ? 1 : 0
        return "m/\(purpose)'/\(coinType)'/\(account)'"
    }

    /// Wraps a key expression (such as `xpub.../0/*` or `[fp/86'/0'/0']xpub.../<0;1>/*`) in this
    /// script standard's output descriptor wrapper (`wpkh`, `tr`, `sh(wpkh)`, or `pkh`).
    public func descriptorExpression(forKeyExpression keyExpression: String) -> String {
        switch self {
        case .bip84NativeSegwit:
            return "wpkh(\(keyExpression))"
        case .bip86Taproot:
            return "tr(\(keyExpression))"
        case .bip49NestedSegwit:
            return "sh(wpkh(\(keyExpression)))"
        case .bip44Legacy:
            return "pkh(\(keyExpression))"
        }
    }

    /// Canonical external (receive) output descriptor string for a BIP32 `xpub`/`tpub`.
    public func externalDescriptor(bip32PublicKey: String) -> String {
        descriptor(bip32PublicKey: bip32PublicKey, chainIndex: 0)
    }

    /// Canonical internal (change) output descriptor string for a BIP32 `xpub`/`tpub`.
    public func internalDescriptor(bip32PublicKey: String) -> String {
        descriptor(bip32PublicKey: bip32PublicKey, chainIndex: 1)
    }

    /// Canonical BIP-389 multipath public output descriptor body (`<0;1>/*`), optionally prefixed
    /// with a BIP-380 key origin (e.g. `"[73c5da0a/86'/0'/0']"`).
    public func multipathDescriptorBody(bip32PublicKey: String, keyOrigin: String? = nil) -> String {
        let originPrefix = keyOrigin ?? ""
        return descriptorExpression(forKeyExpression: "\(originPrefix)\(bip32PublicKey)/<0;1>/*")
    }

    /// Maximum satisfaction weight units added per signed input on top of an empty unsigned input
    /// (41 non-witness bytes = 164 WU), matching BDK's `max_weight_to_satisfy`:
    /// - BIP84 (P2WPKH): `108 WU` witness
    /// - BIP86 (P2TR key-path): `66 WU` witness (`1` stack count + `1` len + `64` Schnorr sig)
    /// - BIP49 (P2SH-P2WPKH): `200 WU` (`108` witness + `23 * 4 = 92` scriptSig)
    /// - BIP44 (P2PKH): `428 WU` (`107 * 4` non-witness scriptSig)
    public var inputSatisfactionWeightUnits: UInt64 {
        switch self {
        case .bip84NativeSegwit: return 108
        case .bip86Taproot: return 66
        case .bip49NestedSegwit: return 200
        case .bip44Legacy: return 428
        }
    }

    /// SegWit marker + flag overhead (`2 WU` for SegWit/Taproot spends, `0 WU` for Legacy P2PKH).
    public var segwitMarkerAndFlagWeightUnits: UInt64 {
        switch self {
        case .bip84NativeSegwit, .bip86Taproot, .bip49NestedSegwit:
            return 2
        case .bip44Legacy:
            return 0
        }
    }

    /// Total signed weight units of a single input (`164 WU` non-witness base + satisfaction WU).
    public var signedInputWeightUnits: UInt64 {
        164 + inputSatisfactionWeightUnits
    }

    /// Serialized change output size in virtual bytes (`31` P2WPKH, `43` P2TR, `32` P2SH, `34` P2PKH).
    public var changeOutputVBytes: UInt64 {
        switch self {
        case .bip84NativeSegwit: return 31
        case .bip86Taproot: return 43
        case .bip49NestedSegwit: return 32
        case .bip44Legacy: return 34
        }
    }

    /// Standard dust relay threshold in satoshis for a change output of this script type at 3 sat/vB.
    public var dustThresholdSatoshis: UInt64 {
        switch self {
        case .bip84NativeSegwit: return 294
        case .bip86Taproot: return 330
        case .bip49NestedSegwit: return 540
        case .bip44Legacy: return 546
        }
    }

    /// Computes overflow-safe estimated signed transaction weight units from an unsigned PSBT
    /// transaction's base weight and input count. Returns `nil` on integer overflow.
    public func estimatedSignedTransactionWeightUnits(
        unsignedTxWeight: UInt64,
        inputCount: UInt64
    ) -> UInt64? {
        let (satisfactionWU, satOverflow) = inputCount.multipliedReportingOverflow(by: inputSatisfactionWeightUnits)
        guard !satOverflow else { return nil }
        let markerWU: UInt64 = inputCount > 0 ? segwitMarkerAndFlagWeightUnits : 0
        let (weightWithMarker, markerOverflow) = unsignedTxWeight.addingReportingOverflow(markerWU)
        guard !markerOverflow else { return nil }
        let (totalWeight, totalOverflow) = weightWithMarker.addingReportingOverflow(satisfactionWU)
        guard !totalOverflow else { return nil }
        return totalWeight
    }

    private func descriptor(bip32PublicKey: String, chainIndex: UInt32) -> String {
        descriptorExpression(forKeyExpression: "\(bip32PublicKey)/\(chainIndex)/*")
    }
}

/// Alias emphasizing that script standards apply to both signing seed wallets and watch-only wallets.
public typealias WalletScriptType = WatchOnlyScriptType

/// BIP32 / SLIP-132 extended **public** keys.
///
/// Supports single-signature extended public keys for both export and watch-only import:
/// - Mainnet: `xpub` (script selectable), `ypub` (BIP49 `sh(wpkh)`), `zpub` (BIP84 `wpkh`)
/// - Test networks: `tpub` (script selectable), `upub` (BIP49 `sh(wpkh)`), `vpub` (BIP84 `wpkh`)
///
/// Extended private keys (`xprv`/`yprv`/`zprv`/`tprv`/`uprv`/`vprv`) and forged private scalars
/// are always rejected.
public enum ExtendedPublicKey {
    /// Version-byte encoding family of a parsed extended public key.
    public enum Encoding: String, Equatable, Hashable, Codable, Sendable {
        /// BIP32 `xpub` (mainnet) or `tpub` (test networks).
        case bip32
        /// SLIP-132 `ypub` (mainnet BIP49) or `upub` (test-network BIP49).
        case slip132NestedSegwit
        /// SLIP-132 `zpub` (mainnet BIP84) or `vpub` (test-network BIP84).
        case slip132NativeSegwit
    }

    /// Typed errors thrown while parsing or validating an extended public key.
    public enum ValidationError: Error, Equatable, LocalizedError {
        /// Input was empty or whitespace-only.
        case empty
        /// Input failed length or Base58 alphabet checks.
        case invalidFormat
        /// Base58Check 4-byte checksum mismatch.
        case invalidChecksum
        /// Input was an extended private key (`xprv`/`tprv`/etc.) or carried a `0x00` private scalar byte.
        case privateKeyRejected
        /// Version bytes did not match any supported single-signature public key standard.
        case unsupportedVersion
        /// Key payload violated BIP32 structural or secp256k1 x-coordinate bounds.
        case invalidKeyData
        /// Mainnet public key was provided while targeting a test network.
        case mainnetKeyRejected
        /// Test-network public key was provided while targeting Mainnet.
        case testnetKeyRejected
        /// Explicit `scriptType` conflicted with the script fixed by a SLIP-132 version prefix.
        case scriptTypeMismatch(expected: WatchOnlyScriptType, provided: WatchOnlyScriptType)

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "No extended public key was provided."
            case .invalidFormat:
                return "That doesn't look like an extended public key."
            case .invalidChecksum:
                return "This extended public key has a typo — at least one character is wrong."
            case .privateKeyRejected:
                return "That is a private key. Watch-only wallets only accept public keys (xpub, ypub, zpub)."
            case .unsupportedVersion:
                return "This extended key format isn't supported. Use a single-sig xpub, ypub, or zpub (or tpub, upub, vpub on test networks)."
            case .invalidKeyData:
                return "This extended public key contains invalid BIP32 key data."
            case .mainnetKeyRejected:
                return "This is a Mainnet extended public key, but the wallet is currently on a test network."
            case .testnetKeyRejected:
                return "This is a test-network extended public key, but the wallet is currently on Mainnet."
            case .scriptTypeMismatch(let expected, _):
                return "This key format fixes the address type to \(expected.displayName)."
            }
        }
    }

    /// Decoded BIP32/SLIP-132 extended public key header and 78-byte payload.
    public struct Parsed: Equatable, Hashable, Sendable {
        /// Encoding format identified by the 4-byte version header.
        public let encoding: Encoding
        /// `true` when the key belongs to Bitcoin test networks (`tpub`/`upub`/`vpub`).
        public let isTestNetwork: Bool
        /// BIP32 derivation depth byte (`0` for master, `3` for standard account keys).
        public let depth: UInt8
        /// Lowercase 8-character hex parent fingerprint.
        public let parentFingerprintHex: String
        /// BIP32 child index (bit 31 set for hardened derivation).
        public let childNumber: UInt32
        /// Raw 78-byte extended key payload (excluding the 4-byte checksum).
        public let payload: [UInt8]
        /// Trimmed original Base58Check key string supplied by the caller.
        public let original: String

        /// Leading 4-character prefix of `original` (e.g. `"xpub"`, `"zpub"`).
        public var prefix: String {
            String(original.prefix(4))
        }

        /// Script type fixed by SLIP-132 version bytes, or `nil` for standard BIP32 `xpub`/`tpub`
        /// where the caller/user should explicitly select the script type.
        public var impliedScriptType: WatchOnlyScriptType? {
            switch encoding {
            case .bip32:
                return nil
            case .slip132NestedSegwit:
                return .bip49NestedSegwit
            case .slip132NativeSegwit:
                return .bip84NativeSegwit
            }
        }

        /// Recommended default script type (`BIP84 Native SegWit` for `xpub`/`tpub`/`zpub`/`vpub`,
        /// `BIP49 Nested SegWit` for `ypub`/`upub`).
        public var defaultScriptType: WatchOnlyScriptType {
            impliedScriptType ?? .bip84NativeSegwit
        }

        /// `true` for `xpub`/`tpub` where the script type cannot be inferred solely from version bytes.
        public var requiresScriptTypeChoice: Bool {
            impliedScriptType == nil
        }

        /// Canonical BIP32 `xpub` (mainnet) or `tpub` (test networks) encoding of this key.
        public var bip32PublicKey: String {
            let version = isTestNetwork ? ExtendedPublicKey.tpubVersion : ExtendedPublicKey.xpubVersion
            return ExtendedPublicKey.encode(payload: payload, version: version)
        }

        /// Returns `true` when this key's network class matches `network`.
        public func isCompatible(with network: AppNetwork) -> Bool {
            network.isTestNetwork == isTestNetwork
        }

        /// Resolves the final script type, enforcing SLIP-132 implied types strictly when present.
        public func resolvedScriptType(requested: WatchOnlyScriptType?) throws -> WatchOnlyScriptType {
            if let implied = impliedScriptType {
                if let requested, requested != implied {
                    throw ValidationError.scriptTypeMismatch(expected: implied, provided: requested)
                }
                return implied
            }
            return requested ?? .bip84NativeSegwit
        }
    }

    /// Network-validated extended public key paired with an unambiguous script type and descriptors.
    public struct Validated: Equatable, Hashable, Sendable {
        /// Underlying parsed extended public key metadata.
        public let parsed: Parsed
        /// Resolved output script type (`bip84NativeSegwit`, `bip86Taproot`, `bip49NestedSegwit`, or `bip44Legacy`).
        public let scriptType: WatchOnlyScriptType
        /// Target Bitcoin network against which this key was validated.
        public let network: AppNetwork

        /// Original user-provided extended public key string.
        public var original: String { parsed.original }
        /// Canonical BIP32 `xpub`/`tpub` string used for BDK descriptor derivation.
        public var bip32PublicKey: String { parsed.bip32PublicKey }
        /// External (receive) BDK output descriptor string.
        public var externalDescriptor: String { scriptType.externalDescriptor(bip32PublicKey: bip32PublicKey) }
        /// Internal (change) BDK output descriptor string.
        public var internalDescriptor: String { scriptType.internalDescriptor(bip32PublicKey: bip32PublicKey) }

        /// Builds a persistable `WatchOnlyWalletConfig` from this validated key.
        public func watchOnlyConfig() -> WatchOnlyWalletConfig {
            WatchOnlyWalletConfig(validated: self)
        }
    }

    /// BIP32 mainnet public version bytes (`xpub`).
    public static let xpubVersion: [UInt8] = [0x04, 0x88, 0xb2, 0x1e]
    /// BIP32 test-network public version bytes (`tpub`).
    public static let tpubVersion: [UInt8] = [0x04, 0x35, 0x87, 0xcf]
    /// SLIP-132 mainnet BIP49 Nested SegWit public version bytes (`ypub`).
    public static let ypubVersion: [UInt8] = [0x04, 0x9d, 0x7c, 0xb2]
    /// SLIP-132 test-network BIP49 Nested SegWit public version bytes (`upub`).
    public static let upubVersion: [UInt8] = [0x04, 0x4a, 0x52, 0x62]
    /// SLIP-132 mainnet BIP84 Native SegWit public version bytes (`zpub`).
    public static let zpubVersion: [UInt8] = [0x04, 0xb2, 0x47, 0x46]
    /// SLIP-132 test-network BIP84 Native SegWit public version bytes (`vpub`).
    public static let vpubVersion: [UInt8] = [0x04, 0x5f, 0x1c, 0xf6]

    private static let privateVersions: [[UInt8]] = [
        [0x04, 0x88, 0xad, 0xe4], // xprv
        [0x04, 0x35, 0x83, 0x94], // tprv
        [0x04, 0xb2, 0x43, 0x0c], // zprv
        [0x04, 0x5f, 0x18, 0xbc], // vprv
        [0x04, 0x9d, 0x78, 0x78], // yprv
        [0x04, 0x4a, 0x4e, 0x28], // uprv
        [0x02, 0x95, 0xb0, 0x05], // Yprv (multisig)
        [0x02, 0x42, 0x85, 0xb5], // Uprv (multisig)
        [0x02, 0xaa, 0x7a, 0x99], // Zprv (multisig)
        [0x02, 0x57, 0x50, 0x48], // Vprv (multisig)
    ]

    /// secp256k1 field prime p = 2^256 - 2^32 - 977.
    private static let secp256k1FieldPrime: [UInt8] = [
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xfe, 0xff, 0xff, 0xfc, 0x2f,
    ]

    /// Parses and validates a Base58Check BIP32/SLIP-132 extended public key, rejecting private
    /// keys, forged `0x00` scalar payloads, bad checksums, and invalid BIP32 metadata.
    public static func parse(_ raw: String) throws -> Parsed {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ValidationError.empty }

        let loweredPrefix = String(trimmed.prefix(4)).lowercased()
        if ["xprv", "tprv", "zprv", "vprv", "yprv", "uprv"].contains(loweredPrefix) {
            throw ValidationError.privateKeyRejected
        }

        // Valid 82-byte Base58Check extended keys are always 111–112 characters. Bound length
        // before O(N²) Base58 decoding so oversized untrusted inputs cannot freeze the app.
        guard trimmed.count >= 100 && trimmed.count <= 120 else {
            throw ValidationError.invalidFormat
        }

        // Decode once and verify checksum directly to avoid redundant O(N²) decoding.
        guard let decoded = Base58Check.decodeRaw(trimmed), decoded.count == 82 else {
            throw ValidationError.invalidFormat
        }
        let payload = Array(decoded[0..<78])
        let checksum = Array(decoded[78..<82])
        let expectedChecksum = Array(PureSHA256.doubleHash(payload)[0..<4])
        guard checksum == expectedChecksum else {
            throw ValidationError.invalidChecksum
        }

        let version = Array(payload[0..<4])
        if privateVersions.contains(version) {
            throw ValidationError.privateKeyRejected
        }

        // Byte 45 is the first byte of the key data. Public keys are compressed
        // (0x02 or 0x03). 0x00 would be a private scalar wearing public version bytes.
        let keyPrefix = payload[45]
        if keyPrefix == 0x00 {
            throw ValidationError.privateKeyRejected
        }
        guard keyPrefix == 0x02 || keyPrefix == 0x03 else {
            throw ValidationError.invalidKeyData
        }

        let xCoord = Array(payload[46..<78])
        guard isValidFieldElement(xCoord) else {
            throw ValidationError.invalidKeyData
        }

        let depth = payload[4]
        let fingerprintBytes = Array(payload[5..<9])
        let childNumber = (UInt32(payload[9]) << 24)
            | (UInt32(payload[10]) << 16)
            | (UInt32(payload[11]) << 8)
            | UInt32(payload[12])

        // BIP32 invariant: master keys (depth 0) must have zero parent fingerprint and zero child number.
        if depth == 0 && (fingerprintBytes != [0, 0, 0, 0] || childNumber != 0) {
            throw ValidationError.invalidKeyData
        }

        let parentFingerprintHex = fingerprintBytes.map { String(format: "%02x", $0) }.joined()

        let encoding: Encoding
        let isTestNetwork: Bool
        switch version {
        case xpubVersion:
            encoding = .bip32
            isTestNetwork = false
        case tpubVersion:
            encoding = .bip32
            isTestNetwork = true
        case ypubVersion:
            encoding = .slip132NestedSegwit
            isTestNetwork = false
        case upubVersion:
            encoding = .slip132NestedSegwit
            isTestNetwork = true
        case zpubVersion:
            encoding = .slip132NativeSegwit
            isTestNetwork = false
        case vpubVersion:
            encoding = .slip132NativeSegwit
            isTestNetwork = true
        default:
            throw ValidationError.unsupportedVersion
        }

        return Parsed(
            encoding: encoding,
            isTestNetwork: isTestNetwork,
            depth: depth,
            parentFingerprintHex: parentFingerprintHex,
            childNumber: childNumber,
            payload: payload,
            original: trimmed
        )
    }

    /// Validates an extended public key against `network` and resolves its script type strictly.
    ///
    /// - For SLIP-132 keys (`zpub`/`vpub`, `ypub`/`upub`), passing `scriptType: nil` uses the
    ///   key's fixed script type; passing a conflicting `scriptType` throws `.scriptTypeMismatch`.
    /// - For standard BIP32 keys (`xpub`/`tpub`), passing `scriptType: nil` defaults to
    ///   `.bip84NativeSegwit`, or callers may explicitly pass `.bip84NativeSegwit`,
    ///   `.bip86Taproot`, `.bip49NestedSegwit`, or `.bip44Legacy`.
    public static func validate(
        _ raw: String,
        for network: AppNetwork,
        scriptType: WatchOnlyScriptType? = nil
    ) throws -> Validated {
        let parsed = try parse(raw)
        if network.isTestNetwork {
            guard parsed.isTestNetwork else {
                throw ValidationError.mainnetKeyRejected
            }
        } else {
            guard !parsed.isTestNetwork else {
                throw ValidationError.testnetKeyRejected
            }
        }
        let resolvedScriptType = try parsed.resolvedScriptType(requested: scriptType)
        return Validated(parsed: parsed, scriptType: resolvedScriptType, network: network)
    }

    /// Converts any supported public key into the matching SLIP-132 native-SegWit form (`zpub`/`vpub`).
    public static func slip132NativeSegwit(fromBIP32PublicKey raw: String) throws -> String {
        let parsed = try parse(raw)
        let version = parsed.isTestNetwork ? vpubVersion : zpubVersion
        return encode(payload: parsed.payload, version: version)
    }

    /// Converts any supported public key into the matching SLIP-132 nested-SegWit form (`ypub`/`upub`).
    public static func slip132NestedSegwit(fromBIP32PublicKey raw: String) throws -> String {
        let parsed = try parse(raw)
        let version = parsed.isTestNetwork ? upubVersion : ypubVersion
        return encode(payload: parsed.payload, version: version)
    }

    /// Converts any supported public key into BIP32 `xpub`/`tpub` form.
    public static func bip32PublicKey(from raw: String) throws -> String {
        let parsed = try parse(raw)
        return parsed.bip32PublicKey
    }

    /// Watch-only pair for a BIP84 account: BIP32 XPUB form and SLIP-132 ZPUB form.
    ///
    /// On test networks the strings start with `tpub` and `vpub`. Those are the
    /// test-network versions of XPUB and ZPUB.
    public static func watchOnlyPair(fromAccountPublicKey raw: String) throws -> (xpub: String, zpub: String) {
        let xpub = try bip32PublicKey(from: raw)
        let zpub = try slip132NativeSegwit(fromBIP32PublicKey: xpub)
        return (xpub, zpub)
    }

    fileprivate static func encode(payload: [UInt8], version: [UInt8]) -> String {
        var rewritten = payload
        rewritten.replaceSubrange(0..<4, with: version)
        return Base58Check.encode(rewritten)
    }

    /// Verifies `0 < x < secp256k1.p` as a fast pure-Swift sanity check on the serialized
    /// compressed public key's x-coordinate.
    ///
    /// Note: Full secp256k1 on-curve verification (checking that `x³ + 7` is a quadratic residue
    /// mod `p`) is enforced by `rust-secp256k1` via BDK when constructing descriptors in
    /// `BDKWalletEngine.buildWatchOnlyDescriptors` (`deriveAddress(index: 0)`).
    private static func isValidFieldElement(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 32 else { return false }
        if bytes.allSatisfy({ $0 == 0 }) { return false }
        for i in 0..<32 {
            if bytes[i] < secp256k1FieldPrime[i] { return true }
            if bytes[i] > secp256k1FieldPrime[i] { return false }
        }
        return false
    }
}
