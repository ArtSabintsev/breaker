import Foundation

/// Parses and builds BIP21 Bitcoin payment URIs (`bitcoin:<address>?amount=<btc>&label=...&message=...`),
/// and also accepts plain Bitcoin addresses directly.
public struct BIP21URI: Equatable, Sendable {
    public let address: String
    public let amount: BitcoinAmount?
    public let label: String?
    public let message: String?

    public init(
        address: String,
        amount: BitcoinAmount? = nil,
        label: String? = nil,
        message: String? = nil
    ) {
        self.address = address
        self.amount = amount
        self.label = label
        self.message = message
    }

    public enum ParseError: Error, Equatable, LocalizedError {
        case empty
        case unsupportedScheme(String)
        case missingAddress
        case invalidAmount(BitcoinAmount.ParseError)
        case duplicateAmount
        case unsupportedRequiredParameter(String)
        case invalidQueryEncoding
        case invalidAddress(AddressValidator.ValidationError)

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "Enter or scan the address you want to send to."
            case .unsupportedScheme(let scheme):
                if scheme == "lightning" || scheme.hasPrefix("ln") {
                    return "This is a Lightning payment request. This wallet only supports regular Bitcoin addresses."
                }
                return "This isn't a Bitcoin address or Bitcoin payment link."
            case .missingAddress:
                return "This Bitcoin payment link doesn't contain an address."
            case .invalidAmount(let err):
                return "This payment link contains an invalid amount: \(err.localizedDescription)"
            case .duplicateAmount:
                return "This payment link contains more than one amount, so it was rejected to keep you safe."
            case .unsupportedRequiredParameter:
                return "This payment link requires a feature this wallet doesn't support, so it can't be paid here."
            case .invalidQueryEncoding:
                return "This payment link contains invalid characters and couldn't be read."
            case .invalidAddress(let err):
                return err.localizedDescription
            }
        }
    }

    /// Maximum characters of a requester-provided label/message shown in the UI.
    public static let maxDisplayTextLength = 120

    /// Cleans untrusted BIP21 `label` / `message` text for display: removes control characters,
    /// all Unicode Format (`Cf`) scalars (including Arabic Letter Mark `U+061C`, bidi overrides,
    /// and zero-width spoofers `U+200B`/`200C`/`200D`/`2060`/`FEFF`/`00AD`), Unicode line/paragraph
    /// separators (`U+2028`/`U+2029`), and truncates.
    public static func sanitizedDisplayText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let bidiControls: Set<UInt32> = [
            0x061C, // Arabic Letter Mark (UAX #9)
            0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
            0x2066, 0x2067, 0x2068, 0x2069,
        ]
        let filteredScalars = raw.unicodeScalars.filter { scalar in
            let category = scalar.properties.generalCategory
            return !CharacterSet.controlCharacters.contains(scalar)
                && category != .format
                && category != .lineSeparator
                && category != .paragraphSeparator
                && !bidiControls.contains(scalar.value)
        }
        var cleaned = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count > maxDisplayTextLength {
            cleaned = String(cleaned.prefix(maxDisplayTextLength)) + "…"
        }
        return cleaned
    }

    /// Parses either a plain Bitcoin address or a `bitcoin:` BIP21 URI and validates
    /// the address against the expected network.
    public static func parse(_ rawInput: String, expectedNetwork: AppNetwork) throws -> BIP21URI {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ParseError.empty
        }

        // Detect scheme prefix (e.g., bitcoin:, lightning:, etc.)
        if let colonIndex = trimmed.firstIndex(of: ":") {
            let scheme = String(trimmed[..<colonIndex]).lowercased()
            guard scheme == "bitcoin" else {
                throw ParseError.unsupportedScheme(scheme)
            }

            let remainder = String(trimmed[trimmed.index(after: colonIndex)...])
            let stripped = remainder.hasPrefix("//") ? String(remainder.dropFirst(2)) : remainder

            let parts = stripped.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            let rawAddress = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawAddress.isEmpty else {
                throw ParseError.missingAddress
            }

            let validatedAddress: String
            do {
                validatedAddress = try AddressValidator.validate(rawAddress, for: expectedNetwork)
            } catch let error as AddressValidator.ValidationError {
                throw ParseError.invalidAddress(error)
            }

            var amount: BitcoinAmount?
            var label: String?
            var message: String?

            if parts.count == 2 {
                let query = String(parts[1])
                for pair in try parseQueryItemsSafely(query) {
                    let key = pair.name.lowercased()
                    // Per BIP21, any unrecognized parameter prefixed with "req-" MUST cause rejection.
                    if key.hasPrefix("req-") {
                        throw ParseError.unsupportedRequiredParameter(pair.name)
                    }
                    switch key {
                    case "amount":
                        if amount != nil {
                            throw ParseError.duplicateAmount
                        }
                        guard let rawVal = pair.value, !rawVal.isEmpty else {
                            throw ParseError.invalidAmount(.empty)
                        }
                        do {
                            let parsedAmount = try BitcoinAmount.parseBTC(rawVal)
                            guard parsedAmount.satoshis > 0 else {
                                throw ParseError.invalidAmount(.negativeNotAllowed)
                            }
                            amount = parsedAmount
                        } catch let err as BitcoinAmount.ParseError {
                            throw ParseError.invalidAmount(err)
                        }
                    case "label":
                        label = sanitizedDisplayText(pair.value)
                    case "message":
                        message = sanitizedDisplayText(pair.value)
                    default:
                        // Optional unknown parameters (e.g. lightning=) are ignored per BIP21.
                        break
                    }
                }
            }

            return BIP21URI(
                address: validatedAddress,
                amount: amount,
                label: label,
                message: message
            )
        }

        // Plain address without scheme
        do {
            let validatedAddress = try AddressValidator.validate(trimmed, for: expectedNetwork)
            return BIP21URI(address: validatedAddress)
        } catch let error as AddressValidator.ValidationError {
            throw ParseError.invalidAddress(error)
        }
    }

    /// Formats this request as a BIP21 URI string suitable for QR encoding.
    public var uriString: String {
        var queryItems: [URLQueryItem] = []
        if let amount, amount.satoshis > 0 {
            queryItems.append(URLQueryItem(name: "amount", value: amount.btcDecimalString(trimTrailingZeros: true)))
        }
        if let label, !label.isEmpty {
            queryItems.append(URLQueryItem(name: "label", value: label))
        }
        if let message, !message.isEmpty {
            queryItems.append(URLQueryItem(name: "message", value: message))
        }
        guard !queryItems.isEmpty else {
            return "bitcoin:\(address)"
        }
        var components = URLComponents()
        components.queryItems = queryItems
        let encodedQuery = components.percentEncodedQuery ?? ""
        return "bitcoin:\(address)?\(encodedQuery)"
    }

    /// Parses URL query parameters without using `URLComponents.percentEncodedQuery`,
    /// which throws an uncaught `NSInvalidArgumentException` on Apple platforms when
    /// untrusted QR input contains unescaped characters or malformed percent sequences.
    ///
    /// Rejects any key or value containing invalid percent-encoding (`removingPercentEncoding == nil`)
    /// so malformed sequences like `req%2Dfoo%ZZ=1` can never bypass BIP21 `req-*` rejection.
    private static func parseQueryItemsSafely(_ query: String) throws -> [(name: String, value: String?)] {
        guard !query.isEmpty else { return [] }
        var items: [(name: String, value: String?)] = []
        for segment in query.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = segment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawName = kv.first, !rawName.isEmpty else { continue }
            guard let decodedName = String(rawName).removingPercentEncoding else {
                throw ParseError.invalidQueryEncoding
            }
            if kv.count == 2 {
                let rawValue = String(kv[1])
                guard let decodedValue = rawValue.removingPercentEncoding else {
                    throw ParseError.invalidQueryEncoding
                }
                items.append((name: decodedName, value: decodedValue))
            } else {
                items.append((name: decodedName, value: nil))
            }
        }
        return items
    }
}
