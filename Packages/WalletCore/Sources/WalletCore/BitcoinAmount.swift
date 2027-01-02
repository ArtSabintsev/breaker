import Foundation

/// Exact integer representation of a Bitcoin amount in satoshis.
///
/// Uses integer arithmetic exclusively to avoid IEEE-754 floating-point rounding bugs.
public struct BitcoinAmount: Equatable, Hashable, Comparable, Codable, Sendable {
    /// Number of satoshis in 1 BTC (`100_000_000`).
    public static let satoshisPerBTC: UInt64 = 100_000_000
    /// Hard consensus maximum Bitcoin supply in satoshis (`21_000_000 BTC`).
    public static let maxSupplySatoshis: UInt64 = 2_100_000_000_000_000
    /// Standard P2WPKH dust limit (294 sats) with a conservative user-facing minimum (546 sats).
    public static let minimumRelayableSatoshis: UInt64 = 546

    /// Exact unsigned integer value in satoshis.
    public let satoshis: UInt64

    /// Creates a `BitcoinAmount` from an exact satoshi count.
    public init(satoshis: UInt64) {
        self.satoshis = satoshis
    }

    /// Zero satoshis (`0 BTC`).
    public static let zero = BitcoinAmount(satoshis: 0)

    /// Compares two amounts strictly by their integer `satoshis` value.
    public static func < (lhs: BitcoinAmount, rhs: BitcoinAmount) -> Bool {
        lhs.satoshis < rhs.satoshis
    }

    /// User-selectable denomination for input fields and balance displays.
    public enum Unit: String, CaseIterable, Identifiable, Sendable {
        /// Integer satoshis (`sats`).
        case sats
        /// Decimal bitcoin (`BTC`, up to 8 fractional digits).
        case btc

        /// Stable identifier matching `rawValue`.
        public var id: String { rawValue }
        /// Display suffix (`"sats"` or `"BTC"`).
        public var label: String {
            switch self {
            case .sats: return "sats"
            case .btc: return "BTC"
            }
        }
    }

