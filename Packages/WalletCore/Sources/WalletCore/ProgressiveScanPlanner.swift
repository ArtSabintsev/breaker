import Foundation

/// Lightweight scan progress telemetry emitted alongside progressive sync snapshots.
public struct WalletSyncProgress: Equatable, Sendable {
    /// Total script pubkeys scanned so far in this sync invocation.
    public let scannedScripts: Int
    /// Total scripts planned when known (incremental sync), or `nil` when open-ended (full scan).
    public let totalScripts: Int?
    /// Cumulative number of transactions currently known to the wallet.
    public let discoveredTransactions: Int
    /// Number of newly discovered or updated transactions in this wave.
    public let newTransactionsInWave: Int

    public init(
        scannedScripts: Int,
        totalScripts: Int?,
        discoveredTransactions: Int,
        newTransactionsInWave: Int
    ) {
        self.scannedScripts = scannedScripts
        self.totalScripts = totalScripts
        self.discoveredTransactions = discoveredTransactions
        self.newTransactionsInWave = newTransactionsInWave
    }
}

/// Deterministic adaptive window planner and per-keychain stop-gap tracker for progressive HD full scans.
///
/// Key invariants:
/// - Never scans overlapping indices across waves (strictly contiguous, non-overlapping progression).
/// - Starts with a tiny Wave 1 (`5` external + `5` internal = `10` scripts) for sub-second first paint.
/// - Stays in compact streaming waves while transactions are being discovered, then widens during
///   empty gap tails (`deepScanning`) so empty wallets finish in ~4 RTTs with zero over-scanning.
/// - Tracks `consecutiveEmpty` independently per keychain and stops each keychain only once both
///   `consecutiveEmpty >= stopGap` and `cursor >= minCoverage`.
/// - Preserves cursor/gap state cleanly across mid-scan retries and candidate server failover.
public struct ProgressiveFullScanPlanner: Equatable, Sendable {
    public struct Wave: Equatable, Sendable {
        public let externalIndices: [UInt32]
        public let internalIndices: [UInt32]
        public let isDeepScan: Bool

        public var scriptCount: Int {
            externalIndices.count + internalIndices.count
        }

        public init(externalIndices: [UInt32], internalIndices: [UInt32], isDeepScan: Bool) {
            self.externalIndices = externalIndices
            self.internalIndices = internalIndices
            self.isDeepScan = isDeepScan
        }
    }

    public static let firstWavePerKeychain: UInt32 = 5
    /// First wave per keychain on unthrottled high-throughput Electrum servers (`Fulcrum`/`electrs`/`Frigate`).
    /// Scanning 10+10=20 scripts has virtually identical RTT (~25-45ms on Fulcrum) to 5+5 while doubling
    /// immediate first-paint address coverage and immediately satisfying `deepScanEmptyThreshold` when empty.
    public static let highThroughputFirstWavePerKeychain: UInt32 = 10
    /// Minimum stop gap for launching a concurrent speculative Wave-1 tail (`10..<stopGap`) in parallel with Wave 0.
    public static let speculativeTailMinStopGap: UInt32 = 30
    public static let deepScanEmptyThreshold: UInt32 = 10

    public let stopGap: UInt32
    public let minExternalCoverage: UInt32
    public let minInternalCoverage: UInt32

    public private(set) var externalCursor: UInt32 = 0
    public private(set) var internalCursor: UInt32 = 0
    public private(set) var consecutiveEmptyExternal: UInt32 = 0
    public private(set) var consecutiveEmptyInternal: UInt32 = 0
    public private(set) var scannedScripts: Int = 0
    public private(set) var waveIndex: Int = 0

    public init(
        stopGap: UInt64,
        minExternalCoverage: UInt32 = 0,
        minInternalCoverage: UInt32 = 0
    ) {
        let clampedGap = max(1, min(stopGap, UInt64(UInt32.max - 1)))
        self.stopGap = UInt32(clampedGap)
        self.minExternalCoverage = minExternalCoverage
        self.minInternalCoverage = minInternalCoverage
    }

    public var isExternalComplete: Bool {
        consecutiveEmptyExternal >= stopGap && externalCursor >= minExternalCoverage
    }

