import Foundation

/// Supported historical chart timeframes for Mainnet BTC/fiat price history.
public enum BitcoinPriceTimeframe: String, CaseIterable, Identifiable, Codable, Sendable {
    case day = "1D"
    case week = "1W"
    case month = "1M"
    case year = "1Y"
    case all = "ALL"

    /// Public `mempool.space` historical price endpoint used as a Tor-friendly fallback for `currency`.
    public static func mempoolHistoricalPricesURL(for currency: FiatCurrency = .usd) -> String {
        "https://mempool.space/api/v1/historical-price?currency=\(currency.mempoolCurrencyKey)"
    }

    public var id: String { rawValue }

    /// Short selector label (e.g. `"1D"`, `"1W"`, `"1M"`, `"1Y"`, `"ALL"`).
    public var shortLabel: String { rawValue }

    /// Human-readable delta period label shown beside the price change readout.
    public var periodLabel: String {
        switch self {
        case .day: return "Past day"
        case .week: return "Past week"
        case .month: return "Past month"
        case .year: return "Past year"
        case .all: return "All time"
        }
    }

    /// Descriptive VoiceOver label for the timeframe selector button.
    public var accessibilityLabel: String {
        switch self {
        case .day: return "1 day"
        case .week: return "1 week"
        case .month: return "1 month"
        case .year: return "1 year"
        case .all: return "All time"
        }
    }

    /// Rolling window duration in seconds, or `nil` for full available history (`.all`).
    public var durationSeconds: TimeInterval? {
        switch self {
        case .day: return 24 * 60 * 60
        case .week: return 7 * 24 * 60 * 60
        case .month: return 30 * 24 * 60 * 60
        case .year: return 365 * 24 * 60 * 60
        case .all: return nil
        }
    }

    /// Minimum interval before automatically re-fetching this timeframe from the network.
    public var refreshIntervalSeconds: TimeInterval {
        switch self {
        case .day: return 180
        case .week: return 600
        case .month: return 1_800
        case .year: return 3_600
        case .all: return 21_600
        }
    }

    /// Age after which a cached series is considered stale for freshness indicators.
    public var staleThresholdSeconds: TimeInterval {
        switch self {
        case .day: return 3_600
        case .week: return 10_800
        case .month: return 21_600
        case .year: return 86_400
        case .all: return 172_800
        }
    }

    /// Maximum age after which a disk-cached series expires and is hidden until refreshed.
    public var maxCachedAgeSeconds: TimeInterval {
        switch self {
        case .day: return 24 * 60 * 60
        case .week: return 3 * 24 * 60 * 60
        case .month: return 7 * 24 * 60 * 60
        case .year: return 14 * 24 * 60 * 60
        case .all: return 30 * 24 * 60 * 60
        }
    }

    /// Kraken public OHLC candle interval in minutes.
    public var krakenIntervalMinutes: Int {
        switch self {
        case .day: return 5
        case .week: return 60
        case .month: return 240
        case .year: return 1_440
        case .all: return 10_080
        }
    }

    /// Maximum points retained after parsing/downsampling for smooth chart rendering and compact caching.
    public var maxChartPoints: Int {
        switch self {
        case .day: return 288
        case .week: return 168
        case .month: return 180
        case .year: return 365
        case .all: return 360
        }
    }

    /// Public, unauthenticated Kraken OHLC endpoint URL for this timeframe and `currency`.
    public func krakenOHLCURL(for currency: FiatCurrency = .usd, now: Date = Date()) -> String {
        let base = "https://api.kraken.com/0/public/OHLC?pair=\(currency.krakenPair)&interval=\(krakenIntervalMinutes)"
        guard let duration = durationSeconds else {
            return base
        }
        // Include one extra candle interval so the opening anchor at the start of the window is present.
        let lookback = duration + TimeInterval(krakenIntervalMinutes * 60)
        let since = max(Int64(BitcoinPricePoint.earliestValidTimestamp), Int64(floor(now.timeIntervalSince1970 - lookback)))
        return "\(base)&since=\(since)"
    }
}

/// A single validated BTC/fiat historical price observation.
public struct BitcoinPricePoint: Identifiable, Equatable, Codable, Sendable {
    /// Bitcoin genesis block timestamp (Jan 3, 2009 18:15:05 UTC).
    public static let earliestValidTimestamp: TimeInterval = 1_231_006_505

    public let timestamp: Date
    public let pricePerBTC: Double

