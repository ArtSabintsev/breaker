import AppIntents
import Foundation
import WalletPriceCore
import WidgetKit

/// Stable WidgetKit kind identifier for Breaker's interactive Bitcoin price widget.
let BitcoinPriceWidgetKind = "com.artsabintsev.breaker.widget.btc-price"

/// Active chart point inspection mode for the interactive Large widget stat strip.
enum BitcoinPriceInspectMode: String, Codable, Sendable, Equatable, CaseIterable {
    case live
    case open
    case low
    case high

    /// Concise stat pill label.
    var shortLabel: String {
        switch self {
        case .live: return "Live"
        case .open: return "Open"
        case .low: return "Low"
        case .high: return "High"
        }
    }

    /// Descriptive VoiceOver label.
    var accessibilityLabel: String {
        switch self {
        case .live: return "Live price"
        case .open: return "Opening price"
        case .low: return "Period low"
        case .high: return "Period high"
        }
    }
}

/// `AppEnum` bridge for `WalletPriceCore.FiatCurrency` used by WidgetKit configuration and interactive intents.
enum FiatCurrencyAppEnum: String, AppEnum, CaseIterable, Sendable {
    case usd = "USD"
    case eur = "EUR"
    case gbp = "GBP"
    case cad = "CAD"
    case chf = "CHF"
    case aud = "AUD"
    case jpy = "JPY"

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "Currency")
    }

    static var caseDisplayRepresentations: [FiatCurrencyAppEnum: DisplayRepresentation] {
        [
            .usd: DisplayRepresentation(title: "US Dollar ($)", subtitle: "USD"),
            .eur: DisplayRepresentation(title: "Euro (€)", subtitle: "EUR"),
            .gbp: DisplayRepresentation(title: "British Pound (£)", subtitle: "GBP"),
            .cad: DisplayRepresentation(title: "Canadian Dollar (CA$)", subtitle: "CAD"),
            .chf: DisplayRepresentation(title: "Swiss Franc (CHF)", subtitle: "CHF"),
            .aud: DisplayRepresentation(title: "Australian Dollar (A$)", subtitle: "AUD"),
            .jpy: DisplayRepresentation(title: "Japanese Yen (¥)", subtitle: "JPY"),
        ]
    }

    init(_ currency: FiatCurrency) {
        switch currency {
        case .usd: self = .usd
        case .eur: self = .eur
        case .gbp: self = .gbp
        case .cad: self = .cad
        case .chf: self = .chf
        case .aud: self = .aud
        case .jpy: self = .jpy
        }
    }

    var currency: FiatCurrency {
        switch self {
        case .usd: return .usd
        case .eur: return .eur
        case .gbp: return .gbp
        case .cad: return .cad
        case .chf: return .chf
        case .aud: return .aud
        case .jpy: return .jpy
        }
    }
}

/// Widget configuration intent allowing users to pick their preferred fiat currency per widget
/// via Edit Widget while keeping `BreakerWidgets` 100% sandboxed (zero App Groups).
struct BitcoinPriceWidgetConfigurationIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "Bitcoin Price" }
    static var description: IntentDescription {
        IntentDescription("Choose the fiat currency for your Bitcoin price widget.")
    }

    @Parameter(title: "Currency", default: .usd)
    var currency: FiatCurrencyAppEnum
}

/// `AppEnum` bridge for `WalletPriceCore.BitcoinPriceTimeframe` used by interactive widget intents.
enum BitcoinPriceTimeframeAppEnum: String, AppEnum, CaseIterable, Sendable {
    case day = "1D"
    case week = "1W"
    case month = "1M"
    case year = "1Y"
    case all = "ALL"

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "Timeframe")
    }

    static var caseDisplayRepresentations: [BitcoinPriceTimeframeAppEnum: DisplayRepresentation] {
        [
            .day: DisplayRepresentation(title: "1D", subtitle: "Past day"),
            .week: DisplayRepresentation(title: "1W", subtitle: "Past week"),
            .month: DisplayRepresentation(title: "1M", subtitle: "Past month"),
            .year: DisplayRepresentation(title: "1Y", subtitle: "Past year"),
            .all: DisplayRepresentation(title: "ALL", subtitle: "All time"),
        ]
    }

    init(_ timeframe: BitcoinPriceTimeframe) {
        switch timeframe {
        case .day: self = .day
        case .week: self = .week
        case .month: self = .month
        case .year: self = .year
        case .all: self = .all
        }
    }

    var timeframe: BitcoinPriceTimeframe {
        switch self {
        case .day: return .day
        case .week: return .week
        case .month: return .month
        case .year: return .year
        case .all: return .all
        }
    }
}

/// `AppEnum` bridge for `BitcoinPriceInspectMode` used by interactive widget inspection toggles.
enum BitcoinPriceInspectModeAppEnum: String, AppEnum, CaseIterable, Sendable {
    case live
    case open
    case low
    case high

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "Inspect Point")
    }

    static var caseDisplayRepresentations: [BitcoinPriceInspectModeAppEnum: DisplayRepresentation] {
        [
            .live: DisplayRepresentation(title: "Live"),
            .open: DisplayRepresentation(title: "Open"),
            .low: DisplayRepresentation(title: "Low"),
            .high: DisplayRepresentation(title: "High"),
        ]
    }

    init(_ mode: BitcoinPriceInspectMode) {
        switch mode {
        case .live: self = .live
        case .open: self = .open
        case .low: self = .low
        case .high: self = .high
        }
    }

    var inspectMode: BitcoinPriceInspectMode {
        switch self {
        case .live: return .live
        case .open: return .open
        case .low: return .low
        case .high: return .high
        }
    }
}