    /// Typed errors thrown when parsing user-typed or BIP21 Bitcoin amount strings.
    public enum ParseError: Error, Equatable, LocalizedError {
        /// Input string was empty after trimming whitespace.
        case empty
        /// Input contained non-numeric characters or malformed decimal syntax.
        case invalidFormat
        /// Input began with a minus sign (`-`).
        case negativeNotAllowed
        /// BTC input had more than 8 digits after the decimal point.
        case tooManyDecimalPlaces
        /// Parsed value overflowed `UInt64` or exceeded `maxSupplySatoshis`.
        case exceedsMaxSupply
        /// Input contained ambiguous grouping or mixed decimal separators.
        case ambiguousDecimalSeparator
        /// Satoshi input contained a decimal point.
        case fractionalSatoshis

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "Enter an amount."
            case .invalidFormat:
                return "Use only numbers for the amount."
            case .negativeNotAllowed:
                return "The amount must be more than zero."
            case .tooManyDecimalPlaces:
                return "BTC amounts can have at most 8 digits after the decimal point."
            case .exceedsMaxSupply:
                return "That's more than 21 million BTC, the most bitcoin that can ever exist."
            case .ambiguousDecimalSeparator:
                return "Use a single decimal point and no thousands separators (for example 0.0005)."
            case .fractionalSatoshis:
                return "Sats are whole numbers. Remove the decimal point, or switch the unit to BTC."
            }
        }
    }

    /// Parses a strict decimal BTC string (e.g., "0.00125", "1", ".5") into exact satoshis.
    ///
    /// Only `.` is accepted as the decimal separator and grouping separators are rejected.
    /// This is the format required by BIP21 `amount=` values; use `parseUserBTC` for
    /// amounts typed by a person on a locale-specific keyboard.
    public static func parseBTC(_ raw: String) throws -> BitcoinAmount {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ParseError.empty }
        // Never silently drop separators: "0,001" must not become "0001" (1 BTC).
        if trimmed.contains(",") { throw ParseError.ambiguousDecimalSeparator }
        if trimmed.hasPrefix("-") { throw ParseError.negativeNotAllowed }
        if trimmed.hasPrefix("+") { throw ParseError.invalidFormat }

        let cleaned = trimmed
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { throw ParseError.invalidFormat }

        let wholePart = String(parts[0])
        let fracPart = parts.count == 2 ? String(parts[1]) : ""

        guard !wholePart.isEmpty || !fracPart.isEmpty else {
            throw ParseError.invalidFormat
        }
        guard wholePart.allSatisfy(\.isASCII) && wholePart.allSatisfy(\.isNumber),
              fracPart.allSatisfy(\.isASCII) && fracPart.allSatisfy(\.isNumber)
        else {
            throw ParseError.invalidFormat
        }
        guard fracPart.count <= 8 else {
            throw ParseError.tooManyDecimalPlaces
        }

        let wholeBTC: UInt64
        if wholePart.isEmpty {
            wholeBTC = 0
        } else {
            guard let parsedWhole = UInt64(wholePart) else {
                throw ParseError.exceedsMaxSupply
            }
            wholeBTC = parsedWhole
        }

        let paddedFrac = fracPart + String(repeating: "0", count: 8 - fracPart.count)
        guard let fracSats = UInt64(paddedFrac) else {
            throw ParseError.invalidFormat
        }

        let (wholeSats, overflow1) = wholeBTC.multipliedReportingOverflow(by: satoshisPerBTC)
        if overflow1 { throw ParseError.exceedsMaxSupply }
        let (totalSats, overflow2) = wholeSats.addingReportingOverflow(fracSats)
        if overflow2 || totalSats > maxSupplySatoshis {
            throw ParseError.exceedsMaxSupply
        }

        return BitcoinAmount(satoshis: totalSats)
    }

    /// Parses a BTC amount typed by a person.
    ///
    /// Many locales (and the iOS decimal pad in those locales) use `,` as the decimal separator.
    /// A single comma with no period is therefore treated as the decimal separator
    /// ("0,001" == 0.001 BTC). Inputs mixing separators or containing several commas are
    /// rejected instead of guessed, because a wrong guess changes the amount by 1000x or more.
    public static func parseUserBTC(_ raw: String) throws -> BitcoinAmount {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ParseError.empty }
        let commaCount = trimmed.filter { $0 == "," }.count
        guard commaCount > 0 else { return try parseBTC(trimmed) }
        guard commaCount == 1, !trimmed.contains(".") else {
            throw ParseError.ambiguousDecimalSeparator
        }
        // "1,000" can mean one thousand or 1.000 depending on locale. Reject grouping
        // rather than guessing. "0,001" is still treated as a decimal comma.
        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        if parts.count == 2, parts[0] != "0", parts[1].count == 3, parts[1].allSatisfy(\.isNumber) {
            throw ParseError.ambiguousDecimalSeparator
        }
        return try parseBTC(trimmed.replacingOccurrences(of: ",", with: "."))
    }

    /// Parses an integer satoshi string (e.g. "25000"). Commas and other grouping
    /// separators are rejected so "10,5" cannot become 105 sats.
    public static func parseSatoshis(_ raw: String) throws -> BitcoinAmount {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ParseError.empty }
        if trimmed.contains(",") || trimmed.contains("_") || trimmed.contains(" ") {
            throw ParseError.ambiguousDecimalSeparator
        }
        if trimmed.hasPrefix("-") { throw ParseError.negativeNotAllowed }
        if trimmed.hasPrefix("+") { throw ParseError.invalidFormat }
        if trimmed.contains(".") { throw ParseError.fractionalSatoshis }
        guard trimmed.allSatisfy(\.isASCII) && trimmed.allSatisfy(\.isNumber) else {
            throw ParseError.invalidFormat
        }
        guard let sats = UInt64(trimmed), sats <= maxSupplySatoshis else {
            throw ParseError.exceedsMaxSupply
        }
        return BitcoinAmount(satoshis: sats)
    }

    /// Parses `raw` according to the active input `unit` (`.sats` or `.btc`).
    public static func parse(_ raw: String, unit: Unit) throws -> BitcoinAmount {
        switch unit {
        case .sats: return try parseSatoshis(raw)
        case .btc: return try parseUserBTC(raw)
        }
    }

    /// Rewrites a typed amount for the other unit. Unreadable text is left unchanged.
    public static func convertedInput(_ raw: String, from previous: Unit, to newUnit: Unit) -> String {
        guard previous != newUnit, let parsed = try? parse(raw, unit: previous) else { return raw }
        switch newUnit {
        case .sats: return String(parsed.satoshis)
        case .btc: return parsed.btcDecimalString()
        }
    }

    /// Formats as a fixed 8-decimal BTC string, e.g. "0.00125000 BTC".
    public var formattedBTC: String {
        "\(btcDecimalString(trimTrailingZeros: false)) BTC"
    }

    /// Formats as a compact BTC string for BIP21 URIs, e.g. "0.00125".
    public func btcDecimalString(trimTrailingZeros: Bool = true) -> String {
        let whole = satoshis / Self.satoshisPerBTC
        let frac = satoshis % Self.satoshisPerBTC
        let rawFrac = String(frac)
        let fracStr = String(repeating: "0", count: max(0, 8 - rawFrac.count)) + rawFrac
        if !trimTrailingZeros {
            return "\(whole).\(fracStr)"
        }
        if frac == 0 {
            return "\(whole)"
        }
        var trimmed = fracStr
        while trimmed.last == "0" {
            trimmed.removeLast()
        }
        return "\(whole).\(trimmed)"
    }

    /// Formats satoshis with ASCII comma grouping, e.g. "125,000 sats".
    public var formattedSats: String {
        "\(Self.groupDigits(satoshis)) sats"
    }

    /// Formats a signed satoshi delta with leading `+`/`-` and comma grouping (overflow-safe for `Int64.min`).
    public static func formattedSignedDelta(_ delta: Int64) -> String {
        let sign = delta >= 0 ? "+" : "-"
        let magnitude = delta == Int64.min ? UInt64(Int64.max) + 1 : UInt64(abs(delta))
        return "\(sign)\(groupDigits(magnitude)) sats"
    }

    /// Formats an unsigned integer with ASCII comma thousands separators (e.g. `125000` → `"125,000"`).
    public static func groupDigits(_ value: UInt64) -> String {
        let digits = String(value)
        var result = ""
        for (index, char) in digits.reversed().enumerated() {
            if index > 0 && index % 3 == 0 {
                result.append(",")
            }
            result.append(char)
        }
        return String(result.reversed())
    }
}
