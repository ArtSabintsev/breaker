import Foundation

extension WalletTransactionItem {
    /// True while the transaction is still in the mempool (`0/6` confirmations).
    public var isUnconfirmed: Bool {
        !isConfirmed
    }

    /// True for strictly incoming unconfirmed transactions (`0/6` with positive net balance delta).
    /// Excludes zero-delta transactions (e.g. OP_RETURN or zero-fee self-transfers).
    public var isUnconfirmedIncoming: Bool {
        !isConfirmed && balanceDelta > 0
    }

    /// True for unconfirmed transactions that credit at least one wallet output,
    /// including single-key (WIF) change and HD self-transfers where `balanceDelta <= 0`.
    public var isUnconfirmedWithReceivedOutputs: Bool {
        !isConfirmed && receivedSatoshis > 0
    }
}

/// Collapsed summary representing two or more unconfirmed incoming transactions in Activity.
public struct ActivityIncomingGroup: Equatable, Sendable {
    /// Unconfirmed incoming transactions collapsed into this group.
    public let transactions: [WalletTransactionItem]
    /// Overflow-safe sum of positive `balanceDelta` values across `transactions`.
    public let totalAmount: BitcoinAmount
    /// Most recent mempool timestamp among `transactions`, if available.
    public let latestTimestamp: Date?

    /// Number of unconfirmed incoming transactions in the group.
    public var count: Int {
        transactions.count
    }

    /// Creates a collapsed incoming-activity group.
    public init(
        transactions: [WalletTransactionItem],
        totalAmount: BitcoinAmount,
        latestTimestamp: Date?
    ) {
        self.transactions = transactions
        self.totalAmount = totalAmount
        self.latestTimestamp = latestTimestamp
    }
}

/// Activity feed partition that collapses 2+ unconfirmed incoming transactions into a single group
/// while leaving 0 or 1 unconfirmed incoming transaction as normal rows.
public struct ActivityIncomingPartition: Equatable, Sendable {
    /// Non-nil when 2 or more unconfirmed incoming transactions were collapsed into a summary row.
    public let groupedIncoming: ActivityIncomingGroup?
    /// Remaining transactions rendered as individual Activity rows.
    public let regularTransactions: [WalletTransactionItem]

    /// `true` when neither a grouped summary nor individual transactions exist.
    public var isEmpty: Bool {
        groupedIncoming == nil && regularTransactions.isEmpty
    }

    /// Creates an Activity feed partition.
    public init(
        groupedIncoming: ActivityIncomingGroup?,
        regularTransactions: [WalletTransactionItem]
    ) {
        self.groupedIncoming = groupedIncoming
        self.regularTransactions = regularTransactions
    }
}

/// Pure, derived summary of unconfirmed incoming and untrusted-pending activity for Hero and Activity UI.
public struct PendingIncomingSummary: Equatable, Sendable {
    /// Navigation target triggered when tapping the Hero pending-incoming pill.
    public enum TapDestination: Equatable, Sendable {
        /// No pending incoming transactions to inspect.
        case none
        /// Single pending transaction: open its detail sheet directly.
        case single(WalletTransactionItem)
        /// Multiple pending transactions: open the Incoming Transactions list sheet.
        case multiple([WalletTransactionItem])
    }

    /// All unconfirmed transactions with strictly positive net balance delta.
    public let incomingTransactions: [WalletTransactionItem]
    /// All unconfirmed transactions crediting at least one wallet output (including WIF self-change).
    public let unconfirmedCreditTransactions: [WalletTransactionItem]
    /// Overflow-safe sum of `incomingTransactions` net received amounts.
    public let incomingTotalAmount: BitcoinAmount
    /// Untrusted pending amount surfaced on the Home Hero card.
    public let heroDisplayAmount: BitcoinAmount
    /// Pending transactions linked from the Home Hero pending pill.
    public let heroTransactions: [WalletTransactionItem]

    /// Derives Hero and Activity pending-incoming summaries from wallet transactions and balance.
    public init(
        transactions: [WalletTransactionItem],
        balance: WalletBalanceSummary,
        isSingleKeyWallet: Bool
    ) {
        let incoming = transactions.filter(\.isUnconfirmedIncoming)
        let unconfirmedCredits = transactions.filter(\.isUnconfirmedWithReceivedOutputs)
        let incomingTotal = Self.saturatingIncomingTotal(for: incoming)

        self.incomingTransactions = incoming
        self.unconfirmedCreditTransactions = unconfirmedCredits
        self.incomingTotalAmount = incomingTotal
        self.heroDisplayAmount = balance.untrustedPending

        if balance.untrustedPending.satoshis == 0 {
            self.heroTransactions = []
        } else if isSingleKeyWallet {
            self.heroTransactions = unconfirmedCredits
        } else if !incoming.isEmpty && balance.untrustedPending.satoshis <= incomingTotal.satoshis {
            self.heroTransactions = incoming
        } else {
            self.heroTransactions = unconfirmedCredits
        }
    }

    /// Count of strictly incoming unconfirmed transactions.
    public var incomingCount: Int {
        incomingTransactions.count
    }

    /// Count of transactions represented by the Hero pending pill.
    public var heroTransactionCount: Int {
        heroTransactions.count
    }

    /// `true` when tapping the Hero pending pill opens the multi-transaction sheet.
    public var hasMultipleHeroTransactions: Bool {
        heroTransactions.count >= 2
    }

    /// Resolved navigation action for tapping the Hero pending pill.
    public var heroTapDestination: TapDestination {
        switch heroTransactions.count {
        case 0:
            return .none
        case 1:
            return .single(heroTransactions[0])
        default:
            return .multiple(heroTransactions)
        }
    }

    /// Partitions a filtered Activity transaction list into an optional collapsed unconfirmed-incoming
    /// group (only when 2+ unconfirmed incoming items are present) and the remaining regular rows.
    public static func partitionForActivity(
        _ filteredTransactions: [WalletTransactionItem]
    ) -> ActivityIncomingPartition {
        let unconfirmedIncoming = filteredTransactions.filter(\.isUnconfirmedIncoming)
        guard unconfirmedIncoming.count >= 2 else {
            return ActivityIncomingPartition(
                groupedIncoming: nil,
                regularTransactions: filteredTransactions
            )
        }

        let group = ActivityIncomingGroup(
            transactions: unconfirmedIncoming,
            totalAmount: saturatingIncomingTotal(for: unconfirmedIncoming),
            latestTimestamp: unconfirmedIncoming.compactMap(\.timestamp).max()
        )
        let regular = filteredTransactions.filter { !$0.isUnconfirmedIncoming }
        return ActivityIncomingPartition(
            groupedIncoming: group,
            regularTransactions: regular
        )
    }

    private static func saturatingIncomingTotal(
        for transactions: [WalletTransactionItem]
    ) -> BitcoinAmount {
        var total: UInt64 = 0
        for tx in transactions where tx.balanceDelta > 0 {
            let (sum, overflow) = total.addingReportingOverflow(UInt64(tx.balanceDelta))
            total = overflow ? UInt64.max : sum
        }
        return BitcoinAmount(satoshis: total)
    }
}
