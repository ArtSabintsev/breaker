import Foundation

/// Pure, deterministic reconciliation policy protecting freshly broadcast local transactions
/// from premature mempool eviction during post-broadcast syncs while preserving conflict safety.
///
/// Bitcoin Electrum and Esplora servers frequently lag 1–10 seconds between accepting a raw
/// transaction broadcast (or receiving P2P gossip from a local Bitcoin Core node) and indexing
/// that transaction into `scripthash.get_history`. Without a bounded local grace window, an
/// immediate post-broadcast BDK sync marks the unindexed transaction as evicted, causing the
/// wallet's local balance and Activity feed to revert to their pre-send state.
public enum PostBroadcastReconciliationPolicy {
    /// Maximum duration (in seconds) a locally broadcast transaction is protected from
    /// lagging-server eviction when no conflicting spend of its inputs exists on the network.
    public static let propagationGraceSeconds: TimeInterval = 120

    /// Bounded follow-up sync backoff intervals (in seconds) used when a post-broadcast sync
    /// finishes before the server has indexed the newly broadcast transaction.
    public static let followUpRetryDelaysSeconds: [TimeInterval] = [3.0, 6.0]

    /// Action to take for a recently broadcast local transaction after applying a server sync update.
    public enum ReconciliationAction: Equatable, Sendable {
        /// The server's sync update proved it observed the transaction (confirmed in a block,
        /// explicitly present in the server's update, or retained past a sync whose start timestamp
        /// was eligible to evict `lastAppliedSeenTimestamp`). Stop local protection; the server is now authoritative.
        case confirmedByServer
        /// A different canonical transaction spent at least one input of this transaction (e.g., an RBF
        /// replacement or spend from another device), or a tracked parent transaction it depends on was
        /// superseded by a conflict. Respect eviction and stop local protection.
        case supersededByConflict
        /// The propagation grace window elapsed without the server observing the transaction (or a
        /// tracked parent transaction it depends on expired). Respect eviction so truly dropped
        /// transactions do not remain stuck locally.
        case expired
        /// The transaction is still canonical locally, but this sync could not prove the server indexed it
        /// (for example, a rapid resync started before `lastAppliedSeenTimestamp` after an earlier
        /// `.preserveLocal` bump, or a partial/scanner-wallet wave that did not run mempool eviction).
        /// Keep tracking it inside `recentlyBroadcastTxs` without re-applying or bumping `last_seen`.
        case keepTracking
        /// The server has not indexed the transaction yet, no conflicting spend exists, and we remain
        /// inside the propagation grace window. Re-apply locally with `reapplyLastSeen` strictly greater
        /// than the sync's eviction timestamp so BDK restores the unconfirmed spend and local balance.
        case preserveLocal(reapplyLastSeen: UInt64)
    }

