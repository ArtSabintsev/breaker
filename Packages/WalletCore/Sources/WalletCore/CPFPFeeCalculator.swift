import Foundation

/// Pure, overflow-safe Child-Pays-For-Parent (CPFP) package fee calculator.
///
/// Computes the exact child transaction fee required to lift an unconfirmed parent transaction's
/// effective mining package fee rate to a target rate:
/// `childFeeSats = max(minRelayFee, targetPackageRate * (parentVsize + childVsize) - parentFeeSats)`.
public enum CPFPFeeCalculator {
    /// Standard Bitcoin Core mempool ancestor package transaction count limit.
    public static let maxMempoolAncestorCount: Int = 25
    /// Standard Bitcoin Core mempool descendant package transaction count limit.
    public static let maxMempoolDescendantCount: Int = 25
    /// Standard Bitcoin Core mempool ancestor/descendant package virtual-size limit (101 kvB).
    public static let maxMempoolPackageVBytes: UInt64 = 101_000
    /// Default minimum relay fee rate (`1 sat/vB`) for the child transaction itself.
    public static let defaultMinRelayFeeRateSatPerVb: UInt64 = 1

    /// Typed errors thrown when CPFP calculation violates policy, dust, maturity, or overflow bounds.
    public enum CalculationError: Error, Equatable, Sendable {
        /// Parent transaction virtual size is invalid (`0`).
        case invalidParentTransaction
        /// Child transaction virtual size is invalid (`0`).
        case invalidChildTransaction
        /// One or more outputs to spend are immature coinbase outputs.
        case immatureOutput(remainingConfirmations: UInt32)
        /// Spending the parent would exceed Bitcoin Core's 25-tx ancestor/descendant mempool limit.
        case mempoolPackageCountLimitExceeded(count: Int, limit: Int)
        /// Combined ancestor/descendant virtual size exceeds Bitcoin Core's 101 kvB mempool limit.
        case mempoolPackageSizeLimitExceeded(vsize: UInt64, limitVsize: UInt64)
        /// Target package fee rate is not strictly greater than the parent's current fee rate.
        case targetRateNotAboveParent(parentFeeRateSatPerVb: UInt64, targetSatPerVb: UInt64)
        /// Available input value cannot cover `childFeeSatoshis + minimumOutputSatoshis`.
        case insufficientInputForFeeAndDust(
            availableSatoshis: UInt64,
            requiredFeeSatoshis: UInt64,
            minimumOutputSatoshis: UInt64
        )
        /// Intermediate fee arithmetic overflowed `UInt64`.
        case arithmeticOverflow
    }

    /// Exact CPFP child fee and combined package quote.
    public struct PackageQuote: Equatable, Sendable {
        /// Parent transaction miner fee in satoshis.
        public let parentFeeSatoshis: UInt64
        /// Parent transaction virtual size in vBytes.
        public let parentVsize: UInt64
        /// Parent transaction ceiling fee rate in sat/vB.
        public let parentFeeRateSatPerVb: UInt64
        /// Child transaction virtual size in vBytes.
        public let childVsize: UInt64
        /// Combined package virtual size (`parentVsize + childVsize`) in vBytes.
        public let packageVsize: UInt64
        /// User-selected target package fee rate in sat/vB.
        public let targetPackageFeeRateSatPerVb: UInt64
        /// Required child transaction miner fee in satoshis.
        public let childFeeSatoshis: UInt64
        /// Child transaction's own effective ceiling fee rate in sat/vB.
        public let childFeeRateSatPerVb: UInt64
        /// Effective combined package ceiling fee rate in sat/vB.
        public let effectivePackageFeeRateSatPerVb: UInt64
        /// Net satoshis swept back to the wallet's fresh address (`totalInput - childFee`).
        public let sweptOutputSatoshis: UInt64

        /// Creates an immutable CPFP package calculation result.
        public init(
            parentFeeSatoshis: UInt64,
            parentVsize: UInt64,
            parentFeeRateSatPerVb: UInt64,
            childVsize: UInt64,
            packageVsize: UInt64,
            targetPackageFeeRateSatPerVb: UInt64,
            childFeeSatoshis: UInt64,
            childFeeRateSatPerVb: UInt64,
            effectivePackageFeeRateSatPerVb: UInt64,
            sweptOutputSatoshis: UInt64
        ) {
            self.parentFeeSatoshis = parentFeeSatoshis
            self.parentVsize = parentVsize
            self.parentFeeRateSatPerVb = parentFeeRateSatPerVb
            self.childVsize = childVsize
            self.packageVsize = packageVsize
            self.targetPackageFeeRateSatPerVb = targetPackageFeeRateSatPerVb
            self.childFeeSatoshis = childFeeSatoshis
            self.childFeeRateSatPerVb = childFeeRateSatPerVb
            self.effectivePackageFeeRateSatPerVb = effectivePackageFeeRateSatPerVb
            self.sweptOutputSatoshis = sweptOutputSatoshis
        }

        /// Exact combined package fee rate as a floating-point display value (`(parentFee + childFee) / packageVsize`).
        public var effectivePackageFeeRateExact: Double {
            guard packageVsize > 0 else { return Double(effectivePackageFeeRateSatPerVb) }
            let (totalFee, overflow) = parentFeeSatoshis.addingReportingOverflow(childFeeSatoshis)
            if overflow {
                return Double(effectivePackageFeeRateSatPerVb)
            }
            return Double(totalFee) / Double(packageVsize)
        }
    }

    /// Estimates the virtual size of a CPFP sweep child transaction with `inputCount` inputs
    /// draining to a single wallet output of `scriptType` (defaults to `.bip84NativeSegwit`).
    public static func estimatedChildVsize(
        inputCount: Int,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit
    ) -> UInt64 {
        P2WPKHTransactionWeight.estimatedVBytes(
            inputCount: max(1, inputCount),
            hasChangeOutput: false,
            recipientOutputVBytes: scriptType.changeOutputVBytes,
            scriptType: scriptType
        )
    }

