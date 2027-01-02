import Foundation
import XCTest
@testable import WalletCore

final class BitcoinPriceTests: XCTestCase {
    func testFiatCurrencyMetadataAndDefault() {
        XCTAssertEqual(FiatCurrency.default, .usd)
        XCTAssertEqual(FiatCurrency.allCases, [.usd, .eur, .gbp, .cad, .chf, .aud, .jpy])
        XCTAssertEqual(FiatCurrency.allCases.map(\.code), ["USD", "EUR", "GBP", "CAD", "CHF", "AUD", "JPY"])
        XCTAssertEqual(FiatCurrency.allCases.map(\.krakenPair), [
            "XBTUSD",
            "XBTEUR",
            "XBTGBP",
            "XBTCAD",
            "XBTCHF",
            "XBTAUD",
            "XBTJPY",
        ])
        XCTAssertEqual(FiatCurrency.allCases.map(\.fractionDigits), [2, 2, 2, 2, 2, 2, 0])
        XCTAssertEqual(FiatCurrency.usd.pickerSummary, "USD ($)")
        XCTAssertEqual(FiatCurrency.eur.pickerSummary, "EUR (€)")
        XCTAssertEqual(FiatCurrency.gbp.pickerSummary, "GBP (£)")
        XCTAssertEqual(FiatCurrency.cad.pickerSummary, "CAD (CA$)")
        XCTAssertEqual(FiatCurrency.chf.pickerSummary, "CHF")
        XCTAssertEqual(FiatCurrency.aud.pickerSummary, "AUD (A$)")
        XCTAssertEqual(FiatCurrency.jpy.pickerSummary, "JPY (¥)")
        XCTAssertEqual(FiatCurrency.chf.formattedPrefix, "CHF ")
        XCTAssertEqual(FiatCurrency.jpy.flatDeltaThreshold, 0.5)
        XCTAssertEqual(FiatCurrency.usd.flatDeltaThreshold, 0.005)
    }

    func testParseKrakenTickerJSONValidPayload() throws {
        let json = """
        {
          "error": [],
          "result": {
            "AA_IGNORED": {},
            "XXBTZUSD": {
              "a": ["51077.80000", "1", "1.000"],
              "b": ["51077.60000", "2", "2.000"],
              "c": ["51077.70000", "0.00063664"],
              "o": "49947.50000"
            }
          }
        }
        """.data(using: .utf8)!
        let fetchedAt = Date(timeIntervalSince1970: 1_798_691_430)

        let quote = try XCTUnwrap(BitcoinPriceQuote.parseKrakenTickerJSON(json, currency: .usd, fetchedAt: fetchedAt))
        XCTAssertEqual(quote.currency, .usd)
        XCTAssertEqual(quote.pricePerBTC, 51_077.70, accuracy: 0.0001)
        XCTAssertEqual(quote.fetchedAt, fetchedAt)
        XCTAssertNil(quote.serverTimestamp)
        XCTAssertEqual(quote.source, "kraken")
        XCTAssertEqual(quote.formattedSpotPrice, "$51,078")
    }

