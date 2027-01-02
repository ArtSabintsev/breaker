import Foundation

/// Coarse throughput classification inferred from an Electrum server's `server.features` banner.
public enum ElectrumServerCapability: String, Codable, Equatable, Sendable {
    /// Indexers such as `electrs`, `mempool-electrs`, `Frigate`, and `Fulcrum` that serve
    /// large pipelined `scripthash.get_history` batches (100+ scripts) in a single fast RTT.
    case highThroughput
    /// Servers such as `ElectrumX` that are very low-latency for small queries (<= 20 scripts)
    /// but enforce a ~1-second cost-sleep throttle on larger bursts.
    case rateLimited
    /// Unclassified or custom server implementation.
    case unknown

    public static func classify(serverVersion: String) -> ElectrumServerCapability {
        let lower = serverVersion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return .unknown }
        if lower.contains("electrumx") {
            return .rateLimited
        }
        if lower.contains("electrs")
            || lower.contains("frigate")
            || lower.contains("fulcrum")
            || lower.contains("esplora")
        {
            return .highThroughput
        }
        return .unknown
    }
}

/// What initiated a wallet sync request so automatic triggers can coalesce cleanly while
/// explicit user refreshes and post-broadcast checks always execute immediately.
public enum SyncTrigger: Equatable, Sendable {
    case launch
    case automatic
    case userInitiated
    case postBroadcast
    case walletSwitch
}

/// Persisted hint of the fastest verified direct servers seen for a network, enabling
/// instant warm reconnection on cold launch without blocking on slow peers.
public struct PersistedAutoRouteHint: Codable, Equatable, Sendable {
    public let fastestURL: String?
    public let fastestHighThroughputURL: String?
    public let updatedAt: Date

    public init(
        fastestURL: String?,
        fastestHighThroughputURL: String?,
        updatedAt: Date = Date()
    ) {
        self.fastestURL = fastestURL
        self.fastestHighThroughputURL = fastestHighThroughputURL
        self.updatedAt = updatedAt
    }

    public func isFresh(now: Date = Date(), maxAge: TimeInterval = 24 * 60 * 60) -> Bool {
        let age = now.timeIntervalSince(updatedAt)
        return age >= 0 && age < maxAge
    }

    public func preferredURL(preferHighThroughput: Bool) -> String? {
        if preferHighThroughput {
            return fastestHighThroughputURL ?? fastestURL
        }
        return fastestURL ?? fastestHighThroughputURL
    }

    /// Merges newly discovered Electrum URLs into an existing hint while discarding stale entries.
    public static func merged(
        existing: PersistedAutoRouteHint?,
        fastestElectrumURL: String?,
        fastestHighThroughputURL: String?,
        now: Date = Date()
    ) -> PersistedAutoRouteHint? {
        let freshExisting = (existing?.isFresh(now: now) == true) ? existing : nil
        guard fastestElectrumURL != nil || fastestHighThroughputURL != nil else {
            return freshExisting
        }
        return PersistedAutoRouteHint(
            fastestURL: fastestElectrumURL ?? freshExisting?.fastestURL ?? fastestHighThroughputURL,
            fastestHighThroughputURL: fastestHighThroughputURL ?? freshExisting?.fastestHighThroughputURL,
            updatedAt: now
        )
    }
}

