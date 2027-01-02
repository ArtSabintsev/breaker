import Foundation

/// Identifies a specific wallet and Bitcoin network pair for live celebration tracking.
public struct TransactionCelebrationScope: Hashable, Equatable, Sendable {
    /// Active wallet profile identifier.
    public let walletID: UUID
    /// Active Bitcoin network.
    public let network: AppNetwork

    /// Creates a celebration tracking scope bound to a wallet profile and network.
    public init(walletID: UUID, network: AppNetwork) {
        self.walletID = walletID
        self.network = network
    }
}

/// Live transaction lifecycle milestone that triggers a celebration modal.
public enum TransactionCelebrationKind: String, CaseIterable, Codable, Hashable, Equatable, Sendable {
    /// A new incoming transaction with positive net value appeared after baseline seeding.
    case received
    /// A previously observed unconfirmed (`0`-conf) transaction reached confirmation (`>= 1` conf).
    case confirmed

    /// Deterministic ordering rank within a single sync batch (`.received` precedes `.confirmed`).
    fileprivate var sortPriority: Int {
        switch self {
        case .received: return 0
        case .confirmed: return 1
        }
    }
}

/// Immutable celebration modal event emitted by `TransactionCelebrationDetector`.
public struct TransactionCelebrationEvent: Identifiable, Equatable, Sendable {
    /// Milestone that triggered this celebration (`.received` or `.confirmed`).
    public let kind: TransactionCelebrationKind
    /// Wallet and network scope in which the event was observed.
    public let scope: TransactionCelebrationScope
    /// Transaction snapshot associated with the celebration event.
    public let transaction: WalletTransactionItem

    /// Creates an immutable celebration event.
    public init(
        kind: TransactionCelebrationKind,
        scope: TransactionCelebrationScope,
        transaction: WalletTransactionItem
    ) {
        self.kind = kind
        self.scope = scope
        self.transaction = transaction
    }

    /// Stable, unique identifier scoped to `(walletID, network, kind, canonicalTxid)`.
    public var id: String {
        "\(scope.walletID.uuidString.lowercased()):\(scope.network.rawValue):\(kind.rawValue):\(canonicalTxid)"
    }

    /// Transaction identifier from `transaction.txid`.
    public var txid: String {
        transaction.txid
    }

    /// Wallet profile identifier from `scope.walletID`.
    public var walletID: UUID {
        scope.walletID
    }

    /// Bitcoin network from `scope.network`.
    public var network: AppNetwork {
        scope.network
    }

    /// `true` when the underlying transaction's net balance delta is non-negative.
    public var isIncoming: Bool {
        transaction.isIncoming
    }

    /// Overflow-safe absolute net satoshi magnitude of `transaction.balanceDelta`.
    public var displayAmount: BitcoinAmount {
        BitcoinAmount(satoshis: transaction.balanceDelta.magnitude)
    }

    fileprivate var canonicalTxid: String {
        TransactionCelebrationDetector.canonicalTxid(for: transaction.txid)
    }
}

/// Pure, deterministic, `Sendable` state machine that diffs wallet transaction snapshots and
/// emits modal celebration events only for genuine live `.received` and `.confirmed` transitions.
///
/// Enforced anti-spam invariants:
/// 1. **Explicit Baseline Gate:** No events can ever fire on cold launch, first sync after wallet
///    activation, wallet switch, or network switch. Callers must call `seedBaseline(scope:transactions:)`
///    for the active `(walletID, network)` scope before `processSnapshot(scope:transactions:)` will emit.
/// 2. **Session Deduplication:** A given `(scope, txid, kind)` can never be emitted more than once
///    in a session, even across duplicate sync refreshes, transient mempool disappearances, or
///    confirmed-to-unconfirmed-to-confirmed block reorg flaps.
/// 3. **Monotonic Observation:** Once a transaction has been observed in the active scope (including
///    at baseline), transient snapshot omissions cannot cause it to re-fire as `.received`, and once
///    observed confirmed it can never re-fire as `.confirmed`.
/// 4. **Deterministic Priority & Bounded FIFO Queueing:** Multi-event batches are sorted using a
///    strict-weak-ordering comparator (`.received` before `.confirmed`, newest first, larger amount
///    first, canonical txid tie-breaker) and capped per batch and overall so bursts never flood the UI.
/// 5. **Clean Scope Reset:** Switching wallets, switching networks, or wiping clears active scope
///    and queued modals cleanly and requires a fresh baseline snapshot before firing again.
public struct TransactionCelebrationDetector: Equatable, Sendable {
    /// Default maximum number of celebration events accepted from any single sync snapshot diff.
    public static let defaultMaxEventsPerBatch: Int = 3
    /// Default maximum number of celebration events retained in the pending FIFO queue.
    public static let defaultMaxQueuedEvents: Int = 6

