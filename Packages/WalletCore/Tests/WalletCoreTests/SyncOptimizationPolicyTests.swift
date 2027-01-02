import XCTest
@testable import WalletCore

final class SyncOptimizationPolicyTests: XCTestCase {
    func testServerCapabilityClassification() {
        XCTAssertEqual(ElectrumServerCapability.classify(serverVersion: "electrs-esplora 0.4.1"), .highThroughput)
        XCTAssertEqual(ElectrumServerCapability.classify(serverVersion: "mempool-electrs 3.4.0-dev"), .highThroughput)
        XCTAssertEqual(ElectrumServerCapability.classify(serverVersion: "Frigate 1.6.1"), .highThroughput)
        XCTAssertEqual(ElectrumServerCapability.classify(serverVersion: "Fulcrum 2.1.4"), .highThroughput)
        XCTAssertEqual(ElectrumServerCapability.classify(serverVersion: "ElectrumX 2.0.1"), .rateLimited)
        XCTAssertEqual(ElectrumServerCapability.classify(serverVersion: "  electrumx 1.16 "), .rateLimited)
        XCTAssertEqual(ElectrumServerCapability.classify(serverVersion: ""), .unknown)
        XCTAssertEqual(ElectrumServerCapability.classify(serverVersion: "custom-server 1.0"), .unknown)
    }