/// Switches the Bitcoin price widget to a specific chart timeframe (`1D`, `1W`, `1M`, `1Y`, `ALL`).
struct SelectBitcoinPriceTimeframeIntent: AppIntent {
    static var title: LocalizedStringResource { "Select Bitcoin Price Timeframe" }
    static var description: IntentDescription {
        IntentDescription("Switches the Breaker Bitcoin price widget to the chosen chart timeframe.")
    }
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Timeframe")
    var timeframe: BitcoinPriceTimeframeAppEnum

    @Parameter(title: "Currency", default: .usd)
    var currency: FiatCurrencyAppEnum

    init() {
        self.timeframe = .day
        self.currency = .usd
    }

    init(timeframe: BitcoinPriceTimeframeAppEnum, currency: FiatCurrencyAppEnum = .usd) {
        self.timeframe = timeframe
        self.currency = currency
    }

    init(timeframe: BitcoinPriceTimeframe, currency: FiatCurrency = .usd) {
        self.timeframe = BitcoinPriceTimeframeAppEnum(timeframe)
        self.currency = FiatCurrencyAppEnum(currency)
    }

    func perform() async throws -> some IntentResult {
        _ = await WidgetPriceStore.shared.selectTimeframe(timeframe.timeframe, currency: currency.currency)
        // WidgetKit automatically reloads the originating widget's timeline when an interactive
        // Button(intent:) completes; omitting `WidgetCenter.shared.reloadTimelines(ofKind:)`
        // avoids redundant reloads and cross-currency reload storms across other pinned widgets.
        return .result()
    }
}

/// Cycles the Small widget's chart timeframe (`1D -> 1W -> 1M -> 1Y -> ALL -> 1D`) in place.
struct CycleBitcoinPriceTimeframeIntent: AppIntent {
    static var title: LocalizedStringResource { "Cycle Bitcoin Price Timeframe" }
    static var description: IntentDescription {
        IntentDescription("Advances the Breaker Bitcoin price widget to the next chart timeframe.")
    }
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Currency", default: .usd)
    var currency: FiatCurrencyAppEnum

    init() {
        self.currency = .usd
    }

    init(currency: FiatCurrency = .usd) {
        self.currency = FiatCurrencyAppEnum(currency)
    }

    func perform() async throws -> some IntentResult {
        _ = await WidgetPriceStore.shared.cycleTimeframe(currency: currency.currency)
        // Rely on WidgetKit's automatic post-intent timeline reload for the tapped widget
        // (avoids redundant reloads and cross-currency storms on other widget instances).
        return .result()
    }
}

/// Forces a fresh network fetch of the live BTC/fiat spot price and active chart timeframe.
struct RefreshBitcoinPriceWidgetIntent: AppIntent {
    static var title: LocalizedStringResource { "Refresh Bitcoin Price" }
    static var description: IntentDescription {
        IntentDescription("Fetches the latest public BTC spot quote and historical chart for the widget.")
    }
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Currency", default: .usd)
    var currency: FiatCurrencyAppEnum

    init() {
        self.currency = .usd
    }

    init(currency: FiatCurrency = .usd) {
        self.currency = FiatCurrencyAppEnum(currency)
    }

    func perform() async throws -> some IntentResult {
        _ = await WidgetPriceStore.shared.refreshCurrentTimeframe(currency: currency.currency)
        // Rely on WidgetKit's automatic post-intent timeline reload for the tapped widget
        // (avoids redundant reloads and cross-currency storms on other widget instances).
        return .result()
    }
}

/// Toggles inspecting the period's Open, Low, or High point on the Large widget without network delay.
struct ToggleBitcoinPriceInspectIntent: AppIntent {
    static var title: LocalizedStringResource { "Inspect Bitcoin Price Point" }
    static var description: IntentDescription {
        IntentDescription("Toggles inspecting the opening, low, or high Bitcoin price point on the widget chart.")
    }
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Inspect Mode")
    var mode: BitcoinPriceInspectModeAppEnum

    @Parameter(title: "Currency", default: .usd)
    var currency: FiatCurrencyAppEnum

    init() {
        self.mode = .live
        self.currency = .usd
    }

    init(mode: BitcoinPriceInspectModeAppEnum, currency: FiatCurrencyAppEnum = .usd) {
        self.mode = mode
        self.currency = currency
    }

    init(mode: BitcoinPriceInspectMode, currency: FiatCurrency = .usd) {
        self.mode = BitcoinPriceInspectModeAppEnum(mode)
        self.currency = FiatCurrencyAppEnum(currency)
    }

    func perform() async throws -> some IntentResult {
        _ = await WidgetPriceStore.shared.toggleInspectMode(mode.inspectMode, currency: currency.currency)
        // Rely on WidgetKit's automatic post-intent timeline reload for the tapped widget
        // (also prevents inspecting Open/Low/High on Large/XL from reloading sibling Small widgets).
        return .result()
    }
}