    private struct ObservedTransactionState: Equatable, Sendable {
        var wasEverConfirmed: Bool
        var wasEverObservedUnconfirmed: Bool
    }

    private struct DeduplicationKey: Hashable, Equatable, Sendable {
        let scope: TransactionCelebrationScope
        let txid: String
        let kind: TransactionCelebrationKind
    }

    /// Maximum number of events accepted from a single `processSnapshot` batch (`>= 1`).
    public let maxEventsPerBatch: Int
    /// Maximum number of events retained in `pendingEvents` (`>= 1`).
    public let maxQueuedEvents: Int

    /// Currently armed `(walletID, network)` scope whose baseline has been seeded, or `nil` if unseeded/reset.
    public private(set) var activeScope: TransactionCelebrationScope?
    /// Pending celebration events awaiting UI presentation in FIFO order.
    public private(set) var pendingEvents: [TransactionCelebrationEvent] = []

    /// Monotonic observation history for `activeScope`, keyed by canonical lowercase txid.
    private var observedStates: [String: ObservedTransactionState] = [:]
    /// Session-wide set of `(scope, canonicalTxid, kind)` keys already emitted or suppressed.
    private var emittedKeys: Set<DeduplicationKey> = []

    /// Creates a celebration detector with bounded batch and queue limits.
    ///
    /// - Parameters:
    ///   - maxEventsPerBatch: Maximum events emitted per snapshot diff (clamped to `>= 1`).
    ///   - maxQueuedEvents: Maximum queued events retained across diffs (clamped to `>= 1`).
    public init(
        maxEventsPerBatch: Int = defaultMaxEventsPerBatch,
        maxQueuedEvents: Int = defaultMaxQueuedEvents
    ) {
        self.maxEventsPerBatch = max(1, maxEventsPerBatch)
        self.maxQueuedEvents = max(1, maxQueuedEvents)
    }

    /// `true` when at least one celebration event is queued for presentation.
    public var hasPendingEvents: Bool {
        !pendingEvents.isEmpty
    }

    /// Next celebration event to present (front of the FIFO queue) without removing it.
    public var nextPendingEvent: TransactionCelebrationEvent? {
        pendingEvents.first
    }

    /// Returns `true` iff `scope` is currently active and has an established baseline snapshot.
    public func isBaselineSeeded(for scope: TransactionCelebrationScope) -> Bool {
        activeScope == scope
    }

    /// Returns `true` iff `(walletID, network)` is currently active and has an established baseline snapshot.
    public func isBaselineSeeded(walletID: UUID, network: AppNetwork) -> Bool {
        isBaselineSeeded(for: TransactionCelebrationScope(walletID: walletID, network: network))
    }

    /// Returns `true` if `(scope, txid, kind)` has already been emitted (or suppressed by batch cap)
    /// during the current session.
    public func hasEmitted(
        txid: String,
        kind: TransactionCelebrationKind,
        in scope: TransactionCelebrationScope
    ) -> Bool {
        let canonical = Self.canonicalTxid(for: txid)
        guard !canonical.isEmpty else { return false }
        return emittedKeys.contains(DeduplicationKey(scope: scope, txid: canonical, kind: kind))
    }

    /// Establishes (or replaces) the baseline snapshot for `scope` without emitting any events.
    ///
    /// Activates `scope`, records every transaction's baseline confirmation state, and clears any
    /// stale pending queue entries. Session-level deduplication history is preserved so switching
    /// away and returning to `scope` cannot re-emit a celebration that already fired in this session.
    public mutating func seedBaseline(
        scope: TransactionCelebrationScope,
        transactions: [WalletTransactionItem]
    ) {
        activeScope = scope
        pendingEvents.removeAll()
        observedStates.removeAll(keepingCapacity: true)

        let deduplicated = Self.deduplicatedTransactions(from: transactions)
        for (canonicalTxid, tx) in deduplicated {
            let confirmed = Self.isTransactionConfirmed(tx)
            observedStates[canonicalTxid] = ObservedTransactionState(
                wasEverConfirmed: confirmed,
                wasEverObservedUnconfirmed: !confirmed
            )
        }
    }