    public var isInternalComplete: Bool {
        consecutiveEmptyInternal >= stopGap && internalCursor >= minInternalCoverage
    }

    public var isComplete: Bool {
        isExternalComplete && isInternalComplete
    }

    /// True once at least one wave has completed and every still-active keychain has seen
    /// at least `min(stopGap, 10)` consecutive empty scripts.
    public var isInDeepScanPhase: Bool {
        guard waveIndex > 0, !isComplete else { return false }
        let threshold = min(stopGap, Self.deepScanEmptyThreshold)
        let extDeep = isExternalComplete || consecutiveEmptyExternal >= threshold
        let intDeep = isInternalComplete || consecutiveEmptyInternal >= threshold
        return extDeep && intDeep
    }

    /// Computes the next non-overlapping wave of derivation indices to scan, or `nil` when complete.
    public func nextWave(
        transport: ServerTransport,
        capability: ElectrumServerCapability,
        torEnabled: Bool,
        isRetryAttempt: Bool = false
    ) -> Wave? {
        guard !isComplete else { return nil }

        let needExt = !isExternalComplete
        let needInt = !isInternalComplete
        let activeKeychains: UInt32 = (needExt ? 1 : 0) + (needInt ? 1 : 0)
        let deep = isInDeepScanPhase

        let totalBudget = waveScriptBudget(
            transport: transport,
            capability: capability,
            torEnabled: torEnabled,
            isDeepScan: deep,
            isRetryAttempt: isRetryAttempt
        )
        let perKeychainBudget = max(1, totalBudget / max(1, activeKeychains))

        let extIndices: [UInt32]
        if needExt {
            let remainingGap = stopGap > consecutiveEmptyExternal ? (stopGap - consecutiveEmptyExternal) : 0
            let remainingCov = minExternalCoverage > externalCursor ? (minExternalCoverage - externalCursor) : 0
            let needed = max(remainingGap, remainingCov)
            let count = min(perKeychainBudget, needed)
            extIndices = makeRange(start: externalCursor, count: count)
        } else {
            extIndices = []
        }

        let intIndices: [UInt32]
        if needInt {
            let remainingGap = stopGap > consecutiveEmptyInternal ? (stopGap - consecutiveEmptyInternal) : 0
            let remainingCov = minInternalCoverage > internalCursor ? (minInternalCoverage - internalCursor) : 0
            let needed = max(remainingGap, remainingCov)
            let count = min(perKeychainBudget, needed)
            intIndices = makeRange(start: internalCursor, count: count)
        } else {
            intIndices = []
        }

        guard !extIndices.isEmpty || !intIndices.isEmpty else { return nil }
        return Wave(externalIndices: extIndices, internalIndices: intIndices, isDeepScan: deep)
    }

    /// Returns the mathematically guaranteed non-overlapping tail wave (`10..<stopGap` on both keychains)
    /// that can be speculatively fetched in parallel with Wave 0 on direct high-throughput Electrum servers.
    ///
    /// Because every `stopGap` full scan must inspect indices `0..<stopGap` on both keychains regardless of
    /// whether Wave 0 (`0..<10`) finds transactions, fetching `10..<stopGap` concurrently on a second socket
    /// to the same server eliminates the sequential tail wait with zero over-scanning and zero extra privacy exposure.
    public func speculativeInitialTailWave(
        transport: ServerTransport,
        capability: ElectrumServerCapability,
        torEnabled: Bool
    ) -> Wave? {
        guard waveIndex == 0,
              externalCursor == 0,
              internalCursor == 0,
              !torEnabled,
              transport == .electrum,
              capability == .highThroughput,
              stopGap >= Self.speculativeTailMinStopGap,
              stopGap > Self.highThroughputFirstWavePerKeychain
        else {
            return nil
        }
        let start = Self.highThroughputFirstWavePerKeychain
        let count = stopGap - start
        let indices = makeRange(start: start, count: count)
        guard !indices.isEmpty else { return nil }
        return Wave(externalIndices: indices, internalIndices: indices, isDeepScan: true)
    }

