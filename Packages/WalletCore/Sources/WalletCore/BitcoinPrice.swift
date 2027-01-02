import Foundation
@_exported import WalletPriceCore

extension BitcoinPriceQuote {
    /// Exact fiat `Decimal` valuation for a given `BitcoinAmount` in this quote's `currency`.
    public func fiatValue(for amount: BitcoinAmount) -> Decimal {
        guard amount.satoshis > 0 else { return .zero }
        let sats = Decimal(amount.satoshis)
        let rate = Decimal(pricePerBTC)
        let satsPerBTC = Decimal(BitcoinAmount.satoshisPerBTC)
        return (sats * rate) / satsPerBTC
    }

    /// Formats a Bitcoin amount in this quote's `currency`
    /// (e.g. `"$40,398.72"`, `"~€0.20"`, `"< €0.01"`, `"< ¥1"`, `"¥0"`).
    public func formattedFiat(for amount: BitcoinAmount, approximate: Bool = false) -> String {
        guard amount.satoshis > 0 else { return currency.formattedZero }
        return currency.formatValuation(fiatValue(for: amount), approximate: approximate)
    }

    /// Formats the magnitude of a signed satoshi delta in this quote's `currency` at the current spot price.
    public func formattedFiat(forSignedDelta deltaSatoshis: Int64, approximate: Bool = true) -> String {
        let magnitude: UInt64 = deltaSatoshis == Int64.min
            ? UInt64(Int64.max) + 1
            : UInt64(abs(deltaSatoshis))
        return formattedFiat(for: BitcoinAmount(satoshis: magnitude), approximate: approximate)
    }
}
