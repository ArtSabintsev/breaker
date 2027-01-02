import Foundation

/// Immutable UI-facing wallet balance breakdown in exact integer satoshis.
/// Optional fiat display valuations are computed separately at presentation time via `BitcoinPriceQuote`.
public struct WalletBalanceSummary: Equatable, Sendable {
    /// Confirmed, mature balance settled in at least one block.
    public let confirmed: BitcoinAmount
    /// Unconfirmed balance from wallet-originated change outputs (0-conf).
    public let trustedPending: BitcoinAmount
    /// Unconfirmed balance received from external transactions (0-conf).
    public let untrustedPending: BitcoinAmount
    /// Confirmed coinbase balance awaiting 100-block consensus maturity.
    public let immature: BitcoinAmount
    /// Balance held in frozen UTXOs excluded from automatic spending and Send Max.
    public let frozen: BitcoinAmount
    /// Default confirmed spendable balance shown as available to send (excludes frozen confirmed UTXOs).
    public let spendable: BitcoinAmount
    /// Total wallet balance across confirmed, pending, and immature buckets.
    public let total: BitcoinAmount

    /// All-zero balance summary used before the first sync completes or after wipe.
    public static let zero = WalletBalanceSummary(
        confirmed: .zero,
        trustedPending: .zero,
        untrustedPending: .zero,
        immature: .zero,
        frozen: .zero,
        spendable: .zero,
        total: .zero
    )

    /// Creates an immutable satoshi balance summary.
    public init(
        confirmed: BitcoinAmount,
        trustedPending: BitcoinAmount,
        untrustedPending: BitcoinAmount,
        immature: BitcoinAmount,
        frozen: BitcoinAmount = .zero,
        spendable: BitcoinAmount,
        total: BitcoinAmount
    ) {
        self.confirmed = confirmed
        self.trustedPending = trustedPending
        self.untrustedPending = untrustedPending
        self.immature = immature
        self.frozen = frozen
        self.spendable = spendable
        self.total = total
    }

    /// `true` when one or more live UTXOs are frozen in Coin Control.
    public var hasFrozen: Bool {
        frozen.satoshis > 0
    }

    /// Returns a copy of this balance summary adjusted for currently live frozen UTXOs:
    /// - Sets `frozen` to the saturating sum of all live UTXOs in `frozenOutpoints` (clamped to `total`).
    /// - Subtracts live frozen confirmed UTXOs from `confirmed` to produce `spendable` (overflow-safe).
    /// - Ignores any outpoints in `frozenOutpoints` that are no longer present in `utxos`.
    public func applyingFrozenUTXOs(
        utxos: [WalletUTXO],
        frozenOutpoints: Set<UTXOOutpoint>
    ) -> WalletBalanceSummary {
        guard !frozenOutpoints.isEmpty, !utxos.isEmpty else {
            return WalletBalanceSummary(
                confirmed: confirmed,
                trustedPending: trustedPending,
                untrustedPending: untrustedPending,
                immature: immature,
                frozen: .zero,
                spendable: confirmed,
                total: total
            )
        }

        var frozenConfirmedSats: UInt64 = 0
        var frozenTotalSats: UInt64 = 0
        for utxo in utxos where frozenOutpoints.contains(utxo.outpoint) {
            let (nextTotal, totalOverflow) = frozenTotalSats.addingReportingOverflow(utxo.amount.satoshis)
            frozenTotalSats = totalOverflow ? UInt64.max : nextTotal
            if utxo.isConfirmed {
                let (nextConf, confOverflow) = frozenConfirmedSats.addingReportingOverflow(utxo.amount.satoshis)
                frozenConfirmedSats = confOverflow ? UInt64.max : nextConf
            }
        }

        let clampedFrozenTotal = min(frozenTotalSats, total.satoshis)
        let unfrozenConfirmedSpendable = confirmed.satoshis >= frozenConfirmedSats
            ? (confirmed.satoshis - frozenConfirmedSats)
            : 0

        return WalletBalanceSummary(
            confirmed: confirmed,
            trustedPending: trustedPending,
            untrustedPending: untrustedPending,
            immature: immature,
            frozen: BitcoinAmount(satoshis: clampedFrozenTotal),
            spendable: BitcoinAmount(satoshis: unfrozenConfirmedSpendable),
            total: total
        )
    }