    /// Advances cursors and updates per-keychain stop-gap counters after a wave succeeds.
    ///
    /// - Parameters:
    ///   - wave: The completed wave previously returned by `nextWave(...)`.
    ///   - highestUsedExternalIndex: Highest external index within `wave.externalIndices` that had
    ///     at least one transaction/output, or `nil` if none in this wave were used.
    ///   - highestUsedInternalIndex: Highest internal index within `wave.internalIndices` that had
    ///     at least one transaction/output, or `nil` if none in this wave were used.
    public mutating func recordCompletedWave(
        _ wave: Wave,
        highestUsedExternalIndex: UInt32?,
        highestUsedInternalIndex: UInt32?
    ) {
        if let first = wave.externalIndices.first, let last = wave.externalIndices.last {
            let count = UInt32(wave.externalIndices.count)
            if let used = highestUsedExternalIndex, used >= first, used <= last {
                consecutiveEmptyExternal = last - used
            } else {
                consecutiveEmptyExternal = saturatingAdd(consecutiveEmptyExternal, count)
            }
            let nextCursor = saturatingAdd(last, 1)
            externalCursor = max(externalCursor, nextCursor)
        }

        if let first = wave.internalIndices.first, let last = wave.internalIndices.last {
            let count = UInt32(wave.internalIndices.count)
            if let used = highestUsedInternalIndex, used >= first, used <= last {
                consecutiveEmptyInternal = last - used
            } else {
                consecutiveEmptyInternal = saturatingAdd(consecutiveEmptyInternal, count)
            }
            let nextCursor = saturatingAdd(last, 1)
            internalCursor = max(internalCursor, nextCursor)
        }

        scannedScripts += wave.scriptCount
        waveIndex += 1
    }

    private func waveScriptBudget(
        transport: ServerTransport,
        capability: ElectrumServerCapability,
        torEnabled: Bool,
        isDeepScan: Bool,
        isRetryAttempt: Bool
    ) -> UInt32 {
        if isRetryAttempt {
            return UInt32(SyncOptimizationPolicy.fallbackSafeBatchSize)
        }
        if waveIndex == 0 {
            if transport == .electrum && capability == .highThroughput {
                return Self.highThroughputFirstWavePerKeychain * 2
            }
            return Self.firstWavePerKeychain * 2
        }
        switch transport {
        case .esplora:
            if torEnabled {
                return isDeepScan ? 20 : 10
            }
            return isDeepScan ? 48 : 24
        case .electrum:
            switch capability {
            case .highThroughput:
                if isDeepScan {
                    // Fulcrum/electrs/Frigate pipeline 182-202 scripthashes in ~15 KB over one
                    // already-open TCP/SOCKS5 stream, finishing the gap tail in 1 RTT even over Tor.
                    return torEnabled ? 182 : 202
                }
                if torEnabled {
                    return waveIndex == 1 ? 60 : 100
                }
                // Geometric ramp during active discovery: fast visible streaming without 10+ tiny waves.
                return waveIndex == 1 ? 60 : 120
            case .rateLimited, .unknown:
                // Keep every ElectrumX wave within the fast <=20-script unthrottled burst threshold.
                return torEnabled ? (isDeepScan ? 20 : 10) : 20
            }
        }
    }

    private func makeRange(start: UInt32, count: UInt32) -> [UInt32] {
        guard count > 0 else { return [] }
        let maxAvailable = UInt32.max - start
        let safeCount = min(count, maxAvailable)
        guard safeCount > 0 else { return [] }
        return Array(start..<(start + safeCount))
    }

    private func saturatingAdd(_ lhs: UInt32, _ rhs: UInt32) -> UInt32 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt32.max : sum
    }
}

/// Deterministic chunk planner for progressive incremental syncs over large revealed script sets.
///
/// Orders active/recent indices first so new activity streams in Wave 1, then sweeps remaining
/// revealed indices in descending order (newest addresses first) without duplicates or omissions.
public enum ProgressiveIncrementalSyncPlanner {
    public struct Chunk: Equatable, Sendable {
        public let externalIndices: [UInt32]
        public let internalIndices: [UInt32]

        public var scriptCount: Int {
            externalIndices.count + internalIndices.count
        }

