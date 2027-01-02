import Foundation

/// Converts Esplora fee estimates (target blocks -> sat/vB) into clear user presets
/// and flags unusually high transaction fees before signing.
public enum FeePreset: String, CaseIterable, Identifiable, Sendable {
    case fast
    case normal
    case economy
    case custom

    public var id: String { rawValue }

    /// Short, jargon-free label for the picker.
    public var title: String {
        switch self {
        case .fast: return "Faster"
        case .normal: return "Standard"
        case .economy: return "Cheaper"
        case .custom: return "Custom"
        }
    }
}

/// Monotonic fee-rate suggestions (`fast >= normal >= economy >= 1` sat/vB) derived from
/// live server estimates or network fallback defaults.
public struct FeeRateSuggestions: Equatable, Sendable {
    public let fastSatPerVb: UInt64
    public let normalSatPerVb: UInt64
    public let economySatPerVb: UInt64
    /// `false` when these are built-in defaults because live estimates couldn't be fetched.
    public let isLiveEstimate: Bool

    /// Approximate size of a typical single-input payment with change (P2WPKH, 1-in / 2-out).
    public static let typicalPaymentVBytes: UInt64 = 141

    /// Server-supplied presets are clamped so a misbehaving server cannot push
    /// Faster/Standard/Cheaper to extreme values. Custom user rates are never capped.
    public static let maximumServerSatPerVb: UInt64 = 250

    public static let testnetFallback = FeeRateSuggestions(
        fastSatPerVb: 5,
        normalSatPerVb: 2,
        economySatPerVb: 1,
        isLiveEstimate: false
    )

    public static let mainnetFallback = FeeRateSuggestions(
        fastSatPerVb: 12,
        normalSatPerVb: 6,
        economySatPerVb: 2,
        isLiveEstimate: false
    )

    public static func fallback(for network: AppNetwork) -> FeeRateSuggestions {
        network.isTestNetwork ? .testnetFallback : .mainnetFallback
    }

    public init(fastSatPerVb: UInt64, normalSatPerVb: UInt64, economySatPerVb: UInt64, isLiveEstimate: Bool = true) {
        self.fastSatPerVb = max(1, fastSatPerVb)
        self.normalSatPerVb = max(1, normalSatPerVb)
        self.economySatPerVb = max(1, economySatPerVb)
        self.isLiveEstimate = isLiveEstimate
    }

    /// Builds monotonic fee rate presets (fast >= normal >= economy >= 1) from Esplora's
    /// `[confirmationTargetBlocks: satPerVByte]` dictionary.
    ///
    /// Returns `nil` when `estimates` is empty or contains no finite positive rates so callers
    /// fall back to `FeeRateSuggestions.fallback(for: network)` with `isLiveEstimate == false`.
    public static func fromEsploraEstimates(_ estimates: [UInt16: Double]) -> FeeRateSuggestions? {
        let validEstimates = estimates.filter { $0.value.isFinite && $0.value > 0 }
        guard !validEstimates.isEmpty else {
            return nil
        }

        func pickRate(targets: [UInt16]) -> UInt64 {
            for target in targets {
                if let rate = validEstimates[target] {
                    return clampedRate(rate)
                }
            }
            // Fall back to nearest available valid target
            let preferredTarget = Int(targets.first ?? 6)
            if let closest = validEstimates.min(by: { lhs, rhs in
                let lhsDist = abs(Int(lhs.key) - preferredTarget)
                let rhsDist = abs(Int(rhs.key) - preferredTarget)
                return lhsDist != rhsDist ? lhsDist < rhsDist : lhs.key < rhs.key
            }) {
                return clampedRate(closest.value)
            }
            return 1
        }

        let economy = pickRate(targets: [24, 18, 12, 6])
        let normal = max(economy, pickRate(targets: [6, 3, 2, 1]))
        let fast = max(normal, pickRate(targets: [1, 2, 3]))

        return FeeRateSuggestions(
            fastSatPerVb: fast,
            normalSatPerVb: normal,
            economySatPerVb: economy,
            isLiveEstimate: true
        )
    }

    /// Builds monotonic fee rate presets from mempool.space `/api/v1/fees/precise` (or `/recommended`).
    public static func fromMempoolRecommended(
        fastest: Double,
        halfHour: Double,
        hour: Double,
        economy: Double
    ) -> FeeRateSuggestions? {
        guard fastest.isFinite, fastest > 0 else { return nil }
        let ecoRaw = (economy.isFinite && economy > 0) ? economy : (hour.isFinite && hour > 0 ? hour : fastest)
        let normRaw = (halfHour.isFinite && halfHour > 0) ? halfHour : (hour.isFinite && hour > 0 ? hour : fastest)
        let eco = clampedRate(ecoRaw)
        let normal = max(eco, clampedRate(normRaw))
        let fast = max(normal, clampedRate(fastest))
        return FeeRateSuggestions(
            fastSatPerVb: fast,
            normalSatPerVb: normal,
            economySatPerVb: eco,
            isLiveEstimate: true
        )
    }

