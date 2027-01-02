import SwiftUI
import WalletPriceCore
import WidgetKit

// MARK: - Timeline Entry

struct BitcoinPriceWidgetEntry: TimelineEntry, Sendable {
    let date: Date
    let snapshot: BitcoinPriceWidgetSnapshot
}

// MARK: - Timeline Provider

struct BitcoinPriceTimelineProvider: AppIntentTimelineProvider {
    typealias Entry = BitcoinPriceWidgetEntry
    typealias Intent = BitcoinPriceWidgetConfigurationIntent

    /// Periodic background refresh cadence (15 minutes).
    private static let refreshIntervalMinutes = 15

    func placeholder(in context: Context) -> BitcoinPriceWidgetEntry {
        let now = Date()
        return BitcoinPriceWidgetEntry(
            date: now,
            snapshot: .placeholder(currency: .usd, timeframe: .day, now: now)
        )
    }

    func snapshot(
        for configuration: BitcoinPriceWidgetConfigurationIntent,
        in context: Context
    ) async -> BitcoinPriceWidgetEntry {
        let now = Date()
        let currency = configuration.currency.currency
        if context.isPreview {
            return BitcoinPriceWidgetEntry(
                date: now,
                snapshot: .preview(currency: currency, timeframe: .day, inspectMode: .live, now: now)
            )
        }

        let cached = WidgetPriceStore.loadCachedSnapshotSync(currency: currency, now: now)
        if cached.effectiveHistory != nil && !cached.isStale {
            return BitcoinPriceWidgetEntry(date: now, snapshot: cached)
        }

        let liveSnapshot = await WidgetPriceStore.shared.loadSnapshot(
            currency: currency,
            forceRefresh: false,
            interactive: false
        )
        let resolved = liveSnapshot.effectiveHistory != nil ? liveSnapshot : cached
        return BitcoinPriceWidgetEntry(date: Date(), snapshot: resolved)
    }

    func timeline(
        for configuration: BitcoinPriceWidgetConfigurationIntent,
        in context: Context
    ) async -> Timeline<BitcoinPriceWidgetEntry> {
        let now = Date()
        let currency = configuration.currency.currency
        let snapshot = await WidgetPriceStore.shared.loadSnapshot(
            currency: currency,
            forceRefresh: false,
            interactive: false
        )
        let entry = BitcoinPriceWidgetEntry(date: now, snapshot: snapshot)
        let nextRefresh = Calendar.current.date(
            byAdding: .minute,
            value: Self.refreshIntervalMinutes,
            to: now
        ) ?? now.addingTimeInterval(TimeInterval(Self.refreshIntervalMinutes * 60))

        return Timeline(entries: [entry], policy: .after(nextRefresh))
    }
}

// MARK: - Widget Configuration

struct BitcoinPriceWidget: Widget {
    let kind: String = BitcoinPriceWidgetKind

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: kind,
            intent: BitcoinPriceWidgetConfigurationIntent.self,
            provider: BitcoinPriceTimelineProvider()
        ) { entry in
            BitcoinPriceWidgetView(entry: entry)
        }
        .configurationDisplayName("Bitcoin Price")
        .description("Live Bitcoin price and interactive chart across 1D, 1W, 1M, 1Y, and ALL timeframes.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}
