import Foundation

/// Pure, overflow-safe BIP-125 Replace-By-Fee (RBF) fee policy and validation rules.
///
/// Enforces both BIP-125 Rule 3 (strictly higher absolute fee and fee rate than the replaced
/// transaction) and Rule 4 (additional fee pays at least `minRelayFeeRate * replacementVsize`).
public enum RBFFeePolicy {
    /// Default Bitcoin Core incremental relay fee rate (`1 sat/vB`).
    public static let defaultMinRelayFeeRateSatPerVb: UInt64 = 1

    /// Standard BIP-125 opt-in RBF sequence number (`0xFFFFFFFD`), matching BDK defaults.
    public static let rbfSequenceNumber: UInt32 = 0xFFFF_FFFD

    /// Minimum fee requirements for replacing an unconfirmed transaction under BIP-125.
    public struct Requirements: Equatable, Sendable {
        /// Original transaction's miner fee in satoshis.
        public let originalFeeSatoshis: UInt64
        /// Original transaction's virtual size in vBytes.
        public let originalVsize: UInt64
        /// Original transaction's ceiling fee rate in sat/vB.
        public let originalFeeRateSatPerVb: UInt64
        /// Estimated virtual size of the replacement transaction in vBytes.
        public let estimatedReplacementVsize: UInt64
        /// Minimum integer fee rate (sat/vB) required for the replacement.
        public let minimumFeeRateSatPerVb: UInt64
        /// Minimum total miner fee in satoshis required by BIP-125 Rule 4.
        public let minimumTotalFeeSatoshis: UInt64
        /// Minimum additional satoshis above `originalFeeSatoshis` (`ceil(minRelayFeeRate * replacementVsize)`).
        public let minimumFeeIncrementSatoshis: UInt64

        /// Creates an immutable BIP-125 fee requirement snapshot.
        public init(
            originalFeeSatoshis: UInt64,
            originalVsize: UInt64,
            originalFeeRateSatPerVb: UInt64,
            estimatedReplacementVsize: UInt64,
            minimumFeeRateSatPerVb: UInt64,
            minimumTotalFeeSatoshis: UInt64,
            minimumFeeIncrementSatoshis: UInt64
        ) {
            self.originalFeeSatoshis = originalFeeSatoshis
            self.originalVsize = originalVsize
            self.originalFeeRateSatPerVb = originalFeeRateSatPerVb
            self.estimatedReplacementVsize = estimatedReplacementVsize
            self.minimumFeeRateSatPerVb = minimumFeeRateSatPerVb
            self.minimumTotalFeeSatoshis = minimumTotalFeeSatoshis
            self.minimumFeeIncrementSatoshis = minimumFeeIncrementSatoshis
        }
    }

    /// Typed errors thrown when computing or validating BIP-125 replacement fees.
    public enum ValidationError: Error, Equatable, Sendable {
        /// Original transaction metadata is invalid (e.g., `originalVsize == 0`).
        case invalidOriginalTransaction
        /// Replacement transaction virtual size is invalid (`0`).
        case invalidReplacementTransaction
        /// Replacement fee rate is not strictly greater than the original transaction's fee rate.
        case feeRateNotIncreased(currentSatPerVb: UInt64, minimumSatPerVb: UInt64)
        /// Replacement absolute fee does not satisfy BIP-125 Rule 4 (`originalFee + minRelayRate * newVsize`).
        case absoluteFeeIncreaseTooSmall(newFeeSatoshis: UInt64, minimumFeeSatoshis: UInt64)
        /// Intermediate fee arithmetic overflowed `UInt64`.
        case arithmeticOverflow
    }

    /// Computes BIP-125 minimum fee rate and absolute fee requirements for replacing an unconfirmed
    /// transaction with `originalFeeSatoshis` and `originalVsize`.
    public static func requirements(
        originalFeeSatoshis: UInt64,
        originalVsize: UInt64,
        estimatedReplacementVsize: UInt64? = nil,
        minRelayFeeRateSatPerVb: UInt64 = defaultMinRelayFeeRateSatPerVb
    ) throws -> Requirements {
        guard originalVsize > 0 else {
            throw ValidationError.invalidOriginalTransaction
        }
        let replacementVsize = estimatedReplacementVsize ?? originalVsize
        guard replacementVsize > 0 else {
            throw ValidationError.invalidReplacementTransaction
        }

        let effectiveRelayRate = max(1, minRelayFeeRateSatPerVb)
        let originalRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: originalFeeSatoshis,
            vsize: originalVsize
        )

