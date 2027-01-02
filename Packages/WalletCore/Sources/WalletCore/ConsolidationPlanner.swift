import Foundation

/// Pure, side-effect-free assessment of a planned multi-UTXO self-consolidation transaction.
///
/// Never mutates BDK state or leaks receive/change derivation indices during live UI previews.
public struct ConsolidationAssessment: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        /// Wallet has zero unfrozen spendable (non-immature) coins.
        case noSpendableCoins
        /// Wallet has fewer than `ConsolidationPlanner.minimumInputCount` (2) unfrozen spendable coins.
        case insufficientAvailableCoins(availableCount: Int)
        /// User has selected fewer than `ConsolidationPlanner.minimumInputCount` (2) spendable coins.
        case needsMoreSelected(selectedCount: Int)
        /// Selected coins cannot cover the consolidation fee while leaving a relayable non-dust output.
        case dustAfterFee(selectedSatoshis: UInt64, estimatedFeeSatoshis: UInt64)
        /// At least 2 valid spendable coins are selected and cover fee + non-dust output.
        case ready(includesTrustedPending: Bool, includesUntrustedPending: Bool)
    }

    /// High-level readiness status for the consolidation UI.
    public let status: Status
    /// Number of unfrozen spendable (non-immature) coins currently in the wallet.
    public let availableSpendableCount: Int
    /// Number of valid, deduplicated, unfrozen spendable coins currently selected.
    public let selectedCount: Int
    /// Overflow-safe sum of all selected input UTXOs in satoshis.
    public let selectedTotalSatoshis: UInt64
    /// Estimated signed virtual size (1 output, 0 change outputs) in vBytes.
    public let estimatedVsize: UInt64
    /// Estimated miner fee in satoshis at the requested fee rate.
    public let estimatedFeeSatoshis: UInt64
    /// Estimated net consolidated output value (`selectedTotal - estimatedFee`), or `0` when dust/insufficient.
    public let estimatedOutputSatoshis: UInt64
    /// Number of selected coins whose value is `<=` their marginal spending fee at the requested rate.
    public let uneconomicalSelectedCount: Int
    /// Outpoints of selected coins whose value is `<=` their marginal spending fee at the requested rate.
    public let uneconomicalSelectedOutpoints: Set<UTXOOutpoint>

    /// `true` when the selection is ready to build a consolidation PSBT.
    public var canConsolidate: Bool {
        if case .ready = status { return true }
        return false
    }

    /// `true` when any selected input is unconfirmed (trusted change or untrusted incoming).
    public var includesUnconfirmedInputs: Bool {
        if case .ready(let trusted, let untrusted) = status {
            return trusted || untrusted
        }
        return false
    }
}

/// Pure, deterministic UTXO consolidation planner shared by UI live previews, engine guards, and unit tests.
public enum ConsolidationPlanner {
    /// Consolidating requires at least 2 distinct spendable inputs.
    public static let minimumInputCount: Int = 2

    /// Result of choosing economical confirmed coins for consolidation at a target fee rate.
    public struct ConfirmedSelectionRecommendation: Equatable, Sendable {
        /// Confirmed, unfrozen, economical outpoints sorted deterministically.
        public let selectedOutpoints: [UTXOOutpoint]
        /// Number of confirmed, unfrozen coins skipped because their value is `<=` their marginal spending fee.
        public let skippedUneconomicalCount: Int
    }

    /// Returns all unfrozen confirmed UTXOs whose value strictly exceeds their marginal spending fee
    /// at `feeRateSatPerVb`, skipping uneconomical coins by default so consolidation never silently
    /// destroys satoshis.
    public static func recommendedConfirmedOutpoints(
        from utxos: [WalletUTXO],
        frozenOutpoints: Set<UTXOOutpoint> = [],
        feeRateSatPerVb: UInt64,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        sortOrder: WalletUTXOSortOrder = .largestFirst
    ) -> ConfirmedSelectionRecommendation {
        let effectiveRate = max(1, feeRateSatPerVb)
        let confirmedUnfrozen = WalletUTXOSortOrder.sorted(
            utxos.filter { $0.isConfirmed && !frozenOutpoints.contains($0.outpoint) },
            by: sortOrder
        )

        var selected: [UTXOOutpoint] = []
        selected.reserveCapacity(confirmedUnfrozen.count)
        var skippedUneconomical = 0

        for utxo in confirmedUnfrozen {
            if utxo.isUneconomical(atFeeRateSatPerVb: effectiveRate, scriptType: scriptType) {
                skippedUneconomical += 1
            } else {
                selected.append(utxo.outpoint)
            }
        }

        return ConfirmedSelectionRecommendation(
            selectedOutpoints: selected,
            skippedUneconomicalCount: skippedUneconomical
        )
    }