    func testParseKrakenTickerJSONNonUSDCurrenciesIncludingJPYAndUnprefixedPairs() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_798_691_435)

        let eurJSON = #"{"error":[],"result":{"XXBTZEUR":{"c":["48392.20000","0.001"]}}}"#.data(using: .utf8)!
        let eurQuote = try XCTUnwrap(BitcoinPriceQuote.parseKrakenTickerJSON(eurJSON, currency: .eur, fetchedAt: fetchedAt))
        XCTAssertEqual(eurQuote.currency, .eur)
        XCTAssertEqual(eurQuote.pricePerBTC, 48_392.20, accuracy: 0.0001)
        XCTAssertEqual(eurQuote.formattedSpotPrice, "€48,392")

        let chfJSON = #"{"error":[],"result":{"XBTCHF":{"c":["44612.20000","0.001"]}}}"#.data(using: .utf8)!
        let chfQuote = try XCTUnwrap(BitcoinPriceQuote.parseKrakenTickerJSON(chfJSON, currency: .chf, fetchedAt: fetchedAt))
        XCTAssertEqual(chfQuote.currency, .chf)
        XCTAssertEqual(chfQuote.pricePerBTC, 44_612.20, accuracy: 0.0001)
        XCTAssertEqual(chfQuote.formattedSpotPrice, "CHF 44,612")

        let jpyJSON = #"{"error":[],"result":{"XXBTZJPY":{"c":["15240000.000","0.001"]}}}"#.data(using: .utf8)!
        let jpyQuote = try XCTUnwrap(BitcoinPriceQuote.parseKrakenTickerJSON(jpyJSON, currency: .jpy, fetchedAt: fetchedAt))
        XCTAssertEqual(jpyQuote.currency, .jpy)
        XCTAssertEqual(jpyQuote.pricePerBTC, 15_240_000, accuracy: 0.0001)
        XCTAssertEqual(jpyQuote.formattedSpotPrice, "¥15,240,000")
    }

    func testParseKrakenTickerJSONNumericLastTrade() throws {
        let json = #"{"error":[],"result":{"XBTUSD":{"c":[96420.25,0.5]}}}"#.data(using: .utf8)!
        let fetchedAt = Date(timeIntervalSince1970: 1_798_691_440)

        let quote = try XCTUnwrap(BitcoinPriceQuote.parseKrakenTickerJSON(json, fetchedAt: fetchedAt))
        XCTAssertEqual(quote.pricePerBTC, 96_420.25, accuracy: 0.0001)
        XCTAssertEqual(quote.source, "kraken")
    }

    func testParseKrakenTickerJSONRejectsInvalidPayloads() {
        let invalidPayloads = [
            "",
            "{}",
            #"{"error":["EQuery:Unknown asset pair"],"result":{}}"#,
            #"{"error":[],"result":{}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{}}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{"c":[]}}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{"c":[true,"0.1"]}}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{"c":["0","0.1"]}}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{"c":["-50000","0.1"]}}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{"c":["0.5","0.1"]}}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{"c":["100000001","0.1"]}}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{"c":["NaN","0.1"]}}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{"c":[null,"0.1"]}}}"#,
            #"{"error":[],"result":{"XXBTZUSD":{"c":["   ","0.1"]}}}"#,
        ]

        for payload in invalidPayloads {
            XCTAssertNil(
                BitcoinPriceQuote.parseKrakenTickerJSON(Data(payload.utf8)),
                "Expected nil for Kraken ticker payload: \(payload)"
            )
        }
    }

    func testParseMempoolPricesJSONAllSupportedCurrencies() throws {
        let json = """
        {"time":1798605006,"USD":47951,"EUR":45130,"GBP":37715,"CAD":69192,"CHF":41449,"AUD":73860,"JPY":7783644}
        """.data(using: .utf8)!
        let fetchedAt = Date(timeIntervalSince1970: 1_798_605_010)
        let expectedRates: [(FiatCurrency, Double, String)] = [
            (.usd, 47_951, "$47,951"),
            (.eur, 45_130, "€45,130"),
            (.gbp, 37_715, "£37,715"),
            (.cad, 69_192, "CA$69,192"),
            (.chf, 41_449, "CHF 41,449"),
            (.aud, 73_860, "A$73,860"),
            (.jpy, 7_783_644, "¥7,783,644"),
        ]

        for (currency, expectedRate, expectedSpot) in expectedRates {
            let quote = try XCTUnwrap(
                BitcoinPriceQuote.parseMempoolPricesJSON(json, currency: currency, fetchedAt: fetchedAt),
                "Failed to parse mempool price for \(currency.code)"
            )
            XCTAssertEqual(quote.currency, currency)
            XCTAssertEqual(quote.pricePerBTC, expectedRate, accuracy: 0.0001)
            XCTAssertEqual(quote.fetchedAt, fetchedAt)
            XCTAssertEqual(quote.serverTimestamp, Date(timeIntervalSince1970: 1_798_605_006))
            XCTAssertEqual(quote.source, "mempool.space")
            XCTAssertEqual(quote.formattedSpotPrice, expectedSpot)
        }
    }

    func testParseMempoolPricesJSONRejectsInvalidPayloads() {
        let invalidPayloads = [
            "",
            "{}",
            #"{"USD":0}"#,
            #"{"USD":-50000}"#,
            #"{"USD":0.5}"#,
            #"{"USD":100000001}"#,
            #"{"USD":"95000"}"#,
            #"{"USD":true}"#,
            #"{"USD":null}"#,
        ]

        for payload in invalidPayloads {
            let data = Data(payload.utf8)
            XCTAssertNil(
                BitcoinPriceQuote.parseMempoolPricesJSON(data, currency: .usd),
                "Expected nil for payload: \(payload)"
            )
        }

        // Missing requested currency fails cleanly even when USD is present.
        let usdOnly = Data(#"{"time":1798605006,"USD":47951}"#.utf8)
        XCTAssertNil(BitcoinPriceQuote.parseMempoolPricesJSON(usdOnly, currency: .eur))
        XCTAssertNil(BitcoinPriceQuote.parseMempoolPricesJSON(usdOnly, currency: .jpy))
    }

    func testInitializerRejectsNonFiniteAndOutOfRangePricesPerCurrency() {
        XCTAssertNil(BitcoinPriceQuote(pricePerBTC: .nan, currency: .usd))
        XCTAssertNil(BitcoinPriceQuote(pricePerBTC: .infinity, currency: .usd))
        XCTAssertNil(BitcoinPriceQuote(pricePerBTC: -.infinity, currency: .usd))
        XCTAssertNil(BitcoinPriceQuote(pricePerBTC: 0, currency: .usd))
        XCTAssertNil(BitcoinPriceQuote(pricePerBTC: -1, currency: .usd))
        XCTAssertNil(BitcoinPriceQuote(pricePerBTC: 0.99, currency: .usd))
        XCTAssertNil(BitcoinPriceQuote(pricePerBTC: 100_000_000.01, currency: .usd))
        XCTAssertNotNil(BitcoinPriceQuote(pricePerBTC: 1.0, currency: .usd))
        XCTAssertNotNil(BitcoinPriceQuote(pricePerBTC: 100_000_000.0, currency: .usd))

        // JPY has currency-aware bounds (100...20_000_000_000 JPY/BTC).
        XCTAssertNil(BitcoinPriceQuote(pricePerBTC: 99.99, currency: .jpy))
        XCTAssertNotNil(BitcoinPriceQuote(pricePerBTC: 100.0, currency: .jpy))
        XCTAssertNotNil(BitcoinPriceQuote(pricePerBTC: 150_000_000.0, currency: .jpy))
        XCTAssertNotNil(BitcoinPriceQuote(pricePerBTC: 20_000_000_000.0, currency: .jpy))
        XCTAssertNil(BitcoinPriceQuote(pricePerBTC: 20_000_000_001.0, currency: .jpy))
    }

    func testFormattedFiatUSDBalancesAndEdgeCases() throws {
        let quote = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 96_420, currency: .usd))

        XCTAssertEqual(quote.formattedFiat(for: .zero), "$0.00")
        XCTAssertEqual(quote.formattedFiat(for: .zero, approximate: true), "$0.00")
        XCTAssertEqual(quote.formattedFiat(for: BitcoinAmount(satoshis: 100_000_000)), "$96,420.00")
        XCTAssertEqual(quote.formattedFiat(for: BitcoinAmount(satoshis: 84_250_000)), "$81,233.85")
        XCTAssertEqual(quote.formattedFiat(for: BitcoinAmount(satoshis: 2_500_000)), "$2,410.50")
        XCTAssertEqual(quote.formattedFiat(for: BitcoinAmount(satoshis: 2_500_000), approximate: true), "~$2,410.50")
        XCTAssertEqual(quote.formattedFiat(for: BitcoinAmount(satoshis: 500)), "$0.48")
        // 1 sat at $96,420/BTC = $0.0009642 -> "< $0.01"
        XCTAssertEqual(quote.formattedFiat(for: BitcoinAmount(satoshis: 1)), "< $0.01")
        XCTAssertEqual(quote.formattedFiat(for: BitcoinAmount(satoshis: 1), approximate: true), "< $0.01")
        // 10 sats = $0.009642 -> still below $0.01 threshold
        XCTAssertEqual(quote.formattedFiat(for: BitcoinAmount(satoshis: 10)), "< $0.01")
        // 11 sats = $0.0106062 -> "$0.01"
        XCTAssertEqual(quote.formattedFiat(for: BitcoinAmount(satoshis: 11)), "$0.01")
    }

    func testFormattedFiatNonUSDCurrenciesIncludingZeroDecimalJPY() throws {
        // JPY: zero decimal places, "< ¥1" floor, "¥0" zero, no ".00"
        let jpy = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 15_240_000, currency: .jpy))
        XCTAssertEqual(jpy.formattedFiat(for: .zero), "¥0")
        XCTAssertEqual(jpy.formattedFiat(for: .zero, approximate: true), "¥0")
        XCTAssertEqual(jpy.formattedFiat(for: BitcoinAmount(satoshis: 100_000_000)), "¥15,240,000")
        XCTAssertEqual(jpy.formattedFiat(for: BitcoinAmount(satoshis: 2_500_000), approximate: true), "~¥381,000")
        // 1 sat at ¥15,240,000/BTC = ¥0.1524 -> "< ¥1"
        XCTAssertEqual(jpy.formattedFiat(for: BitcoinAmount(satoshis: 1)), "< ¥1")
        XCTAssertEqual(jpy.formattedFiat(for: BitcoinAmount(satoshis: 6)), "< ¥1")
        // 7 sats = ¥1.0668 -> "¥1"
        XCTAssertEqual(jpy.formattedFiat(for: BitcoinAmount(satoshis: 7)), "¥1")

        // EUR, GBP, CAD, CHF, AUD formatting
        let eur = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 89_250, currency: .eur))
        XCTAssertEqual(eur.formattedFiat(for: BitcoinAmount(satoshis: 100_000_000)), "€89,250.00")
        XCTAssertEqual(eur.formattedFiat(for: BitcoinAmount(satoshis: 1)), "< €0.01")
        XCTAssertEqual(eur.formattedFiat(for: .zero), "€0.00")

        let gbp = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 76_180, currency: .gbp))
        XCTAssertEqual(gbp.formattedFiat(for: BitcoinAmount(satoshis: 50_000_000), approximate: true), "~£38,090.00")

        let cad = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 134_850, currency: .cad))
        XCTAssertEqual(cad.formattedFiat(for: BitcoinAmount(satoshis: 100_000_000)), "CA$134,850.00")

        let chf = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 84_620, currency: .chf))
        XCTAssertEqual(chf.formattedFiat(for: BitcoinAmount(satoshis: 100_000_000)), "CHF 84,620.00")
        XCTAssertEqual(chf.formattedFiat(for: BitcoinAmount(satoshis: 100_000_000), approximate: true), "~CHF 84,620.00")
        XCTAssertEqual(chf.formattedFiat(for: BitcoinAmount(satoshis: 1)), "< CHF 0.01")
        XCTAssertEqual(chf.formattedFiat(for: .zero), "CHF 0.00")

        let aud = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 148_900, currency: .aud))
        XCTAssertEqual(aud.formattedFiat(for: BitcoinAmount(satoshis: 100_000_000)), "A$148,900.00")
    }

    func testFormattedFiatForSignedDeltas() throws {
        let quote = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 100_000, currency: .usd))

        XCTAssertEqual(quote.formattedFiat(forSignedDelta: 50_000_000), "~$50,000.00")
        XCTAssertEqual(quote.formattedFiat(forSignedDelta: -4_250_000), "~$4,250.00")
        XCTAssertEqual(quote.formattedFiat(forSignedDelta: -4_250_000, approximate: false), "$4,250.00")
        XCTAssertEqual(quote.formattedFiat(forSignedDelta: 0), "$0.00")
        XCTAssertEqual(quote.formattedFiat(forSignedDelta: -5), "< $0.01")

        let jpy = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 15_000_000, currency: .jpy))
        XCTAssertEqual(jpy.formattedFiat(forSignedDelta: -10_000_000), "~¥1,500,000")
        XCTAssertEqual(jpy.formattedFiat(forSignedDelta: -2), "< ¥1")
    }

    func testSpotPriceFormattingBelowAndAboveOneThousand() throws {
        let high = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 96_420.49, currency: .usd))
        XCTAssertEqual(high.formattedSpotPrice, "$96,420")

        let roundedUp = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 96_420.50, currency: .usd))
        XCTAssertEqual(roundedUp.formattedSpotPrice, "$96,421")

        let subThousand = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 850.25, currency: .usd))
        XCTAssertEqual(subThousand.formattedSpotPrice, "$850.25")

        // JPY never displays decimal places even below 1,000.
        let lowJPY = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 850.4, currency: .jpy))
        XCTAssertEqual(lowJPY.formattedSpotPrice, "¥850")
    }

    func testFreshnessWindow() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let quote = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 95_000, fetchedAt: t0))

        XCTAssertEqual(BitcoinPriceQuote.refreshIntervalSeconds, 7)
        XCTAssertTrue(quote.isFresh(now: t0.addingTimeInterval(3)))
        XCTAssertTrue(quote.isFresh(now: t0.addingTimeInterval(6.9)))
        XCTAssertFalse(quote.isFresh(now: t0.addingTimeInterval(7)))
        XCTAssertFalse(quote.isFresh(now: t0.addingTimeInterval(60)))
        XCTAssertTrue(quote.isFresh(now: t0.addingTimeInterval(59), maxAge: 60))
    }

    func testNextLivePollDelaySeconds() {
        XCTAssertEqual(
            BitcoinPriceQuote.nextLivePollDelaySeconds(consecutiveFailures: -1, usingFallbackSource: false),
            7
        )
        XCTAssertEqual(
            BitcoinPriceQuote.nextLivePollDelaySeconds(consecutiveFailures: 0, usingFallbackSource: false),
            7
        )
        XCTAssertEqual(
            BitcoinPriceQuote.nextLivePollDelaySeconds(consecutiveFailures: 1, usingFallbackSource: false),
            15
        )
        XCTAssertEqual(
            BitcoinPriceQuote.nextLivePollDelaySeconds(consecutiveFailures: 2, usingFallbackSource: false),
            30
        )
        XCTAssertEqual(
            BitcoinPriceQuote.nextLivePollDelaySeconds(consecutiveFailures: 10, usingFallbackSource: false),
            30
        )
        XCTAssertEqual(
            BitcoinPriceQuote.nextLivePollDelaySeconds(consecutiveFailures: 0, usingFallbackSource: true),
            30
        )
        XCTAssertEqual(
            BitcoinPriceQuote.nextLivePollDelaySeconds(consecutiveFailures: 1, usingFallbackSource: true),
            30
        )
    }

    func testStalenessWindow() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let quote = try XCTUnwrap(BitcoinPriceQuote(pricePerBTC: 95_000, fetchedAt: t0))

        XCTAssertFalse(quote.isStale(now: t0))
        XCTAssertFalse(quote.isStale(now: t0.addingTimeInterval(BitcoinPriceQuote.staleThresholdSeconds - 1)))
        XCTAssertTrue(quote.isStale(now: t0.addingTimeInterval(BitcoinPriceQuote.staleThresholdSeconds)))
        XCTAssertTrue(quote.isStale(now: t0.addingTimeInterval(-61)))
        XCTAssertFalse(quote.isStale(now: t0.addingTimeInterval(BitcoinPriceQuote.maxCachedAgeSeconds - 1), maxAge: BitcoinPriceQuote.maxCachedAgeSeconds))
        XCTAssertTrue(quote.isStale(now: t0.addingTimeInterval(BitcoinPriceQuote.maxCachedAgeSeconds), maxAge: BitcoinPriceQuote.maxCachedAgeSeconds))
    }

    func testCodableRoundTripAndLegacyUSDCompatibility() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for currency in [FiatCurrency.usd, .eur, .jpy] {
            let original = try XCTUnwrap(
                BitcoinPriceQuote(
                    pricePerBTC: currency.demoAnchorPrice,
                    currency: currency,
                    fetchedAt: t0,
                    serverTimestamp: t0.addingTimeInterval(-5),
                    source: "kraken"
                )
            )
            let encoded = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(BitcoinPriceQuote.self, from: encoded)
            XCTAssertEqual(decoded, original)
        }

        // Backward-compatible decoding of legacy v1 USD-only cached payload (`usdPerBTC` without `currency`).
        let legacyJSON = """
        {"usdPerBTC":96420,"fetchedAt":\(t0.timeIntervalSinceReferenceDate),"source":"mempool.space"}
        """.data(using: .utf8)!
        let migrated = try JSONDecoder().decode(BitcoinPriceQuote.self, from: legacyJSON)
        XCTAssertEqual(migrated.currency, .usd)
        XCTAssertEqual(migrated.pricePerBTC, 96_420)
        XCTAssertEqual(migrated.source, "mempool.space")
    }

    func testPriceEndpointURLs() {
        XCTAssertEqual(BitcoinPriceQuote.krakenTickerURL(for: .usd), "https://api.kraken.com/0/public/Ticker?pair=XBTUSD")
        XCTAssertEqual(BitcoinPriceQuote.krakenTickerURL(for: .eur), "https://api.kraken.com/0/public/Ticker?pair=XBTEUR")
        XCTAssertEqual(BitcoinPriceQuote.krakenTickerURL(for: .gbp), "https://api.kraken.com/0/public/Ticker?pair=XBTGBP")
        XCTAssertEqual(BitcoinPriceQuote.krakenTickerURL(for: .cad), "https://api.kraken.com/0/public/Ticker?pair=XBTCAD")
        XCTAssertEqual(BitcoinPriceQuote.krakenTickerURL(for: .chf), "https://api.kraken.com/0/public/Ticker?pair=XBTCHF")
        XCTAssertEqual(BitcoinPriceQuote.krakenTickerURL(for: .aud), "https://api.kraken.com/0/public/Ticker?pair=XBTAUD")
        XCTAssertEqual(BitcoinPriceQuote.krakenTickerURL(for: .jpy), "https://api.kraken.com/0/public/Ticker?pair=XBTJPY")
        XCTAssertEqual(AppNetwork.mainnet.mempoolPricesURL, "https://mempool.space/api/v1/prices")
        XCTAssertNil(AppNetwork.testnet4.mempoolPricesURL)
        XCTAssertNil(AppNetwork.signet.mempoolPricesURL)
    }

    func testTorRoutingPolicyForPriceQuote() {
        let defaultPolicy = TorRoutingPolicy()
        XCTAssertEqual(defaultPolicy.trafficPolicy, .allTraffic)
        XCTAssertTrue(defaultPolicy.shouldUseTor(for: .priceQuote))

        let hybrid = TorRoutingPolicy(trafficPolicy: .broadcastOnly)
        XCTAssertFalse(hybrid.shouldUseTor(for: .priceQuote))

        let fullTor = TorRoutingPolicy(trafficPolicy: .allTraffic)
        XCTAssertTrue(fullTor.shouldUseTor(for: .priceQuote))
    }
}