        public init(externalIndices: [UInt32], internalIndices: [UInt32]) {
            self.externalIndices = externalIndices
            self.internalIndices = internalIndices
        }
    }

    /// Maximum total revealed scripts synced in a single non-chunked RPC without progressive splitting.
    public static let singleShotScriptThreshold: Int = 20

    /// Returns an ordered list of non-overlapping chunks covering `0..<nextExternalIndex` and
    /// `0..<nextInternalIndex`, or `nil` when the sync should stay single-shot (small script set
    /// or unconfirmed transactions present requiring monolithic mempool eviction tracking).
    public static func planChunks(
        nextExternalIndex: UInt32,
        nextInternalIndex: UInt32,
        priorityExternalIndices: [UInt32],
        priorityInternalIndices: [UInt32],
        transport: ServerTransport,
        capability: ElectrumServerCapability,
        torEnabled: Bool,
        hasUnconfirmedTransactions: Bool,
        isRetryAttempt: Bool = false
    ) -> [Chunk]? {
        let totalRevealed = Int(nextExternalIndex) + Int(nextInternalIndex)
        guard !hasUnconfirmedTransactions, totalRevealed > singleShotScriptThreshold else {
            return nil
        }

        let maxChunkSize = chunkScriptBudget(
            transport: transport,
            capability: capability,
            torEnabled: torEnabled,
            isRetryAttempt: isRetryAttempt
        )

        var seenExternal = Set<UInt32>()
        var seenInternal = Set<UInt32>()

        var orderedItems: [(isExternal: Bool, index: UInt32)] = []
        orderedItems.reserveCapacity(totalRevealed)

        // 1. Priority (active/recent) indices first, descending (newest first).
        for idx in priorityExternalIndices.sorted(by: >) where idx < nextExternalIndex {
            if seenExternal.insert(idx).inserted {
                orderedItems.append((true, idx))
            }
        }
        for idx in priorityInternalIndices.sorted(by: >) where idx < nextInternalIndex {
            if seenInternal.insert(idx).inserted {
                orderedItems.append((false, idx))
            }
        }

        // 2. Remaining revealed indices, interleaved newest-first across both keychains.
        let remainingExt = (0..<nextExternalIndex).reversed().filter { !seenExternal.contains($0) }
        let remainingInt = (0..<nextInternalIndex).reversed().filter { !seenInternal.contains($0) }
        var extPos = 0
        var intPos = 0
        while extPos < remainingExt.count || intPos < remainingInt.count {
            if extPos < remainingExt.count {
                orderedItems.append((true, remainingExt[extPos]))
                extPos += 1
            }
            if intPos < remainingInt.count {
                orderedItems.append((false, remainingInt[intPos]))
                intPos += 1
            }
        }

        guard orderedItems.count > singleShotScriptThreshold else {
            return nil
        }

        var chunks: [Chunk] = []
        var offset = 0
        while offset < orderedItems.count {
            let end = min(orderedItems.count, offset + maxChunkSize)
            var ext: [UInt32] = []
            var int: [UInt32] = []
            for item in orderedItems[offset..<end] {
                if item.isExternal {
                    ext.append(item.index)
                } else {
                    int.append(item.index)
                }
            }
            ext.sort()
            int.sort()
            chunks.append(Chunk(externalIndices: ext, internalIndices: int))
            offset = end
        }

        return chunks.count > 1 ? chunks : nil
    }

    private static func chunkScriptBudget(
        transport: ServerTransport,
        capability: ElectrumServerCapability,
        torEnabled: Bool,
        isRetryAttempt: Bool
    ) -> Int {
        if isRetryAttempt {
            return Int(SyncOptimizationPolicy.fallbackSafeBatchSize)
        }
        switch transport {
        case .esplora:
            return torEnabled ? 16 : 32
        case .electrum:
            switch capability {
            case .highThroughput:
                // Fulcrum/electrs pipeline 120-150 scripthashes in one fast RTT without extra headers.subscribe overhead.
                return torEnabled ? 120 : 150
            case .rateLimited, .unknown:
                return torEnabled ? 16 : 20
            }
        }
    }
}