    /// Convenience overload of `seedBaseline(scope:transactions:)` accepting `walletID` and `network`.
    public mutating func seedBaseline(
        walletID: UUID,
        network: AppNetwork,
        transactions: [WalletTransactionItem]
    ) {
        seedBaseline(
            scope: TransactionCelebrationScope(walletID: walletID, network: network),
            transactions: transactions
        )
    }

    /// Diffs `transactions` against the previously observed snapshot for `scope`, enqueues newly
    /// detected live celebration events in deterministic FIFO order, and returns the events emitted
    /// by this batch.
    ///
    /// Safety invariant: if `scope` is not the currently seeded `activeScope`, this method returns
    /// `[]` immediately without modifying any detector state.
    @discardableResult
    public mutating func processSnapshot(
        scope: TransactionCelebrationScope,
        transactions: [WalletTransactionItem]
    ) -> [TransactionCelebrationEvent] {
        guard activeScope == scope else {
            return []
        }

        let deduplicated = Self.deduplicatedTransactions(from: transactions)
        var candidates: [TransactionCelebrationEvent] = []

        for (canonicalTxid, tx) in deduplicated {
            let isNowConfirmed = Self.isTransactionConfirmed(tx)

            if var previous = observedStates[canonicalTxid] {
                if isNowConfirmed && !previous.wasEverConfirmed && previous.wasEverObservedUnconfirmed {
                    let key = DeduplicationKey(scope: scope, txid: canonicalTxid, kind: .confirmed)
                    if !emittedKeys.contains(key) {
                        candidates.append(
                            TransactionCelebrationEvent(
                                kind: .confirmed,
                                scope: scope,
                                transaction: tx
                            )
                        )
                    }
                }
                previous.wasEverConfirmed = previous.wasEverConfirmed || isNowConfirmed
                previous.wasEverObservedUnconfirmed = previous.wasEverObservedUnconfirmed || !isNowConfirmed
                observedStates[canonicalTxid] = previous
            } else {
                observedStates[canonicalTxid] = ObservedTransactionState(
                    wasEverConfirmed: isNowConfirmed,
                    wasEverObservedUnconfirmed: !isNowConfirmed
                )
                if Self.isEligibleIncomingReceive(tx) {
                    let key = DeduplicationKey(scope: scope, txid: canonicalTxid, kind: .received)
                    if !emittedKeys.contains(key) {
                        candidates.append(
                            TransactionCelebrationEvent(
                                kind: .received,
                                scope: scope,
                                transaction: tx
                            )
                        )
                    }
                }
            }
        }

        guard !candidates.isEmpty else {
            return []
        }

        candidates.sort(by: Self.isEventOrderedBefore)

        // Record all candidates (including any overflow beyond the batch cap) in session dedup
        // so burst overflow items can never fire on a later refresh or reorg flap.
        for candidate in candidates {
            emittedKeys.insert(
                DeduplicationKey(
                    scope: candidate.scope,
                    txid: candidate.canonicalTxid,
                    kind: candidate.kind
                )
            )
        }

        let effectiveBatchLimit = min(maxEventsPerBatch, maxQueuedEvents)
        let accepted = Array(candidates.prefix(effectiveBatchLimit))

        pendingEvents.append(contentsOf: accepted)
        if pendingEvents.count > maxQueuedEvents {
            pendingEvents.removeFirst(pendingEvents.count - maxQueuedEvents)
        }

        return accepted
    }

    /// Convenience overload of `processSnapshot(scope:transactions:)` accepting `walletID` and `network`.
    @discardableResult
    public mutating func processSnapshot(
        walletID: UUID,
        network: AppNetwork,
        transactions: [WalletTransactionItem]
    ) -> [TransactionCelebrationEvent] {
        processSnapshot(
            scope: TransactionCelebrationScope(walletID: walletID, network: network),
            transactions: transactions
        )
    }

    /// Pops and returns the oldest queued celebration event in FIFO order, or `nil` when empty.
    public mutating func dequeueNext() -> TransactionCelebrationEvent? {
        guard !pendingEvents.isEmpty else { return nil }
        return pendingEvents.removeFirst()
    }

    /// Clears queued celebration events without resetting the active baseline or deduplication history.
    public mutating func clearPendingQueue() {
        pendingEvents.removeAll()
    }