/// Deterministic policies governing Electrum/Esplora batch sizing, server selection,
/// active-set syncs, idle socket eviction, and trigger coalescing.
public enum SyncOptimizationPolicy {
    /// Phase-1 quick scan stop gap so balance and recent history paint immediately.
    public static let quickFullScanStopGap: UInt64 = 10
    /// Phase-1 quick scan batch size for unthrottled Electrum servers (`electrs`/`Frigate`/`Fulcrum`),
    /// finishing active restored wallets in 2-3 RTTs without over-deriving on empty wallets.
    public static let highThroughputQuickScanBatchSize: UInt64 = 25
    /// Batch size for unthrottled Electrum servers during deep full scans (covers a 101-gap in 1 RTT per keychain).
    public static let highThroughputFullScanBatchSize: UInt64 = 105
    /// Batch size for unthrottled Electrum servers (`Fulcrum`/`electrs`/`Frigate`) during `electrum.sync(...)`
    /// calls. Intentionally never clamped down to `scriptCount` because `bdk_electrum` reuses `batch_size`
    /// for `batch_transaction_get`, `batch_transaction_get_merkle`, and `batch_block_header`.
    public static let highThroughputSyncBatchSize: UInt64 = 150
    /// Batch size for full scans on rate-limited or unknown Electrum servers.
    public static let defaultFullScanBatchSize: UInt64 = 101
    /// Default incremental batch cap for rate-limited or unknown Electrum servers.
    public static let defaultIncrementalMaxBatchSize: UInt64 = 50
    /// Conservative retry batch size in case a custom Electrum server enforces a strict batch cap
    /// (also stays under ElectrumX's fast unthrottled burst threshold).
    public static let fallbackSafeBatchSize: UInt64 = 20
    /// Script count above which ElectrumX's burst throttle makes high-throughput servers dramatically faster.
    public static let electrumXFastThresholdScripts: Int = 20
    /// Script count that high-throughput servers still complete in a single ~150ms batch.
    public static let highThroughputFastThresholdScripts: Int = 100
    /// Brief grace period during automatic server racing to let a high-throughput Electrum server
    /// finish connecting when a rate-limited ElectrumX server answered first for a heavy scan.
    public static let highThroughputRaceGraceMilliseconds: Int = 400
    /// Minimum age before a redundant automatic trigger (foreground/unlock/timer) re-syncs.
    public static let automaticSyncFreshnessSeconds: TimeInterval = 8
    /// Periodic full-revealed sweep interval so even historical address reuse is discovered automatically.
    public static let fullRevealedSweepIntervalSeconds: TimeInterval = 300
    /// Maximum idle time before a cached Electrum TCP socket is proactively refreshed.
    public static let idleElectrumSocketMaxAgeSeconds: TimeInterval = 45
    /// Minimum background duration after which mobile/desktop Electrum TCP sockets are assumed stale.
    public static let backgroundSocketEvictionThresholdSeconds: TimeInterval = 12

    public enum CoalescingDecision: Equatable, Sendable {
        case start
        case queueFollowUp(fullScan: Bool)
        case skip
    }

    /// Coalesced follow-up sync request queued behind an in-flight sync.
    /// Preserves trigger priority — `.postBroadcast` is NEVER downgraded to `.userInitiated` or
    /// `.automatic` so a privacy-critical post-broadcast Tor sync cannot be silently routed over clearnet.
    public struct PendingFollowUp: Equatable, Sendable {
        public var fullScan: Bool
        public var trigger: SyncTrigger

        public init(fullScan: Bool, trigger: SyncTrigger) {
            self.fullScan = fullScan
            self.trigger = trigger
        }

        public mutating func merge(fullScan incomingFullScan: Bool, trigger incomingTrigger: SyncTrigger) {
            if incomingFullScan {
                self.fullScan = true
            }
            if self.trigger == .postBroadcast || incomingTrigger == .postBroadcast {
                self.trigger = .postBroadcast
            } else {
                self.trigger = SyncOptimizationPolicy.higherPriorityTrigger(self.trigger, incomingTrigger)
            }
        }
    }

    /// Head-start window given to Electrum TLS probes before launching Esplora HTTPS fallback probes.
    /// Avoids wasted HTTPS handshakes on normal launches while still failing over rapidly if Electrum is blocked.
    /// Over Tor, give Electrum circuits 3.5s (normal Tor Electrum RTT is ~1–2s) so Esplora fallback
    /// streams only launch if Electrum over Tor is genuinely stalled.
    public static func esploraFallbackProbeDelayMilliseconds(torEnabled: Bool) -> Int {
        torEnabled ? 3500 : 350
    }