    /// Converts Electrum `blockchain.estimatefee` values (BTC/kvB, where negative values mean unavailable)
    /// into monotonic sat/vB presets. Returns `nil` if the server returned no valid estimates.
    public static func fromElectrumBtcPerKvB(
        fast: Double?,
        normal: Double?,
        economy: Double?
    ) -> FeeRateSuggestions? {
        func toSatPerVb(_ btcPerKvB: Double?) -> Double? {
            guard let btcPerKvB, btcPerKvB.isFinite, btcPerKvB > 0 else { return nil }
            // 1 BTC/kvB = 100,000,000 sats / 1,000 vB = 100,000 sat/vB
            return btcPerKvB * 100_000.0
        }
        let f = toSatPerVb(fast)
        let n = toSatPerVb(normal)
        let e = toSatPerVb(economy)
        guard let best = f ?? n ?? e else { return nil }
        let ecoRate = clampedRate(e ?? n ?? best)
        let normRate = max(ecoRate, clampedRate(n ?? f ?? best))
        let fastRate = max(normRate, clampedRate(f ?? n ?? best))
        return FeeRateSuggestions(
            fastSatPerVb: fastRate,
            normalSatPerVb: normRate,
            economySatPerVb: ecoRate,
            isLiveEstimate: true
        )
    }

    /// Rounds a server-provided estimate up and clamps it to a sane range so a misbehaving
    /// server can't push the presets to absurd values (or overflow `UInt64`).
    private static func clampedRate(_ rate: Double) -> UInt64 {
        guard rate.isFinite, rate > 0 else { return 1 }
        let rounded = ceil(rate)
        guard rounded < Double(maximumServerSatPerVb) else { return maximumServerSatPerVb }
        return max(1, UInt64(rounded))
    }

    public func satPerVb(for preset: FeePreset, custom: UInt64) -> UInt64 {
        switch preset {
        case .fast: return fastSatPerVb
        case .normal: return normalSatPerVb
        case .economy: return economySatPerVb
        case .custom: return max(1, custom)
        }
    }

    /// Computes the exact ceiling effective fee rate in sat/vB using integer arithmetic.
    public static func effectiveSatPerVb(feeSatoshis: UInt64, vsize: UInt64) -> UInt64 {
        guard vsize > 0 else { return 1 }
        let (numerator, overflow) = feeSatoshis.addingReportingOverflow(vsize - 1)
        let rate = overflow ? (feeSatoshis / vsize) + 1 : numerator / vsize
        return max(1, rate)
    }

    /// Approximate fee for a typical payment at the given rate, for display before the exact
    /// fee is known. The review screen always shows the exact fee.
    public static func approximateTypicalFee(satPerVb: UInt64) -> BitcoinAmount {
        let (fee, overflow) = satPerVb.multipliedReportingOverflow(by: typicalPaymentVBytes)
        return BitcoinAmount(satoshis: overflow ? UInt64.max : fee)
    }
}

/// Overflow-safe P2WPKH SegWit transaction weight and virtual-size estimator for live UI
/// previews (without calling `TxBuilder.finish` and advancing BDK change derivation indices).
public enum P2WPKHTransactionWeight {
    /// Standard P2WPKH dust threshold (294 satoshis at 3 sat/vB dust relay fee).
    public static let p2wpkhDustThresholdSatoshis: UInt64 = 294

    /// Non-witness header overhead: version (4) + vin_count (1) + vout_count (1) + locktime (4) = 10 bytes (40 WU).
    public static let baseTransactionHeaderWU: UInt64 = 40
    /// SegWit marker + flag overhead = 2 WU.
    public static let segwitMarkerAndFlagWU: UInt64 = 2
    /// Single P2WPKH input weight: 41 non-witness bytes (164 WU) + 108 WU max witness (matching BDK) = 272 WU (68 vB).
    public static let p2wpkhInputWU: UInt64 = 272
    /// Single P2WPKH input virtual bytes (`272 / 4 = 68 vB`).
    public static let p2wpkhInputVBytes: UInt64 = 68
    /// Single P2WPKH output size in bytes/vbytes (`31 B = 124 WU`).
    public static let p2wpkhOutputVBytes: UInt64 = 31