    /// Resets the active scope, observed baseline, and pending queue while preserving session
    /// deduplication history.
    ///
    /// Call on wallet switch, network switch, or session invalidation; requires a fresh
    /// `seedBaseline(scope:transactions:)` before further events can fire.
    public mutating func resetActiveScope() {
        activeScope = nil
        observedStates.removeAll()
        pendingEvents.removeAll()
    }

    /// Clears deduplication history for `scope`, and resets active state if `scope` is currently active.
    public mutating func resetScope(_ scope: TransactionCelebrationScope) {
        emittedKeys = emittedKeys.filter { $0.scope != scope }
        if activeScope == scope {
            resetActiveScope()
        }
    }

    /// Clears deduplication history for all networks belonging to `walletID`, and resets active state
    /// if `walletID` is currently active.
    public mutating func resetWallet(_ walletID: UUID) {
        emittedKeys = emittedKeys.filter { $0.scope.walletID != walletID }
        if activeScope?.walletID == walletID {
            resetActiveScope()
        }
    }

    /// Resets all detector state including active scope, observed snapshots, pending queue, and
    /// session deduplication history (for example, after wiping all local wallet data).
    public mutating func resetAll() {
        activeScope = nil
        observedStates.removeAll()
        pendingEvents.removeAll()
        emittedKeys.removeAll()
    }

    // MARK: - Helpers

    fileprivate static func canonicalTxid(for rawTxid: String) -> String {
        rawTxid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isTransactionConfirmed(_ transaction: WalletTransactionItem) -> Bool {
        transaction.isConfirmed && transaction.confirmations >= 1
    }

    private static func isEligibleIncomingReceive(_ transaction: WalletTransactionItem) -> Bool {
        transaction.isIncoming && transaction.balanceDelta > 0
    }

    /// Collapses duplicate txid entries within a single snapshot deterministically, preferring the
    /// most advanced/recent transaction record so malformed duplicate inputs cannot double-emit.
    private static func deduplicatedTransactions(
        from transactions: [WalletTransactionItem]
    ) -> [(String, WalletTransactionItem)] {
        var byTxid: [String: WalletTransactionItem] = [:]
        byTxid.reserveCapacity(transactions.count)

        for tx in transactions {
            let key = canonicalTxid(for: tx.txid)
            guard !key.isEmpty else { continue }
            if let existing = byTxid[key] {
                if shouldPreferTransaction(tx, over: existing) {
                    byTxid[key] = tx
                }
            } else {
                byTxid[key] = tx
            }
        }

        return byTxid.map { ($0.key, $0.value) }
    }

    /// Strict weak ordering used when collapsing duplicate txids in a single snapshot.
    private static func shouldPreferTransaction(
        _ candidate: WalletTransactionItem,
        over existing: WalletTransactionItem
    ) -> Bool {
        let candidateConfirmed = isTransactionConfirmed(candidate)
        let existingConfirmed = isTransactionConfirmed(existing)
        if candidateConfirmed != existingConfirmed {
            return candidateConfirmed
        }
        if candidate.confirmations != existing.confirmations {
            return candidate.confirmations > existing.confirmations
        }
        let candidateHeight = candidate.confirmationHeight ?? 0
        let existingHeight = existing.confirmationHeight ?? 0
        if candidateHeight != existingHeight {
            return candidateHeight > existingHeight
        }
        let candidateTime = candidate.timestamp ?? .distantPast
        let existingTime = existing.timestamp ?? .distantPast
        if candidateTime != existingTime {
            return candidateTime > existingTime
        }
        if candidate.balanceDelta.magnitude != existing.balanceDelta.magnitude {
            return candidate.balanceDelta.magnitude > existing.balanceDelta.magnitude
        }
        if candidate.receivedSatoshis != existing.receivedSatoshis {
            return candidate.receivedSatoshis > existing.receivedSatoshis
        }
        return candidate.sentSatoshis > existing.sentSatoshis
    }

    /// Strict weak ordering for events emitted in the same sync batch:
    /// 1. `.received` before `.confirmed`
    /// 2. Unconfirmed (`0`-conf) before confirmed (most recently arrived first)
    /// 3. Higher confirmation block height first
    /// 4. Newer timestamp first (`nil` sorts after dated transactions)
    /// 5. Larger net satoshi magnitude first
    /// 6. Canonical lowercase txid ascending (deterministic total tie-breaker)
    private static func isEventOrderedBefore(
        _ lhs: TransactionCelebrationEvent,
        _ rhs: TransactionCelebrationEvent
    ) -> Bool {
        if lhs.kind.sortPriority != rhs.kind.sortPriority {
            return lhs.kind.sortPriority < rhs.kind.sortPriority
        }
        let lhsConfirmed = isTransactionConfirmed(lhs.transaction)
        let rhsConfirmed = isTransactionConfirmed(rhs.transaction)
        if lhsConfirmed != rhsConfirmed {
            return !lhsConfirmed
        }
        let lhsHeight = lhs.transaction.confirmationHeight ?? 0
        let rhsHeight = rhs.transaction.confirmationHeight ?? 0
        if lhsHeight != rhsHeight {
            return lhsHeight > rhsHeight
        }
        let lhsTime = lhs.transaction.timestamp ?? .distantPast
        let rhsTime = rhs.transaction.timestamp ?? .distantPast
        if lhsTime != rhsTime {
            return lhsTime > rhsTime
        }
        if lhs.displayAmount.satoshis != rhs.displayAmount.satoshis {
            return lhs.displayAmount.satoshis > rhs.displayAmount.satoshis
        }
        return lhs.canonicalTxid < rhs.canonicalTxid
    }
}

/// Pure, deterministic modal-presentation gating policy for queued transaction celebrations.
///
/// Separates UI-shell eligibility from SwiftUI side effects so presentation guards, dismissal
/// cooldown windows, and zero-idle-polling invariants are exhaustively unit-testable.
public struct CelebrationPresentationGate: Equatable, Sendable {
    public let pendingCount: Int
    public let isSceneActive: Bool
    public let isLocked: Bool
    public let isAuthenticating: Bool
    public let isPrivacyCovered: Bool
    public let isWalletReady: Bool
    public let isBroadcasting: Bool
    public let isWalletActionBusy: Bool
    public let hasActiveSheet: Bool
    public let isDismissingActiveSheet: Bool
    public let hasSendReviewPresented: Bool
    public let isDismissingSendReview: Bool
    public let hasAppLockAlert: Bool
    public let hasExternalModal: Bool

