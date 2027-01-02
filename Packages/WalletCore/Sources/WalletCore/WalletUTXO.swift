import Foundation

/// Canonical identifier for a Bitcoin transaction output (`txid:vout`).
/// Always normalized to lowercase hex `txid` so equality and dictionary lookups are case-invariant.
public struct UTXOOutpoint: Hashable, Equatable, Codable, Sendable, Comparable, Identifiable {
    /// Lowercase 64-character hex transaction ID.
    public let txid: String
    /// Zero-based output index within `txid`.
    public let vout: UInt32

    /// Canonical `"<txid>:<vout>"` identifier.
    public var id: String {
        "\(txid):\(vout)"
    }

    /// Abbreviated human-readable outpoint, e.g. `a4b8f1…7c03:0`.
    public var shortDisplay: String {
        if txid.count > 12 {
            return "\(txid.prefix(6))\u{2026}\(txid.suffix(4)):\(vout)"
        }
        return id
    }

    /// Creates a normalized outpoint, trimming whitespace and lowercasing `txid`.
    public init(txid: String, vout: UInt32) {
        self.txid = txid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.vout = vout
    }

    /// Lexicographic ordering by `(txid, vout)` for deterministic sorting and tie-breaking.
    public static func < (lhs: UTXOOutpoint, rhs: UTXOOutpoint) -> Bool {
        if lhs.txid != rhs.txid {
            return lhs.txid < rhs.txid
        }
        return lhs.vout < rhs.vout
    }
}

/// Confirmation and trust classification of an unspent transaction output (UTXO).
public enum UTXOConfirmationStatus: Equatable, Hashable, Sendable {
    /// Confirmed in a block (and mature if coinbase).
    case confirmed(confirmations: UInt32, blockHeight: UInt32?)
    /// Unconfirmed output whose parent transaction and entire unconfirmed ancestor chain
    /// are wallet-originated (safe from external double-spend, though still 0-conf).
    case trustedPending
    /// Unconfirmed output received from an external party, or transitively descended from
    /// an untrusted unconfirmed transaction (subject to external RBF / double-spend).
    case untrustedPending
    /// Confirmed coinbase output with fewer than `requiredConfirmations` (100) confirmations.
    /// Consensus-unspendable until mature.
    case immature(confirmations: UInt32, requiredConfirmations: UInt32)

    /// `true` when mined into a block (and mature if coinbase).
    public var isConfirmed: Bool {
        if case .confirmed = self { return true }
        return false
    }

    /// `true` for 0-confirmation outputs (either `.trustedPending` or `.untrustedPending`).
    public var isUnconfirmed: Bool {
        switch self {
        case .trustedPending, .untrustedPending:
            return true
        case .confirmed, .immature:
            return false
        }
    }

    /// `true` for unconfirmed wallet-originated change outputs.
    public var isTrustedPending: Bool {
        if case .trustedPending = self { return true }
        return false
    }

    /// `true` for unconfirmed externally received outputs.
    public var isUntrustedPending: Bool {
        if case .untrustedPending = self { return true }
        return false
    }

    /// `true` for coinbase outputs with fewer than 100 confirmations.
    public var isImmature: Bool {
        if case .immature = self { return true }
        return false
    }

    /// True if consensus allows spending this UTXO (all non-immature UTXOs).
    public var isSpendable: Bool {
        !isImmature
    }

    /// Monotonic trust rank used by `SendInputVerifier` to reject confirmation downgrades
    /// (e.g., chain reorgs) between transaction review and signing.
    public var trustRank: Int {
        switch self {
        case .confirmed: return 2
        case .trustedPending: return 1
        case .untrustedPending: return 0
        case .immature: return -1
        }
    }

    /// Sort tier for displaying UTXOs: confirmed first, then trusted pending, untrusted pending, immature.
    public var sortPriority: Int {
        switch self {
        case .confirmed: return 0
        case .trustedPending: return 1
        case .untrustedPending: return 2
        case .immature: return 3
        }
    }
}

/// Immutable UI- and engine-facing snapshot of a single unspent wallet output (UTXO).
public struct WalletUTXO: Identifiable, Equatable, Hashable, Sendable {
    /// Standard Bitcoin consensus coinbase maturity depth (100 blocks).
    public static let coinbaseMaturityConfirmations: UInt32 = 100

    /// Canonical `txid:vout` identifying this UTXO.
    public let outpoint: UTXOOutpoint
    /// Output value in exact integer satoshis.
    public let amount: BitcoinAmount
    /// Keychain branch (`.receive` or `.change`) owning this UTXO.
    public let chain: WalletAddressChain
    /// Child derivation index on `chain`.
    public let derivationIndex: UInt32
    /// Bitcoin address locking this UTXO.
    public let address: String
    /// Full derivation path (e.g. `m/84'/0'/0'/0/3`), or `nil` for imported single-key wallets.
    public let derivationPath: String?
    /// Confirmation and trust classification of this output.
    public let confirmationStatus: UTXOConfirmationStatus
    /// Current confirmation depth (`0` when unconfirmed).
    public let confirmations: UInt32
    /// Block height where confirmed, or `nil` while unconfirmed.
    public let blockHeight: UInt32?
    /// Block confirmation timestamp if confirmed, or mempool last-seen timestamp if unconfirmed.
    public let timestamp: Date?
    /// `true` when this output originates from a coinbase transaction.
    public let isCoinbase: Bool

    /// Stable identifier equal to `outpoint.id`.
    public var id: String { outpoint.id }
    /// `true` when confirmed (and mature if coinbase).
    public var isConfirmed: Bool { confirmationStatus.isConfirmed }
    /// `true` when unconfirmed (0-conf).
    public var isUnconfirmed: Bool { confirmationStatus.isUnconfirmed }
    /// `true` when wallet-originated unconfirmed change.
    public var isTrustedPending: Bool { confirmationStatus.isTrustedPending }
    /// `true` when an externally received unconfirmed output.
    public var isUntrustedPending: Bool { confirmationStatus.isUntrustedPending }
    /// `true` when an immature coinbase output (< 100 confirmations).
    public var isImmature: Bool { confirmationStatus.isImmature }
    /// `true` when consensus permits spending this output (all non-immature UTXOs).
    public var isSpendable: Bool { confirmationStatus.isSpendable }
    /// `true` when confirmed and spendable under the default confirmed-only policy.
    public var isConfirmedSpendable: Bool { isConfirmed }