    /// Per-probe socket timeout for automatic server racing.
    /// Tor circuits require 3+ round trips (SOCKS5 + TLS + Electrum handshake) and need extra headroom
    /// on mobile networks compared to direct TLS.
    public static func autoRouteProbeTimeoutSeconds(torEnabled: Bool) -> UInt64 {
        torEnabled ? 15 : 6
    }

    /// Hard wall-clock deadline for automatic server racing before forcing timeout.
    public static func autoRouteHardDeadlineSeconds(torEnabled: Bool) -> Int {
        torEnabled ? 18 : 8
    }

    /// Filters automatic-route presets for the active transport.
    /// Over Tor, skips Electrum servers known to actively reject Tor exit nodes (e.g. ACINQ's
    /// `-101 excessive resource usage` throttle) whenever other presets are available.
    public static func filteredAutoRoutePresets(
        _ presets: [AppNetwork.EsploraPreset],
        torEnabled: Bool
    ) -> [AppNetwork.EsploraPreset] {
        guard torEnabled else { return presets }
        let filtered = presets.filter { preset in
            let lowered = preset.url.lowercased()
            return !lowered.contains("electrum.acinq.co")
        }
        return filtered.isEmpty ? presets : filtered
    }

    /// Returns the higher-priority trigger when coalescing multiple queued follow-up syncs.
    /// `.postBroadcast` holds the highest priority so a Tor-routed post-broadcast sync is never
    /// downgraded to a clearnet `.userInitiated` or `.automatic` sync.
    public static func higherPriorityTrigger(_ lhs: SyncTrigger, _ rhs: SyncTrigger) -> SyncTrigger {
        triggerPriority(lhs) >= triggerPriority(rhs) ? lhs : rhs
    }

    private static func triggerPriority(_ trigger: SyncTrigger) -> Int {
        switch trigger {
        case .postBroadcast: return 4
        case .userInitiated: return 3
        case .walletSwitch: return 2
        case .launch: return 1
        case .automatic: return 0
        }
    }

    /// Computes the optimal Electrum `batch_size` for a scan or incremental sync.
    public static func electrumBatchSize(
        fullScan: Bool,
        stopGap: UInt64,
        revealedScriptCount: Int,
        capability: ElectrumServerCapability,
        isRetryAttempt: Bool = false
    ) -> UInt64 {
        if isRetryAttempt {
            if fullScan {
                return max(10, min(stopGap, fallbackSafeBatchSize))
            }
            return max(1, min(UInt64(max(1, revealedScriptCount)), fallbackSafeBatchSize))
        }

        if fullScan {
            if stopGap <= 20 {
                switch capability {
                case .highThroughput:
                    return max(stopGap, highThroughputQuickScanBatchSize)
                case .rateLimited, .unknown:
                    // Keep Phase-1 quick scans conservative on ElectrumX/unknown servers
                    // so burst limits stay in the sub-100ms fast path.
                    return max(10, stopGap)
                }
            }
            switch capability {
            case .highThroughput:
                return min(max(stopGap + 4, defaultIncrementalMaxBatchSize), highThroughputFullScanBatchSize)
            case .rateLimited, .unknown:
                return min(max(stopGap, defaultIncrementalMaxBatchSize), defaultFullScanBatchSize)
            }
        }

        let maxBatch: UInt64 = (capability == .highThroughput)
            ? highThroughputFullScanBatchSize
            : defaultIncrementalMaxBatchSize
        let count = UInt64(max(1, revealedScriptCount))
        return min(count, maxBatch)
    }