    /// Returns the output size in vbytes for a Bitcoin destination address, defaulting to P2WPKH (31 vB).
    public static func recipientOutputVBytes(forAddress address: String?) -> UInt64 {
        guard let raw = address?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return p2wpkhOutputVBytes
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("bc1p") || lower.hasPrefix("tb1p") || lower.hasPrefix("bcrt1p") {
            return 43 // P2TR
        }
        if lower.hasPrefix("bc1q") || lower.hasPrefix("tb1q") || lower.hasPrefix("bcrt1q") {
            return lower.count > 46 ? 43 : 31 // P2WSH (62 chars) vs P2WPKH (42 chars)
        }
        if raw.hasPrefix("3") || raw.hasPrefix("2") {
            return 32 // P2SH
        }
        if raw.hasPrefix("1") || raw.hasPrefix("m") || raw.hasPrefix("n") {
            return 34 // P2PKH
        }
        return p2wpkhOutputVBytes
    }

    /// Estimates signed transaction weight in weight units (WU) using overflow-safe integer math.
    /// Defaults to `.bip84NativeSegwit` for source compatibility; pass `scriptType` for Taproot,
    /// Nested SegWit, or Legacy spends. Returns `0` when `inputCount <= 0`.
    public static func estimatedWeightUnits(
        inputCount: Int,
        hasChangeOutput: Bool,
        recipientOutputVBytes: UInt64 = p2wpkhOutputVBytes,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit
    ) -> UInt64 {
        guard inputCount > 0 else { return 0 }
        let count = UInt64(inputCount)

        // CompactSize varint overhead beyond the 1 byte already accounted in `baseTransactionHeaderWU`.
        let varintExtraWU: UInt64
        if count >= 65_536 {
            varintExtraWU = 16 // +4 base bytes
        } else if count >= 253 {
            varintExtraWU = 8  // +2 base bytes
        } else {
            varintExtraWU = 0
        }

        let (inputsWU, inputsOverflow) = count.multipliedReportingOverflow(by: scriptType.signedInputWeightUnits)
        if inputsOverflow { return UInt64.max }

        let (recipientWU, recipientOverflow) = recipientOutputVBytes.multipliedReportingOverflow(by: 4)
        if recipientOverflow { return UInt64.max }

        let changeWU: UInt64 = hasChangeOutput ? (scriptType.changeOutputVBytes * 4) : 0
        let markerWU: UInt64 = scriptType.segwitMarkerAndFlagWeightUnits

        var total = baseTransactionHeaderWU
        for component in [markerWU, varintExtraWU, inputsWU, recipientWU, changeWU] {
            let (next, overflow) = total.addingReportingOverflow(component)
            if overflow { return UInt64.max }
            total = next
        }
        return total
    }

    /// Estimates signed transaction virtual size (`ceil(weight / 4)`). Returns `0` when `inputCount <= 0`.
    public static func estimatedVBytes(
        inputCount: Int,
        hasChangeOutput: Bool,
        recipientOutputVBytes: UInt64 = p2wpkhOutputVBytes,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit
    ) -> UInt64 {
        let wu = estimatedWeightUnits(
            inputCount: inputCount,
            hasChangeOutput: hasChangeOutput,
            recipientOutputVBytes: recipientOutputVBytes,
            scriptType: scriptType
        )
        guard wu > 0 else { return 0 }
        let (numerator, overflow) = wu.addingReportingOverflow(3)
        if overflow {
            return (wu / 4) + 1
        }
        return numerator / 4
    }

    /// Estimates miner fee in satoshis for a spend directly from exact weight units
    /// (`ceil(weightWU * satPerVb / 4)`), matching BDK's `FeeRate::fee_wu` so high fee rates
    /// never over-round and false-block valid exact-fit sends. Returns `0` when `inputCount <= 0`.
    public static func estimatedFeeSatoshis(
        inputCount: Int,
        hasChangeOutput: Bool,
        satPerVb: UInt64,
        recipientOutputVBytes: UInt64 = p2wpkhOutputVBytes,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit
    ) -> UInt64 {
        let wu = estimatedWeightUnits(
            inputCount: inputCount,
            hasChangeOutput: hasChangeOutput,
            recipientOutputVBytes: recipientOutputVBytes,
            scriptType: scriptType
        )
        guard wu > 0 else { return 0 }
        let rate = max(1, satPerVb)
        let (weightTimesRate, multOverflow) = wu.multipliedReportingOverflow(by: rate)
        if !multOverflow {
            let (numerator, addOverflow) = weightTimesRate.addingReportingOverflow(3)
            return addOverflow ? (weightTimesRate / 4) + 1 : numerator / 4
        }
        // Overflow fallback for extreme `satPerVb` values: `(wu / 4) * rate + ceil((wu % 4) * rate / 4)`.
        let (wholePart, wholeOverflow) = (wu / 4).multipliedReportingOverflow(by: rate)
        if wholeOverflow { return UInt64.max }
        let (remProd, remOverflow) = (wu % 4).multipliedReportingOverflow(by: rate)
        if remOverflow { return UInt64.max }
        let (remNum, remAddOverflow) = remProd.addingReportingOverflow(3)
        let remPart = remAddOverflow ? (remProd / 4) + 1 : remNum / 4
        let (total, sumOverflow) = wholePart.addingReportingOverflow(remPart)
        return sumOverflow ? UInt64.max : total
    }