    /// Combined unconfirmed balance (`trustedPending + untrustedPending`, overflow-safe).
    public var totalPending: BitcoinAmount {
        let (sum, overflow) = trustedPending.satoshis.addingReportingOverflow(untrustedPending.satoshis)
        return BitcoinAmount(satoshis: overflow ? UInt64.max : sum)
    }

    /// `true` when any trusted or untrusted unconfirmed balance is present.
    public var hasPending: Bool {
        totalPending.satoshis > 0
    }

    /// Confirmed balance plus trusted unconfirmed self-change (overflow-safe).
    public var confirmedAndTrustedPending: BitcoinAmount {
        let (sum, overflow) = confirmed.satoshis.addingReportingOverflow(trustedPending.satoshis)
        return BitcoinAmount(satoshis: overflow ? UInt64.max : sum)
    }

    /// All non-immature balance (`confirmed + trustedPending + untrustedPending`, overflow-safe).
    public var spendableIncludingPending: BitcoinAmount {
        let (sum, overflow) = confirmed.satoshis.addingReportingOverflow(totalPending.satoshis)
        return BitcoinAmount(satoshis: overflow ? UInt64.max : sum)
    }
}

/// Confirmation lifecycle stage relative to Bitcoin's standard 6-block finality threshold.
public enum TransactionConfirmationState: Equatable, Sendable {
    /// 0 confirmations: seen in the mempool, not yet mined into a block (not spendable).
    case unconfirmed
    /// 1 to 5 confirmations: mined into a block (spendable), still accumulating confirmations toward 6/6.
    case confirming(confirmations: UInt32, target: UInt32)
    /// 6 or more confirmations: standard Bitcoin settlement finality reached.
    case finalized(confirmations: UInt32)
}

/// Immutable UI-facing transaction item derived from BDK `TxDetails`.
public struct WalletTransactionItem: Identifiable, Equatable, Sendable {
    /// Conventional Bitcoin finality threshold (6 blocks, ~60 minutes on average).
    public static let finalityConfirmations: UInt32 = 6

    /// 64-character lowercase hex Bitcoin transaction ID.
    public let txid: String
    /// Total satoshis spent from wallet inputs in this transaction.
    public let sentSatoshis: UInt64
    /// Total satoshis paid to wallet outputs (including change) in this transaction.
    public let receivedSatoshis: UInt64
    /// Net wallet balance change (`receivedSatoshis - sentSatoshis`); negative for outgoing spends.
    public let balanceDelta: Int64
    /// Miner fee paid in satoshis when known from BDK input resolution.
    public let feeSatoshis: UInt64?
    /// Effective fee rate in sat/vB when `feeSatoshis` and `vsize` are known.
    public let feeRateSatPerVb: UInt64?
    /// Transaction virtual size in vBytes.
    public let vsize: UInt64
    /// `true` once anchored in a mined block.
    public let isConfirmed: Bool
    /// Block height at which this transaction was mined, or `nil` while unconfirmed.
    public let confirmationHeight: UInt32?
    /// Current confirmation depth (`0` when unconfirmed, `>= 1` when confirmed).
    public let confirmations: UInt32
    /// Block confirmation timestamp or mempool last-seen timestamp, if known.
    public let timestamp: Date?
    /// Wallet receive (external) addresses paid by outputs of this transaction (for label inheritance).
    public let receivedAddresses: [String]
    /// Non-wallet output addresses paid by this transaction (for Saved Address label fallback on outgoing spends).
    public let externalOutputAddresses: [String]

    /// Stable `Identifiable` key equal to `txid`.
    public var id: String { txid }

    /// `true` when net wallet balance delta is non-negative (incoming or zero-fee self-transfer).
    public var isIncoming: Bool {
        balanceDelta >= 0
    }

    /// Computes a transaction's confirmation depth from its block height and the wallet's chain tip.
    ///
    /// - Returns: `0` when unconfirmed, `tipHeight - confirmationHeight + 1` when both heights are
    ///   known and consistent, or `1` as a safe lower bound if the transaction is confirmed in a block
    ///   while the local chain tip height is unavailable or temporarily behind.
    public static func confirmationCount(
        isConfirmed: Bool,
        confirmationHeight: UInt32?,
        chainTipHeight: UInt32?
    ) -> UInt32 {
        guard isConfirmed else { return 0 }
        guard let confirmationHeight, let chainTipHeight, chainTipHeight >= confirmationHeight else {
            return 1
        }
        let delta = chainTipHeight - confirmationHeight
        return delta == UInt32.max ? UInt32.max : delta + 1
    }