    /// Computes the optimal `batch_size` for `bdk_electrum`'s `sync(...)` RPC (both windowed progressive
    /// waves and incremental/single-key syncs).
    ///
    /// Unlike `electrumBatchSize`, this NEVER clamps down to the request's script count: `bdk_electrum`
    /// only sends the scripts present in `SyncRequest` for `scripthash.get_history`, while reusing
    /// `batch_size` for `transaction.get`, `transaction.get_merkle`, and `block.header`. Clamping to
    /// `scriptCount` turns a 1-address WIF wallet or 10-script Wave 1 with 100 transactions into
    /// 30-300 sequential round trips instead of 3.
    public static func electrumSyncBatchSize(
        capability: ElectrumServerCapability,
        isRetryAttempt: Bool = false
    ) -> UInt64 {
        if isRetryAttempt {
            return fallbackSafeBatchSize
        }
        switch capability {
        case .highThroughput:
            return highThroughputSyncBatchSize
        case .rateLimited:
            // Stay within ElectrumX's unthrottled burst threshold (<= 20) to avoid ~1s cost sleeps.
            return fallbackSafeBatchSize
        case .unknown:
            return defaultIncrementalMaxBatchSize
        }
    }

    /// Decides whether a failed Electrum wave should latch the conservative retry batch cap (`20`)
    /// for all subsequent waves of the current scan.
    ///
    /// A failure on an already-cached TCP socket to a known high-throughput server (`Fulcrum`/`electrs`/`Frigate`)
    /// is typically an idle socket drop, so that wave retries once on a fresh socket without permanently
    /// downgrading every subsequent wave of the scan to 20 scripts. By contrast, a failure on a fresh socket
    /// or on an unknown/custom server with `batchSize > fallbackSafeBatchSize` latches the conservative cap.
    public static func shouldLatchRetryBatchCap(
        wasCachedSocket: Bool,
        capability: ElectrumServerCapability,
        usedElectrumBatchSize: UInt64
    ) -> Bool {
        guard usedElectrumBatchSize > fallbackSafeBatchSize else {
            return false
        }
        return !wasCachedSocket || capability != .highThroughput
    }

    private final class OneShotResume<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value?, Never>?
        private var completed = false
        private var bufferedValue: Value?

        func install(_ cont: CheckedContinuation<Value?, Never>) {
            lock.lock()
            if completed {
                let value = bufferedValue
                bufferedValue = nil
                lock.unlock()
                cont.resume(returning: value)
                return
            }
            continuation = cont
            lock.unlock()
        }