    /// Marginal miner fee added by spending one additional input of `scriptType`, overflow-safe.
    public static func singleInputMarginalFeeSatoshis(
        satPerVb: UInt64,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit
    ) -> UInt64 {
        let inputWU = scriptType.signedInputWeightUnits
        let rate = max(1, satPerVb)
        let (prod, multOverflow) = inputWU.multipliedReportingOverflow(by: rate)
        if !multOverflow {
            let (num, addOverflow) = prod.addingReportingOverflow(3)
            return addOverflow ? (prod / 4) + 1 : num / 4
        }
        let vbytes = (inputWU + 3) / 4
        let (fee, overflow) = vbytes.multipliedReportingOverflow(by: rate)
        return overflow ? UInt64.max : fee
    }
}

/// Evaluates prepared transaction fees and emits plain-language warnings before local signing
/// when a fee rate, absolute satoshi fee, fee-to-amount ratio, or dropped-change surplus is unusually high.
public enum FeeWarningEvaluator {
    /// Fee rates at or above this warrant explicit review across Mainnet, Testnet4, and Signet.
    public static let highFeeRateSatPerVb: UInt64 = 100

    /// Absolute fee threshold (0.001 BTC) that triggers a confirmation prompt even when the fee
    /// rate or fee-to-amount ratio is below other warning thresholds (e.g. large multi-UTXO spends).
    public static let highFeeAbsoluteSats: UInt64 = 100_000

    /// Dropped-change surplus threshold (sats) that triggers an explicit fee-burn warning.
    public static let notableSurplusToFeeSats: UInt64 = 1_000

    /// Minimum dropped-change surplus (sats) that triggers a warning when it also doubles the
    /// effective fee rate over the requested rate.
    public static let doubledRateSurplusMinSats: UInt64 = 300

    /// Returns a clear warning combining all triggered fee anomalies (high fee rate, large
    /// absolute satoshi fee, high fee-to-amount ratio, or material dropped-change surplus burned
    /// into miner fee) before local signing.
    public static func warningMessage(
        sendAmountSatoshis: UInt64,
        feeSatoshis: UInt64,
        feeRateSatPerVb: UInt64,
        requestedFeeRateSatPerVb: UInt64? = nil,
        surplusToFeeSatoshis: UInt64 = 0
    ) -> String? {
        var warnings: [String] = []

        if feeRateSatPerVb >= highFeeRateSatPerVb {
            warnings.append(
                "This fee rate (\(feeRateSatPerVb) sat/vB) is unusually high. Make sure you didn't add extra digits by mistake."
            )
        }

        if feeSatoshis >= highFeeAbsoluteSats {
            warnings.append(
                "The total network fee (\(BitcoinAmount(satoshis: feeSatoshis).formattedSats)) is unusually large."
            )
        }

        let (scaledFee, overflow) = feeSatoshis.multipliedReportingOverflow(by: 10)
        if sendAmountSatoshis > 0 && (overflow || scaledFee > sendAmountSatoshis) {
            let (scaledPercent, percentOverflow) = feeSatoshis.multipliedReportingOverflow(by: 100)
            let percentage = (overflow || percentOverflow) ? 100 : scaledPercent / sendAmountSatoshis
            warnings.append(
                "The network fee is about \(percentage)% of the amount you're sending. Sending a larger amount at once is usually cheaper."
            )
        }

        if surplusToFeeSatoshis > 0 {
            let doubledRateJump: Bool
            if let requested = requestedFeeRateSatPerVb, requested > 0 {
                let (doubled, multOverflow) = requested.multipliedReportingOverflow(by: 2)
                doubledRateJump = !multOverflow
                    && feeRateSatPerVb >= doubled
                    && surplusToFeeSatoshis >= doubledRateSurplusMinSats
            } else {
                doubledRateJump = false
            }

            if surplusToFeeSatoshis >= notableSurplusToFeeSats || doubledRateJump {
                let surplusFormatted = BitcoinAmount(satoshis: surplusToFeeSatoshis).formattedSats
                if let requested = requestedFeeRateSatPerVb, requested > 0 {
                    warnings.append(
                        "No change output was created, so \(surplusFormatted) of leftover balance was added to the network fee (\(feeRateSatPerVb) sat/vB effective vs \(requested) sat/vB requested)."
                    )
                } else {
                    warnings.append(
                        "No change output was created, so \(surplusFormatted) of leftover balance was added to the network fee."
                    )
                }
            }
        }

        return warnings.isEmpty ? nil : warnings.joined(separator: " ")
    }
}
