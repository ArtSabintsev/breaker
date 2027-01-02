import Foundation

/// Supported fiat display currencies for optional, Mainnet-only Bitcoin valuations and charts.
///
/// Every case is natively supported by both Kraken's public ticker/OHLC endpoints (primary)
/// and `mempool.space`'s public spot/historical price endpoints (Tor-friendly fallback)
/// without introducing any additional third-party API or FX conversion layer.
public enum FiatCurrency: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case usd = "USD"
    case eur = "EUR"
    case gbp = "GBP"
    case cad = "CAD"
    case chf = "CHF"
    case aud = "AUD"
    case jpy = "JPY"

    /// Default fiat display currency when no user preference has been saved.
    public static let `default`: FiatCurrency = .usd

    /// Union of valid historical BTC prices across all supported fiat currencies,
    /// used for standalone point decoding before currency-specific history validation.
    public static let allCurrenciesValidHistoricalPriceRange: ClosedRange<Double> = 0.01...20_000_000_000.0

    public var id: String { rawValue }

    /// ISO 4217 three-letter currency code (e.g. `"USD"`, `"EUR"`, `"JPY"`).
    public var code: String { rawValue }

    /// Human-readable English currency name shown in Settings and Widget configuration pickers.
    public var displayName: String {
        switch self {
        case .usd: return "US Dollar"
        case .eur: return "Euro"
        case .gbp: return "British Pound"
        case .cad: return "Canadian Dollar"
        case .chf: return "Swiss Franc"
        case .aud: return "Australian Dollar"
        case .jpy: return "Japanese Yen"
        }
    }

    /// Concise display symbol without trailing whitespace (e.g. `"$"`, `"€"`, `"CHF"`, `"¥"`).
    public var symbol: String {
        switch self {
        case .usd: return "$"
        case .eur: return "€"
        case .gbp: return "£"
        case .cad: return "CA$"
        case .chf: return "CHF"
        case .aud: return "A$"
        case .jpy: return "¥"
        }
    }

    /// Exact prefix prepended immediately before formatted numeric values (e.g. `"$"`, `"CHF "`, `"¥"`).
    public var formattedPrefix: String {
        switch self {
        case .usd: return "$"
        case .eur: return "€"
        case .gbp: return "£"
        case .cad: return "CA$"
        case .chf: return "CHF "
        case .aud: return "A$"
        case .jpy: return "¥"
        }
    }

    /// Compact summary label for Settings rows (e.g. `"USD ($)"`, `"EUR (€)"`, `"CHF"`, `"JPY (¥)"`).
    public var pickerSummary: String {
        switch self {
        case .chf:
            return code
        default:
            return "\(code) (\(symbol))"
        }
    }

    /// Standard minor-unit decimal places (`0` for `JPY`, `2` for all other supported currencies).
    public var fractionDigits: Int {
        switch self {
        case .jpy: return 0
        case .usd, .eur, .gbp, .cad, .chf, .aud: return 2
        }
    }

    /// Smallest non-zero displayable fiat unit (`1` for `JPY`, `0.01` for 2-decimal currencies).
    public var minimumDisplayableAmount: Decimal {
        switch self {
        case .jpy:
            return Decimal(1)
        case .usd, .eur, .gbp, .cad, .chf, .aud:
            return Decimal(sign: .plus, exponent: -2, significand: 1)
        }
    }

    /// Threshold at or above which compact spot price displays omit fractional minor units.
    public var wholeNumberSpotThreshold: Double {
        1_000.0
    }

    /// Minimum absolute price delta treated as non-flat for trend direction indicators.
    public var flatDeltaThreshold: Double {
        fractionDigits == 0 ? 0.5 : 0.005
    }

    /// Kraken public REST API pair identifier (e.g. `"XBTUSD"`, `"XBTEUR"`, `"XBTJPY"`).
    public var krakenPair: String {
        switch self {
        case .usd: return "XBTUSD"
        case .eur: return "XBTEUR"
        case .gbp: return "XBTGBP"
        case .cad: return "XBTCAD"
        case .chf: return "XBTCHF"
        case .aud: return "XBTAUD"
        case .jpy: return "XBTJPY"
        }
    }

    /// `mempool.space` JSON field name and `?currency=` query parameter value.
    public var mempoolCurrencyKey: String {
        rawValue
    }

    /// Sanity bounds for live spot BTC prices in this currency, rejecting malformed, zero,
    /// negative, or absurdly inflated API payloads.
    public var validSpotPriceRange: ClosedRange<Double> {
        switch self {
        case .jpy:
            return 100.0...20_000_000_000.0
        case .usd, .eur, .gbp, .cad, .chf, .aud:
            return 1.0...100_000_000.0
        }
    }

    /// Sanity bounds for historical BTC prices (back to 2010) in this currency.
    public var validHistoricalPriceRange: ClosedRange<Double> {
        switch self {
        case .jpy:
            return 1.0...20_000_000_000.0
        case .usd, .eur, .gbp, .cad, .chf, .aud:
            return 0.01...100_000_000.0
        }
    }

    /// Deterministic anchor spot price used for widget placeholders, previews, and demo fixtures.
    public var demoAnchorPrice: Double {
        switch self {
        case .usd: return 104_280
        case .eur: return 89_250
        case .gbp: return 76_180
        case .cad: return 134_850
        case .chf: return 84_620
        case .aud: return 148_900
        case .jpy: return 14_820_000
        }
    }

    // MARK: - Deterministic Formatting

    /// Formats a zero fiat amount cleanly for this currency (e.g. `"$0.00"`, `"CHF 0.00"`, `"¥0"`).
    public var formattedZero: String {
        guard fractionDigits > 0 else {
            return "\(formattedPrefix)0"
        }
        return "\(formattedPrefix)0.\(String(repeating: "0", count: fractionDigits))"
    }

    /// Formats the sub-unit floor indicator for positive amounts below one minor unit
    /// (e.g. `"< $0.01"`, `"< €0.01"`, `"< CHF 0.01"`, `"< ¥1"`).
    public var formattedSubUnitFloor: String {
        guard fractionDigits > 0 else {
            return "< \(formattedPrefix)1"
        }
        let zeros = String(repeating: "0", count: max(0, fractionDigits - 1))
        return "< \(formattedPrefix)0.\(zeros)1"
    }

    /// Deterministic `en_US_POSIX` fiat price formatter respecting this currency's `fractionDigits`.
    ///
    /// For zero-decimal currencies (`JPY`), fractional digits are always omitted regardless of
    /// `includeFractionalDigits`.
    public func formatPrice(_ price: Double, includeFractionalDigits: Bool = true) -> String {
        let digits = includeFractionalDigits ? fractionDigits : 0
        guard price.isFinite else {
            return digits > 0
                ? "\(formattedPrefix)0.\(String(repeating: "0", count: digits))"
                : "\(formattedPrefix)0"
        }
        let rounded = Self.roundedMagnitude(abs(price), fractionDigits: digits)
        let sign = (price < 0 && rounded > .zero) ? "-" : ""
        let formatted = BitcoinPriceQuote.formatDecimalCurrency(rounded, fractionDigits: digits)
        return "\(sign)\(formattedPrefix)\(formatted)"
    }

    /// Deterministic `en_US_POSIX` signed fiat delta formatter (avoids negative zero like `"-$0.00"` or `"-¥0"`).
    public func formatSignedDelta(_ delta: Double, includeFractionalDigits: Bool = true) -> String {
        let digits = includeFractionalDigits ? fractionDigits : 0
        guard delta.isFinite else {
            return digits > 0
                ? "+\(formattedPrefix)0.\(String(repeating: "0", count: digits))"
                : "+\(formattedPrefix)0"
        }
        let rounded = Self.roundedMagnitude(abs(delta), fractionDigits: digits)
        let sign = (delta < 0 && rounded > .zero) ? "-" : "+"
        let formatted = BitcoinPriceQuote.formatDecimalCurrency(rounded, fractionDigits: digits)
        return "\(sign)\(formattedPrefix)\(formatted)"
    }

    /// Formats a non-negative `Decimal` fiat valuation with sub-unit floor handling
    /// (e.g. `"$40,398.72"`, `"~€37,120.50"`, `"< ¥1"`, `"¥0"`).
    public func formatValuation(_ value: Decimal, approximate: Bool = false) -> String {
        guard value > .zero else { return formattedZero }
        if value < minimumDisplayableAmount {
            return formattedSubUnitFloor
        }
        let formatted = BitcoinPriceQuote.formatDecimalCurrency(value, fractionDigits: fractionDigits)
        return approximate ? "~\(formattedPrefix)\(formatted)" : "\(formattedPrefix)\(formatted)"
    }

    private static func roundedMagnitude(_ magnitude: Double, fractionDigits: Int) -> Decimal {
        var source = Decimal(magnitude)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, fractionDigits, .plain)
        return rounded
    }
}