    func testElectrumBatchSizeAdaptsToQuickScanDeepScanIncrementalAndRetry() {
        // Phase-1 quick scan (stopGap = 10): rate-limited/unknown stay conservative at 10,
        // while high-throughput uses 25 so active restored wallets finish Phase 1 in 2-3 RTTs.
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: 10,
                revealedScriptCount: 1,
                capability: .rateLimited
            ),
            10
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: 10,
                revealedScriptCount: 1,
                capability: .unknown
            ),
            10
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: 10,
                revealedScriptCount: 1,
                capability: .highThroughput
            ),
            25
        )

        // Phase-2 deep scan (stopGap = 101): high-throughput uses 105 (single RTT per keychain),
        // while rate-limited/unknown uses 101.
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: 101,
                revealedScriptCount: 1,
                capability: .highThroughput
            ),
            105
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: 101,
                revealedScriptCount: 1,
                capability: .rateLimited
            ),
            101
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: 101,
                revealedScriptCount: 1,
                capability: .unknown
            ),
            101
        )

        // Retry falls back to conservative 20-script cap in case a custom server rejects large batches.
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: 101,
                revealedScriptCount: 1,
                capability: .highThroughput,
                isRetryAttempt: true
            ),
            20
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: 101,
                revealedScriptCount: 1,
                capability: .unknown,
                isRetryAttempt: true
            ),
            20
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: 10,
                revealedScriptCount: 1,
                capability: .highThroughput,
                isRetryAttempt: true
            ),
            10
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: false,
                stopGap: 101,
                revealedScriptCount: 80,
                capability: .unknown,
                isRetryAttempt: true
            ),
            20
        )

        // Incremental sync sizes to the revealed script count, capped by capability.
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: false,
                stopGap: 101,
                revealedScriptCount: 1,
                capability: .rateLimited
            ),
            1
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: false,
                stopGap: 101,
                revealedScriptCount: 80,
                capability: .highThroughput
            ),
            80
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: false,
                stopGap: 101,
                revealedScriptCount: 80,
                capability: .rateLimited
            ),
            50
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumBatchSize(
                fullScan: false,
                stopGap: 101,
                revealedScriptCount: 0,
                capability: .highThroughput
            ),
            1
        )
    }

    func testEsploraParallelRequestsRespectTorAndScanSize() {
        XCTAssertEqual(SyncOptimizationPolicy.esploraParallelRequests(fullScan: true, stopGap: 10, torEnabled: false), 10)
        XCTAssertEqual(SyncOptimizationPolicy.esploraParallelRequests(fullScan: true, stopGap: 101, torEnabled: false), 16)
        XCTAssertEqual(SyncOptimizationPolicy.esploraParallelRequests(fullScan: false, stopGap: 101, torEnabled: false), 10)
        XCTAssertEqual(SyncOptimizationPolicy.esploraParallelRequests(fullScan: true, stopGap: 101, torEnabled: true), 6)
        XCTAssertEqual(SyncOptimizationPolicy.esploraParallelRequests(fullScan: false, stopGap: 101, torEnabled: true), 4)
    }

    func testShouldPreferHighThroughputServer() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        XCTAssertTrue(SyncOptimizationPolicy.shouldPreferHighThroughputServer(fullScan: true, revealedScriptCount: 1))
        XCTAssertFalse(SyncOptimizationPolicy.shouldPreferHighThroughputServer(fullScan: false, revealedScriptCount: 1))
        XCTAssertFalse(SyncOptimizationPolicy.shouldPreferHighThroughputServer(fullScan: false, revealedScriptCount: 20))
        XCTAssertTrue(SyncOptimizationPolicy.shouldPreferHighThroughputServer(fullScan: false, revealedScriptCount: 21))

        // Fast active sync on a wallet with 202+ revealed scripts but a small active subset (~10 scripts)
        // must NOT wait 400ms for a high-throughput server on launch, walletSwitch, postBroadcast, or recent automatic polls.
        for trigger in [SyncTrigger.launch, .walletSwitch, .postBroadcast] {
            XCTAssertFalse(
                SyncOptimizationPolicy.shouldPreferHighThroughputServer(
                    fullScan: false,
                    revealedScriptCount: 220,
                    activeScriptCount: 10,
                    preferFastActiveSync: true,
                    trigger: trigger,
                    lastFullRevealedSyncAt: nil,
                    now: now
                ),
                "Fast active sync for \(trigger) with 10 active scripts must route to fastest peer"
            )
        }
        XCTAssertFalse(
            SyncOptimizationPolicy.shouldPreferHighThroughputServer(
                fullScan: false,
                revealedScriptCount: 220,
                activeScriptCount: 12,
                preferFastActiveSync: true,
                trigger: .automatic,
                lastFullRevealedSyncAt: now.addingTimeInterval(-60),
                now: now
            )
        )

        // When even the active subset exceeds 20 scripts (e.g. 30 UTXO addresses), prefer high-throughput.
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldPreferHighThroughputServer(
                fullScan: false,
                revealedScriptCount: 220,
                activeScriptCount: 30,
                preferFastActiveSync: true,
                trigger: .launch,
                lastFullRevealedSyncAt: now,
                now: now
            )
        )

        // Explicit user refresh or periodic 5-minute full revealed sweep MUST still prefer high-throughput.
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldPreferHighThroughputServer(
                fullScan: false,
                revealedScriptCount: 220,
                activeScriptCount: 10,
                preferFastActiveSync: true,
                trigger: .userInitiated,
                lastFullRevealedSyncAt: now,
                now: now
            )
        )
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldPreferHighThroughputServer(
                fullScan: false,
                revealedScriptCount: 220,
                activeScriptCount: 10,
                preferFastActiveSync: true,
                trigger: .automatic,
                lastFullRevealedSyncAt: now.addingTimeInterval(-300),
                now: now
            )
        )
    }

    func testPendingFollowUpPreservesTriggerPriorityWithoutForcingUserInitiated() {
        var followUp = SyncOptimizationPolicy.PendingFollowUp(fullScan: false, trigger: .automatic)
        XCTAssertEqual(followUp.trigger, .automatic)
        XCTAssertFalse(followUp.fullScan)

        // Merging a `.userInitiated` refresh upgrades `.automatic` to `.userInitiated`.
        followUp.merge(fullScan: true, trigger: .userInitiated)
        XCTAssertEqual(followUp, .init(fullScan: true, trigger: .userInitiated))

        // Merging `.automatic` after `.userInitiated` never downgrades `.userInitiated`.
        followUp.merge(fullScan: false, trigger: .automatic)
        XCTAssertEqual(followUp, .init(fullScan: true, trigger: .userInitiated))
    }

    func testPendingFollowUpNeverDowngradesPostBroadcastToUserInitiatedOrAutomatic() {
        // Queued `.postBroadcast` must stay `.postBroadcast` when `.automatic` or `.userInitiated` merges in
        // so a privacy-critical Tor-routed post-broadcast sync is never silently downgraded to clearnet.
        var fromPostBroadcast = SyncOptimizationPolicy.PendingFollowUp(fullScan: false, trigger: .postBroadcast)
        fromPostBroadcast.merge(fullScan: true, trigger: .automatic)
        XCTAssertEqual(fromPostBroadcast, .init(fullScan: true, trigger: .postBroadcast))

        fromPostBroadcast.merge(fullScan: false, trigger: .userInitiated)
        XCTAssertEqual(fromPostBroadcast, .init(fullScan: true, trigger: .postBroadcast))

        // Conversely, merging `.postBroadcast` into a queued `.userInitiated` upgrades to `.postBroadcast`.
        var fromUserInitiated = SyncOptimizationPolicy.PendingFollowUp(fullScan: false, trigger: .userInitiated)
        fromUserInitiated.merge(fullScan: false, trigger: .postBroadcast)
        XCTAssertEqual(fromUserInitiated, .init(fullScan: false, trigger: .postBroadcast))

        XCTAssertEqual(SyncOptimizationPolicy.higherPriorityTrigger(.postBroadcast, .userInitiated), .postBroadcast)
        XCTAssertEqual(SyncOptimizationPolicy.higherPriorityTrigger(.userInitiated, .postBroadcast), .postBroadcast)
    }

    func testEsploraFallbackProbeDelayRespectsTorMode() {
        XCTAssertEqual(SyncOptimizationPolicy.esploraFallbackProbeDelayMilliseconds(torEnabled: false), 350)
        XCTAssertEqual(SyncOptimizationPolicy.esploraFallbackProbeDelayMilliseconds(torEnabled: true), 3500)
    }

    func testAutoRouteTimeoutsAndTorPresetFiltering() {
        XCTAssertEqual(SyncOptimizationPolicy.autoRouteProbeTimeoutSeconds(torEnabled: false), 6)
        XCTAssertEqual(SyncOptimizationPolicy.autoRouteHardDeadlineSeconds(torEnabled: false), 8)
        XCTAssertEqual(SyncOptimizationPolicy.autoRouteProbeTimeoutSeconds(torEnabled: true), 15)
        XCTAssertEqual(SyncOptimizationPolicy.autoRouteHardDeadlineSeconds(torEnabled: true), 18)

        let mainnetPresets = AppNetwork.mainnet.esploraPresets
        let directFiltered = SyncOptimizationPolicy.filteredAutoRoutePresets(mainnetPresets, torEnabled: false)
        XCTAssertEqual(directFiltered, mainnetPresets)

        let torFiltered = SyncOptimizationPolicy.filteredAutoRoutePresets(mainnetPresets, torEnabled: true)
        XCTAssertFalse(torFiltered.contains { $0.url.lowercased().contains("electrum.acinq.co") })
        XCTAssertTrue(torFiltered.contains { $0.url.lowercased().contains("electrum.blockstream.info") })
        XCTAssertTrue(torFiltered.contains { $0.transport == .esplora })

        // Never return empty if a filtered preset were the sole option.
        let onlyAcinq = mainnetPresets.filter { $0.url.lowercased().contains("electrum.acinq.co") }
        XCTAssertEqual(SyncOptimizationPolicy.filteredAutoRoutePresets(onlyAcinq, torEnabled: true), onlyAcinq)
    }

    func testFastActiveSyncPolicyBalancesSpeedAndReusedAddressDetection() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // Manual user refresh ALWAYS sweeps every revealed script.
        XCTAssertFalse(
            SyncOptimizationPolicy.shouldUseFastActiveSync(
                trigger: .userInitiated,
                totalRevealedScripts: 250,
                capability: .rateLimited,
                lastFullRevealedSyncAt: now,
                now: now
            )
        )

        // Small wallets (<= 12 scripts) never need active-set pruning.
        XCTAssertFalse(
            SyncOptimizationPolicy.shouldUseFastActiveSync(
                trigger: .launch,
                totalRevealedScripts: 12,
                capability: .rateLimited,
                lastFullRevealedSyncAt: now,
                now: now
            )
        )

        // High-throughput servers handle up to 100 scripts in one fast RTT -> sweep all revealed!
        XCTAssertFalse(
            SyncOptimizationPolicy.shouldUseFastActiveSync(
                trigger: .launch,
                totalRevealedScripts: 80,
                capability: .highThroughput,
                lastFullRevealedSyncAt: now,
                now: now
            )
        )
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldUseFastActiveSync(
                trigger: .launch,
                totalRevealedScripts: 120,
                capability: .highThroughput,
                lastFullRevealedSyncAt: now,
                now: now
            )
        )

        // Rate-limited (ElectrumX) uses fast active sync on launch and recent automatic polls,
        // then performs a full revealed sweep once 5 minutes have elapsed.
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldUseFastActiveSync(
                trigger: .launch,
                totalRevealedScripts: 50,
                capability: .rateLimited,
                lastFullRevealedSyncAt: now,
                now: now
            )
        )
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldUseFastActiveSync(
                trigger: .automatic,
                totalRevealedScripts: 50,
                capability: .rateLimited,
                lastFullRevealedSyncAt: now.addingTimeInterval(-60),
                now: now
            )
        )
        XCTAssertFalse(
            SyncOptimizationPolicy.shouldUseFastActiveSync(
                trigger: .automatic,
                totalRevealedScripts: 50,
                capability: .rateLimited,
                lastFullRevealedSyncAt: now.addingTimeInterval(-300),
                now: now
            )
        )
        XCTAssertFalse(
            SyncOptimizationPolicy.shouldUseFastActiveSync(
                trigger: .automatic,
                totalRevealedScripts: 50,
                capability: .rateLimited,
                lastFullRevealedSyncAt: nil,
                now: now
            )
        )
    }

    func testCoalescingPreventsDuplicateLaunchAndForegroundSyncs() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // Automatic triggers while a sync is already running are skipped, not stacked.
        XCTAssertEqual(
            SyncOptimizationPolicy.coalescingDecision(
                trigger: .automatic,
                fullScan: false,
                isSyncing: true,
                lastSuccessfulSyncAt: nil,
                now: now
            ),
            .skip
        )

        // Automatic triggers within 8s of a successful sync are skipped.
        XCTAssertEqual(
            SyncOptimizationPolicy.coalescingDecision(
                trigger: .automatic,
                fullScan: false,
                isSyncing: false,
                lastSuccessfulSyncAt: now.addingTimeInterval(-3),
                now: now
            ),
            .skip
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.coalescingDecision(
                trigger: .automatic,
                fullScan: false,
                isSyncing: false,
                lastSuccessfulSyncAt: now.addingTimeInterval(-8),
                now: now
            ),
            .start
        )

        // User-initiated and post-broadcast syncs are NEVER throttled and ALWAYS queue if busy.
        XCTAssertEqual(
            SyncOptimizationPolicy.coalescingDecision(
                trigger: .userInitiated,
                fullScan: false,
                isSyncing: false,
                lastSuccessfulSyncAt: now.addingTimeInterval(-1),
                now: now
            ),
            .start
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.coalescingDecision(
                trigger: .postBroadcast,
                fullScan: false,
                isSyncing: true,
                lastSuccessfulSyncAt: now.addingTimeInterval(-1),
                now: now
            ),
            .queueFollowUp(fullScan: false)
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.coalescingDecision(
                trigger: .userInitiated,
                fullScan: true,
                isSyncing: true,
                isFullScanning: false,
                lastSuccessfulSyncAt: now.addingTimeInterval(-1),
                now: now
            ),
            .queueFollowUp(fullScan: true)
        )

        // When a full scan is ALREADY in flight (e.g. initial restore), automatic foreground/unlock
        // triggers whose `shouldFullScan` is still true MUST NOT queue a duplicate back-to-back full scan.
        XCTAssertEqual(
            SyncOptimizationPolicy.coalescingDecision(
                trigger: .automatic,
                fullScan: true,
                isSyncing: true,
                isFullScanning: true,
                lastSuccessfulSyncAt: nil,
                now: now
            ),
            .skip
        )
        // But an incremental sync running when a full scan is needed DOES upgrade to a follow-up full scan.
        XCTAssertEqual(
            SyncOptimizationPolicy.coalescingDecision(
                trigger: .automatic,
                fullScan: true,
                isSyncing: true,
                isFullScanning: false,
                lastSuccessfulSyncAt: nil,
                now: now
            ),
            .queueFollowUp(fullScan: true)
        )
        // And an explicit user rescan while a full scan is running still queues.
        XCTAssertEqual(
            SyncOptimizationPolicy.coalescingDecision(
                trigger: .userInitiated,
                fullScan: true,
                isSyncing: true,
                isFullScanning: true,
                lastSuccessfulSyncAt: nil,
                now: now
            ),
            .queueFollowUp(fullScan: true)
        )
    }

    func testIdleAndPostBackgroundSocketEviction() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        XCTAssertFalse(
            SyncOptimizationPolicy.shouldEvictIdleElectrumSocket(
                lastUsedAt: now.addingTimeInterval(-20),
                backgroundDuration: 5,
                now: now
            )
        )
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldEvictIdleElectrumSocket(
                lastUsedAt: now.addingTimeInterval(-45),
                backgroundDuration: nil,
                now: now
            )
        )
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldEvictIdleElectrumSocket(
                lastUsedAt: now.addingTimeInterval(-5),
                backgroundDuration: 12,
                now: now
            )
        )
    }

    func testPersistedAutoRouteHintSelectionAndExpiry() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let hint = PersistedAutoRouteHint(
            fastestURL: "ssl://electrum.acinq.co:50002",
            fastestHighThroughputURL: "ssl://electrum.blockstream.info:50002",
            updatedAt: now.addingTimeInterval(-3600)
        )
        XCTAssertTrue(hint.isFresh(now: now))
        XCTAssertEqual(hint.preferredURL(preferHighThroughput: false), "ssl://electrum.acinq.co:50002")
        XCTAssertEqual(hint.preferredURL(preferHighThroughput: true), "ssl://electrum.blockstream.info:50002")

        let stale = PersistedAutoRouteHint(
            fastestURL: "ssl://electrum.acinq.co:50002",
            fastestHighThroughputURL: nil,
            updatedAt: now.addingTimeInterval(-25 * 60 * 60)
        )
        XCTAssertFalse(stale.isFresh(now: now))
        XCTAssertEqual(stale.preferredURL(preferHighThroughput: true), "ssl://electrum.acinq.co:50002")
    }

    func testElectrumSyncBatchSizePreventsTxBatchStarvationAndElectrumXThrottling() {
        // High-throughput Fulcrum/electrs/Frigate always get 150-item tx/merkle/header batches even for 1-script syncs.
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumSyncBatchSize(capability: .highThroughput),
            SyncOptimizationPolicy.highThroughputSyncBatchSize
        )
        XCTAssertEqual(SyncOptimizationPolicy.electrumSyncBatchSize(capability: .highThroughput), 150)

        // Rate-limited ElectrumX stays strictly at <= 20 so it never triggers ~1s cost-sleep throttling.
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumSyncBatchSize(capability: .rateLimited),
            SyncOptimizationPolicy.fallbackSafeBatchSize
        )
        XCTAssertEqual(SyncOptimizationPolicy.electrumSyncBatchSize(capability: .rateLimited), 20)

        // Unknown servers use 50 (never starved down to 1 on WIF wallets).
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumSyncBatchSize(capability: .unknown),
            SyncOptimizationPolicy.defaultIncrementalMaxBatchSize
        )

        // Retry always falls back to conservative 20.
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumSyncBatchSize(capability: .highThroughput, isRetryAttempt: true),
            20
        )
        XCTAssertEqual(
            SyncOptimizationPolicy.electrumSyncBatchSize(capability: .unknown, isRetryAttempt: true),
            20
        )
    }

    func testShouldLatchRetryBatchCapDoesNotDowngradeHighThroughputOnCachedSocketDrop() {
        // Stale cached TCP socket on a known Fulcrum/electrs server must NOT permanently latch 20-script cap.
        XCTAssertFalse(
            SyncOptimizationPolicy.shouldLatchRetryBatchCap(
                wasCachedSocket: true,
                capability: .highThroughput,
                usedElectrumBatchSize: 150
            )
        )

        // Fresh socket failing on batchSize > 20 DOES latch the conservative retry cap.
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldLatchRetryBatchCap(
                wasCachedSocket: false,
                capability: .highThroughput,
                usedElectrumBatchSize: 150
            )
        )

        // Unknown/custom server failing on batchSize > 20 latches even if socket was cached.
        XCTAssertTrue(
            SyncOptimizationPolicy.shouldLatchRetryBatchCap(
                wasCachedSocket: true,
                capability: .unknown,
                usedElectrumBatchSize: 50
            )
        )

        // Already at or below fallbackSafeBatchSize (20) never needs latching.
        XCTAssertFalse(
            SyncOptimizationPolicy.shouldLatchRetryBatchCap(
                wasCachedSocket: false,
                capability: .unknown,
                usedElectrumBatchSize: 20
            )
        )
    }

    func testAwaitWithImmediateCancellationUnblocksImmediatelyOnBlockingTask() async {
        // 1. Normal completion returns the task's value cleanly.
        let fastTask = Task<Int?, Never> {
            try? await Task.sleep(nanoseconds: 10_000_000)
            return 42
        }
        let fastResult = await SyncOptimizationPolicy.awaitWithImmediateCancellation(fastTask)
        XCTAssertEqual(fastResult, 42)

        // 2. Non-cooperative blocking task (simulating blocking Rust FFI inside withCheckedContinuation)
        //    must unblock the parent await in milliseconds on cancellation instead of hanging 5 seconds.
        let semaphore = DispatchSemaphore(value: 0)
        let blockingTask = Task.detached(priority: .userInitiated) { () -> Int? in
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    _ = semaphore.wait(timeout: .now() + .seconds(5))
                    continuation.resume(returning: 99)
                }
            }
        }
        defer { semaphore.signal() }

        let start = Date()
        let parent = Task<Int?, Never> {
            await SyncOptimizationPolicy.awaitWithImmediateCancellation(blockingTask)
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        parent.cancel()
        let cancelledResult = await parent.value
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertNil(cancelledResult, "Cancelled parent must immediately receive nil")
        XCTAssertLessThan(elapsed, 0.5, "Cancellation must not hang waiting on blocking FFI (took \(elapsed)s)")

        // Release the background worker and confirm late resolution is a safe no-op (no double-resume crash).
        semaphore.signal()
        _ = await blockingTask.value
    }
}
