import Foundation
import XCTest
@testable import WalletCore

final class BitcoinPriceHistoryTests: XCTestCase {
    // MARK: - Timeframe Metadata & URLs

    func testTimeframeMetadataAndOrdering() {
        XCTAssertEqual(BitcoinPriceTimeframe.allCases, [.day, .week, .month, .year, .all])
        XCTAssertEqual(BitcoinPriceTimeframe.allCases.map(\.shortLabel), ["1D", "1W", "1M", "1Y", "ALL"])
        XCTAssertEqual(BitcoinPriceTimeframe.allCases.map(\.periodLabel), [
            "Past day",
            "Past week",
            "Past month",
            "Past year",
            "All time",
        ])
        XCTAssertEqual(BitcoinPriceTimeframe.allCases.map(\.accessibilityLabel), [
            "1 day",
            "1 week",
            "1 month",
            "1 year",
            "All time",
        ])
        XCTAssertEqual(BitcoinPriceTimeframe.day.durationSeconds, 86_400)
        XCTAssertEqual(BitcoinPriceTimeframe.week.durationSeconds, 7 * 86_400)
        XCTAssertEqual(BitcoinPriceTimeframe.month.durationSeconds, 30 * 86_400)
        XCTAssertEqual(BitcoinPriceTimeframe.year.durationSeconds, 365 * 86_400)
        XCTAssertNil(BitcoinPriceTimeframe.all.durationSeconds)
    }

    func testKrakenOHLCAndMempoolHistoricalURLGenerationAcrossCurrencies() {
        let now = Date(timeIntervalSince1970: 1_798_644_000)

        let dayURL = BitcoinPriceTimeframe.day.krakenOHLCURL(for: .usd, now: now)
        XCTAssertTrue(dayURL.hasPrefix("https://api.kraken.com/0/public/OHLC?pair=XBTUSD&interval=5&since="))
        XCTAssertTrue(dayURL.hasSuffix("\(Int64(1_798_644_000 - 86_400 - 300))"))

        let weekEUR = BitcoinPriceTimeframe.week.krakenOHLCURL(for: .eur, now: now)
        XCTAssertTrue(weekEUR.hasPrefix("https://api.kraken.com/0/public/OHLC?pair=XBTEUR&interval=60&since="))

        let monthCHF = BitcoinPriceTimeframe.month.krakenOHLCURL(for: .chf, now: now)
        XCTAssertTrue(monthCHF.hasPrefix("https://api.kraken.com/0/public/OHLC?pair=XBTCHF&interval=240&since="))

        let yearJPY = BitcoinPriceTimeframe.year.krakenOHLCURL(for: .jpy, now: now)
        XCTAssertTrue(yearJPY.hasPrefix("https://api.kraken.com/0/public/OHLC?pair=XBTJPY&interval=1440&since="))

        let allURL = BitcoinPriceTimeframe.all.krakenOHLCURL(for: .gbp, now: now)
        XCTAssertEqual(allURL, "https://api.kraken.com/0/public/OHLC?pair=XBTGBP&interval=10080")

        for currency in FiatCurrency.allCases {
            XCTAssertEqual(
                BitcoinPriceTimeframe.mempoolHistoricalPricesURL(for: currency),
                "https://mempool.space/api/v1/historical-price?currency=\(currency.code)"
            )
        }
    }

    // MARK: - Point & History Validation