    /// Current confirmation lifecycle stage relative to the 6-block finality target.
    public var confirmationState: TransactionConfirmationState {
        guard isConfirmed, confirmations > 0 else {
            return .unconfirmed
        }
        if confirmations < Self.finalityConfirmations {
            return .confirming(confirmations: confirmations, target: Self.finalityConfirmations)
        }
        return .finalized(confirmations: confirmations)
    }

    /// True once the transaction has reached the standard 6-confirmation finality threshold.
    public var isFullyConfirmed: Bool {
        isConfirmed && confirmations >= Self.finalityConfirmations
    }

    /// Confirmation count clamped to `0...6` for 6-segment progress indicators.
    public var clampedConfirmationsForProgress: Int {
        guard isConfirmed else { return 0 }
        return Int(min(confirmations, Self.finalityConfirmations))
    }

    /// Fraction in `0.0...1.0` toward 6/6 confirmations.
    public var confirmationProgressFraction: Double {
        Double(clampedConfirmationsForProgress) / Double(Self.finalityConfirmations)
    }

    /// Compact ratio string from `"0/6"` through `"6/6"`.
    public var confirmationRatioLabel: String {
        "\(clampedConfirmationsForProgress)/\(Self.finalityConfirmations)"
    }

    /// Approximate remaining minutes to reach 6/6 once the transaction is in a block (~10 min/block).
    public var estimatedMinutesToFinality: Int? {
        guard case .confirming(let count, let target) = confirmationState, target > count else {
            return nil
        }
        return Int(target - count) * 10
    }

    /// Returns a copy with an updated confirmation count (used when cached confirmed txs advance with new blocks).
    public func withConfirmations(_ newConfirmations: UInt32) -> WalletTransactionItem {
        WalletTransactionItem(
            txid: txid,
            sentSatoshis: sentSatoshis,
            receivedSatoshis: receivedSatoshis,
            balanceDelta: balanceDelta,
            feeSatoshis: feeSatoshis,
            feeRateSatPerVb: feeRateSatPerVb,
            vsize: vsize,
            isConfirmed: isConfirmed,
            confirmationHeight: confirmationHeight,
            confirmations: newConfirmations,
            timestamp: timestamp,
            receivedAddresses: receivedAddresses,
            externalOutputAddresses: externalOutputAddresses
        )
    }

    /// Creates an immutable transaction summary item, normalizing `confirmations` to `0` when unconfirmed.
    public init(
        txid: String,
        sentSatoshis: UInt64,
        receivedSatoshis: UInt64,
        balanceDelta: Int64,
        feeSatoshis: UInt64?,
        feeRateSatPerVb: UInt64?,
        vsize: UInt64,
        isConfirmed: Bool,
        confirmationHeight: UInt32?,
        confirmations: UInt32? = nil,
        timestamp: Date?,
        receivedAddresses: [String] = [],
        externalOutputAddresses: [String] = []
    ) {
        self.txid = txid
        self.sentSatoshis = sentSatoshis
        self.receivedSatoshis = receivedSatoshis
        self.balanceDelta = balanceDelta
        self.feeSatoshis = feeSatoshis
        self.feeRateSatPerVb = feeRateSatPerVb
        self.vsize = vsize
        self.isConfirmed = isConfirmed
        self.confirmationHeight = confirmationHeight
        self.confirmations = isConfirmed ? max(1, confirmations ?? 1) : 0
        self.timestamp = timestamp
        self.receivedAddresses = receivedAddresses
        self.externalOutputAddresses = externalOutputAddresses
    }
}

/// Verified input actually spent by a prepared PSBT, resolved directly from `unsignedTx.input()`
/// against the wallet's live UTXO set.
public struct PreparedSendInput: Identifiable, Equatable, Hashable, Sendable {
    /// Canonical `txid:vout` outpoint being spent.
    public let outpoint: UTXOOutpoint
    /// Value of the UTXO being spent in exact integer satoshis.
    public let amount: BitcoinAmount
    /// Keychain branch (`.receive` or `.change`) owning this UTXO.
    public let chain: WalletAddressChain
    /// Child derivation index on `chain`.
    public let derivationIndex: UInt32
    /// Bitcoin address associated with this UTXO.
    public let address: String
    /// Confirmation/trust classification verified at PSBT construction time.
    public let confirmationStatus: UTXOConfirmationStatus
    /// Confirmation count at PSBT construction time (`0` when unconfirmed).
    public let confirmations: UInt32