        func resolve(_ value: Value?) {
            lock.lock()
            guard !completed else {
                lock.unlock()
                return
            }
            completed = true
            let cont = continuation
            continuation = nil
            if cont == nil {
                bufferedValue = value
            }
            lock.unlock()
            cont?.resume(returning: value)
        }
    }

    /// Awaits an optional-returning task (such as a blocking Rust FFI prefetch) while guaranteeing
    /// immediate `nil` resumption on parent task cancellation instead of blocking until socket timeout.
    public static func awaitWithImmediateCancellation<T: Sendable>(
        _ task: Task<T?, Never>
    ) async -> T? {
        if Task.isCancelled {
            task.cancel()
            return nil
        }

        let box = OneShotResume<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.install(continuation)
                Task.detached(priority: .userInitiated) {
                    let result = await task.value
                    box.resolve(result)
                }
            }
        } onCancel: {
            task.cancel()
            box.resolve(nil)
        }
    }

    /// Computes Esplora HTTP concurrency based on scan mode and whether Tor is active.
    public static func esploraParallelRequests(
        fullScan: Bool,
        stopGap: UInt64,
        torEnabled: Bool
    ) -> UInt64 {
        if torEnabled {
            return fullScan ? 6 : 4
        }
        if fullScan {
            return stopGap <= 15 ? 10 : 16
        }
        return 10
    }

    /// True when the workload benefits substantially from routing to an unthrottled
    /// (`electrs`/`Frigate`/`Fulcrum`) Electrum server instead of a rate-limited `ElectrumX` node.
    /// When `preferFastActiveSync` will prune the query to a small active script subset (`<= 20`),
    /// returns `false` so low-latency peers answer immediately without waiting on the HT grace window.
    public static func shouldPreferHighThroughputServer(
        fullScan: Bool,
        revealedScriptCount: Int,
        activeScriptCount: Int? = nil,
        preferFastActiveSync: Bool = false,
        trigger: SyncTrigger = .userInitiated,
        lastFullRevealedSyncAt: Date? = nil,
        now: Date = Date()
    ) -> Bool {
        if fullScan {
            return true
        }
        if preferFastActiveSync,
           shouldUseFastActiveSync(
               trigger: trigger,
               totalRevealedScripts: revealedScriptCount,
               capability: .rateLimited,
               lastFullRevealedSyncAt: lastFullRevealedSyncAt,
               now: now
           )
        {
            let effectiveScripts = activeScriptCount ?? electrumXFastThresholdScripts
            return effectiveScripts > electrumXFastThresholdScripts
        }
        return revealedScriptCount > electrumXFastThresholdScripts
    }

    /// Decides whether an incremental sync should query only the active script subset
    /// (unused + UTXOs + unconfirmed/confirming + recent indices) instead of all revealed scripts.
    public static func shouldUseFastActiveSync(
        trigger: SyncTrigger,
        totalRevealedScripts: Int,
        capability: ElectrumServerCapability,
        lastFullRevealedSyncAt: Date?,
        now: Date = Date()
    ) -> Bool {
        // Explicit user refreshes always sweep every revealed script so reused old addresses update immediately.
        if trigger == .userInitiated {
            return false
        }
        guard totalRevealedScripts > 12 else {
            return false
        }

        // High-throughput servers handle up to 100 scripts in one single ~150ms batch,
        // so there is no need to skip historical scripts unless the wallet is very large.
        if capability == .highThroughput && totalRevealedScripts <= highThroughputFastThresholdScripts {
            return false
        }

        // On periodic background polls, run a full revealed-script sweep every 5 minutes
        // so historical address reuse is still detected automatically.
        if trigger == .automatic {
            if let lastFull = lastFullRevealedSyncAt {
                if now.timeIntervalSince(lastFull) >= fullRevealedSweepIntervalSeconds {
                    return false
                }
            } else {
                return false
            }
        }

        return true
    }

    /// Decides whether an idle or post-background Electrum TCP client should be proactively evicted
    /// to avoid stalling on a half-open mobile TCP socket until read timeout.
    public static func shouldEvictIdleElectrumSocket(
        lastUsedAt: Date?,
        backgroundDuration: TimeInterval? = nil,
        now: Date = Date()
    ) -> Bool {
        if let backgroundDuration, backgroundDuration >= backgroundSocketEvictionThresholdSeconds {
            return true
        }
        if let lastUsedAt, now.timeIntervalSince(lastUsedAt) >= idleElectrumSocketMaxAgeSeconds {
            return true
        }
        return false
    }

    /// Coalesces overlapping and back-to-back automatic sync triggers while preserving
    /// guaranteed execution for user refreshes, rescans, and post-broadcast confirmations.
    public static func coalescingDecision(
        trigger: SyncTrigger,
        fullScan: Bool,
        isSyncing: Bool,
        isFullScanning: Bool = false,
        lastSuccessfulSyncAt: Date?,
        now: Date = Date()
    ) -> CoalescingDecision {
        if isSyncing {
            if fullScan && !isFullScanning {
                return .queueFollowUp(fullScan: true)
            }
            switch trigger {
            case .postBroadcast, .userInitiated:
                return .queueFollowUp(fullScan: fullScan)
            case .automatic, .launch, .walletSwitch:
                return .skip
            }
        }

        if !fullScan,
           trigger == .automatic,
           let lastSuccessfulSyncAt,
           now.timeIntervalSince(lastSuccessfulSyncAt) < automaticSyncFreshnessSeconds
        {
            return .skip
        }

        return .start
    }
}
