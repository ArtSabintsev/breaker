import Foundation
import WalletPriceCore

/// Immutable render snapshot consumed by `BreakerWidgets` views and timeline entries.
///
/// Contains strictly public BTC/fiat market price data and local widget UI selection state —
/// never wallet keys, addresses, balances, or transaction metadata.
struct BitcoinPriceWidgetSnapshot: Equatable, Sendable {
    let currency: FiatCurrency
    let timeframe: BitcoinPriceTimeframe
    let inspectMode: BitcoinPriceInspectMode
    let history: BitcoinPriceHistory?
    let quote: BitcoinPriceQuote?
    let fetchedAt: Date?
    let isPlaceholder: Bool

    init(
        currency: FiatCurrency = .usd,
        timeframe: BitcoinPriceTimeframe,
        inspectMode: BitcoinPriceInspectMode = .live,
        history: BitcoinPriceHistory?,
        quote: BitcoinPriceQuote?,
        fetchedAt: Date? = nil,
        isPlaceholder: Bool = false
    ) {
        self.currency = currency
        self.timeframe = timeframe
        self.inspectMode = inspectMode
        self.history = history?.currency == currency ? history : nil
        self.quote = quote?.currency == currency ? quote : nil
        self.fetchedAt = fetchedAt
        self.isPlaceholder = isPlaceholder
    }

    /// Chart history synchronized with the freshest live spot quote when both are available
    /// and match `currency`.
    var effectiveHistory: BitcoinPriceHistory? {
        guard let history, history.currency == currency else { return nil }
        guard let quote, quote.currency == currency else { return history }
        return history.mergingLiveQuote(quote)
    }

    /// Highlighted historical anchor point when inspecting `.open`, `.low`, or `.high`, or `nil` in `.live` mode.
    var inspectedPoint: BitcoinPricePoint? {
        guard let history = effectiveHistory else { return nil }
        switch inspectMode {
        case .live:
            return nil
        case .open:
            return history.firstPoint
        case .low:
            return history.minPoint
        case .high:
            return history.maxPoint
        }
    }

    /// Point currently represented by the headline price readout (inspected anchor or live tip).
    var activePoint: BitcoinPricePoint? {
        inspectedPoint ?? effectiveHistory?.latestPoint
    }

    /// Whether the widget is actively highlighting a specific Open/Low/High anchor point.
    var isInspecting: Bool {
        inspectMode != .live && inspectedPoint != nil
    }

    /// Headline BTC/fiat price to render (inspected point, merged series tip, or spot quote fallback).
    var displayedPrice: Double? {
        inspectedPoint?.pricePerBTC ?? effectiveHistory?.latestPrice ?? quote?.pricePerBTC
    }

    /// Headline BTC/fiat price formatted with standard currency precision (e.g. `"$104,280.00"`, `"¥14,820,000"`).
    var formattedDisplayedPrice: String? {
        displayedPrice.map { currency.formatPrice($0, includeFractionalDigits: true) }
    }

    /// Compact BTC/fiat price formatted cleanly for tight layouts (whole units at or above `1,000`,
    /// or always whole units for zero-decimal currencies like `JPY`).
    var formattedCompactPrice: String? {
        displayedPrice.map {
            currency.formatPrice($0, includeFractionalDigits: $0 < currency.wholeNumberSpotThreshold)
        }
    }

    /// Signed dollar change from period open to the active point.
    var displayedPriceChange: Double? {
        guard let history = effectiveHistory else { return nil }
        if let point = inspectedPoint {
            return history.priceChange(to: point)
        }
        return history.priceChange
    }

    /// Signed percentage change from period open to the active point.
    var displayedPercentChange: Double? {
        guard let history = effectiveHistory else { return nil }
        if let point = inspectedPoint {
            return history.percentChange(to: point)
        }
        return history.percentChange
    }

    /// Signed dollar delta string (e.g. `"+$1,420.50"`).
    var formattedDisplayedPriceChange: String? {
        guard let history = effectiveHistory else { return nil }
        if let point = inspectedPoint {
            return history.formattedPriceChange(to: point)
        }
        return history.formattedPriceChange
    }

    /// Signed percentage delta string (e.g. `"+1.48%"`).
    var formattedDisplayedPercentChange: String? {
        guard let history = effectiveHistory else { return nil }
        if let point = inspectedPoint {
            return history.formattedPercentChange(to: point)
        }
        return history.formattedPercentChange
    }

    /// Combined delta readout (e.g. `"+$1,420.50 (+1.48%)"`).
    var formattedDisplayedDeltaSummary: String? {
        guard let history = effectiveHistory else { return nil }
        if let point = inspectedPoint {
            return history.formattedDeltaSummary(to: point)
        }
        return history.formattedDeltaSummary
    }

    /// Whether the underlying cached price data has passed its staleness threshold.
    ///
    /// Also checks spot quote staleness (`1h`) even when a long-horizon historical series
    /// (`1W`/`1M`/`1Y`/`ALL`) is present, so a stale headline price is never masked.
    var isStale: Bool {
        let quoteIsStale = quote?.isStale() ?? false
        if let history = effectiveHistory {
            if quoteIsStale {
                return true
            }
            if quote == nil && history.isStale(maxAge: BitcoinPriceQuote.staleThresholdSeconds) {
                return true
            }
            return history.isStale()
        }
        return quoteIsStale
    }