    /// Stable identifier equal to `outpoint.id`.
    public var id: String { outpoint.id }
    /// `true` when this input is confirmed in a block.
    public var isConfirmed: Bool { confirmationStatus.isConfirmed }
    /// `true` when this input is unconfirmed (0-conf).
    public var isUnconfirmed: Bool { confirmationStatus.isUnconfirmed }
    /// `true` when this input is wallet-originated unconfirmed change.
    public var isTrustedPending: Bool { confirmationStatus.isTrustedPending }
    /// `true` when this input is an external unconfirmed output.
    public var isUntrustedPending: Bool { confirmationStatus.isUntrustedPending }

    /// Creates a verified input snapshot for a prepared PSBT.
    public init(
        outpoint: UTXOOutpoint,
        amount: BitcoinAmount,
        chain: WalletAddressChain,
        derivationIndex: UInt32,
        address: String,
        confirmationStatus: UTXOConfirmationStatus,
        confirmations: UInt32
    ) {
        self.outpoint = outpoint
        self.amount = amount
        self.chain = chain
        self.derivationIndex = derivationIndex
        self.address = address
        self.confirmationStatus = confirmationStatus
        self.confirmations = confirmations
    }
}

/// Immutable preview shown on the Send Review confirmation screen prior to local PSBT signing.
public struct PreparedSendPreview: Identifiable, Equatable, Sendable {
    /// Active wallet profile ID bound when the preview was built; verified before Keychain signing.
    public let walletID: UUID?
    public let network: AppNetwork
    public let recipientAddress: String
    public let amount: BitcoinAmount
    public let fee: BitcoinAmount
    /// Effective signed fee rate in sat/vB (ceiling).
    public let feeRateSatPerVb: UInt64
    /// User-requested target fee rate in sat/vB (before any dust-to-fee surplus).
    public let requestedFeeRateSatPerVb: UInt64
    public let estimatedVsize: UInt64
    public let isDrainMax: Bool
    /// Exact verified inputs spent by `psbtBase64`, resolved from `unsignedTx.input()`.
    public let selectedInputs: [PreparedSendInput]
    /// True when the user explicitly selected inputs via Coin Control (`manuallySelectedOnly`).
    public let isManualCoinSelection: Bool
    /// Change output returned to the wallet, or `nil` when changeless / drain.
    public let changeAmount: BitcoinAmount?
    /// Extra satoshis absorbed into miner fee because leftover change was below dust (0 when change exists or drain).
    public let surplusToFee: BitcoinAmount
    public let psbtBase64: String

    public var id: String { psbtBase64 }

    public init(
        walletID: UUID? = nil,
        network: AppNetwork,
        recipientAddress: String,
        amount: BitcoinAmount,
        fee: BitcoinAmount,
        feeRateSatPerVb: UInt64,
        requestedFeeRateSatPerVb: UInt64? = nil,
        estimatedVsize: UInt64 = FeeRateSuggestions.typicalPaymentVBytes,
        isDrainMax: Bool,
        selectedInputs: [PreparedSendInput] = [],
        isManualCoinSelection: Bool = false,
        changeAmount: BitcoinAmount? = nil,
        surplusToFee: BitcoinAmount = .zero,
        psbtBase64: String
    ) {
        self.walletID = walletID
        self.network = network
        self.recipientAddress = recipientAddress
        self.amount = amount
        self.fee = fee
        self.feeRateSatPerVb = feeRateSatPerVb
        self.requestedFeeRateSatPerVb = requestedFeeRateSatPerVb ?? feeRateSatPerVb
        self.estimatedVsize = estimatedVsize
        self.isDrainMax = isDrainMax
        self.selectedInputs = selectedInputs
        self.isManualCoinSelection = isManualCoinSelection
        self.changeAmount = changeAmount
        self.surplusToFee = surplusToFee
        self.psbtBase64 = psbtBase64
    }

    /// Total satoshis leaving the wallet (`amount + fee`, overflow-safe).
    public var totalDeducted: BitcoinAmount {
        let (sum, overflow) = amount.satoshis.addingReportingOverflow(fee.satoshis)
        return BitcoinAmount(satoshis: overflow ? UInt64.max : sum)
    }

