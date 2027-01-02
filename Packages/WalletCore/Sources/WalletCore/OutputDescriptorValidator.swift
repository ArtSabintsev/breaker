import Foundation

/// Pure-Swift validator and normalizer for standard single-signature **public** Bitcoin output
/// descriptors (`tr(...)`, `wpkh(...)`, `sh(wpkh(...))`, and `pkh(...)`), including BIP-380
/// checksum verification and BIP-389 multipath `<0;1>/*` expansion.
///
/// Security invariants:
/// - **Strictly public-only:** Rejects any extended private keys (`xprv`/`tprv`/`yprv`/`uprv`/
///   `zprv`/`vprv`), WIF private keys, raw hex private scalars, BIP39 mnemonics, and forged
///   `0x00`-prefix BIP32 payloads immediately.
/// - **Single-sig standard wrappers only:** Rejects multisig (`multi`/`sortedmulti`), `wsh`,
///   `combo`, Taproot script trees (`tr(KEY,{...})`), and post-xpub hardened derivation (`'`/`h`).
/// - **Strict network enforcement:** Mainnet `xpub`/`ypub`/`zpub` descriptors are refused on test
///   networks and `tpub`/`upub`/`vpub` descriptors are refused on Mainnet.
public enum OutputDescriptorValidator {
    /// Maximum accepted raw descriptor length before parsing to prevent CPU stalls on huge pastes.
    public static let maximumLength = 1024