    public init(
        pendingCount: Int,
        isSceneActive: Bool,
        isLocked: Bool,
        isAuthenticating: Bool,
        isPrivacyCovered: Bool,
        isWalletReady: Bool,
        isBroadcasting: Bool,
        isWalletActionBusy: Bool,
        hasActiveSheet: Bool,
        isDismissingActiveSheet: Bool,
        hasSendReviewPresented: Bool,
        isDismissingSendReview: Bool,
        hasAppLockAlert: Bool,
        hasExternalModal: Bool
    ) {
        self.pendingCount = pendingCount
        self.isSceneActive = isSceneActive
        self.isLocked = isLocked
        self.isAuthenticating = isAuthenticating
        self.isPrivacyCovered = isPrivacyCovered
        self.isWalletReady = isWalletReady
        self.isBroadcasting = isBroadcasting
        self.isWalletActionBusy = isWalletActionBusy
        self.hasActiveSheet = hasActiveSheet
        self.isDismissingActiveSheet = isDismissingActiveSheet
        self.hasSendReviewPresented = hasSendReviewPresented
        self.isDismissingSendReview = isDismissingSendReview
        self.hasAppLockAlert = hasAppLockAlert
        self.hasExternalModal = hasExternalModal
    }

    /// True when the root shell itself is foreground-active, unlocked, ready, and free of any
    /// root-owned modal, alert, or in-flight sheet dismissal.
    public var isRootShellClear: Bool {
        pendingCount > 0
            && isSceneActive
            && !isLocked
            && !isAuthenticating
            && !isPrivacyCovered
            && isWalletReady
            && !isBroadcasting
            && !isWalletActionBusy
            && !hasActiveSheet
            && !isDismissingActiveSheet
            && !hasSendReviewPresented
            && !isDismissingSendReview
            && !hasAppLockAlert
    }

    /// True only when a celebration modal can be dequeued and presented immediately without
    /// colliding with any root-owned sheet, dismissal transition, or child-VC modal.
    public var canPresentNow: Bool {
        isRootShellClear && !hasExternalModal
    }

    /// True only when a celebration is queued and waiting on a child-VC sheet/alert to finish
    /// dismissing while the app is actively foregrounded and unlocked. Always `false` while
    /// backgrounded, locked, privacy-covered, or mid-dismissal of a root-owned sheet (0% idle CPU).
    public var shouldWaitForExternalModalDismissal: Bool {
        isRootShellClear
    }
}