    public var id: TimeInterval { timestamp.timeIntervalSince1970 }

    public init?(timestamp: Date, pricePerBTC: Double, currency: FiatCurrency = .usd) {
        let seconds = timestamp.timeIntervalSince1970
        guard seconds.isFinite,
              seconds >= Self.earliestValidTimestamp,
              pricePerBTC.isFinite,
              currency.validHistoricalPriceRange.contains(pricePerBTC)
        else {
            return nil
        }
        self.timestamp = timestamp
        self.pricePerBTC = pricePerBTC
    }

    /// Internal non-failable initializer for pre-validated constant/fallback points.
    fileprivate init(validatedTimestamp: Date, pricePerBTC: Double) {
        self.timestamp = validatedTimestamp
        self.pricePerBTC = pricePerBTC
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp
        case pricePerBTC
        case usdPerBTC
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let timestamp = try container.decode(Date.self, forKey: .timestamp)
        let decodedPrice: Double
        if let price = try container.decodeIfPresent(Double.self, forKey: .pricePerBTC) {
            decodedPrice = price
        } else if let legacyUSD = try container.decodeIfPresent(Double.self, forKey: .usdPerBTC) {
            decodedPrice = legacyUSD
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.pricePerBTC,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing pricePerBTC for BitcoinPricePoint."
                )
            )
        }

        let seconds = timestamp.timeIntervalSince1970
        guard seconds.isFinite,
              seconds >= Self.earliestValidTimestamp,
              decodedPrice.isFinite,
              FiatCurrency.allCurrenciesValidHistoricalPriceRange.contains(decodedPrice)
        else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Invalid BitcoinPricePoint timestamp or price bounds."
                )
            )
        }
        self.timestamp = timestamp
        self.pricePerBTC = decodedPrice
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(pricePerBTC, forKey: .pricePerBTC)
    }
}

/// Immutable, validated BTC/fiat price history series for a single `(FiatCurrency, BitcoinPriceTimeframe)`.
///
/// Pricing is strictly optional, mainnet-only, and never touches wallet keys, addresses, or balances.
public struct BitcoinPriceHistory: Equatable, Codable, Sendable {
    /// Maximum tolerated forward clock skew on server timestamps (1 hour).
    public static let maxFutureTimestampSkewSeconds: TimeInterval = 3_600

    public let timeframe: BitcoinPriceTimeframe
    public let currency: FiatCurrency
    public let points: [BitcoinPricePoint]
    public let fetchedAt: Date
    public let source: String
    /// Lowest-priced point in the series (earliest occurrence on exact price ties), precomputed at `init`.
    public let minPoint: BitcoinPricePoint
    /// Highest-priced point in the series (earliest occurrence on exact price ties), precomputed at `init`.
    public let maxPoint: BitcoinPricePoint

    public init?(
        timeframe: BitcoinPriceTimeframe,
        currency: FiatCurrency = .usd,
        points: [BitcoinPricePoint],
        fetchedAt: Date = Date(),
        source: String
    ) {
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let validRange = currency.validHistoricalPriceRange
        guard points.allSatisfy({ $0.pricePerBTC.isFinite && validRange.contains($0.pricePerBTC) }) else {
            return nil
        }
        let normalized = Self.sortAndDeduplicate(points)
        guard normalized.count >= 2 else {
            return nil
        }
        let (minPt, maxPt) = Self.computeExtrema(for: normalized)
        self.timeframe = timeframe
        self.currency = currency
        self.points = normalized
        self.fetchedAt = fetchedAt
        self.source = source
        self.minPoint = minPt
        self.maxPoint = maxPt
    }

    /// Internal non-failable initializer for guaranteed-valid fallback series.
    private init(
        validatedTimeframe: BitcoinPriceTimeframe,
        currency: FiatCurrency,
        points: [BitcoinPricePoint],
        fetchedAt: Date,
        source: String
    ) {
        let (minPt, maxPt) = Self.computeExtrema(for: points)
        self.timeframe = validatedTimeframe
        self.currency = currency
        self.points = points
        self.fetchedAt = fetchedAt
        self.source = source
        self.minPoint = minPt
        self.maxPoint = maxPt
    }

    private static func computeExtrema(
        for points: [BitcoinPricePoint]
    ) -> (min: BitcoinPricePoint, max: BitcoinPricePoint) {
        var minPt = points[0]
        var maxPt = points[0]
        for point in points.dropFirst() {
            if point.pricePerBTC < minPt.pricePerBTC {
                minPt = point
            }
            if point.pricePerBTC > maxPt.pricePerBTC {
                maxPt = point
            }
        }
        return (minPt, maxPt)
    }