    /// Remaining confirmations required before an immature coinbase output becomes spendable.
    public var remainingMaturityConfirmations: UInt32 {
        guard case .immature(let current, let required) = confirmationStatus, required > current else {
            return 0
        }
        return required - current
    }

    /// True if spending this input of `scriptType` at `feeRateSatPerVb` costs at least as much in
    /// miner fee as the UTXO itself holds.
    public func isUneconomical(
        atFeeRateSatPerVb feeRateSatPerVb: UInt64,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit
    ) -> Bool {
        let marginalFee = P2WPKHTransactionWeight.singleInputMarginalFeeSatoshis(
            satPerVb: feeRateSatPerVb,
            scriptType: scriptType
        )
        return amount.satoshis <= marginalFee
    }

    public init(
        outpoint: UTXOOutpoint,
        amount: BitcoinAmount,
        chain: WalletAddressChain,
        derivationIndex: UInt32,
        address: String,
        derivationPath: String?,
        confirmationStatus: UTXOConfirmationStatus,
        confirmations: UInt32,
        blockHeight: UInt32?,
        timestamp: Date?,
        isCoinbase: Bool = false
    ) {
        self.outpoint = outpoint
        self.amount = amount
        self.chain = chain
        self.derivationIndex = derivationIndex
        self.address = address
        self.derivationPath = derivationPath
        self.confirmationStatus = confirmationStatus
        self.confirmations = confirmations
        self.blockHeight = blockHeight
        self.timestamp = timestamp
        self.isCoinbase = isCoinbase
    }
}

/// Deterministic sorting options for displaying UTXOs in Coin Control.
public enum WalletUTXOSortOrder: String, CaseIterable, Identifiable, Sendable {
    /// Confirmed first (largest amount first), then pending, then immature.
    case confirmedLargest
    /// Largest satoshi value first regardless of status.
    case largestFirst
    /// Smallest satoshi value first.
    case smallestFirst
    /// Oldest / most confirmations first.
    case oldestFirst
    /// Newest / fewest confirmations first (unconfirmed at top).
    case newestFirst

    /// Stable identifier matching `rawValue`.
    public var id: String { rawValue }

    /// Short menu label for this UTXO sort order.
    public var displayName: String {
        switch self {
        case .confirmedLargest: return "Default"
        case .largestFirst: return "Largest"
        case .smallestFirst: return "Smallest"
        case .oldestFirst: return "Oldest"
        case .newestFirst: return "Newest"
        }
    }

    /// Returns `utxos` sorted deterministically according to `order` (tie-broken by `outpoint`).
    public static func sorted(_ utxos: [WalletUTXO], by order: WalletUTXOSortOrder = .confirmedLargest) -> [WalletUTXO] {
        utxos.sorted { lhs, rhs in
            switch order {
            case .confirmedLargest:
                if lhs.confirmationStatus.sortPriority != rhs.confirmationStatus.sortPriority {
                    return lhs.confirmationStatus.sortPriority < rhs.confirmationStatus.sortPriority
                }
                if lhs.amount.satoshis != rhs.amount.satoshis {
                    return lhs.amount.satoshis > rhs.amount.satoshis
                }
                return lhs.outpoint < rhs.outpoint

            case .largestFirst:
                if lhs.amount.satoshis != rhs.amount.satoshis {
                    return lhs.amount.satoshis > rhs.amount.satoshis
                }
                if lhs.confirmationStatus.sortPriority != rhs.confirmationStatus.sortPriority {
                    return lhs.confirmationStatus.sortPriority < rhs.confirmationStatus.sortPriority
                }
                return lhs.outpoint < rhs.outpoint

            case .smallestFirst:
                if lhs.amount.satoshis != rhs.amount.satoshis {
                    return lhs.amount.satoshis < rhs.amount.satoshis
                }
                if lhs.confirmationStatus.sortPriority != rhs.confirmationStatus.sortPriority {
                    return lhs.confirmationStatus.sortPriority < rhs.confirmationStatus.sortPriority
                }
                return lhs.outpoint < rhs.outpoint

            case .oldestFirst:
                if lhs.confirmations != rhs.confirmations {
                    return lhs.confirmations > rhs.confirmations
                }
                let lHeight = lhs.blockHeight ?? UInt32.max
                let rHeight = rhs.blockHeight ?? UInt32.max
                if lHeight != rHeight {
                    return lHeight < rHeight
                }
                return lhs.outpoint < rhs.outpoint

            case .newestFirst:
                if lhs.confirmations != rhs.confirmations {
                    return lhs.confirmations < rhs.confirmations
                }
                let lHeight = lhs.blockHeight ?? UInt32.max
                let rHeight = rhs.blockHeight ?? UInt32.max
                if lHeight != rHeight {
                    return lHeight > rHeight
                }
                let lDate = lhs.timestamp ?? .distantFuture
                let rDate = rhs.timestamp ?? .distantFuture
                if lDate != rDate {
                    return lDate > rDate
                }
                return lhs.outpoint < rhs.outpoint
            }
        }
    }
}

/// Controls whether automatic coin selection may fall back to unconfirmed UTXOs.
public enum AutomaticCoinSelectionPolicy: Equatable, Hashable, Sendable {
    /// Strict confirmed-only selection: never touches unconfirmed UTXOs.
    case confirmedOnly
    /// 3-tier confirmed-first cascade:
    /// 1) Confirmed only;
    /// 2) Confirmed + trusted pending (own change);
    /// 3) Confirmed + all non-immature pending.
    case confirmedFirstAllowUnconfirmed
}