    /// Sum of all selected input UTXO values (overflow-safe).
    public var totalInputAmount: BitcoinAmount {
        var total: UInt64 = 0
        for input in selectedInputs {
            let (sum, overflow) = total.addingReportingOverflow(input.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return BitcoinAmount(satoshis: total)
    }

    /// Number of inputs spent by `psbtBase64`.
    public var inputCount: Int {
        selectedInputs.count
    }

    /// `true` when at least one spent input is unconfirmed (trusted or untrusted).
    public var spendsUnconfirmedInputs: Bool {
        selectedInputs.contains(where: \.isUnconfirmed)
    }

    /// `true` when at least one spent input is an external unconfirmed output.
    public var spendsUntrustedUnconfirmedInputs: Bool {
        selectedInputs.contains(where: \.isUntrustedPending)
    }

    /// `true` when at least one spent input is wallet-originated unconfirmed change.
    public var spendsTrustedPendingInputs: Bool {
        selectedInputs.contains(where: \.isTrustedPending)
    }

    /// Sum of confirmed input values spent by `psbtBase64` (overflow-safe).
    public var confirmedInputAmount: BitcoinAmount {
        var total: UInt64 = 0
        for input in selectedInputs where input.isConfirmed {
            let (sum, overflow) = total.addingReportingOverflow(input.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return BitcoinAmount(satoshis: total)
    }

    /// Sum of unconfirmed input values spent by `psbtBase64` (overflow-safe).
    public var unconfirmedInputAmount: BitcoinAmount {
        var total: UInt64 = 0
        for input in selectedInputs where input.isUnconfirmed {
            let (sum, overflow) = total.addingReportingOverflow(input.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return BitcoinAmount(satoshis: total)
    }

    /// Advisory warning message when the fee, fee rate, or dust-to-fee surplus is unusually high.
    public var feeWarning: String? {
        FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: amount.satoshis,
            feeSatoshis: fee.satoshis,
            feeRateSatPerVb: feeRateSatPerVb,
            requestedFeeRateSatPerVb: requestedFeeRateSatPerVb,
            surplusToFeeSatoshis: surplusToFee.satoshis
        )
    }
}

/// Resolved parent fee metadata required before computing a CPFP acceleration package.
public struct ParentTransactionFeeInfo: Equatable, Sendable {
    /// Lowercase 64-character hex transaction ID of the unconfirmed parent transaction.
    public let txid: String
    /// Exact miner fee paid by the parent transaction in satoshis.
    public let feeSatoshis: UInt64
    /// Parent transaction virtual size in vBytes.
    public let vsize: UInt64

    /// Ceiling effective fee rate of the parent transaction in sat/vB.
    public var feeRateSatPerVb: UInt64 {
        FeeRateSuggestions.effectiveSatPerVb(feeSatoshis: feeSatoshis, vsize: vsize)
    }

    public init(txid: String, feeSatoshis: UInt64, vsize: UInt64) {
        self.txid = txid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.feeSatoshis = feeSatoshis
        self.vsize = vsize
    }
}

/// Specific acceleration or replacement operation represented by a `PreparedAccelerationPreview`.
public enum TransactionAccelerationKind: Equatable, Sendable {
    /// BIP-125 RBF Bump Fee: preserves all original external recipient outputs while paying a higher miner fee.
    case rbfBumpFee(
        originalTxid: String,
        originalFeeSatoshis: UInt64,
        originalVsize: UInt64,
        originalFeeRateSatPerVb: UInt64,
        fundedFromChange: Bool,
        addedFundingInputCount: Int,
        preservedExternalOutputs: [SendOutputVerifier.Output]
    )
    /// BIP-125 RBF Attempt to Cancel: spends all inputs of the original unconfirmed outgoing transaction
    /// back to a fresh address owned by this wallet at a higher fee rate (best-effort; not guaranteed).
    case rbfCancel(
        originalTxid: String,
        originalFeeSatoshis: UInt64,
        originalVsize: UInt64,
        originalFeeRateSatPerVb: UInt64,
        originalSentSatoshis: UInt64
    )
    /// CPFP Accelerate Incoming: spends unconfirmed output(s) of `parentTxid` (optionally with confirmed
    /// funding UTXOs) back to a fresh wallet address at a package-boosting fee rate.
    case cpfpAccelerate(
        parentTxid: String,
        parentFeeSatoshis: UInt64,
        parentVsize: UInt64,
        parentFeeRateSatPerVb: UInt64,
        targetPackageFeeRateSatPerVb: UInt64,
        effectivePackageFeeRateSatPerVb: UInt64,
        addedConfirmedFundingCount: Int
    )

    /// Original or parent transaction ID targeted by this acceleration action.
    public var targetTxid: String {
        switch self {
        case .rbfBumpFee(let originalTxid, _, _, _, _, _, _):
            return originalTxid
        case .rbfCancel(let originalTxid, _, _, _, _):
            return originalTxid
        case .cpfpAccelerate(let parentTxid, _, _, _, _, _, _):
            return parentTxid
        }
    }

    /// `true` for BIP-125 replacement transactions (`.rbfBumpFee` and `.rbfCancel`).
    public var isRBFReplacement: Bool {
        switch self {
        case .rbfBumpFee, .rbfCancel:
            return true
        case .cpfpAccelerate:
            return false
        }
    }
}

/// Immutable preview shown before local PSBT signing for RBF Bump Fee, RBF Attempt to Cancel,
/// or CPFP Accelerate Incoming transactions.
public struct PreparedAccelerationPreview: Identifiable, Equatable, Sendable {
    /// Active wallet profile ID bound when the preview was built; verified before Keychain signing.
    public let walletID: UUID?
    public let network: AppNetwork
    public let kind: TransactionAccelerationKind
    /// Primary recipient address (Bump Fee) or fresh own receive address (Cancel / CPFP).
    public let destinationAddress: String
    /// External recipient total (Bump Fee) or net amount swept back to this wallet (Cancel / CPFP).
    public let amount: BitcoinAmount
    /// Total miner fee paid by the replacement or child transaction.
    public let fee: BitcoinAmount
    /// Additional satoshis paid over the original transaction (for RBF) or child fee (for CPFP).
    public let feeDeltaSatoshis: UInt64
    /// Effective signed fee rate of this transaction in sat/vB (ceiling).
    public let feeRateSatPerVb: UInt64
    /// User-requested fee rate (RBF) or target package fee rate (CPFP) in sat/vB.
    public let requestedFeeRateSatPerVb: UInt64
    /// Estimated signed virtual size in vBytes.
    public let estimatedVsize: UInt64
    /// Exact verified inputs spent by `psbtBase64`, resolved from `unsignedTx.input()`.
    public let selectedInputs: [PreparedSendInput]
    /// Change output returned to the wallet (for Bump Fee), or `nil` when changeless / drain.
    public let changeAmount: BitcoinAmount?
    /// Extra satoshis absorbed into miner fee because leftover change was below dust.
    public let surplusToFee: BitcoinAmount
    public let psbtBase64: String

    public var id: String { psbtBase64 }

    public init(
        walletID: UUID? = nil,
        network: AppNetwork,
        kind: TransactionAccelerationKind,
        destinationAddress: String,
        amount: BitcoinAmount,
        fee: BitcoinAmount,
        feeDeltaSatoshis: UInt64,
        feeRateSatPerVb: UInt64,
        requestedFeeRateSatPerVb: UInt64? = nil,
        estimatedVsize: UInt64,
        selectedInputs: [PreparedSendInput],
        changeAmount: BitcoinAmount? = nil,
        surplusToFee: BitcoinAmount = .zero,
        psbtBase64: String
    ) {
        self.walletID = walletID
        self.network = network
        self.kind = kind
        self.destinationAddress = destinationAddress
        self.amount = amount
        self.fee = fee
        self.feeDeltaSatoshis = feeDeltaSatoshis
        self.feeRateSatPerVb = feeRateSatPerVb
        self.requestedFeeRateSatPerVb = requestedFeeRateSatPerVb ?? feeRateSatPerVb
        self.estimatedVsize = estimatedVsize
        self.selectedInputs = selectedInputs
        self.changeAmount = changeAmount
        self.surplusToFee = surplusToFee
        self.psbtBase64 = psbtBase64
    }

    /// Advisory warning message when the replacement/child fee, fee rate, or fee-to-amount ratio is unusually high.
    public var feeWarning: String? {
        FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: amount.satoshis,
            feeSatoshis: fee.satoshis,
            feeRateSatPerVb: feeRateSatPerVb,
            requestedFeeRateSatPerVb: requestedFeeRateSatPerVb,
            surplusToFeeSatoshis: surplusToFee.satoshis
        )
    }
}

/// Immutable preview shown before local PSBT signing for a multi-UTXO self-consolidation transaction
/// sending all selected inputs to a single fresh receive address in the same wallet.
public struct PreparedConsolidationPreview: Identifiable, Equatable, Sendable {
    /// Active wallet profile ID bound when the preview was built; verified before Keychain signing.
    public let walletID: UUID?
    public let network: AppNetwork
    /// Fresh unused external receive address in the active wallet receiving the consolidated output.
    public let destinationAddress: String
    /// BIP32 external chain derivation index of `destinationAddress`.
    public let destinationDerivationIndex: UInt32
    /// Net consolidated single output value returning to this wallet (`totalInputAmount - fee`).
    public let amount: BitcoinAmount
    /// Total miner fee paid by the consolidation transaction.
    public let fee: BitcoinAmount
    /// Effective signed fee rate in sat/vB (ceiling).
    public let feeRateSatPerVb: UInt64
    /// User-requested target fee rate in sat/vB.
    public let requestedFeeRateSatPerVb: UInt64
    /// Estimated signed virtual size in vBytes.
    public let estimatedVsize: UInt64
    /// Exact verified inputs spent by `psbtBase64`, resolved from `unsignedTx.input()`.
    public let selectedInputs: [PreparedSendInput]
    public let psbtBase64: String

    public var id: String { psbtBase64 }

    public init(
        walletID: UUID? = nil,
        network: AppNetwork,
        destinationAddress: String,
        destinationDerivationIndex: UInt32,
        amount: BitcoinAmount,
        fee: BitcoinAmount,
        feeRateSatPerVb: UInt64,
        requestedFeeRateSatPerVb: UInt64? = nil,
        estimatedVsize: UInt64,
        selectedInputs: [PreparedSendInput],
        psbtBase64: String
    ) {
        self.walletID = walletID
        self.network = network
        self.destinationAddress = destinationAddress
        self.destinationDerivationIndex = destinationDerivationIndex
        self.amount = amount
        self.fee = fee
        self.feeRateSatPerVb = feeRateSatPerVb
        self.requestedFeeRateSatPerVb = requestedFeeRateSatPerVb ?? feeRateSatPerVb
        self.estimatedVsize = estimatedVsize
        self.selectedInputs = selectedInputs
        self.psbtBase64 = psbtBase64
    }

    /// Overflow-safe sum of all selected input UTXO values.
    public var totalInputAmount: BitcoinAmount {
        var total: UInt64 = 0
        for input in selectedInputs {
            let (sum, overflow) = total.addingReportingOverflow(input.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return BitcoinAmount(satoshis: total)
    }

    /// Number of inputs combined by this consolidation transaction.
    public var inputCount: Int {
        selectedInputs.count
    }

    /// `true` when at least one input is unconfirmed (trusted change or untrusted incoming).
    public var spendsUnconfirmedInputs: Bool {
        selectedInputs.contains(where: \.isUnconfirmed)
    }

    /// `true` when at least one input is an externally received unconfirmed output.
    public var spendsUntrustedUnconfirmedInputs: Bool {
        selectedInputs.contains(where: \.isUntrustedPending)
    }

    /// `true` when at least one input is wallet-originated unconfirmed change.
    public var spendsTrustedPendingInputs: Bool {
        selectedInputs.contains(where: \.isTrustedPending)
    }

    /// Overflow-safe sum of external unconfirmed inputs.
    public var untrustedUnconfirmedInputAmount: BitcoinAmount {
        var total: UInt64 = 0
        for input in selectedInputs where input.isUntrustedPending {
            let (sum, overflow) = total.addingReportingOverflow(input.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return BitcoinAmount(satoshis: total)
    }

    /// Overflow-safe sum of wallet-originated unconfirmed change inputs.
    public var trustedPendingInputAmount: BitcoinAmount {
        var total: UInt64 = 0
        for input in selectedInputs where input.isTrustedPending {
            let (sum, overflow) = total.addingReportingOverflow(input.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return BitcoinAmount(satoshis: total)
    }

    /// Advisory warning message when the fee, fee rate, or fee-to-output ratio is unusually high.
    public var feeWarning: String? {
        FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: amount.satoshis,
            feeSatoshis: fee.satoshis,
            feeRateSatPerVb: feeRateSatPerVb,
            requestedFeeRateSatPerVb: requestedFeeRateSatPerVb,
            surplusToFeeSatoshis: 0
        )
    }
}