        let (minIncrement, incOverflow) = effectiveRelayRate.multipliedReportingOverflow(by: replacementVsize)
        guard !incOverflow else {
            throw ValidationError.arithmeticOverflow
        }
        let (minTotalFee, sumOverflow) = originalFeeSatoshis.addingReportingOverflow(minIncrement)
        guard !sumOverflow else {
            throw ValidationError.arithmeticOverflow
        }

        let (strictlyHigherRate, rateOverflow) = originalRate.addingReportingOverflow(1)
        guard !rateOverflow else {
            throw ValidationError.arithmeticOverflow
        }
        let minRateForTotalFee = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: minTotalFee,
            vsize: replacementVsize
        )
        let minimumFeeRate = max(strictlyHigherRate, minRateForTotalFee)

        return Requirements(
            originalFeeSatoshis: originalFeeSatoshis,
            originalVsize: originalVsize,
            originalFeeRateSatPerVb: originalRate,
            estimatedReplacementVsize: replacementVsize,
            minimumFeeRateSatPerVb: minimumFeeRate,
            minimumTotalFeeSatoshis: minTotalFee,
            minimumFeeIncrementSatoshis: minIncrement
        )
    }

    /// Validates a built replacement transaction's exact fee and vsize against BIP-125 Rules 3 & 4.
    public static func validateReplacement(
        originalFeeSatoshis: UInt64,
        originalVsize: UInt64,
        newFeeSatoshis: UInt64,
        newVsize: UInt64,
        minRelayFeeRateSatPerVb: UInt64 = defaultMinRelayFeeRateSatPerVb
    ) throws {
        let reqs = try requirements(
            originalFeeSatoshis: originalFeeSatoshis,
            originalVsize: originalVsize,
            estimatedReplacementVsize: newVsize,
            minRelayFeeRateSatPerVb: minRelayFeeRateSatPerVb
        )

        let newFeeRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: newFeeSatoshis,
            vsize: newVsize
        )

        // Exact 128-bit rational comparison: `newFee / newVsize > originalFee / originalVsize`,
        // paired with integer ceiling rate strictly above `originalFeeRateSatPerVb`.
        let lhs = newFeeSatoshis.multipliedFullWidth(by: originalVsize)
        let rhs = originalFeeSatoshis.multipliedFullWidth(by: newVsize)
        let rationalRateStrictlyHigher = (lhs.high > rhs.high) || (lhs.high == rhs.high && lhs.low > rhs.low)

        guard rationalRateStrictlyHigher, newFeeRate > reqs.originalFeeRateSatPerVb else {
            throw ValidationError.feeRateNotIncreased(
                currentSatPerVb: newFeeRate,
                minimumSatPerVb: reqs.minimumFeeRateSatPerVb
            )
        }

        guard newFeeSatoshis >= reqs.minimumTotalFeeSatoshis else {
            throw ValidationError.absoluteFeeIncreaseTooSmall(
                newFeeSatoshis: newFeeSatoshis,
                minimumFeeSatoshis: reqs.minimumTotalFeeSatoshis
            )
        }
    }

    /// Computes three monotonic, distinct fee-rate presets (`economy <= normal <= fast`), all
    /// guaranteed to meet or exceed `minimumFeeRateSatPerVb`.
    public static func suggestedPresets(
        from suggestions: FeeRateSuggestions,
        minimumFeeRateSatPerVb: UInt64
    ) -> (economy: UInt64, normal: UInt64, fast: UInt64) {
        let floorRate = max(1, minimumFeeRateSatPerVb)
        let economy = max(suggestions.economySatPerVb, floorRate)
        let normalStep = max(2, floorRate / 4)
        let normalFloor = saturatingAdd(economy, normalStep)
        let normal = max(suggestions.normalSatPerVb, suggestions.normalSatPerVb > economy ? suggestions.normalSatPerVb : normalFloor)
        let fastStep = max(3, normal / 3)
        let fastFloor = saturatingAdd(normal, fastStep)
        let fast = max(suggestions.fastSatPerVb, suggestions.fastSatPerVb > normal ? suggestions.fastSatPerVb : fastFloor)
        return (economy: economy, normal: normal, fast: fast)
    }

    private static func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt64.max : sum
    }
}