    /// Deterministic placeholder snapshot for WidgetKit redaction & initial layout.
    static func placeholder(
        currency: FiatCurrency = .usd,
        timeframe: BitcoinPriceTimeframe = .day,
        now: Date = Date()
    ) -> BitcoinPriceWidgetSnapshot {
        let anchor = currency.demoAnchorPrice
        let history = BitcoinPriceHistory.demoHistory(
            for: timeframe,
            currency: currency,
            anchorPrice: anchor,
            now: now
        )
        let quote = BitcoinPriceQuote(
            pricePerBTC: anchor,
            currency: currency,
            fetchedAt: now,
            serverTimestamp: now,
            source: "demo"
        )
        return BitcoinPriceWidgetSnapshot(
            currency: currency,
            timeframe: timeframe,
            inspectMode: .live,
            history: history,
            quote: quote,
            fetchedAt: now,
            isPlaceholder: true
        )
    }

    /// Deterministic preview snapshot for Widget Gallery previews and SwiftUI previews.
    static func preview(
        currency: FiatCurrency = .usd,
        timeframe: BitcoinPriceTimeframe = .day,
        inspectMode: BitcoinPriceInspectMode = .live,
        now: Date = Date()
    ) -> BitcoinPriceWidgetSnapshot {
        let anchor = currency.demoAnchorPrice
        let history = BitcoinPriceHistory.demoHistory(
            for: timeframe,
            currency: currency,
            anchorPrice: anchor,
            now: now
        )
        let quote = BitcoinPriceQuote(
            pricePerBTC: anchor,
            currency: currency,
            fetchedAt: now,
            serverTimestamp: now,
            source: "demo"
        )
        return BitcoinPriceWidgetSnapshot(
            currency: currency,
            timeframe: timeframe,
            inspectMode: inspectMode,
            history: history,
            quote: quote,
            fetchedAt: now,
            isPlaceholder: false
        )
    }
}