    /// Typed errors thrown while parsing or validating a public output descriptor.
    public enum ValidationError: Error, Equatable, LocalizedError, Sendable {
        case empty
        case tooLong
        case privateKeyRejected
        case invalidChecksum
        case unsupportedDescriptor
        case invalidKeyOrigin
        case invalidDerivationPath
        case hardenedDerivationNotAllowed
        case invalidExtendedKey(ExtendedPublicKey.ValidationError)

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "No output descriptor was provided."
            case .tooLong:
                return "Input is too long to be a standard public output descriptor."
            case .privateKeyRejected:
                return "That descriptor contains private key material. Watch-only wallets only accept public descriptors."
            case .invalidChecksum:
                return "This output descriptor has an invalid checksum — check for a typo."
            case .unsupportedDescriptor:
                return "Only standard single-sig public descriptors are supported (tr, wpkh, sh(wpkh), or pkh)."
            case .invalidKeyOrigin:
                return "The key origin prefix ([fingerprint/path]) in this descriptor is malformed."
            case .invalidDerivationPath:
                return "The derivation path in this descriptor isn't supported. Use /<0;1>/* or /0/*."
            case .hardenedDerivationNotAllowed:
                return "Public descriptors cannot use hardened derivation steps after the extended public key."
            case .invalidExtendedKey(let keyError):
                return keyError.errorDescription
            }
        }
    }

    /// Validated public single-signature descriptor ready for BDK watch-only wallet construction.
    public struct Validated: Equatable, Hashable, Sendable {
        /// Output script standard identified by the descriptor wrapper.
        public let scriptType: WatchOnlyScriptType
        /// Target network against which the embedded public key was validated.
        public let network: AppNetwork
        /// Validated embedded extended public key.
        public let extendedKey: ExtendedPublicKey.Validated
        /// Optional validated BIP-380 key origin bracket (e.g. `"[73c5da0a/86'/0'/0']"`), normalized with `'`.
        public let keyOrigin: String?
        /// External (receive) single-chain descriptor string with freshly computed BIP-380 checksum.
        public let externalDescriptor: String
        /// Internal (change) single-chain descriptor string with freshly computed BIP-380 checksum.
        public let internalDescriptor: String
        /// Canonical BIP-389 multipath descriptor string (`.../<0;1>/*#checksum`).
        public let canonicalMultipathDescriptor: String
        /// `true` when the caller supplied an explicit multipath `<0;1>/*` expression.
        public let wasMultipath: Bool

        /// Builds a persistable `WatchOnlyWalletConfig` preserving both the embedded extended key
        /// metadata and the validated external/internal public descriptors.
        public func watchOnlyConfig() -> WatchOnlyWalletConfig {
            WatchOnlyWalletConfig(validatedDescriptor: self)
        }
    }

    // MARK: - Detection

    /// Lightweight check indicating whether `raw` looks like a Bitcoin output descriptor wrapper
    /// rather than a bare extended public key.
    public static func looksLikeDescriptor(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("(") else { return false }
        let lower = trimmed.lowercased()
        return lower.hasPrefix("tr(")
            || lower.hasPrefix("wpkh(")
            || lower.hasPrefix("sh(")
            || lower.hasPrefix("pkh(")
            || lower.hasPrefix("wsh(")
            || lower.hasPrefix("combo(")
            || lower.hasPrefix("pk(")
            || lower.hasPrefix("multi(")
            || lower.hasPrefix("sortedmulti(")
            || lower.hasPrefix("raw(")
            || lower.hasPrefix("addr(")
    }

    // MARK: - Validation

    /// Validates a single-sig public output descriptor for `network`, verifying any `#checksum`,
    /// rejecting all private key material, and splitting multipath `<0;1>/*` into external and
    /// internal descriptors.
    public static func validate(
        _ raw: String,
        for network: AppNetwork
    ) throws -> Validated {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ValidationError.empty
        }
        guard trimmed.count <= maximumLength else {
            throw ValidationError.tooLong
        }

        // Fast defense-in-depth private material rejection before any structural parsing.
        if containsPrivateMaterial(trimmed) {
            throw ValidationError.privateKeyRejected
        }

        // 1. Optional BIP-380 checksum verification (`body#8chars`).
        let body: String
        if let hashIndex = trimmed.firstIndex(of: "#") {
            let bodySlice = String(trimmed[..<hashIndex])
            let checksumSlice = String(trimmed[trimmed.index(after: hashIndex)...])
            // Reject multiple `#` characters or malformed checksum length.
            guard !checksumSlice.contains("#"), checksumSlice.count == 8 else {
                throw ValidationError.invalidChecksum
            }
            guard let expected = checksum(for: bodySlice), expected == checksumSlice else {
                throw ValidationError.invalidChecksum
            }
            body = bodySlice
        } else {
            body = trimmed
        }

        // 2. Reject whitespace inside descriptor body and unsupported script-tree/multisig syntax.
        guard !body.contains(where: { $0.isWhitespace }) else {
            throw ValidationError.unsupportedDescriptor
        }
        if body.contains("{") || body.contains("}") || body.contains(",") {
            throw ValidationError.unsupportedDescriptor
        }

        // 3. Parse standard single-sig wrapper strictly (case-sensitive per BIP-380).
        let scriptType: WatchOnlyScriptType
        let innerKeyExpr: String
        if body.hasPrefix("tr("), body.hasSuffix(")") {
            scriptType = .bip86Taproot
            innerKeyExpr = String(body.dropFirst(3).dropLast(1))
        } else if body.hasPrefix("wpkh("), body.hasSuffix(")") {
            scriptType = .bip84NativeSegwit
            innerKeyExpr = String(body.dropFirst(5).dropLast(1))
        } else if body.hasPrefix("sh(wpkh("), body.hasSuffix("))") {
            scriptType = .bip49NestedSegwit
            innerKeyExpr = String(body.dropFirst(8).dropLast(2))
        } else if body.hasPrefix("pkh("), body.hasSuffix(")") {
            scriptType = .bip44Legacy
            innerKeyExpr = String(body.dropFirst(4).dropLast(1))
        } else {
            throw ValidationError.unsupportedDescriptor
        }

        // Disallow any nested parentheses left inside the key expression.
        guard !innerKeyExpr.isEmpty,
              !innerKeyExpr.contains("("),
              !innerKeyExpr.contains(")")
        else {
            throw ValidationError.unsupportedDescriptor
        }

        // 4. Optional BIP-380 key origin: `[8-hex-fingerprint(/index['hH])*]`
        let normalizedKeyOrigin: String?
        let remainderAfterOrigin: Substring
        if innerKeyExpr.hasPrefix("[") {
            guard let closeBracket = innerKeyExpr.firstIndex(of: "]") else {
                throw ValidationError.invalidKeyOrigin
            }
            let originContent = String(innerKeyExpr[innerKeyExpr.index(after: innerKeyExpr.startIndex)..<closeBracket])
            normalizedKeyOrigin = try validateAndNormalizeKeyOrigin(originContent)
            remainderAfterOrigin = innerKeyExpr[innerKeyExpr.index(after: closeBracket)...]
        } else {
            guard !innerKeyExpr.contains("]") else {
                throw ValidationError.invalidKeyOrigin
            }
            normalizedKeyOrigin = nil
            remainderAfterOrigin = innerKeyExpr[...]
        }

        guard !remainderAfterOrigin.isEmpty else {
            throw ValidationError.unsupportedDescriptor
        }

        // 5. Split extended public key token from trailing derivation suffix.
        let keyToken: String
        let rawDerivationSuffix: String
        if let firstSlash = remainderAfterOrigin.firstIndex(of: "/") {
            keyToken = String(remainderAfterOrigin[..<firstSlash])
            rawDerivationSuffix = String(remainderAfterOrigin[firstSlash...])
        } else {
            keyToken = String(remainderAfterOrigin)
            rawDerivationSuffix = ""
        }

        // Explicitly check for private key prefixes on the key token itself.
        let loweredKeyPrefix = String(keyToken.prefix(4)).lowercased()
        if ["xprv", "tprv", "yprv", "uprv", "zprv", "vprv"].contains(loweredKeyPrefix) {
            throw ValidationError.privateKeyRejected
        }

        // Validate embedded extended public key against `network` and `scriptType`.
        let validatedKey: ExtendedPublicKey.Validated
        do {
            validatedKey = try ExtendedPublicKey.validate(
                keyToken,
                for: network,
                scriptType: scriptType
            )
        } catch let keyError as ExtendedPublicKey.ValidationError {
            if keyError == .privateKeyRejected {
                throw ValidationError.privateKeyRejected
            }
            throw ValidationError.invalidExtendedKey(keyError)
        }

        // 6. Validate and expand derivation suffix into external + internal paths.
        let (externalPath, internalPath, wasMultipath) = try parseDerivationSuffix(rawDerivationSuffix)

        let originPrefix = normalizedKeyOrigin ?? ""
        let keyBase = "\(originPrefix)\(validatedKey.bip32PublicKey)"
        let externalBody = scriptType.descriptorExpression(forKeyExpression: "\(keyBase)\(externalPath)")
        let internalBody = scriptType.descriptorExpression(forKeyExpression: "\(keyBase)\(internalPath)")

        guard let externalWithChecksum = appendChecksum(to: externalBody),
              let internalWithChecksum = appendChecksum(to: internalBody)
        else {
            throw ValidationError.unsupportedDescriptor
        }

        let multipathPath: String
        if externalPath.hasSuffix("/0/*") && internalPath.hasSuffix("/1/*") {
            let prefix = String(externalPath.dropLast(4))
            multipathPath = "\(prefix)/<0;1>/*"
        } else {
            multipathPath = "/<0;1>/*"
        }
        let multipathBody = scriptType.descriptorExpression(forKeyExpression: "\(keyBase)\(multipathPath)")
        let canonicalMultipath = appendChecksum(to: multipathBody) ?? multipathBody

        return Validated(
            scriptType: scriptType,
            network: network,
            extendedKey: validatedKey,
            keyOrigin: normalizedKeyOrigin,
            externalDescriptor: externalWithChecksum,
            internalDescriptor: internalWithChecksum,
            canonicalMultipathDescriptor: canonicalMultipath,
            wasMultipath: wasMultipath
        )
    }

    // MARK: - BIP-380 Descriptor Checksum

    private static let inputCharset: [UnicodeScalar] = Array(
        "0123456789()[],'/*abcdefgh@:$%{}IJKLMNOPQRSTUVWXYZ&+-.;<=>?!^_|~ijklmnopqrstuvwxyzABCDEFGH`#\"\\ ".unicodeScalars
    )

    private static let inputCharsetIndex: [UnicodeScalar: Int] = {
        var map: [UnicodeScalar: Int] = [:]
        map.reserveCapacity(inputCharset.count)
        for (idx, scalar) in inputCharset.enumerated() {
            map[scalar] = idx
        }
        return map
    }()

    private static let checksumCharset: [Character] = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")

    private static func polymod(_ c: UInt64, _ val: UInt64) -> UInt64 {
        let c0 = c >> 35
        var next = ((c & 0x7_ffff_ffff) << 5) ^ val
        if (c0 & 1) != 0 { next ^= 0xf5dee51989 }
        if (c0 & 2) != 0 { next ^= 0xa9fdca3312 }
        if (c0 & 4) != 0 { next ^= 0x1bab10e32d }
        if (c0 & 8) != 0 { next ^= 0x3706b1677a }
        if (c0 & 16) != 0 { next ^= 0x644d626ffd }
        return next
    }

    /// Computes the 8-character BIP-380 descriptor checksum for `descriptorBody` (without `#`),
    /// returning `nil` if `descriptorBody` contains any character outside BIP-380's `INPUT_CHARSET`.
    public static func checksum(for descriptorBody: String) -> String? {
        guard !descriptorBody.isEmpty else { return nil }
        var c: UInt64 = 1
        var cls: UInt64 = 0
        var clscount: UInt64 = 0

        for scalar in descriptorBody.unicodeScalars {
            guard let pos = inputCharsetIndex[scalar] else { return nil }
            c = polymod(c, UInt64(pos & 31))
            cls = cls * 3 + UInt64(pos >> 5)
            clscount += 1
            if clscount == 3 {
                c = polymod(c, cls)
                cls = 0
                clscount = 0
            }
        }
        if clscount > 0 {
            c = polymod(c, cls)
        }
        for _ in 0..<8 {
            c = polymod(c, 0)
        }
        c ^= 1

        var result = ""
        result.reserveCapacity(8)
        for j in 0..<8 {
            let idx = Int((c >> UInt64(5 * (7 - j))) & 31)
            result.append(checksumCharset[idx])
        }
        return result
    }

    /// Returns `"\(descriptorBody)#<checksum>"` for a valid BIP-380 descriptor body.
    public static func appendChecksum(to descriptorBody: String) -> String? {
        guard !descriptorBody.contains("#"),
              let sum = checksum(for: descriptorBody)
        else {
            return nil
        }
        return "\(descriptorBody)#\(sum)"
    }

    // MARK: - Private Parsing Helpers

    private static func containsPrivateMaterial(_ text: String) -> Bool {
        if SecretRedactor.containsSecret(text) {
            return true
        }
        // Catch standalone private extended key prefixes even if truncated/malformed inside a descriptor.
        let lower = text.lowercased()
        let privatePrefixes = ["xprv", "tprv", "yprv", "uprv", "zprv", "vprv"]
        for prefix in privatePrefixes {
            var searchStart = lower.startIndex
            while let range = lower.range(of: prefix, range: searchStart..<lower.endIndex) {
                let validStart: Bool
                if range.lowerBound == lower.startIndex {
                    validStart = true
                } else {
                    let prev = lower[lower.index(before: range.lowerBound)]
                    validStart = !(prev.isASCII && (prev.isLetter || prev.isNumber))
                }
                if validStart {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
    }

    private static func validateAndNormalizeKeyOrigin(_ content: String) throws -> String {
        let parts = content.split(separator: "/", omittingEmptySubsequences: false)
        guard let fingerprintPart = parts.first,
              fingerprintPart.count == 8,
              fingerprintPart.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else {
            throw ValidationError.invalidKeyOrigin
        }

        var normalizedParts = [fingerprintPart.lowercased()]
        for component in parts.dropFirst() {
            guard !component.isEmpty else {
                throw ValidationError.invalidKeyOrigin
            }
            let lastChar = component.last
            let isHardened = (lastChar == "'" || lastChar == "h" || lastChar == "H")
            let digitsPart = isHardened ? component.dropLast() : component
            guard !digitsPart.isEmpty,
                  digitsPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = UInt32(digitsPart),
                  value < 0x8000_0000
            else {
                throw ValidationError.invalidKeyOrigin
            }
            normalizedParts.append(isHardened ? "\(value)'" : "\(value)")
        }

        return "[\(normalizedParts.joined(separator: "/"))]"
    }

    /// Parses the derivation path suffix after the extended public key:
    /// - `""` -> `("/0/*", "/1/*", false)`
    /// - `"/<0;1>/*"` (or `"/prefix/<0;1>/*"`) -> `("/prefix/0/*", "/prefix/1/*", true)`
    /// - `"/0/*"` (or `"/prefix/0/*"`) -> `("/prefix/0/*", "/prefix/1/*", false)`
    private static func parseDerivationSuffix(
        _ suffix: String
    ) throws -> (external: String, internal: String, wasMultipath: Bool) {
        if suffix.isEmpty {
            return ("/0/*", "/1/*", false)
        }
        guard suffix.hasPrefix("/") else {
            throw ValidationError.invalidDerivationPath
        }
        if suffix.contains("'") || suffix.contains("h") || suffix.contains("H") {
            throw ValidationError.hardenedDerivationNotAllowed
        }

        let components = suffix.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty }) else {
            throw ValidationError.invalidDerivationPath
        }

        // Case A: Multipath `<0;1>/*` (with optional unhardened prefix steps before `<0;1>`)
        if components.count >= 2,
           components[components.count - 1] == "*",
           components[components.count - 2] == "<0;1>"
        {
            let prefixSteps = Array(components.dropLast(2))
            try validateUnhardenedNumericSteps(prefixSteps)
            let prefix = prefixSteps.isEmpty ? "" : "/" + prefixSteps.joined(separator: "/")
            return ("\(prefix)/0/*", "\(prefix)/1/*", true)
        }

        // Case B: Explicit external wildcard `/0/*` (with optional unhardened prefix steps)
        if components.count >= 2,
           components[components.count - 1] == "*",
           components[components.count - 2] == "0"
        {
            let prefixSteps = Array(components.dropLast(2))
            try validateUnhardenedNumericSteps(prefixSteps)
            let prefix = prefixSteps.isEmpty ? "" : "/" + prefixSteps.joined(separator: "/")
            return ("\(prefix)/0/*", "\(prefix)/1/*", false)
        }

        // Reject other multipath shapes (`<0;1;2>`, `<1;0>`, non-wildcard fixed indices, etc.)
        throw ValidationError.invalidDerivationPath
    }

    private static func validateUnhardenedNumericSteps(_ steps: [String]) throws {
        guard steps.count <= 8 else {
            throw ValidationError.invalidDerivationPath
        }
        for step in steps {
            guard !step.isEmpty,
                  step.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = UInt32(step),
                  value < 0x8000_0000
            else {
                throw ValidationError.invalidDerivationPath
            }
        }
    }
}