    /// Evaluates how a recently broadcast local transaction should be reconciled after `wallet.applyUpdate(...)`.
    ///
    /// - Parameters:
    ///   - txid: Hex transaction ID of the locally broadcast transaction.
    ///   - spentOutpoints: Wallet input outpoints consumed by the locally broadcast transaction.
    ///   - elapsedSinceBroadcastSeconds: Monotonic elapsed seconds since broadcast succeeded.
    ///   - lastAppliedSeenTimestamp: Last Unix timestamp passed to `applyUnconfirmedTxs` for this transaction.
    ///   - canonicalTxidsAfterSync: Canonical lowercase txids present in `wallet.transactions()` immediately after `applyUpdate`.
    ///   - spentOutpointsByOtherCanonicalTxs: Input outpoints spent by any canonical wallet transaction whose txid differs from `txid`.
    ///   - nowUnixSeconds: Current Unix timestamp in seconds (must be >= the sync request's `start_time`).
    ///   - isConfirmedOnServer: `true` when the transaction's post-sync `ChainPosition` is `.confirmed`.
    ///   - observedUnconfirmedLastSeen: Post-sync `.unconfirmed(timestamp:)` value if present in `wallet.transactions()`.
    ///   - serverObservedTxids: Lowercase txids explicitly emitted by the server update (e.g., `scannerEvents` in a progressive full scan).
    ///   - syncStartUnixSeconds: Unix timestamp captured immediately before building the `SyncRequest` (defaults to `nowUnixSeconds`).
    ///   - evictionCheckedBySync: `true` when the sync request ran against the active wallet's unconfirmed set (so missing server txs with `start_time >= lastAppliedSeenTimestamp` would have been evicted by BDK).
    ///   - supersededParentTxids: Lowercase txids of tracked parent transactions already determined to be `.supersededByConflict` during this reconciliation pass.
    ///   - expiredParentTxids: Lowercase txids of tracked parent transactions already determined to be `.expired` during this reconciliation pass.
    ///   - propagationGraceSeconds: Grace duration before allowing eviction (defaults to `Self.propagationGraceSeconds`).
    /// - Returns: The deterministic `ReconciliationAction` for this transaction.
    public static func evaluate(
        txid: String,
        spentOutpoints: Set<UTXOOutpoint>,
        elapsedSinceBroadcastSeconds: TimeInterval,
        lastAppliedSeenTimestamp: UInt64,
        canonicalTxidsAfterSync: Set<String>,
        spentOutpointsByOtherCanonicalTxs: Set<UTXOOutpoint>,
        nowUnixSeconds: UInt64,
        isConfirmedOnServer: Bool = false,
        observedUnconfirmedLastSeen: UInt64? = nil,
        serverObservedTxids: Set<String> = [],
        syncStartUnixSeconds: UInt64? = nil,
        evictionCheckedBySync: Bool = true,
        supersededParentTxids: Set<String> = [],
        expiredParentTxids: Set<String> = [],
        propagationGraceSeconds: TimeInterval = PostBroadcastReconciliationPolicy.propagationGraceSeconds
    ) -> ReconciliationAction {
        let canonicalTxid = txid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !canonicalTxid.isEmpty else {
            return .expired
        }

        let isCanonicalAfterSync = canonicalTxidsAfterSync.contains(canonicalTxid)
        if isCanonicalAfterSync {
            if isConfirmedOnServer || serverObservedTxids.contains(canonicalTxid) {
                return .confirmedByServer
            }
            if let observedSeen = observedUnconfirmedLastSeen, observedSeen > lastAppliedSeenTimestamp {
                return .confirmedByServer
            }
            let effectiveSyncStart = syncStartUnixSeconds ?? nowUnixSeconds
            if evictionCheckedBySync && effectiveSyncStart >= lastAppliedSeenTimestamp {
                return .confirmedByServer
            }
        }

        if !spentOutpoints.isEmpty {
            if !spentOutpoints.isDisjoint(with: spentOutpointsByOtherCanonicalTxs) {
                return .supersededByConflict
            }
            if !supersededParentTxids.isEmpty
                && spentOutpoints.contains(where: { supersededParentTxids.contains($0.txid.lowercased()) })
            {
                return .supersededByConflict
            }
            if !expiredParentTxids.isEmpty
                && spentOutpoints.contains(where: { expiredParentTxids.contains($0.txid.lowercased()) })
            {
                return .expired
            }
        }

        let effectiveGrace = max(0, propagationGraceSeconds)
        guard elapsedSinceBroadcastSeconds.isFinite,
              elapsedSinceBroadcastSeconds >= 0,
              elapsedSinceBroadcastSeconds < effectiveGrace
        else {
            return .expired
        }

        if isCanonicalAfterSync {
            return .keepTracking
        }

        let baseTimestamp = max(nowUnixSeconds, lastAppliedSeenTimestamp)
        let (nextSeen, overflow) = baseTimestamp.addingReportingOverflow(1)
        return .preserveLocal(reapplyLastSeen: overflow ? UInt64.max : nextSeen)
    }

    /// Returns the next bounded follow-up sync delay (in seconds) when recently broadcast transactions
    /// remain unindexed on the server, or `nil` when no further automatic retry should be scheduled.
    public static func nextFollowUpDelaySeconds(
        attemptIndex: Int,
        hasUnindexedLocalBroadcasts: Bool
    ) -> TimeInterval? {
        guard hasUnindexedLocalBroadcasts,
              attemptIndex >= 0,
              attemptIndex < followUpRetryDelaysSeconds.count
        else {
            return nil
        }
        return followUpRetryDelaysSeconds[attemptIndex]
    }

    /// Decides whether returning to the Home Screen after a send should trigger an immediate
    /// `.postBroadcast` refresh.
    ///
    /// - Avoids duplicate concurrent syncs while a sync is already running (Home already displays live syncing state).
    /// - Triggers a refresh whenever the initial post-broadcast sync failed, hasn't completed yet,
    ///   still left `sendBlockedUntilRefresh` active, or completed before the server indexed the transaction.
    public static func shouldSyncOnHomeReturn(
        isSyncing: Bool,
        sendBlockedUntilRefresh: Bool,
        hasUnindexedLocalBroadcasts: Bool,
        didCompleteSyncSinceLastBroadcast: Bool
    ) -> Bool {
        guard !isSyncing else { return false }
        return sendBlockedUntilRefresh
            || hasUnindexedLocalBroadcasts
            || !didCompleteSyncSinceLastBroadcast
    }
}
