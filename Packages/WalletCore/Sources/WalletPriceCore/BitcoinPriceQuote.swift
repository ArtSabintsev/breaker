import Foundation

/// Immutable BTC/fiat spot price quote with exact `Decimal` conversion and deterministic formatting.
///
/// Pricing is strictly optional, mainnet-only, and never touches wallet keys or addresses.
public struct BitcoinPriceQuote: Equatable, Codable, Sendable {
    /// Public Kraken unauthenticated spot ticker endpoint for the given fiat `currency`
    /// (live trade-by-trade BTC/fiat price).
    public static func krakenTickerURL(for currency: FiatCurrency = .usd) -> String {
        "https://api.kraken.com/0/public/Ticker?pair=\(currency.krakenPair)"
    }

    /// Public `mempool.space` spot price endpoint used as a Tor-friendly fallback
    /// (returns JSON with `USD`, `EUR`, `GBP`, `CAD`, `CHF`, `AUD`, `JPY`, `time`, etc.).
    public static let mempoolPricesURL = "https://mempool.space/api/v1/prices"

    /// Default minimum interval between live foreground spot price refreshes (7 seconds).
    public static let refreshIntervalSeconds: TimeInterval = 7

    /// Reduced foreground polling interval (30 seconds) when temporarily using the coarser
    /// `mempool.space` fallback feed (e.g. while a Kraken rate-limit or Tor-exit cooldown is active).
    public static let fallbackSourceRefreshIntervalSeconds: TimeInterval = 30

    /// Maximum backoff interval (30 seconds) while consecutive spot price fetches are failing (e.g. offline).
    public static let maxFailureBackoffIntervalSeconds: TimeInterval = 30

    /// Maximum age after which a cached quote is considered stale for display metadata (1 hour).
    public static let staleThresholdSeconds: TimeInterval = 3_600

    /// Maximum age after which a cached offline quote is expired and hidden from display (24 hours).
    public static let maxCachedAgeSeconds: TimeInterval = 24 * 60 * 60

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Fiat currency of `pricePerBTC`.
    public let currency: FiatCurrency

    /// Spot price of 1 BTC denominated in `currency`.
    public let pricePerBTC: Double
    public let fetchedAt: Date
    public let serverTimestamp: Date?
    public let source: String