    /// Evaluates a candidate consolidation input selection at `feeRateSatPerVb` without mutating BDK state.
    ///
    /// - Enforces frozen UTXO exclusion and immature coinbase exclusion.
    /// - Requires at least `minimumInputCount` (2) valid inputs.
    /// - Uses single-output (no change) weight estimation for `scriptType`.
    /// - Flags every selected input whose value is `<=` its marginal spending fee.
    public static func evaluate(
        utxos: [WalletUTXO],
        selectedOutpoints: [UTXOOutpoint],
        feeRateSatPerVb: UInt64,
        frozenOutpoints: Set<UTXOOutpoint> = [],
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit
    ) -> ConsolidationAssessment {
        let effectiveRate = max(1, feeRateSatPerVb)
        let spendableUTXOs = utxos.filter { $0.isSpendable && !frozenOutpoints.contains($0.outpoint) }

        guard !spendableUTXOs.isEmpty else {
            return ConsolidationAssessment(
                status: .noSpendableCoins,
                availableSpendableCount: 0,
                selectedCount: 0,
                selectedTotalSatoshis: 0,
                estimatedVsize: 0,
                estimatedFeeSatoshis: 0,
                estimatedOutputSatoshis: 0,
                uneconomicalSelectedCount: 0,
                uneconomicalSelectedOutpoints: []
            )
        }

        let byOutpoint = Dictionary(
            spendableUTXOs.map { ($0.outpoint, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var seen: Set<UTXOOutpoint> = []
        var selected: [WalletUTXO] = []
        selected.reserveCapacity(selectedOutpoints.count)
        for outpoint in selectedOutpoints where seen.insert(outpoint).inserted {
            if let utxo = byOutpoint[outpoint] {
                selected.append(utxo)
            }
        }

        let selectedTotal = saturatingSum(selected.map(\.amount.satoshis))
        let uneconomicalOutpoints = Set(
            selected
                .filter { $0.isUneconomical(atFeeRateSatPerVb: effectiveRate, scriptType: scriptType) }
                .map(\.outpoint)
        )

        guard spendableUTXOs.count >= minimumInputCount else {
            return ConsolidationAssessment(
                status: .insufficientAvailableCoins(availableCount: spendableUTXOs.count),
                availableSpendableCount: spendableUTXOs.count,
                selectedCount: selected.count,
                selectedTotalSatoshis: selectedTotal,
                estimatedVsize: 0,
                estimatedFeeSatoshis: 0,
                estimatedOutputSatoshis: 0,
                uneconomicalSelectedCount: uneconomicalOutpoints.count,
                uneconomicalSelectedOutpoints: uneconomicalOutpoints
            )
        }

        let destinationOutputVBytes = scriptType.changeOutputVBytes
        let estimatedVsize = selected.isEmpty
            ? 0
            : P2WPKHTransactionWeight.estimatedVBytes(
                inputCount: selected.count,
                hasChangeOutput: false,
                recipientOutputVBytes: destinationOutputVBytes,
                scriptType: scriptType
            )
        let estimatedFee = selected.isEmpty
            ? 0
            : P2WPKHTransactionWeight.estimatedFeeSatoshis(
                inputCount: selected.count,
                hasChangeOutput: false,
                satPerVb: effectiveRate,
                recipientOutputVBytes: destinationOutputVBytes,
                scriptType: scriptType
            )

        guard selected.count >= minimumInputCount else {
            let provisionalOutput: UInt64 = selectedTotal > estimatedFee ? (selectedTotal - estimatedFee) : 0
            return ConsolidationAssessment(
                status: .needsMoreSelected(selectedCount: selected.count),
                availableSpendableCount: spendableUTXOs.count,
                selectedCount: selected.count,
                selectedTotalSatoshis: selectedTotal,
                estimatedVsize: estimatedVsize,
                estimatedFeeSatoshis: estimatedFee,
                estimatedOutputSatoshis: provisionalOutput,
                uneconomicalSelectedCount: uneconomicalOutpoints.count,
                uneconomicalSelectedOutpoints: uneconomicalOutpoints
            )
        }

        let minimumOutputSatoshis = max(
            BitcoinAmount.minimumRelayableSatoshis,
            scriptType.dustThresholdSatoshis
        )
        guard selectedTotal > estimatedFee else {
            return ConsolidationAssessment(
                status: .dustAfterFee(selectedSatoshis: selectedTotal, estimatedFeeSatoshis: estimatedFee),
                availableSpendableCount: spendableUTXOs.count,
                selectedCount: selected.count,
                selectedTotalSatoshis: selectedTotal,
                estimatedVsize: estimatedVsize,
                estimatedFeeSatoshis: estimatedFee,
                estimatedOutputSatoshis: 0,
                uneconomicalSelectedCount: uneconomicalOutpoints.count,
                uneconomicalSelectedOutpoints: uneconomicalOutpoints
            )
        }

        let outputSatoshis = selectedTotal - estimatedFee
        guard outputSatoshis >= minimumOutputSatoshis else {
            return ConsolidationAssessment(
                status: .dustAfterFee(selectedSatoshis: selectedTotal, estimatedFeeSatoshis: estimatedFee),
                availableSpendableCount: spendableUTXOs.count,
                selectedCount: selected.count,
                selectedTotalSatoshis: selectedTotal,
                estimatedVsize: estimatedVsize,
                estimatedFeeSatoshis: estimatedFee,
                estimatedOutputSatoshis: 0,
                uneconomicalSelectedCount: uneconomicalOutpoints.count,
                uneconomicalSelectedOutpoints: uneconomicalOutpoints
            )
        }

        let includesTrusted = selected.contains(where: \.isTrustedPending)
        let includesUntrusted = selected.contains(where: \.isUntrustedPending)
        return ConsolidationAssessment(
            status: .ready(includesTrustedPending: includesTrusted, includesUntrustedPending: includesUntrusted),
            availableSpendableCount: spendableUTXOs.count,
            selectedCount: selected.count,
            selectedTotalSatoshis: selectedTotal,
            estimatedVsize: estimatedVsize,
            estimatedFeeSatoshis: estimatedFee,
            estimatedOutputSatoshis: outputSatoshis,
            uneconomicalSelectedCount: uneconomicalOutpoints.count,
            uneconomicalSelectedOutpoints: uneconomicalOutpoints
        )
    }

    private static func saturatingSum(_ values: [UInt64]) -> UInt64 {
        var total: UInt64 = 0
        for value in values {
            let (sum, overflow) = total.addingReportingOverflow(value)
            total = overflow ? UInt64.max : sum
        }
        return total
    }
}