/// Strictly sandboxed public BTC/fiat market-price store for the `BreakerWidgets` extension.
///
/// Security & privacy invariants:
/// - Links only `WalletPriceCore`; has zero access to wallet keys, Keychain items, SQLite databases,
///   or App Groups shared with the main wallet app.
/// - Uses an ephemeral, cookie-free, URLCache-free, redirect-disabled HTTPS `URLSession` with
///   strict chunked streaming byte caps (64 KiB spot, 256 KiB Kraken OHLC, 2 MiB mempool historical
///   fallback — sized conservatively for WidgetKit's ~30 MB memory ceiling).
/// - Persists only public BTC/fiat market series and UI selection state inside the widget extension's
///   own sandbox (`UserDefaults.standard` and `Caches/BreakerWidgets/price-history.v2.json`).
actor WidgetPriceStore {
    static let shared = WidgetPriceStore()

    private enum DefaultsKey {
        static let legacySelectedTimeframe = "breaker.widget.btcPrice.selectedTimeframe"
        static let legacyInspectMode = "breaker.widget.btcPrice.inspectMode"
        static let legacyLastRefreshAt = "breaker.widget.btcPrice.lastRefreshAt"
        static let legacyDeferNetworkFetchUntil = "breaker.widget.btcPrice.deferNetworkFetchUntil"

        static func selectedTimeframe(for currency: FiatCurrency) -> String {
            "breaker.widget.btcPrice.\(currency.rawValue).selectedTimeframe"
        }

        static func inspectMode(for currency: FiatCurrency) -> String {
            "breaker.widget.btcPrice.\(currency.rawValue).inspectMode"
        }

        static func lastRefreshAt(for currency: FiatCurrency) -> String {
            "breaker.widget.btcPrice.\(currency.rawValue).lastRefreshAt"
        }

        static func deferNetworkFetchUntil(for currency: FiatCurrency) -> String {
            "breaker.widget.btcPrice.\(currency.rawValue).deferNetworkFetchUntil"
        }

        static func lastInteractiveRefreshAt(
            for currency: FiatCurrency,
            timeframe: BitcoinPriceTimeframe
        ) -> String {
            "breaker.widget.btcPrice.\(currency.rawValue).\(timeframe.rawValue).lastInteractiveRefreshAt"
        }
    }

    private static let interactiveDeferWindowSeconds: TimeInterval = 12
    private static let maxValidDeferWindowSeconds: TimeInterval = 15
    /// Brief post-completion cooldown for explicit interactive refresh taps per currency/timeframe
    /// so rapid repeat taps do not hammer Kraken/mempool or exhaust WidgetKit's reload budget.
    private static let interactiveRefreshCooldownSeconds: TimeInterval = 5

    private struct LegacyCachedPayload: Codable, Sendable {
        let histories: [String: BitcoinPriceHistory]
        let quote: BitcoinPriceQuote?
        let savedAt: Date
    }

    private struct CurrencyCachedPayload: Codable, Sendable {
        let histories: [String: BitcoinPriceHistory]
        let quote: BitcoinPriceQuote?
    }

    private struct CachedPayloadV2: Codable, Sendable {
        let currencies: [String: CurrencyCachedPayload]
        let savedAt: Date
    }

    private struct HistoryTaskKey: Hashable, Sendable {
        let currency: FiatCurrency
        let timeframe: BitcoinPriceTimeframe
    }

    private struct HistoryFetchResult: Sendable {
        let primary: BitcoinPriceHistory
        let siblingHistories: [BitcoinPriceTimeframe: BitcoinPriceHistory]
    }

    /// Thread-safe `URLSessionDataDelegate` that disables HTTP redirects and enforces strict
    /// per-request response byte caps in chunks (avoiding 1-byte-at-a-time async iteration overhead
    /// and immediately cancelling oversized payloads to respect WidgetKit's ~30 MB Jetsam ceiling).
    private final class BoundedSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private struct PendingTask {
            let maxBytes: Int
            var data: Data
            var exceededLimit: Bool
            var rejectedResponse: Bool
            var continuation: CheckedContinuation<Data?, Never>?
        }

        private let lock = NSLock()
        private var tasks: [Int: PendingTask] = [:]
        private var preCancelledTaskIDs: Set<Int> = []

        func register(
            taskIdentifier: Int,
            maxBytes: Int,
            continuation: CheckedContinuation<Data?, Never>
        ) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if preCancelledTaskIDs.remove(taskIdentifier) != nil {
                return false
            }
            tasks[taskIdentifier] = PendingTask(
                maxBytes: maxBytes,
                data: Data(),
                exceededLimit: false,
                rejectedResponse: false,
                continuation: continuation
            )
            return true
        }

        func cancel(taskIdentifier: Int, task: URLSessionDataTask) {
            let continuation: CheckedContinuation<Data?, Never>?
            let isAlreadyCompleted = (task.state == .completed)
            lock.lock()
            if let removed = tasks.removeValue(forKey: taskIdentifier) {
                continuation = removed.continuation
            } else {
                if !isAlreadyCompleted {
                    preCancelledTaskIDs.insert(taskIdentifier)
                }
                continuation = nil
            }
            lock.unlock()

            task.cancel()
            continuation?.resume(returning: nil)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let taskID = dataTask.taskIdentifier
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode)
            else {
                lock.lock()
                tasks[taskID]?.rejectedResponse = true
                lock.unlock()
                completionHandler(.cancel)
                return
            }

            let disposition: URLSession.ResponseDisposition
            lock.lock()
            if var entry = tasks[taskID] {
                if http.expectedContentLength > Int64(entry.maxBytes) {
                    entry.exceededLimit = true
                    tasks[taskID] = entry
                    disposition = .cancel
                } else {
                    if http.expectedContentLength > 0 {
                        entry.data.reserveCapacity(min(entry.maxBytes, Int(http.expectedContentLength)))
                        tasks[taskID] = entry
                    }
                    disposition = .allow
                }
            } else {
                disposition = .cancel
            }
            lock.unlock()
            completionHandler(disposition)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive data: Data
        ) {
            let taskID = dataTask.taskIdentifier
            var overflowContinuation: CheckedContinuation<Data?, Never>?

            lock.lock()
            if var entry = tasks[taskID] {
                if entry.data.count + data.count > entry.maxBytes {
                    overflowContinuation = entry.continuation
                    tasks.removeValue(forKey: taskID)
                } else {
                    entry.data.append(data)
                    tasks[taskID] = entry
                }
            }
            lock.unlock()

            if let overflowContinuation {
                dataTask.cancel()
                overflowContinuation.resume(returning: nil)
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            let taskID = task.taskIdentifier
            let removed: PendingTask?
            lock.lock()
            preCancelledTaskIDs.remove(taskID)
            removed = tasks.removeValue(forKey: taskID)
            lock.unlock()

            guard let continuation = removed?.continuation else { return }
            guard error == nil,
                  let entry = removed,
                  !entry.exceededLimit,
                  !entry.rejectedResponse,
                  !entry.data.isEmpty
            else {
                continuation.resume(returning: nil)
                return
            }
            continuation.resume(returning: entry.data)
        }
    }

    private static let maxSpotQuoteBytes = 65_536
    /// Minimum spot quote reuse window inside WidgetKit interactive timeframe switching (60 seconds).
    private static let widgetQuoteRefreshIntervalSeconds: TimeInterval = 60
    private static let maxKrakenHistoryBytes = 262_144
    /// Conservative 2 MiB cap for WidgetKit's ~30 MB Jetsam memory budget during JSON decoding.
    private static let maxMempoolHistoricalBytes = 2_097_152
    private static let maxCacheFileBytes = 3 * 1_024 * 1_024

    private let sessionDelegate: BoundedSessionDelegate
    private let session: URLSession
    private var cachedHistoriesByCurrency: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]] = [:]
    private var cachedQuotesByCurrency: [FiatCurrency: BitcoinPriceQuote] = [:]
    private var hasLoadedDiskCache = false
    private var inFlightQuoteTasks: [FiatCurrency: Task<BitcoinPriceQuote?, Never>] = [:]
    private var inFlightHistoryTasks: [HistoryTaskKey: Task<HistoryFetchResult?, Never>] = [:]

    init() {
        let delegate = BoundedSessionDelegate()
        self.sessionDelegate = delegate
        self.session = Self.makeEphemeralSession(delegate: delegate)
    }

    // MARK: - Synchronous Cache Access

    /// Reads the widget's persisted local state and unexpired disk cache without network I/O.
    nonisolated static func loadCachedSnapshotSync(
        currency: FiatCurrency = .usd,
        now: Date = Date()
    ) -> BitcoinPriceWidgetSnapshot {
        let timeframe = readSelectedTimeframe(for: currency)
        let inspectMode = readInspectMode(for: currency)
        let lastRefreshAt = readLastRefreshAt(for: currency)
        let (historiesByCurrency, quotesByCurrency) = readDiskCache(now: now)
        let history = historiesByCurrency[currency]?[timeframe]
        let quote = quotesByCurrency[currency]
        let effectiveFetchedAt = [history?.fetchedAt, quote?.fetchedAt, lastRefreshAt]
            .compactMap { $0 }
            .max()
        return BitcoinPriceWidgetSnapshot(
            currency: currency,
            timeframe: timeframe,
            inspectMode: inspectMode,
            history: history,
            quote: quote,
            fetchedAt: effectiveFetchedAt,
            isPlaceholder: false
        )
    }

    // MARK: - Public Store API

    /// Returns the latest locally cached snapshot with zero network activity.
    func cachedSnapshot(
        currency: FiatCurrency = .usd,
        now: Date = Date()
    ) -> BitcoinPriceWidgetSnapshot {
        ensureDiskCacheLoaded(now: now)
        pruneExpiredCache(now: now)
        return buildSnapshot(
            currency: currency,
            timeframe: Self.readSelectedTimeframe(for: currency),
            inspectMode: Self.readInspectMode(for: currency)
        )
    }

    /// Loads a snapshot for `currency` and its currently selected timeframe, serving fresh cached
    /// data immediately unless `forceRefresh` is `true` or the active timeframe / spot quote needs updating.
    func loadSnapshot(
        currency: FiatCurrency = .usd,
        forceRefresh: Bool = false,
        interactive: Bool = false
    ) async -> BitcoinPriceWidgetSnapshot {
        let now = Date()
        ensureDiskCacheLoaded(now: now)
        pruneExpiredCache(now: now)

        let timeframe = Self.readSelectedTimeframe(for: currency)
        let inspectMode = Self.readInspectMode(for: currency)

        if !forceRefresh, !interactive, Self.shouldDeferNetworkFetch(for: currency, now: now) {
            return buildSnapshot(currency: currency, timeframe: timeframe, inspectMode: inspectMode)
        }

        let existingHistory = cachedHistoriesByCurrency[currency]?[timeframe]
        let existingQuote = cachedQuotesByCurrency[currency]

        let needsHistory = forceRefresh
            || existingHistory == nil
            || !(existingHistory?.isFresh(now: now) ?? false)
        let needsQuote = forceRefresh
            || existingQuote == nil
            || !(existingQuote?.isFresh(now: now, maxAge: Self.widgetQuoteRefreshIntervalSeconds) ?? false)

        guard needsHistory || needsQuote else {
            return buildSnapshot(currency: currency, timeframe: timeframe, inspectMode: inspectMode)
        }

        await fetchAndPersist(
            currency: currency,
            timeframe: timeframe,
            fetchHistory: needsHistory,
            fetchQuote: needsQuote,
            interactive: interactive
        )

        if interactive {
            Self.writeDeferNetworkFetchUntil(
                Date().addingTimeInterval(Self.interactiveDeferWindowSeconds),
                for: currency
            )
        }

        return buildSnapshot(
            currency: currency,
            timeframe: Self.readSelectedTimeframe(for: currency),
            inspectMode: Self.readInspectMode(for: currency)
        )
    }

    /// Updates the selected timeframe for `currency`, resets inspect mode to `.live`, and ensures
    /// the timeframe's history is ready (instant from fresh cache, or a quick bounded fetch when missing/stale).
    func selectTimeframe(
        _ timeframe: BitcoinPriceTimeframe,
        currency: FiatCurrency = .usd
    ) async -> BitcoinPriceWidgetSnapshot {
        let now = Date()
        ensureDiskCacheLoaded(now: now)
        pruneExpiredCache(now: now)

        Self.writeSelectedTimeframe(timeframe, for: currency)
        Self.writeInspectMode(.live, for: currency)

        let existingHistory = cachedHistoriesByCurrency[currency]?[timeframe]
        let existingQuote = cachedQuotesByCurrency[currency]
        let needsHistory = existingHistory == nil || !(existingHistory?.isFresh(now: now) ?? false)
        let needsQuote = existingQuote == nil
            || !(existingQuote?.isFresh(now: now, maxAge: Self.widgetQuoteRefreshIntervalSeconds) ?? false)

        if needsHistory || needsQuote {
            await fetchAndPersist(
                currency: currency,
                timeframe: timeframe,
                fetchHistory: needsHistory,
                fetchQuote: needsQuote,
                interactive: true
            )
        }

        // Prevent the immediate follow-up `timeline()` reload from issuing a redundant fetch
        // (or retrying an offline failure a second time).
        Self.writeDeferNetworkFetchUntil(
            Date().addingTimeInterval(Self.interactiveDeferWindowSeconds),
            for: currency
        )

        return buildSnapshot(
            currency: currency,
            timeframe: Self.readSelectedTimeframe(for: currency),
            inspectMode: Self.readInspectMode(for: currency)
        )
    }

    /// Advances to the next timeframe (`1D -> 1W -> 1M -> 1Y -> ALL -> 1D`) for `currency`,
    /// resets inspect mode, and ensures the new timeframe's history is available.
    func cycleTimeframe(currency: FiatCurrency = .usd) async -> BitcoinPriceWidgetSnapshot {
        let current = Self.readSelectedTimeframe(for: currency)
        let next = Self.nextTimeframe(after: current)
        return await selectTimeframe(next, currency: currency)
    }

    /// Forces a fresh network fetch of both the live spot quote and the active timeframe history
    /// for `currency`, resetting inspect mode to `.live`.
    ///
    /// Enforces a brief post-completion cooldown (`5s` per currency/timeframe) so rapid repeat
    /// taps on Refresh do not hammer Kraken/mempool or exhaust WidgetKit's daily reload budget,
    /// while leaving timeframe cycling/selection completely unthrottled.
    func refreshCurrentTimeframe(currency: FiatCurrency = .usd) async -> BitcoinPriceWidgetSnapshot {
        let now = Date()
        ensureDiskCacheLoaded(now: now)
        pruneExpiredCache(now: now)

        let timeframe = Self.readSelectedTimeframe(for: currency)
        Self.writeInspectMode(.live, for: currency)

        if Self.isWithinInteractiveRefreshCooldown(for: currency, timeframe: timeframe, now: now) {
            Self.writeDeferNetworkFetchUntil(
                now.addingTimeInterval(Self.interactiveDeferWindowSeconds),
                for: currency
            )
            return buildSnapshot(
                currency: currency,
                timeframe: timeframe,
                inspectMode: .live
            )
        }

        let snapshot = await loadSnapshot(currency: currency, forceRefresh: true, interactive: true)
        Self.writeLastInteractiveRefreshAt(Date(), for: currency, timeframe: timeframe)
        return snapshot
    }

    /// Toggles the Open/Low/High point inspection mode instantaneously from local state without
    /// performing any network I/O.
    func toggleInspectMode(
        _ mode: BitcoinPriceInspectMode,
        currency: FiatCurrency = .usd
    ) -> BitcoinPriceWidgetSnapshot {
        let now = Date()
        ensureDiskCacheLoaded(now: now)
        pruneExpiredCache(now: now)

        let timeframe = Self.readSelectedTimeframe(for: currency)
        let current = Self.readInspectMode(for: currency)
        let updated: BitcoinPriceInspectMode = (mode == .live || current == mode) ? .live : mode
        Self.writeInspectMode(updated, for: currency)

        if cachedHistoriesByCurrency[currency]?[timeframe] != nil {
            // Keep the subsequent `timeline()` reload instantaneous with zero network blocking.
            Self.writeDeferNetworkFetchUntil(
                now.addingTimeInterval(Self.interactiveDeferWindowSeconds),
                for: currency
            )
        }

        return buildSnapshot(
            currency: currency,
            timeframe: timeframe,
            inspectMode: updated
        )
    }

    // MARK: - Networking

    private func fetchAndPersist(
        currency: FiatCurrency,
        timeframe: BitcoinPriceTimeframe,
        fetchHistory: Bool,
        fetchQuote: Bool,
        interactive: Bool
    ) async {
        let spotTimeout: TimeInterval = interactive ? 4.5 : 6.0
        let krakenTimeout: TimeInterval = interactive ? 5.0 : 7.0
        let fallbackTimeout: TimeInterval = interactive ? 6.5 : 9.0

        async let quoteResult: BitcoinPriceQuote? = fetchQuote
            ? deduplicatedSpotQuote(for: currency, timeoutSeconds: spotTimeout)
            : nil
        async let historyResult: HistoryFetchResult? = fetchHistory
            ? deduplicatedHistorySeries(
                for: currency,
                timeframe: timeframe,
                krakenTimeoutSeconds: krakenTimeout,
                fallbackTimeoutSeconds: fallbackTimeout
            )
            : nil

        let (newQuote, newHistory) = await (quoteResult, historyResult)

        var didUpdate = false
        if let newQuote, newQuote.currency == currency {
            if let existing = cachedQuotesByCurrency[currency], existing.fetchedAt > newQuote.fetchedAt {
                // Keep newer quote if an overlapping slower fetch completed out of order.
            } else {
                cachedQuotesByCurrency[currency] = newQuote
                didUpdate = true
            }
        }
        if let newHistory, newHistory.primary.currency == currency {
            var currencyHistories = cachedHistoriesByCurrency[currency] ?? [:]
            for (siblingTimeframe, siblingHistory) in newHistory.siblingHistories
                where siblingTimeframe != timeframe && siblingHistory.currency == currency
            {
                if let existing = currencyHistories[siblingTimeframe],
                   existing.fetchedAt > siblingHistory.fetchedAt
                {
                    continue
                }
                currencyHistories[siblingTimeframe] = siblingHistory
                didUpdate = true
            }
            if let existing = currencyHistories[timeframe],
               existing.fetchedAt > newHistory.primary.fetchedAt
            {
                // Keep newer primary history if an overlapping slower fetch completed out of order.
            } else {
                currencyHistories[timeframe] = newHistory.primary
                didUpdate = true
            }
            cachedHistoriesByCurrency[currency] = currencyHistories
        }

        if didUpdate {
            let refreshDate = Date()
            Self.writeLastRefreshAt(refreshDate, for: currency)
            Self.writeDiskCache(
                historiesByCurrency: cachedHistoriesByCurrency,
                quotesByCurrency: cachedQuotesByCurrency,
                savedAt: refreshDate
            )
        }
    }

    private func deduplicatedSpotQuote(
        for currency: FiatCurrency,
        timeoutSeconds: TimeInterval
    ) async -> BitcoinPriceQuote? {
        if let existingTask = inFlightQuoteTasks[currency] {
            return await existingTask.value
        }
        let task = Task<BitcoinPriceQuote?, Never> {
            await self.fetchSpotQuote(for: currency, timeoutSeconds: timeoutSeconds)
        }
        inFlightQuoteTasks[currency] = task
        let result = await task.value
        inFlightQuoteTasks[currency] = nil
        return result
    }

    private func deduplicatedHistorySeries(
        for currency: FiatCurrency,
        timeframe: BitcoinPriceTimeframe,
        krakenTimeoutSeconds: TimeInterval,
        fallbackTimeoutSeconds: TimeInterval
    ) async -> HistoryFetchResult? {
        let key = HistoryTaskKey(currency: currency, timeframe: timeframe)
        if let existingTask = inFlightHistoryTasks[key] {
            return await existingTask.value
        }
        let task = Task<HistoryFetchResult?, Never> {
            await self.fetchHistorySeries(
                for: currency,
                timeframe: timeframe,
                krakenTimeoutSeconds: krakenTimeoutSeconds,
                fallbackTimeoutSeconds: fallbackTimeoutSeconds
            )
        }
        inFlightHistoryTasks[key] = task
        let result = await task.value
        inFlightHistoryTasks[key] = nil
        return result
    }

    private func fetchSpotQuote(
        for currency: FiatCurrency,
        timeoutSeconds: TimeInterval
    ) async -> BitcoinPriceQuote? {
        // 1. Primary: Kraken public spot ticker (real-time trade price matching OHLC candles).
        if let krakenURL = URL(string: BitcoinPriceQuote.krakenTickerURL(for: currency)),
           let data = await fetchBoundedJSON(
               from: krakenURL,
               maxBytes: Self.maxSpotQuoteBytes,
               timeoutSeconds: timeoutSeconds
           ),
           let quote = BitcoinPriceQuote.parseKrakenTickerJSON(
               data,
               currency: currency,
               fetchedAt: Date()
           )
        {
            return quote
        }

        guard !Task.isCancelled else { return nil }

        // 2. Fallback: mempool.space spot prices endpoint.
        guard let url = URL(string: BitcoinPriceQuote.mempoolPricesURL),
              let data = await fetchBoundedJSON(
                  from: url,
                  maxBytes: Self.maxSpotQuoteBytes,
                  timeoutSeconds: timeoutSeconds
              )
        else {
            return nil
        }
        return BitcoinPriceQuote.parseMempoolPricesJSON(
            data,
            currency: currency,
            fetchedAt: Date()
        )
    }

    private func fetchHistorySeries(
        for currency: FiatCurrency,
        timeframe: BitcoinPriceTimeframe,
        krakenTimeoutSeconds: TimeInterval,
        fallbackTimeoutSeconds: TimeInterval
    ) async -> HistoryFetchResult? {
        let now = Date()

        // 1. Primary: Kraken unauthenticated public OHLC endpoint (compact 8–57 KiB response).
        if let krakenURL = URL(string: timeframe.krakenOHLCURL(for: currency, now: now)),
           let data = await fetchBoundedJSON(
               from: krakenURL,
               maxBytes: Self.maxKrakenHistoryBytes,
               timeoutSeconds: krakenTimeoutSeconds
           ),
           let history = BitcoinPriceHistory.parseKrakenOHLCJSON(
               data,
               timeframe: timeframe,
               currency: currency,
               now: now,
               fetchedAt: Date()
           )
        {
            return HistoryFetchResult(primary: history, siblingHistories: [:])
        }

        guard !Task.isCancelled else { return nil }

        // 2. Fallback: mempool.space historical price endpoint (caches all 5 timeframes at once).
        if let mempoolURL = URL(string: BitcoinPriceTimeframe.mempoolHistoricalPricesURL(for: currency)),
           let data = await fetchBoundedJSON(
               from: mempoolURL,
               maxBytes: Self.maxMempoolHistoricalBytes,
               timeoutSeconds: fallbackTimeoutSeconds
           )
        {
            let fetchedAt = Date()
            let allHistories: [BitcoinPriceTimeframe: BitcoinPriceHistory] = autoreleasepool {
                BitcoinPriceHistory.parseAllMempoolHistoricalPricesJSON(
                    data,
                    currency: currency,
                    now: now,
                    fetchedAt: fetchedAt
                )
            }
            if let primary = allHistories[timeframe] {
                return HistoryFetchResult(primary: primary, siblingHistories: allHistories)
            }
        }

        return nil
    }

    private func fetchBoundedJSON(
        from url: URL,
        maxBytes: Int,
        timeoutSeconds: TimeInterval
    ) async -> Data? {
        guard !Task.isCancelled, url.scheme?.lowercased() == "https" else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let dataTask = session.dataTask(with: request)
        let taskID = dataTask.taskIdentifier
        let delegate = sessionDelegate

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldResume = delegate.register(
                    taskIdentifier: taskID,
                    maxBytes: maxBytes,
                    continuation: continuation
                )
                if shouldResume {
                    dataTask.resume()
                } else {
                    continuation.resume(returning: nil)
                }
            }
        } onCancel: {
            delegate.cancel(taskIdentifier: taskID, task: dataTask)
        }
    }

    private static func makeEphemeralSession(delegate: BoundedSessionDelegate) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCredentialStorage = nil
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    // MARK: - Snapshot & Cache Helpers

    private func buildSnapshot(
        currency: FiatCurrency,
        timeframe: BitcoinPriceTimeframe,
        inspectMode: BitcoinPriceInspectMode
    ) -> BitcoinPriceWidgetSnapshot {
        let history = cachedHistoriesByCurrency[currency]?[timeframe]
        let quote = cachedQuotesByCurrency[currency]
        let lastRefreshAt = Self.readLastRefreshAt(for: currency)
        let effectiveFetchedAt = [history?.fetchedAt, quote?.fetchedAt, lastRefreshAt]
            .compactMap { $0 }
            .max()
        return BitcoinPriceWidgetSnapshot(
            currency: currency,
            timeframe: timeframe,
            inspectMode: inspectMode,
            history: history,
            quote: quote,
            fetchedAt: effectiveFetchedAt,
            isPlaceholder: false
        )
    }

    private func ensureDiskCacheLoaded(now: Date) {
        guard !hasLoadedDiskCache else { return }
        let (historiesByCurrency, quotesByCurrency) = Self.readDiskCache(now: now)
        cachedHistoriesByCurrency = historiesByCurrency
        cachedQuotesByCurrency = quotesByCurrency
        hasLoadedDiskCache = true
    }

    private func pruneExpiredCache(now: Date) {
        var prunedHistories: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]] = [:]
        for (currency, histories) in cachedHistoriesByCurrency {
            let valid = histories.filter { timeframe, history in
                history.currency == currency
                    && !history.isStale(now: now, maxAge: timeframe.maxCachedAgeSeconds)
            }
            if !valid.isEmpty {
                prunedHistories[currency] = valid
            }
        }
        cachedHistoriesByCurrency = prunedHistories

        cachedQuotesByCurrency = cachedQuotesByCurrency.filter { currency, quote in
            quote.currency == currency
                && !quote.isStale(now: now, maxAge: BitcoinPriceQuote.maxCachedAgeSeconds)
        }
    }

    private static func nextTimeframe(after current: BitcoinPriceTimeframe) -> BitcoinPriceTimeframe {
        let all = BitcoinPriceTimeframe.allCases
        guard let index = all.firstIndex(of: current) else {
            return .day
        }
        return all[(index + 1) % all.count]
    }

    // MARK: - Extension-Local UserDefaults

    private static func readSelectedTimeframe(for currency: FiatCurrency) -> BitcoinPriceTimeframe {
        let key = DefaultsKey.selectedTimeframe(for: currency)
        if let raw = UserDefaults.standard.string(forKey: key),
           let timeframe = BitcoinPriceTimeframe(rawValue: raw)
        {
            return timeframe
        }
        if currency == .usd,
           let legacyRaw = UserDefaults.standard.string(forKey: DefaultsKey.legacySelectedTimeframe),
           let timeframe = BitcoinPriceTimeframe(rawValue: legacyRaw)
        {
            return timeframe
        }
        return .day
    }

    private static func writeSelectedTimeframe(_ timeframe: BitcoinPriceTimeframe, for currency: FiatCurrency) {
        UserDefaults.standard.set(timeframe.rawValue, forKey: DefaultsKey.selectedTimeframe(for: currency))
    }

    private static func readInspectMode(for currency: FiatCurrency) -> BitcoinPriceInspectMode {
        let key = DefaultsKey.inspectMode(for: currency)
        if let raw = UserDefaults.standard.string(forKey: key),
           let mode = BitcoinPriceInspectMode(rawValue: raw)
        {
            return mode
        }
        if currency == .usd,
           let legacyRaw = UserDefaults.standard.string(forKey: DefaultsKey.legacyInspectMode),
           let mode = BitcoinPriceInspectMode(rawValue: legacyRaw)
        {
            return mode
        }
        return .live
    }

    private static func writeInspectMode(_ mode: BitcoinPriceInspectMode, for currency: FiatCurrency) {
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKey.inspectMode(for: currency))
    }

    private static func readLastRefreshAt(for currency: FiatCurrency) -> Date? {
        let key = DefaultsKey.lastRefreshAt(for: currency)
        let timestamp = UserDefaults.standard.double(forKey: key)
        if timestamp > BitcoinPricePoint.earliestValidTimestamp {
            return Date(timeIntervalSince1970: timestamp)
        }
        if currency == .usd {
            let legacyTimestamp = UserDefaults.standard.double(forKey: DefaultsKey.legacyLastRefreshAt)
            if legacyTimestamp > BitcoinPricePoint.earliestValidTimestamp {
                return Date(timeIntervalSince1970: legacyTimestamp)
            }
        }
        return nil
    }

    private static func writeLastRefreshAt(_ date: Date, for currency: FiatCurrency) {
        UserDefaults.standard.set(date.timeIntervalSince1970, forKey: DefaultsKey.lastRefreshAt(for: currency))
    }

    private static func writeDeferNetworkFetchUntil(_ date: Date, for currency: FiatCurrency) {
        UserDefaults.standard.set(
            date.timeIntervalSince1970,
            forKey: DefaultsKey.deferNetworkFetchUntil(for: currency)
        )
    }

    private static func shouldDeferNetworkFetch(for currency: FiatCurrency, now: Date) -> Bool {
        let key = DefaultsKey.deferNetworkFetchUntil(for: currency)
        let deadlineSeconds = UserDefaults.standard.double(forKey: key)
        guard deadlineSeconds > 0 else { return false }
        let remaining = deadlineSeconds - now.timeIntervalSince1970
        if remaining > 0 && remaining <= maxValidDeferWindowSeconds {
            return true
        }
        UserDefaults.standard.removeObject(forKey: key)
        return false
    }

    private static func writeLastInteractiveRefreshAt(
        _ date: Date,
        for currency: FiatCurrency,
        timeframe: BitcoinPriceTimeframe
    ) {
        UserDefaults.standard.set(
            date.timeIntervalSince1970,
            forKey: DefaultsKey.lastInteractiveRefreshAt(for: currency, timeframe: timeframe)
        )
    }

    private static func isWithinInteractiveRefreshCooldown(
        for currency: FiatCurrency,
        timeframe: BitcoinPriceTimeframe,
        now: Date
    ) -> Bool {
        let key = DefaultsKey.lastInteractiveRefreshAt(for: currency, timeframe: timeframe)
        let timestamp = UserDefaults.standard.double(forKey: key)
        guard timestamp > 0 else { return false }
        let elapsed = now.timeIntervalSince1970 - timestamp
        if elapsed >= 0 && elapsed < interactiveRefreshCooldownSeconds {
            return true
        }
        // Clear expired or future-skewed timestamps so clock adjustments never block refreshes.
        UserDefaults.standard.removeObject(forKey: key)
        return false
    }

    // MARK: - Extension-Local Disk Cache (`Caches/BreakerWidgets/price-history.v2.json`)

    private static func legacyCacheFileURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("BreakerWidgets", isDirectory: true)
            .appendingPathComponent("price-history.v1.json")
    }

    private static func cacheFileURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("BreakerWidgets", isDirectory: true)
            .appendingPathComponent("price-history.v2.json")
    }

    private static func readDiskCache(
        now: Date
    ) -> ([FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]], [FiatCurrency: BitcoinPriceQuote]) {
        if let url = cacheFileURL(),
           let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileSize = (attributes[.size] as? NSNumber)?.intValue,
           fileSize > 0,
           fileSize <= maxCacheFileBytes,
           let data = try? Data(contentsOf: url),
           let payload = try? JSONDecoder().decode(CachedPayloadV2.self, from: data)
        {
            var historiesByCurrency: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]] = [:]
            var quotesByCurrency: [FiatCurrency: BitcoinPriceQuote] = [:]

            for (rawCurrency, currencyPayload) in payload.currencies {
                guard let currency = FiatCurrency(rawValue: rawCurrency) else { continue }
                var histories: [BitcoinPriceTimeframe: BitcoinPriceHistory] = [:]
                for (rawTF, history) in currencyPayload.histories {
                    guard let timeframe = BitcoinPriceTimeframe(rawValue: rawTF),
                          timeframe == history.timeframe,
                          currency == history.currency,
                          !history.isStale(now: now, maxAge: timeframe.maxCachedAgeSeconds)
                    else {
                        continue
                    }
                    histories[timeframe] = history
                }
                if !histories.isEmpty {
                    historiesByCurrency[currency] = histories
                }
                if let quote = currencyPayload.quote,
                   quote.currency == currency,
                   !quote.isStale(now: now, maxAge: BitcoinPriceQuote.maxCachedAgeSeconds)
                {
                    quotesByCurrency[currency] = quote
                }
            }
            return (historiesByCurrency, quotesByCurrency)
        }

        // Transparent fallback for legacy single-currency USD v1 disk cache.
        if let legacyURL = legacyCacheFileURL(),
           let attributes = try? FileManager.default.attributesOfItem(atPath: legacyURL.path),
           let fileSize = (attributes[.size] as? NSNumber)?.intValue,
           fileSize > 0,
           fileSize <= maxCacheFileBytes,
           let data = try? Data(contentsOf: legacyURL),
           let payload = try? JSONDecoder().decode(LegacyCachedPayload.self, from: data)
        {
            var histories: [BitcoinPriceTimeframe: BitcoinPriceHistory] = [:]
            for (rawKey, history) in payload.histories {
                guard let timeframe = BitcoinPriceTimeframe(rawValue: rawKey),
                      timeframe == history.timeframe,
                      history.currency == .usd,
                      !history.isStale(now: now, maxAge: timeframe.maxCachedAgeSeconds)
                else {
                    continue
                }
                histories[timeframe] = history
            }
            var historiesByCurrency: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]] = [:]
            if !histories.isEmpty {
                historiesByCurrency[.usd] = histories
            }
            var quotesByCurrency: [FiatCurrency: BitcoinPriceQuote] = [:]
            if let quote = payload.quote,
               quote.currency == .usd,
               !quote.isStale(now: now, maxAge: BitcoinPriceQuote.maxCachedAgeSeconds)
            {
                quotesByCurrency[.usd] = quote
            }
            return (historiesByCurrency, quotesByCurrency)
        }

        return ([:], [:])
    }

    private static func writeDiskCache(
        historiesByCurrency: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]],
        quotesByCurrency: [FiatCurrency: BitcoinPriceQuote],
        savedAt: Date
    ) {
        guard let url = cacheFileURL() else { return }
        let allCurrencies = Set(historiesByCurrency.keys).union(quotesByCurrency.keys)
        var currencyPayloads: [String: CurrencyCachedPayload] = [:]
        for currency in allCurrencies {
            let validHistories = Dictionary(
                uniqueKeysWithValues: (historiesByCurrency[currency] ?? [:]).compactMap { tf, history -> (String, BitcoinPriceHistory)? in
                    guard history.currency == currency, history.timeframe == tf else { return nil }
                    return (tf.rawValue, history)
                }
            )
            let validQuote = quotesByCurrency[currency]?.currency == currency ? quotesByCurrency[currency] : nil
            if !validHistories.isEmpty || validQuote != nil {
                currencyPayloads[currency.rawValue] = CurrencyCachedPayload(
                    histories: validHistories,
                    quote: validQuote
                )
            }
        }
        let payload = CachedPayloadV2(currencies: currencyPayloads, savedAt: savedAt)
        guard let data = try? JSONEncoder().encode(payload),
              data.count <= maxCacheFileBytes
        else {
            return
        }

        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )

        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var excludedDir = dir
        try? excludedDir.setResourceValues(resourceValues)

        #if os(iOS)
        // Public market prices use UntilFirstUserAuthentication so background WidgetKit reloads
        // remain readable while the device is locked (zero wallet data is ever stored here).
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: url.path)
        var excludedFile = url
        try? excludedFile.setResourceValues(resourceValues)
        #else
        // Create temp file directly with 0o600 permissions inside the 0o700 cache directory,
        // exclude from backups, and atomically rename into place (zero 0o644 window).
        let tempURL = dir.appendingPathComponent(".price-history.\(UUID().uuidString).tmp")
        guard fm.createFile(
            atPath: tempURL.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o600))]
        ) else {
            return
        }
        var excludedTemp = tempURL
        try? excludedTemp.setResourceValues(resourceValues)
        if rename(tempURL.path, url.path) != 0 {
            try? fm.removeItem(at: tempURL)
        }
        #endif
    }
}