    public init?(
        pricePerBTC: Double,
        currency: FiatCurrency = .usd,
        fetchedAt: Date = Date(),
        serverTimestamp: Date? = nil,
        source: String = "mempool.space"
    ) {
        guard pricePerBTC.isFinite, currency.validSpotPriceRange.contains(pricePerBTC) else {
            return nil
        }
        self.currency = currency
        self.pricePerBTC = pricePerBTC
        self.fetchedAt = fetchedAt
        self.serverTimestamp = serverTimestamp
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case currency
        case pricePerBTC
        case usdPerBTC
        case fetchedAt
        case serverTimestamp
        case source
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let explicitCurrency = try container.decodeIfPresent(FiatCurrency.self, forKey: .currency)
        let currency = explicitCurrency ?? .usd

        let decodedPrice: Double
        if let price = try container.decodeIfPresent(Double.self, forKey: .pricePerBTC) {
            decodedPrice = price
        } else if explicitCurrency == nil || explicitCurrency == .usd,
                  let legacyUSD = try container.decodeIfPresent(Double.self, forKey: .usdPerBTC)
        {
            decodedPrice = legacyUSD
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.pricePerBTC,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing pricePerBTC for BitcoinPriceQuote."
                )
            )
        }

        let fetchedAt = try container.decode(Date.self, forKey: .fetchedAt)
        let serverTimestamp = try container.decodeIfPresent(Date.self, forKey: .serverTimestamp)
        let source = try container.decode(String.self, forKey: .source)

        guard let validated = BitcoinPriceQuote(
            pricePerBTC: decodedPrice,
            currency: currency,
            fetchedAt: fetchedAt,
            serverTimestamp: serverTimestamp,
            source: source
        ) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Invalid BitcoinPriceQuote price bounds for \(currency.code)."
                )
            )
        }
        self = validated
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(currency, forKey: .currency)
        try container.encode(pricePerBTC, forKey: .pricePerBTC)
        try container.encode(fetchedAt, forKey: .fetchedAt)
        try container.encodeIfPresent(serverTimestamp, forKey: .serverTimestamp)
        try container.encode(source, forKey: .source)
    }

    /// Parses a public Kraken ticker response (`https://api.kraken.com/0/public/Ticker?pair=<krakenPair>`).
    ///
    /// Expected payload shape:
    /// `{"error":[],"result":{"XXBTZUSD":{"a":[...],"b":[...],"c":["51077.70000","0.00063664"],...}}}`
    /// Uses `c[0]` (last trade closed price) for real-time spot accuracy matching Kraken OHLC candles.
    public static func parseKrakenTickerJSON(
        _ data: Data,
        currency: FiatCurrency = .usd,
        fetchedAt: Date = Date()
    ) -> BitcoinPriceQuote? {
        struct Response: Decodable {
            let error: [String]
            let result: [String: ResultEntry]?
        }

        enum ResultEntry: Decodable {
            case ticker(TickerPayload)
            case ignored

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let ticker = try? container.decode(TickerPayload.self) {
                    self = .ticker(ticker)
                } else {
                    self = .ignored
                }
            }
        }

        struct TickerPayload: Decodable {
            let c: [PriceField]
        }

        enum PriceField: Decodable {
            case number(Double)
            case string(String)
            case other

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                // Reject booleans explicitly before numeric decoding so JSON `true`/`false`
                // are never interpreted as prices.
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

        guard let lastTradePrice = result
            .sorted(by: { $0.key < $1.key })
            .compactMap({ entry -> Double? in
                guard case .ticker(let payload) = entry.value,
                      let firstField = payload.c.first
                else {
                    return nil
                }
                return firstField.doubleValue
            })
            .first
        else {
            return nil
        }

        return BitcoinPriceQuote(
            pricePerBTC: lastTradePrice,
            currency: currency,
            fetchedAt: fetchedAt,
            serverTimestamp: nil,
            source: "kraken"
        )
    }

    /// Parses a `mempool.space /api/v1/prices` JSON response for the specified `currency`.
    ///
    /// Example payload:
    /// `{"time":1798605006,"USD":47951,"EUR":45130,"GBP":37715,"CAD":69192,"CHF":41449,"AUD":73860,"JPY":7783644}`
    public static func parseMempoolPricesJSON(
        _ data: Data,
        currency: FiatCurrency = .usd,
        fetchedAt: Date = Date()
    ) -> BitcoinPriceQuote? {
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
            let time: Double?
            let rates: [String: Double]

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: DynamicKey.self)
                var decodedTime: Double?
                var decodedRates: [String: Double] = [:]
                for key in container.allKeys {
                    // Reject booleans explicitly before numeric decoding so JSON `true`/`false`
                    // are never interpreted as timestamps or prices.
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
                self.time = decodedTime
                self.rates = decodedRates
            }
        }

        guard !data.isEmpty,
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let rate = payload.rates[currency.mempoolCurrencyKey]
        else {
            return nil
        }

        let serverDate: Date?
        if let unixTime = payload.time, unixTime.isFinite, unixTime > 1_231_006_505 {
            serverDate = Date(timeIntervalSince1970: unixTime)
        } else {
            serverDate = nil
        }

        return BitcoinPriceQuote(
            pricePerBTC: rate,
            currency: currency,
            fetchedAt: fetchedAt,
            serverTimestamp: serverDate,
            source: "mempool.space"
        )
    }

    /// Computes the delay before the next foreground live spot price poll.
    ///
    /// - Healthy primary (`kraken`) feed: `7` seconds (`refreshIntervalSeconds`).
    /// - Healthy fallback (`mempool.space`) feed: `30` seconds (`fallbackSourceRefreshIntervalSeconds`)
    ///   so Breaker avoids hammering `mempool.space`'s coarse feed while waiting for any Kraken cooldown to clear.
    /// - Consecutive fetch failures (offline / captive network): backs off `15s -> 30s` and resets immediately
    ///   on the next successful quote or foreground resume.
    public static func nextLivePollDelaySeconds(
        consecutiveFailures: Int,
        usingFallbackSource: Bool = false
    ) -> TimeInterval {
        let failures = max(0, consecutiveFailures)
        if failures == 0 {
            return usingFallbackSource ? fallbackSourceRefreshIntervalSeconds : refreshIntervalSeconds
        }
        if failures == 1 {
            return usingFallbackSource ? maxFailureBackoffIntervalSeconds : 15
        }
        return maxFailureBackoffIntervalSeconds
    }

    /// Returns `true` if the quote was fetched within `maxAge` seconds of `now`.
    public func isFresh(now: Date = Date(), maxAge: TimeInterval = refreshIntervalSeconds) -> Bool {
        let age = now.timeIntervalSince(fetchedAt)
        return age >= -60 && age < maxAge
    }

    /// Returns `true` if the quote is older than `maxAge` seconds relative to `now`
    /// (or carries a timestamp significantly in the future).
    public func isStale(now: Date = Date(), maxAge: TimeInterval = Self.staleThresholdSeconds) -> Bool {
        let age = now.timeIntervalSince(fetchedAt)
        return age < -60 || age >= maxAge
    }

    /// Formats the BTC/fiat spot rate cleanly (e.g. `"$47,951"`, `"$850.25"`, `"€45,130"`, `"¥14,820,000"`).
    public var formattedSpotPrice: String {
        currency.formatPrice(
            pricePerBTC,
            includeFractionalDigits: pricePerBTC < currency.wholeNumberSpotThreshold
        )
    }

    /// Deterministic `en_US_POSIX` decimal currency formatter shared across `WalletPriceCore` and `WalletCore`.
    package static func formatDecimalCurrency(_ value: Decimal, fractionDigits: Int) -> String {
        var source = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, fractionDigits, .plain)

        let raw = NSDecimalString(&rounded, Self.posixLocale)
        let parts = raw.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let rawWhole = String(parts.first ?? "0")
        let groupedWhole = groupASCIIDigits(rawWhole)

        guard fractionDigits > 0 else {
            return groupedWhole
        }

        let rawFrac = parts.count > 1 ? String(parts[1]) : ""
        let paddedFrac: String
        if rawFrac.count >= fractionDigits {
            paddedFrac = String(rawFrac.prefix(fractionDigits))
        } else {
            paddedFrac = rawFrac + String(repeating: "0", count: fractionDigits - rawFrac.count)
        }
        return "\(groupedWhole).\(paddedFrac)"
    }

    private static func groupASCIIDigits(_ digits: String) -> String {
        guard !digits.isEmpty else { return "0" }
        var result = ""
        result.reserveCapacity(digits.count + digits.count / 3)
        for (index, char) in digits.reversed().enumerated() {
            if index > 0 && index % 3 == 0 {
                result.append(",")
            }
            result.append(char)
        }
        return String(result.reversed())
    }
}