/// Specifies how transaction inputs are chosen when preparing a Bitcoin payment.
public enum CoinSelectionMode: Equatable, Hashable, Sendable {
    /// Wallet chooses UTXOs automatically according to `policy`.
    case automatic(policy: AutomaticCoinSelectionPolicy = .confirmedOnly)
    /// User manually chose the exact UTXOs to spend (`manuallySelectedOnly`).
    case manual(outpoints: [UTXOOutpoint])

    /// `true` when the user manually selected specific UTXOs via Coin Control.
    public var isManual: Bool {
        if case .manual = self { return true }
        return false
    }

    /// Manually selected outpoints, or empty when in `.automatic` mode.
    public var manualOutpoints: [UTXOOutpoint] {
        if case .manual(let outpoints) = self { return outpoints }
        return []
    }

    /// Active automatic selection policy, or `nil` when in `.manual` mode.
    public var automaticPolicy: AutomaticCoinSelectionPolicy? {
        if case .automatic(let policy) = self { return policy }
        return nil
    }
}

/// Pure, side-effect-free live funding and fee assessment for `SendView` and `CoinSelectionSheet`.
/// Never touches BDK `TxBuilder.finish` (so change derivation indices are never leaked).
public struct SendFundingAssessment: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        /// Confirmed coins cover the amount and estimated fee (zero unconfirmed warning).
        case coveredByConfirmed
        /// Automatic mode: typed amount <= confirmed balance, but `amount + fee` exceeds confirmed.
        /// Offers a clear explanation and exact `maxConfirmedSendSats` for 1-tap recovery.
        case requiresUnconfirmedForFee(
            confirmedSats: UInt64,
            neededWithFeeSats: UInt64,
            maxConfirmedSendSats: UInt64,
            pendingAvailableSats: UInt64
        )
        /// Automatic mode: typed amount exceeds confirmed balance, while confirmed + pending can cover `amount + fee`.
        case requiresUnconfirmedForAmount(
            confirmedSats: UInt64,
            neededWithFeeSats: UInt64,
            pendingAvailableSats: UInt64
        )
        /// Automatic mode: confirmed balance is 0, but pending coins exist.
        case onlyUnconfirmedAvailable(pendingAvailableSats: UInt64)
        /// Manual mode: selected coins cover the send and include at least one unconfirmed coin.
        case manualSelectionIncludesUnconfirmed(
            confirmedSats: UInt64,
            trustedPendingSats: UInt64,
            untrustedPendingSats: UInt64
        )
        /// Manual mode with 0 valid selected coins (e.g., all selected coins vanished on sync).
        case noCoinsSelected
        /// Manual mode: selected coins cannot cover `amount + fee` (or drain leaves < dust).
        case insufficientSelectedCoins(
            selectedSats: UInt64,
            neededWithFeeSats: UInt64
        )
        /// Available balance cannot cover `amount + fee`.
        case insufficientFunds(
            availableSats: UInt64,
            neededWithFeeSats: UInt64
        )
        /// Coins exist, but subtracting the network fee leaves less than `minimumRelayableSatoshis`.
        case dustAfterFee(
            availableSats: UInt64,
            estimatedFeeSats: UInt64
        )
        /// Wallet has no spendable (non-immature) coins.
        case noSpendableCoins
    }

    /// High-level funding status driving SendView banners, CTAs, and unconfirmed warnings.
    public let status: Status
    /// Total confirmed spendable satoshis across the wallet.
    public let confirmedAvailableSats: UInt64
    /// Total trusted unconfirmed (self-change) satoshis across the wallet.
    public let trustedPendingAvailableSats: UInt64
    /// Total untrusted unconfirmed (external) satoshis across the wallet.
    public let untrustedPendingAvailableSats: UInt64
    /// Sum of confirmed and pending spendable satoshis (excluding immature coinbase outputs).
    public let totalSpendableSats: UInt64
    /// Total satoshis in the currently active selection pool (confirmed, all spendable, or manually selected).
    public let activePoolSats: UInt64
    /// Estimated number of transaction inputs required for the planned send.
    public let estimatedInputCount: Int
    /// Estimated miner fee in satoshis for the planned send.
    public let estimatedFeeSats: UInt64
    /// Maximum satoshis drainable from confirmed UTXOs alone at the target fee rate.
    public let estimatedMaxConfirmedSendSats: UInt64
    /// Maximum satoshis drainable from the currently active/selected UTXO pool.
    public let estimatedMaxSelectedSendSats: UInt64
    /// Estimated change output value in satoshis, or `nil` when changeless or draining.
    public let estimatedChangeSats: UInt64?
    /// Leftover satoshis below P2WPKH dust absorbed into the miner fee.
    public let estimatedSurplusToFeeSats: UInt64
    /// Number of manually selected inputs whose value is `<=` their marginal spending fee.
    public let uneconomicalSelectedCount: Int

    /// Combined pending satoshis (`trustedPendingAvailableSats + untrustedPendingAvailableSats`, overflow-safe).
    public var pendingAvailableSats: UInt64 {
        let (sum, overflow) = trustedPendingAvailableSats.addingReportingOverflow(untrustedPendingAvailableSats)
        return overflow ? UInt64.max : sum
    }

    /// Evaluates whether the wallet's UTXOs can fund a requested payment under `coinSelection`,
    /// `frozenOutpoints`, and `feeRateSatPerVb` without mutating BDK state or deriving change addresses.
    ///
    /// Frozen UTXOs are strictly excluded from automatic selection, Send Max, and manual pools.
    public static func evaluate(
        utxos: [WalletUTXO],
        coinSelection: CoinSelectionMode,
        requestedAmountSatoshis: UInt64?,
        isSendMax: Bool,
        feeRateSatPerVb: UInt64,
        recipientAddress: String? = nil,
        frozenOutpoints: Set<UTXOOutpoint> = [],
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit
    ) -> SendFundingAssessment {
        let effectiveRate = max(1, feeRateSatPerVb)
        let recipientOutVBytes = P2WPKHTransactionWeight.recipientOutputVBytes(forAddress: recipientAddress)

        let spendableUTXOs = utxos.filter { $0.isSpendable && !frozenOutpoints.contains($0.outpoint) }
        let confirmedUTXOs = spendableUTXOs.filter(\.isConfirmed)
        let trustedPendingUTXOs = spendableUTXOs.filter(\.isTrustedPending)
        let untrustedPendingUTXOs = spendableUTXOs.filter(\.isUntrustedPending)

        let confirmedSats = saturatingSum(confirmedUTXOs.map(\.amount.satoshis))
        let trustedSats = saturatingSum(trustedPendingUTXOs.map(\.amount.satoshis))
        let untrustedSats = saturatingSum(untrustedPendingUTXOs.map(\.amount.satoshis))
        let pendingSats = saturatingAdd(trustedSats, untrustedSats)
        let totalSpendableSats = saturatingAdd(confirmedSats, pendingSats)

        let maxConfirmedSendSats = maxDrainAmount(
            totalSats: confirmedSats,
            inputCount: confirmedUTXOs.count,
            feeRateSatPerVb: effectiveRate,
            recipientOutputVBytes: recipientOutVBytes,
            scriptType: scriptType
        )

        switch coinSelection {
        case .manual(let requestedOutpoints):
            return evaluateManual(
                requestedOutpoints: requestedOutpoints,
                spendableUTXOs: spendableUTXOs,
                confirmedSats: confirmedSats,
                trustedSats: trustedSats,
                untrustedSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                maxConfirmedSendSats: maxConfirmedSendSats,
                requestedAmountSatoshis: requestedAmountSatoshis,
                isSendMax: isSendMax,
                feeRateSatPerVb: effectiveRate,
                recipientOutputVBytes: recipientOutVBytes,
                scriptType: scriptType
            )

        case .automatic(let policy):
            return evaluateAutomatic(
                policy: policy,
                spendableUTXOs: spendableUTXOs,
                confirmedUTXOs: confirmedUTXOs,
                confirmedSats: confirmedSats,
                trustedSats: trustedSats,
                untrustedSats: untrustedSats,
                pendingSats: pendingSats,
                totalSpendableSats: totalSpendableSats,
                maxConfirmedSendSats: maxConfirmedSendSats,
                requestedAmountSatoshis: requestedAmountSatoshis,
                isSendMax: isSendMax,
                feeRateSatPerVb: effectiveRate,
                recipientOutputVBytes: recipientOutVBytes,
                scriptType: scriptType
            )
        }
    }

    // MARK: - Manual Coin Control Assessment

    private static func evaluateManual(
        requestedOutpoints: [UTXOOutpoint],
        spendableUTXOs: [WalletUTXO],
        confirmedSats: UInt64,
        trustedSats: UInt64,
        untrustedSats: UInt64,
        totalSpendableSats: UInt64,
        maxConfirmedSendSats: UInt64,
        requestedAmountSatoshis: UInt64?,
        isSendMax: Bool,
        feeRateSatPerVb: UInt64,
        recipientOutputVBytes: UInt64,
        scriptType: WatchOnlyScriptType
    ) -> SendFundingAssessment {
        let byOutpoint = Dictionary(
            spendableUTXOs.map { ($0.outpoint, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var seen: Set<UTXOOutpoint> = []
        var selected: [WalletUTXO] = []
        for outpoint in requestedOutpoints where seen.insert(outpoint).inserted {
            if let utxo = byOutpoint[outpoint] {
                selected.append(utxo)
            }
        }

        guard !selected.isEmpty else {
            let status: Status = spendableUTXOs.isEmpty ? .noSpendableCoins : .noCoinsSelected
            return SendFundingAssessment(
                status: status,
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: 0,
                estimatedInputCount: 0,
                estimatedFeeSats: 0,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: 0,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: 0
            )
        }

        let selectedSats = saturatingSum(selected.map(\.amount.satoshis))
        let selectedConfirmedSats = saturatingSum(selected.filter(\.isConfirmed).map(\.amount.satoshis))
        let selectedTrustedSats = saturatingSum(selected.filter(\.isTrustedPending).map(\.amount.satoshis))
        let selectedUntrustedSats = saturatingSum(selected.filter(\.isUntrustedPending).map(\.amount.satoshis))
        let uneconomicalCount = selected.filter {
            $0.isUneconomical(atFeeRateSatPerVb: feeRateSatPerVb, scriptType: scriptType)
        }.count

        let feeNoChange = P2WPKHTransactionWeight.estimatedFeeSatoshis(
            inputCount: selected.count,
            hasChangeOutput: false,
            satPerVb: feeRateSatPerVb,
            recipientOutputVBytes: recipientOutputVBytes,
            scriptType: scriptType
        )
        let feeWithChange = P2WPKHTransactionWeight.estimatedFeeSatoshis(
            inputCount: selected.count,
            hasChangeOutput: true,
            satPerVb: feeRateSatPerVb,
            recipientOutputVBytes: recipientOutputVBytes,
            scriptType: scriptType
        )
        let maxSelectedSendSats = maxDrainAmount(
            totalSats: selectedSats,
            inputCount: selected.count,
            feeRateSatPerVb: feeRateSatPerVb,
            recipientOutputVBytes: recipientOutputVBytes,
            scriptType: scriptType
        )

        let successStatus: Status = (selectedTrustedSats > 0 || selectedUntrustedSats > 0)
            ? .manualSelectionIncludesUnconfirmed(
                confirmedSats: selectedConfirmedSats,
                trustedPendingSats: selectedTrustedSats,
                untrustedPendingSats: selectedUntrustedSats
            )
            : .coveredByConfirmed

        if isSendMax {
            guard maxSelectedSendSats >= BitcoinAmount.minimumRelayableSatoshis else {
                return SendFundingAssessment(
                    status: .dustAfterFee(availableSats: selectedSats, estimatedFeeSats: feeNoChange),
                    confirmedAvailableSats: confirmedSats,
                    trustedPendingAvailableSats: trustedSats,
                    untrustedPendingAvailableSats: untrustedSats,
                    totalSpendableSats: totalSpendableSats,
                    activePoolSats: selectedSats,
                    estimatedInputCount: selected.count,
                    estimatedFeeSats: feeNoChange,
                    estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                    estimatedMaxSelectedSendSats: 0,
                    estimatedChangeSats: nil,
                    estimatedSurplusToFeeSats: 0,
                    uneconomicalSelectedCount: uneconomicalCount
                )
            }
            return SendFundingAssessment(
                status: successStatus,
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: selectedSats,
                estimatedInputCount: selected.count,
                estimatedFeeSats: feeNoChange,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxSelectedSendSats,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: uneconomicalCount
            )
        }

        guard let amountSats = requestedAmountSatoshis, amountSats > 0 else {
            return SendFundingAssessment(
                status: successStatus,
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: selectedSats,
                estimatedInputCount: selected.count,
                estimatedFeeSats: feeWithChange,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxSelectedSendSats,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: uneconomicalCount
            )
        }

        let neededNoChange = saturatingAdd(amountSats, feeNoChange)
        guard selectedSats >= neededNoChange else {
            return SendFundingAssessment(
                status: .insufficientSelectedCoins(selectedSats: selectedSats, neededWithFeeSats: neededNoChange),
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: selectedSats,
                estimatedInputCount: selected.count,
                estimatedFeeSats: feeNoChange,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxSelectedSendSats,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: uneconomicalCount
            )
        }

        let neededWithChange = saturatingAdd(amountSats, feeWithChange)
        let changeThreshold = scriptType.dustThresholdSatoshis
        if selectedSats >= saturatingAdd(neededWithChange, changeThreshold) {
            let changeSats = selectedSats - neededWithChange
            return SendFundingAssessment(
                status: successStatus,
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: selectedSats,
                estimatedInputCount: selected.count,
                estimatedFeeSats: feeWithChange,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxSelectedSendSats,
                estimatedChangeSats: changeSats,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: uneconomicalCount
            )
        } else {
            // Leftover after 1-output fee cannot produce a viable change output and will be absorbed into miner fee.
            let surplusSats = selectedSats - neededNoChange
            let actualFeeEstimate = saturatingAdd(feeNoChange, surplusSats)
            return SendFundingAssessment(
                status: successStatus,
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: selectedSats,
                estimatedInputCount: selected.count,
                estimatedFeeSats: actualFeeEstimate,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxSelectedSendSats,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: surplusSats,
                uneconomicalSelectedCount: uneconomicalCount
            )
        }
    }

    // MARK: - Automatic Coin Selection Assessment

    private static func evaluateAutomatic(
        policy: AutomaticCoinSelectionPolicy,
        spendableUTXOs: [WalletUTXO],
        confirmedUTXOs: [WalletUTXO],
        confirmedSats: UInt64,
        trustedSats: UInt64,
        untrustedSats: UInt64,
        pendingSats: UInt64,
        totalSpendableSats: UInt64,
        maxConfirmedSendSats: UInt64,
        requestedAmountSatoshis: UInt64?,
        isSendMax: Bool,
        feeRateSatPerVb: UInt64,
        recipientOutputVBytes: UInt64,
        scriptType: WatchOnlyScriptType
    ) -> SendFundingAssessment {
        let activePoolSats = (policy == .confirmedOnly) ? confirmedSats : totalSpendableSats
        let maxAllSendSats = maxDrainAmount(
            totalSats: totalSpendableSats,
            inputCount: spendableUTXOs.count,
            feeRateSatPerVb: feeRateSatPerVb,
            recipientOutputVBytes: recipientOutputVBytes,
            scriptType: scriptType
        )
        let maxActivePoolSendSats = (policy == .confirmedOnly) ? maxConfirmedSendSats : maxAllSendSats

        guard totalSpendableSats > 0 else {
            return SendFundingAssessment(
                status: .noSpendableCoins,
                confirmedAvailableSats: 0,
                trustedPendingAvailableSats: 0,
                untrustedPendingAvailableSats: 0,
                totalSpendableSats: 0,
                activePoolSats: 0,
                estimatedInputCount: 0,
                estimatedFeeSats: 0,
                estimatedMaxConfirmedSendSats: 0,
                estimatedMaxSelectedSendSats: 0,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: 0
            )
        }

        if confirmedSats == 0 && policy == .confirmedOnly {
            let typicalFee = P2WPKHTransactionWeight.estimatedFeeSatoshis(
                inputCount: max(1, spendableUTXOs.count),
                hasChangeOutput: !isSendMax,
                satPerVb: feeRateSatPerVb,
                recipientOutputVBytes: recipientOutputVBytes,
                scriptType: scriptType
            )
            return SendFundingAssessment(
                status: .onlyUnconfirmedAvailable(pendingAvailableSats: pendingSats),
                confirmedAvailableSats: 0,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: 0,
                estimatedInputCount: 0,
                estimatedFeeSats: typicalFee,
                estimatedMaxConfirmedSendSats: 0,
                estimatedMaxSelectedSendSats: 0,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: 0
            )
        }

        if isSendMax {
            let drainUTXOs = (policy == .confirmedOnly) ? confirmedUTXOs : spendableUTXOs
            let drainFee = P2WPKHTransactionWeight.estimatedFeeSatoshis(
                inputCount: drainUTXOs.count,
                hasChangeOutput: false,
                satPerVb: feeRateSatPerVb,
                recipientOutputVBytes: recipientOutputVBytes,
                scriptType: scriptType
            )
            guard maxActivePoolSendSats >= BitcoinAmount.minimumRelayableSatoshis else {
                return SendFundingAssessment(
                    status: .dustAfterFee(availableSats: activePoolSats, estimatedFeeSats: drainFee),
                    confirmedAvailableSats: confirmedSats,
                    trustedPendingAvailableSats: trustedSats,
                    untrustedPendingAvailableSats: untrustedSats,
                    totalSpendableSats: totalSpendableSats,
                    activePoolSats: activePoolSats,
                    estimatedInputCount: drainUTXOs.count,
                    estimatedFeeSats: drainFee,
                    estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                    estimatedMaxSelectedSendSats: 0,
                    estimatedChangeSats: nil,
                    estimatedSurplusToFeeSats: 0,
                    uneconomicalSelectedCount: 0
                )
            }
            let status: Status = (policy == .confirmedFirstAllowUnconfirmed && pendingSats > 0)
                ? .manualSelectionIncludesUnconfirmed(
                    confirmedSats: confirmedSats,
                    trustedPendingSats: trustedSats,
                    untrustedPendingSats: untrustedSats
                )
                : .coveredByConfirmed
            return SendFundingAssessment(
                status: status,
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: activePoolSats,
                estimatedInputCount: drainUTXOs.count,
                estimatedFeeSats: drainFee,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxActivePoolSendSats,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: 0
            )
        }

        guard let amountSats = requestedAmountSatoshis, amountSats > 0 else {
            let defaultFee = P2WPKHTransactionWeight.estimatedFeeSatoshis(
                inputCount: 1,
                hasChangeOutput: true,
                satPerVb: feeRateSatPerVb,
                recipientOutputVBytes: recipientOutputVBytes,
                scriptType: scriptType
            )
            return SendFundingAssessment(
                status: .coveredByConfirmed,
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: activePoolSats,
                estimatedInputCount: min(1, confirmedUTXOs.count),
                estimatedFeeSats: defaultFee,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxActivePoolSendSats,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: 0
            )
        }

        // First simulate confirmed-only greedy coin selection (largest-first) to see if confirmed UTXOs suffice.
        let confirmedPlan = estimateGreedySelection(
            pool: confirmedUTXOs,
            amountSats: amountSats,
            feeRateSatPerVb: feeRateSatPerVb,
            recipientOutputVBytes: recipientOutputVBytes,
            scriptType: scriptType
        )
        if confirmedPlan.isCovered {
            return SendFundingAssessment(
                status: .coveredByConfirmed,
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: activePoolSats,
                estimatedInputCount: confirmedPlan.inputCount,
                estimatedFeeSats: confirmedPlan.estimatedFeeSats,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxActivePoolSendSats,
                estimatedChangeSats: confirmedPlan.changeSats,
                estimatedSurplusToFeeSats: confirmedPlan.surplusToFeeSats,
                uneconomicalSelectedCount: 0
            )
        }

        // Confirmed UTXOs alone cannot cover `amount + fee`.
        let neededWithConfirmedFee = saturatingAdd(amountSats, confirmedPlan.estimatedFeeSats)

        // Under `.confirmedFirstAllowUnconfirmed`, evaluate the 3-tier cascade (confirmed + trustedPending,
        // then all spendable) directly so multi-input fees and unconfirmed breakdowns are exact.
        if policy == .confirmedFirstAllowUnconfirmed {
            let confirmedAndTrusted = confirmedUTXOs + spendableUTXOs.filter(\.isTrustedPending)
            let tier2Plan = estimateGreedySelection(
                pool: confirmedAndTrusted,
                amountSats: amountSats,
                feeRateSatPerVb: feeRateSatPerVb,
                recipientOutputVBytes: recipientOutputVBytes,
                scriptType: scriptType
            )
            if tier2Plan.isCovered {
                return SendFundingAssessment(
                    status: .manualSelectionIncludesUnconfirmed(
                        confirmedSats: confirmedSats,
                        trustedPendingSats: trustedSats,
                        untrustedPendingSats: 0
                    ),
                    confirmedAvailableSats: confirmedSats,
                    trustedPendingAvailableSats: trustedSats,
                    untrustedPendingAvailableSats: untrustedSats,
                    totalSpendableSats: totalSpendableSats,
                    activePoolSats: activePoolSats,
                    estimatedInputCount: tier2Plan.inputCount,
                    estimatedFeeSats: tier2Plan.estimatedFeeSats,
                    estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                    estimatedMaxSelectedSendSats: maxActivePoolSendSats,
                    estimatedChangeSats: tier2Plan.changeSats,
                    estimatedSurplusToFeeSats: tier2Plan.surplusToFeeSats,
                    uneconomicalSelectedCount: 0
                )
            }

            let tier3Plan = estimateGreedySelection(
                pool: spendableUTXOs,
                amountSats: amountSats,
                feeRateSatPerVb: feeRateSatPerVb,
                recipientOutputVBytes: recipientOutputVBytes,
                scriptType: scriptType
            )
            let neededWithAllFee = saturatingAdd(amountSats, tier3Plan.estimatedFeeSats)
            if tier3Plan.isCovered {
                return SendFundingAssessment(
                    status: .manualSelectionIncludesUnconfirmed(
                        confirmedSats: confirmedSats,
                        trustedPendingSats: trustedSats,
                        untrustedPendingSats: untrustedSats
                    ),
                    confirmedAvailableSats: confirmedSats,
                    trustedPendingAvailableSats: trustedSats,
                    untrustedPendingAvailableSats: untrustedSats,
                    totalSpendableSats: totalSpendableSats,
                    activePoolSats: activePoolSats,
                    estimatedInputCount: tier3Plan.inputCount,
                    estimatedFeeSats: tier3Plan.estimatedFeeSats,
                    estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                    estimatedMaxSelectedSendSats: maxActivePoolSendSats,
                    estimatedChangeSats: tier3Plan.changeSats,
                    estimatedSurplusToFeeSats: tier3Plan.surplusToFeeSats,
                    uneconomicalSelectedCount: 0
                )
            }
            return SendFundingAssessment(
                status: .insufficientFunds(
                    availableSats: totalSpendableSats,
                    neededWithFeeSats: neededWithAllFee
                ),
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: activePoolSats,
                estimatedInputCount: tier3Plan.inputCount,
                estimatedFeeSats: tier3Plan.estimatedFeeSats,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxActivePoolSendSats,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: 0
            )
        }

        // Policy is `.confirmedOnly`. Check whether pending coins exist AND actually help cover the shortfall.
        let allPoolPlan = pendingSats > 0
            ? estimateGreedySelection(
                pool: spendableUTXOs,
                amountSats: amountSats,
                feeRateSatPerVb: feeRateSatPerVb,
                recipientOutputVBytes: recipientOutputVBytes,
                scriptType: scriptType
            )
            : nil
        let pendingCanCover = allPoolPlan?.isCovered ?? false

        if amountSats <= confirmedSats {
            // If confirmed funds cannot even clear dust after fee and pending doesn't cover, surface `.dustAfterFee`.
            if maxConfirmedSendSats == 0 && !pendingCanCover {
                return SendFundingAssessment(
                    status: .dustAfterFee(
                        availableSats: confirmedSats,
                        estimatedFeeSats: confirmedPlan.estimatedFeeSats
                    ),
                    confirmedAvailableSats: confirmedSats,
                    trustedPendingAvailableSats: trustedSats,
                    untrustedPendingAvailableSats: untrustedSats,
                    totalSpendableSats: totalSpendableSats,
                    activePoolSats: activePoolSats,
                    estimatedInputCount: confirmedPlan.inputCount,
                    estimatedFeeSats: confirmedPlan.estimatedFeeSats,
                    estimatedMaxConfirmedSendSats: 0,
                    estimatedMaxSelectedSendSats: maxActivePoolSendSats,
                    estimatedChangeSats: nil,
                    estimatedSurplusToFeeSats: 0,
                    uneconomicalSelectedCount: 0
                )
            }
            // Exact `0.001 confirmed + fee > 0.001 confirmed` case! Only advertise `pendingAvailableSats`
            // when pending coins actually help cover `amount + fee`.
            return SendFundingAssessment(
                status: .requiresUnconfirmedForFee(
                    confirmedSats: confirmedSats,
                    neededWithFeeSats: neededWithConfirmedFee,
                    maxConfirmedSendSats: maxConfirmedSendSats,
                    pendingAvailableSats: pendingCanCover ? pendingSats : 0
                ),
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: activePoolSats,
                estimatedInputCount: confirmedPlan.inputCount,
                estimatedFeeSats: confirmedPlan.estimatedFeeSats,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxActivePoolSendSats,
                estimatedChangeSats: nil,
                estimatedSurplusToFeeSats: 0,
                uneconomicalSelectedCount: 0
            )
        }

        // Typed amount exceeds confirmed balance under `.confirmedOnly`.
        if let allPoolPlan, allPoolPlan.isCovered {
            let neededWithAllFee = saturatingAdd(amountSats, allPoolPlan.estimatedFeeSats)
            return SendFundingAssessment(
                status: .requiresUnconfirmedForAmount(
                    confirmedSats: confirmedSats,
                    neededWithFeeSats: neededWithAllFee,
                    pendingAvailableSats: pendingSats
                ),
                confirmedAvailableSats: confirmedSats,
                trustedPendingAvailableSats: trustedSats,
                untrustedPendingAvailableSats: untrustedSats,
                totalSpendableSats: totalSpendableSats,
                activePoolSats: activePoolSats,
                estimatedInputCount: allPoolPlan.inputCount,
                estimatedFeeSats: allPoolPlan.estimatedFeeSats,
                estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
                estimatedMaxSelectedSendSats: maxActivePoolSendSats,
                estimatedChangeSats: allPoolPlan.changeSats,
                estimatedSurplusToFeeSats: allPoolPlan.surplusToFeeSats,
                uneconomicalSelectedCount: 0
            )
        }

        // Neither confirmed nor confirmed+pending covers the amount; report consistent confirmed pool + confirmed fee.
        return SendFundingAssessment(
            status: .insufficientFunds(
                availableSats: confirmedSats,
                neededWithFeeSats: neededWithConfirmedFee
            ),
            confirmedAvailableSats: confirmedSats,
            trustedPendingAvailableSats: trustedSats,
            untrustedPendingAvailableSats: untrustedSats,
            totalSpendableSats: totalSpendableSats,
            activePoolSats: activePoolSats,
            estimatedInputCount: confirmedPlan.inputCount,
            estimatedFeeSats: confirmedPlan.estimatedFeeSats,
            estimatedMaxConfirmedSendSats: maxConfirmedSendSats,
            estimatedMaxSelectedSendSats: maxActivePoolSendSats,
            estimatedChangeSats: nil,
            estimatedSurplusToFeeSats: 0,
            uneconomicalSelectedCount: 0
        )
    }

    // MARK: - Greedy Selection Helper

    private struct GreedyPlan {
        let isCovered: Bool
        let inputCount: Int
        let estimatedFeeSats: UInt64
        let changeSats: UInt64?
        let surplusToFeeSats: UInt64
    }

    private static func estimateGreedySelection(
        pool: [WalletUTXO],
        amountSats: UInt64,
        feeRateSatPerVb: UInt64,
        recipientOutputVBytes: UInt64,
        scriptType: WatchOnlyScriptType
    ) -> GreedyPlan {
        let sorted = WalletUTXOSortOrder.sorted(pool, by: .confirmedLargest)
        guard !sorted.isEmpty else {
            let fee = P2WPKHTransactionWeight.estimatedFeeSatoshis(
                inputCount: 1,
                hasChangeOutput: true,
                satPerVb: feeRateSatPerVb,
                recipientOutputVBytes: recipientOutputVBytes,
                scriptType: scriptType
            )
            return GreedyPlan(isCovered: false, inputCount: 0, estimatedFeeSats: fee, changeSats: nil, surplusToFeeSats: 0)
        }

        var accumulated: UInt64 = 0
        var count = 0
        for utxo in sorted {
            accumulated = saturatingAdd(accumulated, utxo.amount.satoshis)
            count += 1

            let feeNoChange = P2WPKHTransactionWeight.estimatedFeeSatoshis(
                inputCount: count,
                hasChangeOutput: false,
                satPerVb: feeRateSatPerVb,
                recipientOutputVBytes: recipientOutputVBytes,
                scriptType: scriptType
            )
            let neededNoChange = saturatingAdd(amountSats, feeNoChange)
            guard accumulated >= neededNoChange else { continue }

            let feeWithChange = P2WPKHTransactionWeight.estimatedFeeSatoshis(
                inputCount: count,
                hasChangeOutput: true,
                satPerVb: feeRateSatPerVb,
                recipientOutputVBytes: recipientOutputVBytes,
                scriptType: scriptType
            )
            let neededWithChange = saturatingAdd(amountSats, feeWithChange)
            let dust = scriptType.dustThresholdSatoshis
            if accumulated >= saturatingAdd(neededWithChange, dust) {
                return GreedyPlan(
                    isCovered: true,
                    inputCount: count,
                    estimatedFeeSats: feeWithChange,
                    changeSats: accumulated - neededWithChange,
                    surplusToFeeSats: 0
                )
            } else {
                let surplus = accumulated - neededNoChange
                return GreedyPlan(
                    isCovered: true,
                    inputCount: count,
                    estimatedFeeSats: saturatingAdd(feeNoChange, surplus),
                    changeSats: nil,
                    surplusToFeeSats: surplus
                )
            }
        }

        let allInputsFee = P2WPKHTransactionWeight.estimatedFeeSatoshis(
            inputCount: count,
            hasChangeOutput: false,
            satPerVb: feeRateSatPerVb,
            recipientOutputVBytes: recipientOutputVBytes,
            scriptType: scriptType
        )
        return GreedyPlan(
            isCovered: false,
            inputCount: count,
            estimatedFeeSats: allInputsFee,
            changeSats: nil,
            surplusToFeeSats: 0
        )
    }

    private static func maxDrainAmount(
        totalSats: UInt64,
        inputCount: Int,
        feeRateSatPerVb: UInt64,
        recipientOutputVBytes: UInt64,
        scriptType: WatchOnlyScriptType
    ) -> UInt64 {
        guard inputCount > 0, totalSats > 0 else { return 0 }
        let fee = P2WPKHTransactionWeight.estimatedFeeSatoshis(
            inputCount: inputCount,
            hasChangeOutput: false,
            satPerVb: feeRateSatPerVb,
            recipientOutputVBytes: recipientOutputVBytes,
            scriptType: scriptType
        )
        guard totalSats > fee else { return 0 }
        let remainder = totalSats - fee
        return remainder >= BitcoinAmount.minimumRelayableSatoshis ? remainder : 0
    }

    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }

    private static func saturatingSum(_ values: [UInt64]) -> UInt64 {
        var total: UInt64 = 0
        for value in values {
            total = saturatingAdd(total, value)
        }
        return total
    }
}

/// Parses BDK 2.x `CreateTxError.CoinSelection(errorMessage:)` strings (e.g.
/// `"Insufficient funds: 0.00100000 BTC available of 0.00100548 BTC needed"`) into exact integer satoshis.
public enum CoinSelectionErrorParser {
    /// Parsed satoshi quantities extracted from a BDK insufficient-funds error message.
    public struct InsufficientFundsDetail: Equatable, Sendable {
        /// Total satoshis required (send amount + fee), if parsed from the error string.
        public let neededSatoshis: UInt64?
        /// Total spendable satoshis available, if parsed from the error string.
        public let availableSatoshis: UInt64?

        /// Creates a parsed insufficient-funds breakdown.
        public init(neededSatoshis: UInt64?, availableSatoshis: UInt64?) {
            self.neededSatoshis = neededSatoshis
            self.availableSatoshis = availableSatoshis
        }
    }

    /// Returns an `InsufficientFundsDetail` if `message` represents an insufficient-funds
    /// coin selection failure; otherwise returns `nil`.
    public static func parseInsufficientFunds(_ message: String) -> InsufficientFundsDetail? {
        let lower = message.lowercased()
        guard lower.contains("insufficient funds") else {
            return nil
        }
        let tokens = message
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)

        var availableSats: UInt64?
        var neededSats: UInt64?

        // Pattern in bdk_coin_select / bdk_wallet 2.x:
        // "Insufficient funds: <avail> BTC available of <needed> BTC needed"
        // Also supports "<avail> sat available of <needed> sat needed" defensively.
        // Trim only non-decimal punctuation so a leading `.` (e.g. `.001`) is never stripped.
        let nonDecimalPunctuation = CharacterSet(charactersIn: ",:;()[]{}\"'")
        for index in tokens.indices {
            let word = tokens[index].lowercased().trimmingCharacters(in: .punctuationCharacters)
            guard index >= 2 else { continue }
            let unit = tokens[index - 1].lowercased().trimmingCharacters(in: .punctuationCharacters)
            let rawAmount = tokens[index - 2].trimmingCharacters(in: nonDecimalPunctuation)
            let parsedSats: UInt64?
            if unit == "btc" {
                parsedSats = (try? BitcoinAmount.parseBTC(rawAmount))?.satoshis
            } else if unit == "sat" || unit == "sats" {
                parsedSats = (try? BitcoinAmount.parseSatoshis(rawAmount))?.satoshis
            } else {
                parsedSats = nil
            }
            guard let parsedSats else { continue }
            if word == "available" {
                availableSats = parsedSats
            } else if word == "needed" {
                neededSats = parsedSats
            }
        }

        return InsufficientFundsDetail(
            neededSatoshis: neededSats,
            availableSatoshis: availableSats
        )
    }
}