    /// Minimum target package fee rate (sat/vB) strictly above the parent transaction's current fee rate.
    public static func minimumTargetPackageFeeRate(
        parentFeeSatoshis: UInt64,
        parentVsize: UInt64
    ) -> UInt64 {
        guard parentVsize > 0 else { return 2 }
        let parentRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: parentFeeSatoshis,
            vsize: parentVsize
        )
        let (next, overflow) = parentRate.addingReportingOverflow(1)
        return overflow ? UInt64.max : next
    }

    /// Calculates the exact CPFP child fee and swept output amount for an unconfirmed parent transaction.
    public static func calculate(
        parentFeeSatoshis: UInt64,
        parentVsize: UInt64,
        childVsize: UInt64,
        totalInputSatoshis: UInt64,
        targetPackageFeeRateSatPerVb: UInt64,
        minRelayFeeRateSatPerVb: UInt64 = defaultMinRelayFeeRateSatPerVb,
        minimumOutputSatoshis: UInt64 = BitcoinAmount.minimumRelayableSatoshis,
        ancestorCountIncludingChild: Int = 2,
        ancestorVsizeIncludingChild: UInt64? = nil,
        descendantCountIncludingChild: Int = 2
    ) throws -> PackageQuote {
        guard parentVsize > 0 else {
            throw CalculationError.invalidParentTransaction
        }
        guard childVsize > 0 else {
            throw CalculationError.invalidChildTransaction
        }
        guard ancestorCountIncludingChild <= maxMempoolAncestorCount else {
            throw CalculationError.mempoolPackageCountLimitExceeded(
                count: ancestorCountIncludingChild,
                limit: maxMempoolAncestorCount
            )
        }
        guard descendantCountIncludingChild <= maxMempoolDescendantCount else {
            throw CalculationError.mempoolPackageCountLimitExceeded(
                count: descendantCountIncludingChild,
                limit: maxMempoolDescendantCount
            )
        }

        let (packageVsize, pkgOverflow) = parentVsize.addingReportingOverflow(childVsize)
        guard !pkgOverflow else {
            throw CalculationError.arithmeticOverflow
        }

        let effectivePackageVsize = ancestorVsizeIncludingChild ?? packageVsize
        guard effectivePackageVsize <= maxMempoolPackageVBytes else {
            throw CalculationError.mempoolPackageSizeLimitExceeded(
                vsize: effectivePackageVsize,
                limitVsize: maxMempoolPackageVBytes
            )
        }

        let parentRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: parentFeeSatoshis,
            vsize: parentVsize
        )
        guard targetPackageFeeRateSatPerVb > parentRate else {
            throw CalculationError.targetRateNotAboveParent(
                parentFeeRateSatPerVb: parentRate,
                targetSatPerVb: targetPackageFeeRateSatPerVb
            )
        }

        let effectiveMinRelayRate = max(1, minRelayFeeRateSatPerVb)
        let (minRelayChildFee, minFeeOverflow) = effectiveMinRelayRate.multipliedReportingOverflow(by: childVsize)
        guard !minFeeOverflow else {
            throw CalculationError.arithmeticOverflow
        }

        let (requiredPackageFee, targetOverflow) = targetPackageFeeRateSatPerVb.multipliedReportingOverflow(by: packageVsize)
        guard !targetOverflow else {
            throw CalculationError.arithmeticOverflow
        }

        let deltaFee = requiredPackageFee > parentFeeSatoshis ? (requiredPackageFee - parentFeeSatoshis) : 0
        let childFeeSatoshis = max(minRelayChildFee, deltaFee)

        let (requiredTotalInput, reqOverflow) = childFeeSatoshis.addingReportingOverflow(minimumOutputSatoshis)
        guard !reqOverflow else {
            throw CalculationError.arithmeticOverflow
        }
        guard totalInputSatoshis >= requiredTotalInput else {
            throw CalculationError.insufficientInputForFeeAndDust(
                availableSatoshis: totalInputSatoshis,
                requiredFeeSatoshis: childFeeSatoshis,
                minimumOutputSatoshis: minimumOutputSatoshis
            )
        }

        let sweptOutputSatoshis = totalInputSatoshis - childFeeSatoshis
        let childFeeRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: childFeeSatoshis,
            vsize: childVsize
        )
        let (combinedFee, combinedOverflow) = parentFeeSatoshis.addingReportingOverflow(childFeeSatoshis)
        guard !combinedOverflow else {
            throw CalculationError.arithmeticOverflow
        }
        let effectivePackageRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: combinedFee,
            vsize: packageVsize
        )

        return PackageQuote(
            parentFeeSatoshis: parentFeeSatoshis,
            parentVsize: parentVsize,
            parentFeeRateSatPerVb: parentRate,
            childVsize: childVsize,
            packageVsize: packageVsize,
            targetPackageFeeRateSatPerVb: targetPackageFeeRateSatPerVb,
            childFeeSatoshis: childFeeSatoshis,
            childFeeRateSatPerVb: childFeeRate,
            effectivePackageFeeRateSatPerVb: effectivePackageRate,
            sweptOutputSatoshis: sweptOutputSatoshis
        )
    }

    /// Validates that every candidate UTXO for a CPFP child spend is mature (non-immature).
    public static func validateMaturity(utxos: [WalletUTXO]) throws {
        for utxo in utxos where utxo.isImmature {
            throw CalculationError.immatureOutput(
                remainingConfirmations: utxo.remainingMaturityConfirmations
            )
        }
    }
}