    private enum CodingKeys: String, CodingKey {
        case timeframe
        case currency
        case points
        case fetchedAt
        case source
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let timeframe = try container.decode(BitcoinPriceTimeframe.self, forKey: .timeframe)
        let currency = try container.decodeIfPresent(FiatCurrency.self, forKey: .currency) ?? .usd
        let points = try container.decode([BitcoinPricePoint].self, forKey: .points)
        let fetchedAt = try container.decode(Date.self, forKey: .fetchedAt)
        let source = try container.decode(String.self, forKey: .source)
        guard let validated = BitcoinPriceHistory(
            timeframe: timeframe,
            currency: currency,
            points: points,
            fetchedAt: fetchedAt,
            source: source
        ) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "BitcoinPriceHistory requires at least 2 currency-valid points and a non-empty source."
                )
            )
        }
        self = validated
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(timeframe, forKey: .timeframe)
        try container.encode(currency, forKey: .currency)
        try container.encode(points, forKey: .points)
        try container.encode(fetchedAt, forKey: .fetchedAt)
        try container.encode(source, forKey: .source)
    }

    // MARK: - Computed Statistics

    /// Earliest point in the series (period opening reference baseline).
    public var firstPoint: BitcoinPricePoint { points[0] }

    /// Most recent point in the series.
    public var latestPoint: BitcoinPricePoint { points[points.count - 1] }

    public var firstPrice: Double { firstPoint.pricePerBTC }
    public var latestPrice: Double { latestPoint.pricePerBTC }

    /// Lowest BTC/fiat price in the series (O(1) precomputed at `init`).
    public var minPrice: Double {
        minPoint.pricePerBTC
    }

    /// Highest BTC/fiat price in the series (O(1) precomputed at `init`).
    public var maxPrice: Double {
        maxPoint.pricePerBTC
    }

    public var priceChange: Double {
        latestPrice - firstPrice
    }

    public var percentChange: Double {
        percentChange(to: latestPoint)
    }

    public var isPositive: Bool {
        priceChange >= 0
    }

    public var isNegative: Bool {
        priceChange < 0
    }

    public func priceChange(to point: BitcoinPricePoint) -> Double {
        point.pricePerBTC - firstPrice
    }

    public func percentChange(to point: BitcoinPricePoint) -> Double {
        guard firstPrice > 0 else { return 0 }
        return ((point.pricePerBTC - firstPrice) / firstPrice) * 100.0
    }

    // MARK: - Freshness & Staleness

    public func isFresh(now: Date = Date(), maxAge: TimeInterval? = nil) -> Bool {
        let limit = maxAge ?? timeframe.refreshIntervalSeconds
        let age = now.timeIntervalSince(fetchedAt)
        return age >= -60 && age < limit
    }

    public func isStale(now: Date = Date(), maxAge: TimeInterval? = nil) -> Bool {
        let limit = maxAge ?? timeframe.staleThresholdSeconds
        let age = now.timeIntervalSince(fetchedAt)
        return age < -60 || age >= limit
    }

    // MARK: - Deterministic Formatting

    /// Latest BTC/fiat price formatted with standard currency precision (e.g. `"$104,280.00"`, `"¥14,820,000"`).
    public var formattedLatestPrice: String {
        currency.formatPrice(latestPrice, includeFractionalDigits: true)
    }

    /// Latest BTC/fiat price formatted cleanly (whole units when `>= 1,000` or for zero-decimal currencies).
    public var formattedLatestWholePrice: String {
        currency.formatPrice(
            latestPrice,
            includeFractionalDigits: latestPrice < currency.wholeNumberSpotThreshold
        )
    }

    /// Signed fiat delta for the full timeframe (e.g. `"+$1,420.50"`, `"-€312.25"`, `"+¥215,000"`).
    public var formattedPriceChange: String {
        currency.formatSignedDelta(priceChange, includeFractionalDigits: true)
    }

    /// Signed percentage delta for the full timeframe (e.g. `"+1.48%"` or `"-0.32%"`).
    public var formattedPercentChange: String {
        Self.formatSignedPercent(percentChange)
    }

    /// Combined delta readout (e.g. `"+$1,420.50 (+1.48%)"` or `"+¥215,000 (+1.48%)"`).
    public var formattedDeltaSummary: String {
        formattedDeltaSummary(to: latestPoint)
    }

    public func formattedPriceChange(to point: BitcoinPricePoint) -> String {
        currency.formatSignedDelta(priceChange(to: point), includeFractionalDigits: true)
    }

    public func formattedPercentChange(to point: BitcoinPricePoint) -> String {
        Self.formatSignedPercent(percentChange(to: point))
    }

    public func formattedDeltaSummary(to point: BitcoinPricePoint) -> String {
        "\(formattedPriceChange(to: point)) (\(formattedPercentChange(to: point)))"
    }

    /// Deterministic `en_US_POSIX` fiat price formatter matching `FiatCurrency` and `BitcoinPriceQuote`.
    public static func formatPrice(
        _ price: Double,
        currency: FiatCurrency = .usd,
        includeFractionalDigits: Bool = true
    ) -> String {
        currency.formatPrice(price, includeFractionalDigits: includeFractionalDigits)
    }

    /// Deterministic `en_US_POSIX` signed fiat delta formatter (avoids negative zero like `"-$0.00"` or `"-¥0"`).
    public static func formatSignedDelta(
        _ delta: Double,
        currency: FiatCurrency = .usd,
        includeFractionalDigits: Bool = true
    ) -> String {
        currency.formatSignedDelta(delta, includeFractionalDigits: includeFractionalDigits)
    }

    /// Deterministic `en_US_POSIX` signed percentage formatter (avoids negative zero like `"-0.00%"`).
    public static func formatSignedPercent(_ percent: Double) -> String {
        guard percent.isFinite else { return "+0.00%" }
        let rounded = roundedMagnitude(abs(percent), fractionDigits: 2)
        let sign = (percent < 0 && rounded > .zero) ? "-" : "+"
        let formatted = BitcoinPriceQuote.formatDecimalCurrency(rounded, fractionDigits: 2)
        return "\(sign)\(formatted)%"
    }

    private static func roundedMagnitude(_ magnitude: Double, fractionDigits: Int) -> Decimal {
        var source = Decimal(magnitude)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, fractionDigits, .plain)
        return rounded
    }

    // MARK: - Live Spot Quote Merging

    /// Synchronizes the chart's trailing point with a fresher live `BitcoinPriceQuote` of the
    /// **same** `FiatCurrency` so the chart header price and spot valuation never drift apart
    /// or mix currencies.
    public func mergingLiveQuote(_ quote: BitcoinPriceQuote) -> BitcoinPriceHistory {
        guard quote.currency == currency else {
            return self
        }
        let quoteTime = quote.serverTimestamp ?? quote.fetchedAt
        let isNewerQuote = quote.fetchedAt >= fetchedAt || quoteTime >= latestPoint.timestamp
        guard isNewerQuote, quoteTime >= firstPoint.timestamp else {
            return self
        }

        var updatedPoints = points
        let effectiveTime = max(latestPoint.timestamp, quoteTime)
        guard let mergedPoint = BitcoinPricePoint(
            timestamp: effectiveTime,
            pricePerBTC: quote.pricePerBTC,
            currency: currency
        ) else {
            return self
        }

        if effectiveTime.timeIntervalSince(latestPoint.timestamp) > 60 {
            updatedPoints.append(mergedPoint)
        } else {
            updatedPoints[updatedPoints.count - 1] = mergedPoint
        }

        // Fast path: `points` is already strictly ascending with >= 2 points and
        // `effectiveTime >= latestPoint.timestamp`, so replacing or appending the tail
        // preserves strict ascending order without re-running O(N log N) sortAndDeduplicate.
        return BitcoinPriceHistory(
            validatedTimeframe: timeframe,
            currency: currency,
            points: updatedPoints,
            fetchedAt: max(fetchedAt, quote.fetchedAt),
            source: source
        )
    }

    // MARK: - API Parsers

    /// Parses a public Kraken OHLC response (`https://api.kraken.com/0/public/OHLC?pair=<krakenPair>&interval=...`).
    ///
    /// Expected payload shape:
    /// `{"error":[],"result":{"XXBTZUSD":[[1798557900,"47976.6","48218.8","47890.0","48194.9","48110.2","12.34",89],...],"last":1798643700}}`
    public static func parseKrakenOHLCJSON(
        _ data: Data,
        timeframe: BitcoinPriceTimeframe,
        currency: FiatCurrency = .usd,
        now: Date = Date(),
        fetchedAt: Date = Date()
    ) -> BitcoinPriceHistory? {
        struct Response: Decodable {
            let error: [String]
            let result: [String: ResultValue]?
        }

        enum ResultValue: Decodable {
            case candles([[CandleField]])
            case ignored

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let candles = try? container.decode([[CandleField]].self) {
                    self = .candles(candles)
                } else {
                    self = .ignored
                }
            }
        }

        enum CandleField: Decodable {
            case number(Double)
            case string(String)
            case other

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                // Reject booleans explicitly before numeric decoding so JSON `true`/`false`
                // are never interpreted as timestamps or prices.
                if (try? container.decode(Bool.self)) != nil {
                    self = .other
                } else if let double = try? container.decode(Double.self) {
                    self = .number(double)
                } else if let string = try? container.decode(String.self) {
                    self = .string(string)
                } else {
                    self = .other
                }
            }

            var doubleValue: Double? {
                switch self {
                case .number(let value):
                    return value
                case .string(let raw):
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    return Double(trimmed)
                case .other:
                    return nil
                }
            }
        }

        guard !data.isEmpty,
              let response = try? JSONDecoder().decode(Response.self, from: data),
              response.error.isEmpty,
              let result = response.result
        else {
            return nil
        }

        guard let candleRows = result
            .filter({ $0.key != "last" })
            .sorted(by: { $0.key < $1.key })
            .compactMap({ entry -> [[CandleField]]? in
                if case .candles(let rows) = entry.value { return rows }
                return nil
            })
            .first
        else {
            return nil
        }

        let maxTimestamp = now.timeIntervalSince1970 + maxFutureTimestampSkewSeconds
        var rawPoints: [BitcoinPricePoint] = []
        rawPoints.reserveCapacity(candleRows.count)

        for row in candleRows {
            // Kraken OHLC row: [time, open, high, low, close, vwap, volume, count]
            guard row.count >= 5,
                  case .number(let unixSeconds) = row[0],
                  unixSeconds.isFinite,
                  unixSeconds <= maxTimestamp,
                  let closePrice = row[4].doubleValue,
                  let point = BitcoinPricePoint(
                      timestamp: Date(timeIntervalSince1970: unixSeconds),
                      pricePerBTC: closePrice,
                      currency: currency
                  )
            else {
                continue
            }
            rawPoints.append(point)
        }

        let sorted = sortAndDeduplicate(rawPoints)
        let windowed = filterToWindow(
            sorted,
            timeframe: timeframe,
            now: now,
            anchorToleranceSeconds: TimeInterval(timeframe.krakenIntervalMinutes * 60 * 2)
        )
        let sampled = downsampleLTTB(windowed, maxPoints: timeframe.maxChartPoints)
        return BitcoinPriceHistory(
            timeframe: timeframe,
            currency: currency,
            points: sampled,
            fetchedAt: fetchedAt,
            source: "kraken"
        )
    }

    /// Parses a `mempool.space/api/v1/historical-price?currency=<CODE>` payload for a single timeframe.
    public static func parseMempoolHistoricalPricesJSON(
        _ data: Data,
        timeframe: BitcoinPriceTimeframe,
        currency: FiatCurrency = .usd,
        now: Date = Date(),
        fetchedAt: Date = Date()
    ) -> BitcoinPriceHistory? {
        guard let allPoints = decodeMempoolHistoricalPoints(data, currency: currency, now: now) else {
            return nil
        }
        return buildMempoolHistory(
            fromSortedPoints: allPoints,
            timeframe: timeframe,
            currency: currency,
            now: now,
            fetchedAt: fetchedAt
        )
    }

    /// Parses a `mempool.space/api/v1/historical-price?currency=<CODE>` payload once and extracts
    /// histories for every `BitcoinPriceTimeframe`.
    public static func parseAllMempoolHistoricalPricesJSON(
        _ data: Data,
        currency: FiatCurrency = .usd,
        now: Date = Date(),
        fetchedAt: Date = Date()
    ) -> [BitcoinPriceTimeframe: BitcoinPriceHistory] {
        guard let allPoints = decodeMempoolHistoricalPoints(data, currency: currency, now: now) else {
            return [:]
        }
        var results: [BitcoinPriceTimeframe: BitcoinPriceHistory] = [:]
        for timeframe in BitcoinPriceTimeframe.allCases {
            if let history = buildMempoolHistory(
                fromSortedPoints: allPoints,
                timeframe: timeframe,
                currency: currency,
                now: now,
                fetchedAt: fetchedAt
            ) {
                results[timeframe] = history
            }
        }
        return results
    }

    private static func decodeMempoolHistoricalPoints(
        _ data: Data,
        currency: FiatCurrency,
        now: Date
    ) -> [BitcoinPricePoint]? {
        struct DynamicKey: CodingKey {
            let stringValue: String
            let intValue: Int?

            init?(stringValue: String) {
                self.stringValue = stringValue
                self.intValue = nil
            }

            init?(intValue: Int) {
                return nil
            }
        }

        struct Payload: Decodable {
            let prices: [Entry]
        }

        struct Entry: Decodable {
            let time: Double
            let rates: [String: Double]

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: DynamicKey.self)
                var decodedTime: Double?
                var decodedRates: [String: Double] = [:]
                for key in container.allKeys {
                    if (try? container.decode(Bool.self, forKey: key)) != nil {
                        continue
                    }
                    if let value = try? container.decode(Double.self, forKey: key) {
                        if key.stringValue == "time" {
                            decodedTime = value
                        } else {
                            decodedRates[key.stringValue] = value
                        }
                    }
                }
                guard let decodedTime else {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(
                            codingPath: decoder.codingPath,
                            debugDescription: "Missing numeric time in mempool historical price entry."
                        )
                    )
                }
                self.time = decodedTime
                self.rates = decodedRates
            }
        }

        guard !data.isEmpty,
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              !payload.prices.isEmpty
        else {
            return nil
        }

        let currencyKey = currency.mempoolCurrencyKey
        let maxTimestamp = now.timeIntervalSince1970 + maxFutureTimestampSkewSeconds
        var valid: [BitcoinPricePoint] = []
        valid.reserveCapacity(payload.prices.count)

        for entry in payload.prices {
            guard entry.time.isFinite,
                  entry.time <= maxTimestamp,
                  let price = entry.rates[currencyKey],
                  let point = BitcoinPricePoint(
                      timestamp: Date(timeIntervalSince1970: entry.time),
                      pricePerBTC: price,
                      currency: currency
                  )
            else {
                continue
            }
            valid.append(point)
        }

        let sorted = sortAndDeduplicate(valid)
        return sorted.count >= 2 ? sorted : nil
    }

    private static func buildMempoolHistory(
        fromSortedPoints sorted: [BitcoinPricePoint],
        timeframe: BitcoinPriceTimeframe,
        currency: FiatCurrency,
        now: Date,
        fetchedAt: Date
    ) -> BitcoinPriceHistory? {
        let tolerance: TimeInterval
        if let duration = timeframe.durationSeconds {
            tolerance = max(7_200, min(86_400, duration * 0.05))
        } else {
            tolerance = 0
        }
        let windowed = filterToWindow(
            sorted,
            timeframe: timeframe,
            now: now,
            anchorToleranceSeconds: tolerance
        )
        let sampled = downsampleLTTB(windowed, maxPoints: timeframe.maxChartPoints)
        return BitcoinPriceHistory(
            timeframe: timeframe,
            currency: currency,
            points: sampled,
            fetchedAt: fetchedAt,
            source: "mempool.space"
        )
    }

    // MARK: - Demo / Screenshot Fixtures

    /// Generates a realistic, deterministic BTC/fiat curve for screenshot & preview mode ending
    /// cleanly at `anchorPrice` (defaults to `currency.demoAnchorPrice`).
    public static func demoHistory(
        for timeframe: BitcoinPriceTimeframe,
        currency: FiatCurrency = .usd,
        anchorPrice: Double? = nil,
        now: Date = Date()
    ) -> BitcoinPriceHistory {
        let requestedAnchor = anchorPrice ?? currency.demoAnchorPrice
        let safeAnchor = currency.validHistoricalPriceRange.contains(requestedAnchor) && requestedAnchor.isFinite
            ? requestedAnchor
            : currency.demoAnchorPrice

        let count: Int
        let spanSeconds: TimeInterval
        let startRatio: Double
        let waveAmplitude: Double
        let phaseOffset: Double

        switch timeframe {
        case .day:
            count = 96
            spanSeconds = 24 * 60 * 60
            startRatio = 0.9785   // ~ +2.20%
            waveAmplitude = 0.0085
            phaseOffset = 0.4
        case .week:
            count = 112
            spanSeconds = 7 * 24 * 60 * 60
            startRatio = 0.944    // ~ +5.93%
            waveAmplitude = 0.019
            phaseOffset = 1.3
        case .month:
            count = 120
            spanSeconds = 30 * 24 * 60 * 60
            startRatio = 0.892    // ~ +12.11%
            waveAmplitude = 0.036
            phaseOffset = 2.1
        case .year:
            count = 180
            spanSeconds = 365 * 24 * 60 * 60
            startRatio = 0.618    // ~ +61.81%
            waveAmplitude = 0.075
            phaseOffset = 0.8
        case .all:
            count = 200
            spanSeconds = 11 * 365 * 24 * 60 * 60
            startRatio = 0.0032
            waveAmplitude = 0.22
            phaseOffset = 1.7
        }

        // Clamp end and start timestamps cleanly to Bitcoin's genesis era so pre-2009 or
        // early-2009 `now` dates always produce a valid ascending series without crashing.
        let minEndTimestamp = BitcoinPricePoint.earliestValidTimestamp + TimeInterval(count)
        let rawEndTimestamp = now.timeIntervalSince1970
        let effectiveEndTimestamp = rawEndTimestamp.isFinite
            ? max(rawEndTimestamp, minEndTimestamp)
            : minEndTimestamp
        let startTimestamp = max(
            BitcoinPricePoint.earliestValidTimestamp,
            effectiveEndTimestamp - spanSeconds
        )
        let effectiveSpan = max(TimeInterval(count - 1), effectiveEndTimestamp - startTimestamp)
        let startDate = Date(timeIntervalSince1970: startTimestamp)
        let step = effectiveSpan / Double(count - 1)
        let floorPrice = max(1.0, currency.validHistoricalPriceRange.lowerBound)
        let startPrice = max(floorPrice, safeAnchor * startRatio)
        let roundingScale = currency.fractionDigits == 0 ? 1.0 : 100.0

        var points: [BitcoinPricePoint] = []
        points.reserveCapacity(count)

        for index in 0..<count {
            let t = Double(index) / Double(count - 1)
            let timestamp = startDate.addingTimeInterval(step * Double(index))

            let price: Double
            if index == count - 1 {
                price = safeAnchor
            } else if timeframe == .all {
                // Multi-cycle log-growth curve resembling Bitcoin's 2015–2026 bull/bear cycles.
                let logStart = log(startPrice)
                let logEnd = log(safeAnchor)
                let baseLog = logStart + (logEnd - logStart) * pow(t, 0.78)
                let envelope = sin(t * .pi)
                let cycles =
                    0.58 * sin(t * 2.0 * .pi * 2.65 - 0.5)
                    + 0.24 * sin(t * 2.0 * .pi * 6.3 + phaseOffset)
                    + 0.10 * cos(t * 2.0 * .pi * 13.5)
                let value = exp(baseLog + cycles * waveAmplitude * 2.4 * envelope)
                price = min(max(value, floorPrice), safeAnchor * 1.12)
            } else {
                // Smooth drift + multi-harmonic intraday/swing structure, tapering cleanly to anchor.
                let trend = startPrice + (safeAnchor - startPrice) * (0.65 * t + 0.35 * pow(t, 1.35))
                let envelope = sin(t * .pi)
                let primary = sin(t * 2.0 * .pi * 2.3 + phaseOffset)
                let secondary = 0.45 * sin(t * 2.0 * .pi * 5.7 + phaseOffset * 1.9)
                let micro = 0.18 * cos(t * 2.0 * .pi * 14.2 + phaseOffset * 0.7)
                let dip = -0.35 * exp(-pow((t - 0.38) / 0.12, 2))
                let bump = 0.28 * exp(-pow((t - 0.76) / 0.11, 2))
                let modulation = (primary + secondary + micro + dip + bump) * waveAmplitude * envelope
                price = max(floorPrice, trend * (1.0 + modulation))
            }

            let roundedPrice = (price * roundingScale).rounded() / roundingScale
            if let point = BitcoinPricePoint(
                timestamp: timestamp,
                pricePerBTC: roundedPrice,
                currency: currency
            ) {
                points.append(point)
            }
        }

        if let history = BitcoinPriceHistory(
            timeframe: timeframe,
            currency: currency,
            points: points,
            fetchedAt: now,
            source: "demo"
        ) {
            return history
        }
        let fallbackPoints = [
            BitcoinPricePoint(
                validatedTimestamp: Date(timeIntervalSince1970: BitcoinPricePoint.earliestValidTimestamp),
                pricePerBTC: safeAnchor
            ),
            BitcoinPricePoint(
                validatedTimestamp: Date(timeIntervalSince1970: BitcoinPricePoint.earliestValidTimestamp + 60),
                pricePerBTC: safeAnchor
            ),
        ]
        return BitcoinPriceHistory(
            validatedTimeframe: timeframe,
            currency: currency,
            points: fallbackPoints,
            fetchedAt: now,
            source: "demo"
        )
    }

    // MARK: - Series Processing Helpers

    private static func sortAndDeduplicate(_ points: [BitcoinPricePoint]) -> [BitcoinPricePoint] {
        guard points.count > 1 else { return points }
        let sorted = points.sorted { $0.timestamp < $1.timestamp }
        var result: [BitcoinPricePoint] = []
        result.reserveCapacity(sorted.count)
        for point in sorted {
            if let last = result.last, last.timestamp == point.timestamp {
                result[result.count - 1] = point
            } else {
                result.append(point)
            }
        }
        return result
    }

    private static func filterToWindow(
        _ sorted: [BitcoinPricePoint],
        timeframe: BitcoinPriceTimeframe,
        now: Date,
        anchorToleranceSeconds: TimeInterval
    ) -> [BitcoinPricePoint] {
        guard let duration = timeframe.durationSeconds else {
            return sorted
        }
        let cutoff = now.addingTimeInterval(-duration)
        guard let firstInWindowIndex = sorted.firstIndex(where: { $0.timestamp >= cutoff }) else {
            return []
        }

        var startIndex = firstInWindowIndex
        if startIndex > 0, sorted[startIndex].timestamp > cutoff {
            let preceding = sorted[startIndex - 1]
            if cutoff.timeIntervalSince(preceding.timestamp) <= anchorToleranceSeconds {
                startIndex -= 1
            }
        }
        return Array(sorted[startIndex...])
    }

    /// Largest-Triangle-Three-Buckets (LTTB) downsampling preserving visual peaks, troughs,
    /// opening baseline, and latest closing price while capping point count to `maxPoints`.
    package static func downsampleLTTB(_ points: [BitcoinPricePoint], maxPoints: Int) -> [BitcoinPricePoint] {
        guard maxPoints >= 2, points.count > maxPoints else {
            return points
        }

        var sampled: [BitcoinPricePoint] = []
        sampled.reserveCapacity(maxPoints)
        sampled.append(points[0])

        let bucketSize = Double(points.count - 2) / Double(maxPoints - 2)
        var previousSelectedIndex = 0

        for bucketIndex in 0..<(maxPoints - 2) {
            let avgRangeStart = Int(floor(Double(bucketIndex + 1) * bucketSize)) + 1
            let avgRangeEnd = min(Int(floor(Double(bucketIndex + 2) * bucketSize)) + 1, points.count)

            var avgX = 0.0
            var avgY = 0.0
            let avgCount = max(1, avgRangeEnd - avgRangeStart)
            for idx in avgRangeStart..<avgRangeEnd {
                avgX += points[idx].timestamp.timeIntervalSince1970
                avgY += points[idx].pricePerBTC
            }
            avgX /= Double(avgCount)
            avgY /= Double(avgCount)

            let rangeStart = Int(floor(Double(bucketIndex) * bucketSize)) + 1
            let rangeEnd = min(Int(floor(Double(bucketIndex + 1) * bucketSize)) + 1, points.count - 1)

            let pointAX = points[previousSelectedIndex].timestamp.timeIntervalSince1970
            let pointAY = points[previousSelectedIndex].pricePerBTC

            var maxArea = -1.0
            var selectedIndex = rangeStart

            for idx in rangeStart..<rangeEnd {
                let pointX = points[idx].timestamp.timeIntervalSince1970
                let pointY = points[idx].pricePerBTC
                let area = abs(
                    (pointAX - avgX) * (pointY - pointAY)
                    - (pointAX - pointX) * (avgY - pointAY)
                ) * 0.5
                if area > maxArea {
                    maxArea = area
                    selectedIndex = idx
                }
            }

            sampled.append(points[selectedIndex])
            previousSelectedIndex = selectedIndex
        }

        sampled.append(points[points.count - 1])
        return sampled
    }
}