    func testPointInitializerBoundsValidationPerCurrency() {
        let validDate = Date(timeIntervalSince1970: 1_750_000_000)
        let preGenesis = Date(timeIntervalSince1970: 1_200_000_000)

        XCTAssertNil(BitcoinPricePoint(timestamp: preGenesis, pricePerBTC: 50_000, currency: .usd))
        XCTAssertNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 0, currency: .usd))
        XCTAssertNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: -10, currency: .usd))
        XCTAssertNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 0.009, currency: .usd))
        XCTAssertNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 100_000_000.01, currency: .usd))
        XCTAssertNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: .nan, currency: .usd))
        XCTAssertNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: .infinity, currency: .usd))

        // 2010 historical prices down to $0.01 are valid.
        XCTAssertNotNil(BitcoinPricePoint(timestamp: Date(timeIntervalSince1970: 1_279_497_600), pricePerBTC: 0.08, currency: .usd))
        XCTAssertNotNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 0.01, currency: .usd))
        XCTAssertNotNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 100_000_000.0, currency: .usd))

        // JPY historical bounds accept multi-hundred-million yen values and reject > 20B JPY.
        XCTAssertNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 0.99, currency: .jpy))
        XCTAssertNotNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 1.0, currency: .jpy))
        XCTAssertNotNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 250_000_000.0, currency: .jpy))
        XCTAssertNotNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 20_000_000_000.0, currency: .jpy))
        XCTAssertNil(BitcoinPricePoint(timestamp: validDate, pricePerBTC: 20_000_000_001.0, currency: .jpy))
    }

    func testHistoryInitializerSortsDeduplicatesEnforcesCurrencyBoundsAndRequiresAtLeastTwoPoints() throws {
        let t1 = Date(timeIntervalSince1970: 1_798_600_000)
        let t2 = Date(timeIntervalSince1970: 1_798_603_600)
        let t3 = Date(timeIntervalSince1970: 1_798_607_200)

        let p1 = try XCTUnwrap(BitcoinPricePoint(timestamp: t1, pricePerBTC: 90_000))
        let p2Old = try XCTUnwrap(BitcoinPricePoint(timestamp: t2, pricePerBTC: 91_000))
        let p2New = try XCTUnwrap(BitcoinPricePoint(timestamp: t2, pricePerBTC: 91_500))
        let p3 = try XCTUnwrap(BitcoinPricePoint(timestamp: t3, pricePerBTC: 93_000))

        XCTAssertNil(BitcoinPriceHistory(timeframe: .day, points: [], source: "kraken"))
        XCTAssertNil(BitcoinPriceHistory(timeframe: .day, points: [p1], source: "kraken"))
        XCTAssertNil(BitcoinPriceHistory(timeframe: .day, points: [p2Old, p2New], source: "kraken"))
        XCTAssertNil(BitcoinPriceHistory(timeframe: .day, points: [p1, p3], source: "   "))

        // JPY-scaled point (> 100M) must be rejected if passed into a USD history.
        let jpyHigh1 = try XCTUnwrap(BitcoinPricePoint(timestamp: t1, pricePerBTC: 250_000_000, currency: .jpy))
        let jpyHigh2 = try XCTUnwrap(BitcoinPricePoint(timestamp: t2, pricePerBTC: 260_000_000, currency: .jpy))
        XCTAssertNil(BitcoinPriceHistory(timeframe: .day, currency: .usd, points: [jpyHigh1, jpyHigh2], source: "kraken"))
        XCTAssertNotNil(BitcoinPriceHistory(timeframe: .day, currency: .jpy, points: [jpyHigh1, jpyHigh2], source: "kraken"))

        let history = try XCTUnwrap(
            BitcoinPriceHistory(
                timeframe: .day,
                currency: .usd,
                points: [p3, p1, p2Old, p2New],
                fetchedAt: t3,
                source: "kraken"
            )
        )
        XCTAssertEqual(history.points.count, 3)
        XCTAssertEqual(history.firstPrice, 90_000)
        XCTAssertEqual(history.points[1].pricePerBTC, 91_500)
        XCTAssertEqual(history.latestPrice, 93_000)
        XCTAssertEqual(history.minPrice, 90_000)
        XCTAssertEqual(history.maxPrice, 93_000)
    }

    // MARK: - Delta, Percentage, and Deterministic Formatting

    func testPositiveNegativeAndFlatStatsAndFormatting() throws {
        let t0 = Date(timeIntervalSince1970: 1_798_600_000)
        let t1 = t0.addingTimeInterval(3_600)
        let t2 = t0.addingTimeInterval(7_200)

        let upHistory = try XCTUnwrap(
            BitcoinPriceHistory(
                timeframe: .day,
                currency: .usd,
                points: [
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t0, pricePerBTC: 95_000.00)),
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t1, pricePerBTC: 94_200.25)),
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t2, pricePerBTC: 96_420.50)),
                ],
                fetchedAt: t2,
                source: "kraken"
            )
        )

        XCTAssertEqual(upHistory.minPrice, 94_200.25, accuracy: 0.001)
        XCTAssertEqual(upHistory.maxPrice, 96_420.50, accuracy: 0.001)
        XCTAssertEqual(upHistory.priceChange, 1_420.50, accuracy: 0.001)
        XCTAssertEqual(upHistory.percentChange, (1_420.50 / 95_000.00) * 100.0, accuracy: 0.0001)
        XCTAssertTrue(upHistory.isPositive)
        XCTAssertFalse(upHistory.isNegative)
        XCTAssertEqual(upHistory.formattedLatestPrice, "$96,420.50")
        XCTAssertEqual(upHistory.formattedLatestWholePrice, "$96,421")
        XCTAssertEqual(upHistory.formattedPriceChange, "+$1,420.50")
        XCTAssertEqual(upHistory.formattedPercentChange, "+1.50%")
        XCTAssertEqual(upHistory.formattedDeltaSummary, "+$1,420.50 (+1.50%)")

        // Scrubbing to midpoint below opening price should produce negative delta relative to firstPrice.
        let midPoint = upHistory.points[1]
        XCTAssertEqual(upHistory.priceChange(to: midPoint), -799.75, accuracy: 0.001)
        XCTAssertEqual(upHistory.formattedPriceChange(to: midPoint), "-$799.75")
        XCTAssertEqual(upHistory.formattedPercentChange(to: midPoint), "-0.84%")
        XCTAssertEqual(upHistory.formattedDeltaSummary(to: midPoint), "-$799.75 (-0.84%)")

        // Negative-zero guard: tiny negative delta that rounds to 0.00 formats as positive zero.
        XCTAssertEqual(BitcoinPriceHistory.formatSignedDelta(-0.001, currency: .usd), "+$0.00")
        XCTAssertEqual(BitcoinPriceHistory.formatSignedDelta(-0.001, currency: .eur), "+€0.00")
        XCTAssertEqual(BitcoinPriceHistory.formatSignedDelta(-0.4, currency: .jpy), "+¥0")
        XCTAssertEqual(BitcoinPriceHistory.formatSignedPercent(-0.0004), "+0.00%")

        // Large ALL-timeframe percentage includes thousands grouping.
        XCTAssertEqual(BitcoinPriceHistory.formatSignedPercent(38_468.126), "+38,468.13%")
        XCTAssertEqual(BitcoinPriceHistory.formatPrice(0.085, currency: .usd, includeFractionalDigits: true), "$0.09")
        XCTAssertEqual(BitcoinPriceHistory.formatPrice(96_420.49, currency: .usd, includeFractionalDigits: false), "$96,420")

        // Zero-decimal JPY history formatting (no ".00").
        let jpyHistory = try XCTUnwrap(
            BitcoinPriceHistory(
                timeframe: .day,
                currency: .jpy,
                points: [
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t0, pricePerBTC: 15_025_000, currency: .jpy)),
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t1, pricePerBTC: 14_976_800, currency: .jpy)),
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t2, pricePerBTC: 15_240_000, currency: .jpy)),
                ],
                fetchedAt: t2,
                source: "kraken"
            )
        )
        XCTAssertEqual(jpyHistory.formattedLatestPrice, "¥15,240,000")
        XCTAssertEqual(jpyHistory.formattedLatestWholePrice, "¥15,240,000")
        XCTAssertEqual(jpyHistory.formattedPriceChange, "+¥215,000")
        XCTAssertEqual(jpyHistory.formattedPriceChange(to: jpyHistory.points[1]), "-¥48,200")
    }

    // MARK: - Kraken OHLC Parsing

    func testParseKrakenOHLCValidPayloadAndWindowFiltering() throws {
        let now = Date(timeIntervalSince1970: 1_798_644_000)
        let tooOld = Int(now.timeIntervalSince1970) - 86_400 - 3_600 // outside 1D + anchor tolerance
        let anchor = Int(now.timeIntervalSince1970) - 86_400 - 300   // 5m before cutoff (kept as opening anchor)
        let mid = Int(now.timeIntervalSince1970) - 43_200
        let latest = Int(now.timeIntervalSince1970) - 300
        let farFuture = Int(now.timeIntervalSince1970) + 10_000      // rejected

        let json = """
        {
          "error": [],
          "result": {
            "XXBTZUSD": [
              [\(tooOld), "45000.0", "45100.0", "44900.0", "45050.0", "45000.0", "1.0", 5],
              [\(anchor), "48000.0", "48200.0", "47950.0", "48100.5", "48050.0", "12.5", 42],
              [\(mid), "48100.5", "48600.0", "48050.0", "48500.25", "48300.0", "18.2", 77],
              [\(latest), "48500.25", "49100.0", "48450.0", "49000.75", "48800.0", "22.1", 95],
              [\(farFuture), "99999.0", "99999.0", "99999.0", "99999.0", "99999.0", "1.0", 1]
            ],
            "last": \(latest)
          }
        }
        """.data(using: .utf8)!

        let history = try XCTUnwrap(
            BitcoinPriceHistory.parseKrakenOHLCJSON(
                json,
                timeframe: .day,
                currency: .usd,
                now: now,
                fetchedAt: now
            )
        )

        XCTAssertEqual(history.timeframe, .day)
        XCTAssertEqual(history.currency, .usd)
        XCTAssertEqual(history.source, "kraken")
        XCTAssertEqual(history.points.count, 3)
        XCTAssertEqual(history.firstPrice, 48_100.5, accuracy: 0.001)
        XCTAssertEqual(history.latestPrice, 49_000.75, accuracy: 0.001)
        XCTAssertEqual(history.priceChange, 900.25, accuracy: 0.001)

        // Kraken JPY OHLC with multi-million yen candles
        let jpyJSON = """
        {
          "error": [],
          "result": {
            "XXBTZJPY": [
              [\(anchor), "15000000", "15100000", "14950000", "15025000", "15010000", "1.2", 10],
              [\(latest), "15025000", "15300000", "15000000", "15240000", "15150000", "2.4", 20]
            ],
            "last": \(latest)
          }
        }
        """.data(using: .utf8)!
        let jpyHistory = try XCTUnwrap(
            BitcoinPriceHistory.parseKrakenOHLCJSON(
                jpyJSON,
                timeframe: .day,
                currency: .jpy,
                now: now,
                fetchedAt: now
            )
        )
        XCTAssertEqual(jpyHistory.currency, .jpy)
        XCTAssertEqual(jpyHistory.formattedLatestPrice, "¥15,240,000")
        XCTAssertEqual(jpyHistory.formattedPriceChange, "+¥215,000")
    }

    func testParseKrakenOHLCRejectsMalformedErrorsAndBooleans() {
        let now = Date(timeIntervalSince1970: 1_798_644_000)
        let t1 = Int(now.timeIntervalSince1970) - 600
        let t2 = Int(now.timeIntervalSince1970) - 300

        let invalidPayloads = [
            "",
            "{}",
            #"{"error":["EQuery:Unknown asset pair"],"result":{}}"#,
            #"{"error":[],"result":{"XXBTZUSD":[]}}"#,
            #"{"error":[],"result":{"XXBTZUSD":[[\#(t1),"1","1","1","48000"]]}}"#, // only 1 point
            #"{"error":[],"result":{"XXBTZUSD":[[true,"1","1","1","48000"],[\#(t2),"1","1","1",true]]}}"#,
            #"{"error":[],"result":{"XXBTZUSD":[[\#(t1),"1","1","1","0"],[\#(t2),"1","1","1","-50"]]}}"#,
            #"{"error":[],"result":{"XXBTZUSD":[[\#(t1),"1","1","1","999999999"],[\#(t2),"1","1","1","NaN"]]}}"#,
        ]

        for payload in invalidPayloads {
            XCTAssertNil(
                BitcoinPriceHistory.parseKrakenOHLCJSON(
                    Data(payload.utf8),
                    timeframe: .day,
                    currency: .usd,
                    now: now,
                    fetchedAt: now
                ),
                "Expected nil for Kraken payload: \(payload)"
            )
        }
    }

    // MARK: - Mempool.space Fallback Parsing

    func testParseMempoolHistoricalPricesSingleAndBatchAcrossCurrencies() throws {
        let now = Date(timeIntervalSince1970: 1_798_644_000)
        // Descending order as returned by mempool.space/api/v1/historical-price?currency=EUR (includes USD too)
        let entries: [(Int, Double, Double, Double)] = [
            (Int(now.timeIntervalSince1970) - 1_200, 49_072, 46_120, 7_960_000),
            (Int(now.timeIntervalSince1970) - 43_200, 48_620, 45_700, 7_890_000),
            (Int(now.timeIntervalSince1970) - 86_000, 48_328, 45_410, 7_840_000),
            (Int(now.timeIntervalSince1970) - 4 * 86_400, 47_100, 44_270, 7_640_000),
            (Int(now.timeIntervalSince1970) - 7 * 86_400, 46_542, 43_750, 7_550_000),
            (Int(now.timeIntervalSince1970) - 25 * 86_400, 58_000, 54_520, 9_410_000),
            (Int(now.timeIntervalSince1970) - 300 * 86_400, 82_000, 77_080, 13_300_000),
            (1_279_497_600, 0.08584, 0.068, 8.0), // July 2010
        ]

        let pricesJSON = entries.map {
            #"{"time":\#($0.0),"USD":\#($0.1),"EUR":\#($0.2),"JPY":\#($0.3)}"#
        }.joined(separator: ",")
        let payload = #"{"prices":[\#(pricesJSON),{"time":1279400000,"USD":0,"EUR":0,"JPY":0},{"time":1279300000}],"exchangeRates":{}}"#
        let data = Data(payload.utf8)

        let dayUSD = try XCTUnwrap(
            BitcoinPriceHistory.parseMempoolHistoricalPricesJSON(data, timeframe: .day, currency: .usd, now: now, fetchedAt: now)
        )
        XCTAssertEqual(dayUSD.currency, .usd)
        XCTAssertEqual(dayUSD.source, "mempool.space")
        XCTAssertEqual(dayUSD.points.count, 3)
        XCTAssertEqual(dayUSD.firstPrice, 48_328)
        XCTAssertEqual(dayUSD.latestPrice, 49_072)

        let dayEUR = try XCTUnwrap(
            BitcoinPriceHistory.parseMempoolHistoricalPricesJSON(data, timeframe: .day, currency: .eur, now: now, fetchedAt: now)
        )
        XCTAssertEqual(dayEUR.currency, .eur)
        XCTAssertEqual(dayEUR.firstPrice, 45_410)
        XCTAssertEqual(dayEUR.latestPrice, 46_120)
        XCTAssertEqual(dayEUR.formattedLatestPrice, "€46,120.00")

        let allJPY = BitcoinPriceHistory.parseAllMempoolHistoricalPricesJSON(data, currency: .jpy, now: now, fetchedAt: now)
        XCTAssertEqual(Set(allJPY.keys), Set(BitcoinPriceTimeframe.allCases))
        XCTAssertEqual(allJPY[.all]?.currency, .jpy)
        XCTAssertEqual(allJPY[.all]?.points.count, 8)
        XCTAssertEqual(allJPY[.all]?.firstPrice, 8.0)
        XCTAssertEqual(allJPY[.all]?.latestPrice, 7_960_000)
        XCTAssertEqual(allJPY[.day]?.formattedLatestPrice, "¥7,960,000")
    }

    // MARK: - LTTB Downsampling

    func testLTTBDownsamplingPreservesEndpointsAndExtremum() throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        var points: [BitcoinPricePoint] = []
        for idx in 0..<1_000 {
            let price: Double = (idx == 500) ? 140_000 : (60_000 + Double(idx % 50) * 10.0)
            points.append(try XCTUnwrap(BitcoinPricePoint(timestamp: base.addingTimeInterval(Double(idx) * 3_600), pricePerBTC: price)))
        }

        let downsampled = BitcoinPriceHistory.downsampleLTTB(points, maxPoints: 120)
        XCTAssertEqual(downsampled.count, 120)
        XCTAssertEqual(downsampled.first, points.first)
        XCTAssertEqual(downsampled.last, points.last)
        // Prominent spike at index 500 must be preserved by LTTB.
        XCTAssertTrue(downsampled.contains(where: { $0.pricePerBTC == 140_000 }))
        // Timestamps remain strictly ascending.
        for idx in 1..<downsampled.count {
            XCTAssertLessThan(downsampled[idx - 1].timestamp, downsampled[idx].timestamp)
        }
    }

    // MARK: - Live Quote Merging, Currency Isolation, Freshness, Staleness, and Codable

    func testMergingLiveQuoteUpdatesTipAndEnforcesCurrencyIsolation() throws {
        let t0 = Date(timeIntervalSince1970: 1_798_600_000)
        let t1 = t0.addingTimeInterval(3_600)
        let history = try XCTUnwrap(
            BitcoinPriceHistory(
                timeframe: .day,
                currency: .usd,
                points: [
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t0, pricePerBTC: 95_000)),
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t1, pricePerBTC: 96_000)),
                ],
                fetchedAt: t1,
                source: "kraken"
            )
        )

        // Newer quote > 60s ahead appends a live tip point.
        let newerQuote = try XCTUnwrap(
            BitcoinPriceQuote(
                pricePerBTC: 96_420,
                currency: .usd,
                fetchedAt: t1.addingTimeInterval(120),
                serverTimestamp: t1.addingTimeInterval(115)
            )
        )
        let appended = history.mergingLiveQuote(newerQuote)
        XCTAssertEqual(appended.points.count, 3)
        XCTAssertEqual(appended.latestPrice, 96_420)
        XCTAssertEqual(appended.firstPrice, 95_000)

        // Cross-currency quote must NEVER be merged into a mismatched history.
        let eurQuote = try XCTUnwrap(
            BitcoinPriceQuote(
                pricePerBTC: 88_000,
                currency: .eur,
                fetchedAt: t1.addingTimeInterval(120),
                serverTimestamp: t1.addingTimeInterval(115)
            )
        )
        XCTAssertEqual(history.mergingLiveQuote(eurQuote), history)

        let jpyQuote = try XCTUnwrap(
            BitcoinPriceQuote(
                pricePerBTC: 15_000_000,
                currency: .jpy,
                fetchedAt: t1.addingTimeInterval(120),
                serverTimestamp: t1.addingTimeInterval(115)
            )
        )
        XCTAssertEqual(history.mergingLiveQuote(jpyQuote), history)

        // Quote within 60s replaces final point price cleanly.
        let nearQuote = try XCTUnwrap(
            BitcoinPriceQuote(
                pricePerBTC: 96_150,
                currency: .usd,
                fetchedAt: t1.addingTimeInterval(30),
                serverTimestamp: t1.addingTimeInterval(25)
            )
        )
        let replaced = history.mergingLiveQuote(nearQuote)
        XCTAssertEqual(replaced.points.count, 2)
        XCTAssertEqual(replaced.latestPrice, 96_150)

        // Stale older quote leaves history unchanged.
        let olderQuote = try XCTUnwrap(
            BitcoinPriceQuote(
                pricePerBTC: 90_000,
                currency: .usd,
                fetchedAt: t0.addingTimeInterval(600),
                serverTimestamp: t0.addingTimeInterval(595)
            )
        )
        XCTAssertEqual(history.mergingLiveQuote(olderQuote), history)
    }

    func testFreshnessStalenessAndCodableRoundTripWithLegacyUSDCompatibility() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for currency in [FiatCurrency.usd, .eur, .jpy] {
            let history = BitcoinPriceHistory.demoHistory(for: .week, currency: currency, now: t0)

            XCTAssertTrue(history.isFresh(now: t0.addingTimeInterval(300)))
            XCTAssertFalse(history.isFresh(now: t0.addingTimeInterval(BitcoinPriceTimeframe.week.refreshIntervalSeconds)))
            XCTAssertFalse(history.isStale(now: t0.addingTimeInterval(3_600)))
            XCTAssertTrue(history.isStale(now: t0.addingTimeInterval(BitcoinPriceTimeframe.week.staleThresholdSeconds)))
            XCTAssertTrue(history.isStale(now: t0.addingTimeInterval(-61)))

            let encoded = try JSONEncoder().encode(history)
            let decoded = try JSONDecoder().decode(BitcoinPriceHistory.self, from: encoded)
            XCTAssertEqual(decoded, history)
        }

        // Legacy v1 USD-only JSON without `currency` key and with `usdPerBTC` point keys decodes cleanly as USD.
        let t1 = t0.addingTimeInterval(3_600)
        let legacyJSON = """
        {
          "timeframe": "1D",
          "points": [
            {"timestamp": \(t0.timeIntervalSinceReferenceDate), "usdPerBTC": 95000},
            {"timestamp": \(t1.timeIntervalSinceReferenceDate), "usdPerBTC": 96420}
          ],
          "fetchedAt": \(t1.timeIntervalSinceReferenceDate),
          "source": "kraken"
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(BitcoinPriceHistory.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.currency, .usd)
        XCTAssertEqual(decodedLegacy.firstPrice, 95_000)
        XCTAssertEqual(decodedLegacy.latestPrice, 96_420)
    }

    func testDemoHistoriesCoverAllCurrenciesAndTimeframesDeterministically() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for currency in FiatCurrency.allCases {
            for timeframe in BitcoinPriceTimeframe.allCases {
                let firstRun = BitcoinPriceHistory.demoHistory(for: timeframe, currency: currency, now: now)
                let secondRun = BitcoinPriceHistory.demoHistory(for: timeframe, currency: currency, now: now)

                XCTAssertEqual(firstRun, secondRun, "Demo curve must be deterministic for \(currency.code)/\(timeframe.rawValue)")
                XCTAssertEqual(firstRun.currency, currency)
                XCTAssertEqual(firstRun.timeframe, timeframe)
                XCTAssertEqual(firstRun.source, "demo")
                XCTAssertGreaterThanOrEqual(firstRun.points.count, 96)
                XCTAssertEqual(firstRun.latestPrice, currency.demoAnchorPrice, accuracy: 0.01)
                XCTAssertGreaterThan(firstRun.maxPrice, firstRun.minPrice)
                XCTAssertEqual(firstRun.minPoint.pricePerBTC, firstRun.minPrice)
                XCTAssertEqual(firstRun.maxPoint.pricePerBTC, firstRun.maxPrice)
                XCTAssertTrue(firstRun.points.contains(firstRun.minPoint))
                XCTAssertTrue(firstRun.points.contains(firstRun.maxPoint))
                XCTAssertTrue(firstRun.isPositive)

                if currency == .jpy {
                    XCTAssertFalse(firstRun.formattedLatestPrice.contains("."))
                }

                for idx in 1..<firstRun.points.count {
                    XCTAssertLessThan(firstRun.points[idx - 1].timestamp, firstRun.points[idx].timestamp)
                }
            }
        }
    }

    func testMinPointAndMaxPointIdentificationAndTieBreaking() throws {
        let t0 = Date(timeIntervalSince1970: 1_798_600_000)
        let t1 = t0.addingTimeInterval(3_600)
        let t2 = t0.addingTimeInterval(7_200)
        let t3 = t0.addingTimeInterval(10_800)
        let t4 = t0.addingTimeInterval(14_400)

        let p0 = try XCTUnwrap(BitcoinPricePoint(timestamp: t0, pricePerBTC: 95_000))
        let p1 = try XCTUnwrap(BitcoinPricePoint(timestamp: t1, pricePerBTC: 92_400.50))
        let p2 = try XCTUnwrap(BitcoinPricePoint(timestamp: t2, pricePerBTC: 98_750.25))
        let p3 = try XCTUnwrap(BitcoinPricePoint(timestamp: t3, pricePerBTC: 92_400.50)) // ties min
        let p4 = try XCTUnwrap(BitcoinPricePoint(timestamp: t4, pricePerBTC: 98_750.25)) // ties max

        let history = try XCTUnwrap(
            BitcoinPriceHistory(
                timeframe: .day,
                currency: .usd,
                points: [p0, p1, p2, p3, p4],
                fetchedAt: t4,
                source: "kraken"
            )
        )

        // Earliest occurrence wins on exact price ties.
        XCTAssertEqual(history.minPoint, p1)
        XCTAssertEqual(history.maxPoint, p2)
        XCTAssertEqual(history.minPoint.pricePerBTC, history.minPrice)
        XCTAssertEqual(history.maxPoint.pricePerBTC, history.maxPrice)

        // Flat series selects the opening point for both minPoint and maxPoint.
        let flat = try XCTUnwrap(
            BitcoinPriceHistory(
                timeframe: .day,
                currency: .usd,
                points: [
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t0, pricePerBTC: 90_000)),
                    try XCTUnwrap(BitcoinPricePoint(timestamp: t1, pricePerBTC: 90_000)),
                ],
                fetchedAt: t1,
                source: "kraken"
            )
        )
        XCTAssertEqual(flat.minPoint, flat.firstPoint)
        XCTAssertEqual(flat.maxPoint, flat.firstPoint)

        // Merging a higher live quote updates maxPoint to the live tip.
        let higherQuote = try XCTUnwrap(
            BitcoinPriceQuote(
                pricePerBTC: 101_250,
                currency: .usd,
                fetchedAt: t4.addingTimeInterval(120),
                serverTimestamp: t4.addingTimeInterval(115)
            )
        )
        let mergedHigh = history.mergingLiveQuote(higherQuote)
        XCTAssertEqual(mergedHigh.maxPoint, mergedHigh.latestPoint)
        XCTAssertEqual(mergedHigh.maxPoint.pricePerBTC, 101_250)
        XCTAssertEqual(mergedHigh.minPoint, p1)

        // Merging a lower live quote updates minPoint to the live tip.
        let lowerQuote = try XCTUnwrap(
            BitcoinPriceQuote(
                pricePerBTC: 89_500,
                currency: .usd,
                fetchedAt: t4.addingTimeInterval(120),
                serverTimestamp: t4.addingTimeInterval(115)
            )
        )
        let mergedLow = history.mergingLiveQuote(lowerQuote)
        XCTAssertEqual(mergedLow.minPoint, mergedLow.latestPoint)
        XCTAssertEqual(mergedLow.minPoint.pricePerBTC, 89_500)
        XCTAssertEqual(mergedLow.maxPoint, p2)
    }

    func testDemoHistoryHandlesEdgeDatesWithoutCrashing() {
        let edgeDates: [(label: String, date: Date)] = [
            ("epoch-1970", Date(timeIntervalSince1970: 0)),
            ("pre-2009", Date(timeIntervalSince1970: 946_684_800)), // 2000-01-01
            ("genesis-2009", Date(timeIntervalSince1970: BitcoinPricePoint.earliestValidTimestamp)),
            ("mid-2009", Date(timeIntervalSince1970: 1_243_814_400)), // 2009-06-01
            ("modern-2026", Date(timeIntervalSince1970: 1_798_675_200)), // 2026-12-31
        ]
        let anchorCandidates: [Double] = [96_420, 0, -50, .nan, .infinity]

        for (label, date) in edgeDates {
            for timeframe in BitcoinPriceTimeframe.allCases {
                for anchor in anchorCandidates {
                    let history = BitcoinPriceHistory.demoHistory(
                        for: timeframe,
                        currency: .usd,
                        anchorPrice: anchor,
                        now: date
                    )
                    XCTAssertEqual(history.timeframe, timeframe, "\(label) / \(timeframe)")
                    XCTAssertEqual(history.source, "demo", "\(label) / \(timeframe)")
                    XCTAssertGreaterThanOrEqual(history.points.count, 2, "\(label) / \(timeframe)")
                    for point in history.points {
                        XCTAssertGreaterThanOrEqual(
                            point.timestamp.timeIntervalSince1970,
                            BitcoinPricePoint.earliestValidTimestamp,
                            "Timestamp before Bitcoin genesis for \(label) / \(timeframe)"
                        )
                        XCTAssertTrue(FiatCurrency.usd.validHistoricalPriceRange.contains(point.pricePerBTC))
                    }
                    for idx in 1..<history.points.count {
                        XCTAssertLessThan(
                            history.points[idx - 1].timestamp,
                            history.points[idx].timestamp,
                            "Points must be strictly ascending for \(label) / \(timeframe)"
                        )
                    }
                }
            }
        }
    }

    func testMergingLiveQuoteFastPathMatchesFullSortAndPreservesStrictOrdering() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let history = BitcoinPriceHistory.demoHistory(for: .day, currency: .usd, anchorPrice: 95_000, now: t0)
        let lastTS = history.latestPoint.timestamp

        // 1. In-window update (<= 60s): replaces trailing point without altering count or order.
        let nearQuote = try XCTUnwrap(
            BitcoinPriceQuote(
                pricePerBTC: 95_432.10,
                currency: .usd,
                fetchedAt: lastTS.addingTimeInterval(25),
                serverTimestamp: lastTS.addingTimeInterval(20)
            )
        )
        let mergedNear = history.mergingLiveQuote(nearQuote)
        XCTAssertEqual(mergedNear.points.count, history.points.count)
        XCTAssertEqual(mergedNear.latestPrice, 95_432.10, accuracy: 0.001)
        let refNear = try XCTUnwrap(
            BitcoinPriceHistory(
                timeframe: history.timeframe,
                currency: history.currency,
                points: mergedNear.points,
                fetchedAt: mergedNear.fetchedAt,
                source: mergedNear.source
            )
        )
        XCTAssertEqual(mergedNear, refNear)

        // 2. Out-of-window update (> 60s): appends new trailing point in strict ascending order.
        let farQuote = try XCTUnwrap(
            BitcoinPriceQuote(
                pricePerBTC: 96_123.45,
                currency: .usd,
                fetchedAt: lastTS.addingTimeInterval(180),
                serverTimestamp: lastTS.addingTimeInterval(175)
            )
        )
        let mergedFar = history.mergingLiveQuote(farQuote)
        XCTAssertEqual(mergedFar.points.count, history.points.count + 1)
        XCTAssertEqual(mergedFar.latestPrice, 96_123.45, accuracy: 0.001)
        let refFar = try XCTUnwrap(
            BitcoinPriceHistory(
                timeframe: history.timeframe,
                currency: history.currency,
                points: mergedFar.points,
                fetchedAt: mergedFar.fetchedAt,
                source: mergedFar.source
            )
        )
        XCTAssertEqual(mergedFar, refFar)

        for idx in 1..<mergedFar.points.count {
            XCTAssertLessThan(mergedFar.points[idx - 1].timestamp, mergedFar.points[idx].timestamp)
        }
    }
}
