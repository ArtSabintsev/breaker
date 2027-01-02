import XCTest
@testable import WalletCore

final class ProgressiveScanPlannerTests: XCTestCase {
    func testEmptyWalletHighThroughputElectrumCompletesIn2WavesWithExactStopGap() {
        var planner = ProgressiveFullScanPlanner(stopGap: 101, minExternalCoverage: 1, minInternalCoverage: 0)
        var waves: [ProgressiveFullScanPlanner.Wave] = []

        while let wave = planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false) {
            waves.append(wave)
            planner.recordCompletedWave(wave, highestUsedExternalIndex: nil, highestUsedInternalIndex: nil)
        }

        XCTAssertTrue(planner.isComplete)
        XCTAssertEqual(waves.count, 2, "Expected 2 non-overlapping waves (10+10, 91+91) on Fulcrum/electrs")
        XCTAssertEqual(waves[0].externalIndices, Array(0..<10))
        XCTAssertEqual(waves[0].internalIndices, Array(0..<10))
        XCTAssertFalse(waves[0].isDeepScan)

        XCTAssertEqual(waves[1].externalIndices, Array(10..<101))
        XCTAssertEqual(waves[1].internalIndices, Array(10..<101))
        XCTAssertTrue(waves[1].isDeepScan)

        // Exact coverage: 0..<101 on both keychains, zero overlap, zero over-scan.
        let allExt = waves.flatMap(\.externalIndices)
        let allInt = waves.flatMap(\.internalIndices)
        XCTAssertEqual(allExt, Array(0..<101))
        XCTAssertEqual(allInt, Array(0..<101))
        XCTAssertEqual(planner.scannedScripts, 202)
    }

    func testSpeculativeInitialTailWaveIsDisjointContiguousAndGatedByCapabilityAndTor() {
        var planner = ProgressiveFullScanPlanner(stopGap: 101, minExternalCoverage: 1, minInternalCoverage: 0)

        // Only offered for direct high-throughput Electrum at waveIndex == 0.
        XCTAssertNil(planner.speculativeInitialTailWave(transport: .esplora, capability: .unknown, torEnabled: false))
        XCTAssertNil(planner.speculativeInitialTailWave(transport: .electrum, capability: .rateLimited, torEnabled: false))
        XCTAssertNil(planner.speculativeInitialTailWave(transport: .electrum, capability: .unknown, torEnabled: false))
        XCTAssertNil(planner.speculativeInitialTailWave(transport: .electrum, capability: .highThroughput, torEnabled: true))

        let smallGap = ProgressiveFullScanPlanner(stopGap: 20)
        XCTAssertNil(smallGap.speculativeInitialTailWave(transport: .electrum, capability: .highThroughput, torEnabled: false))

        let wave0 = planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false)!
        let tail = planner.speculativeInitialTailWave(transport: .electrum, capability: .highThroughput, torEnabled: false)!

        XCTAssertEqual(wave0.externalIndices, Array(0..<10))
        XCTAssertEqual(tail.externalIndices, Array(10..<101))
        XCTAssertEqual(wave0.internalIndices, Array(0..<10))
        XCTAssertEqual(tail.internalIndices, Array(10..<101))
        XCTAssertTrue(tail.isDeepScan)

        // Recording Wave 0 with activity at ext index 4, then empty tail 10..<101 leaves exactly 5 remaining external indices (101..<106).
        planner.recordCompletedWave(wave0, highestUsedExternalIndex: 4, highestUsedInternalIndex: nil)
        XCTAssertNil(planner.speculativeInitialTailWave(transport: .electrum, capability: .highThroughput, torEnabled: false))
        planner.recordCompletedWave(tail, highestUsedExternalIndex: nil, highestUsedInternalIndex: nil)

        XCTAssertTrue(planner.isInternalComplete)
        XCTAssertFalse(planner.isExternalComplete)
        XCTAssertEqual(planner.consecutiveEmptyExternal, 96)

        let cleanup = planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false)!
        XCTAssertEqual(cleanup.externalIndices, Array(101..<106))
        XCTAssertTrue(cleanup.internalIndices.isEmpty)
        planner.recordCompletedWave(cleanup, highestUsedExternalIndex: nil, highestUsedInternalIndex: nil)
        XCTAssertTrue(planner.isComplete)
        XCTAssertEqual(planner.consecutiveEmptyExternal, 101)
    }

    func testRateLimitedElectrumNeverExceeds20ScriptsPerWave() {
        var planner = ProgressiveFullScanPlanner(stopGap: 101)
        var allExt: [UInt32] = []
        var allInt: [UInt32] = []

        while let wave = planner.nextWave(transport: .electrum, capability: .rateLimited, torEnabled: false) {
            XCTAssertLessThanOrEqual(wave.scriptCount, 20)
            allExt.append(contentsOf: wave.externalIndices)
            allInt.append(contentsOf: wave.internalIndices)
            planner.recordCompletedWave(wave, highestUsedExternalIndex: nil, highestUsedInternalIndex: nil)
        }

        XCTAssertEqual(allExt, Array(0..<101))
        XCTAssertEqual(allInt, Array(0..<101))
    }

    func testDiscoveryResetsStopGapAndReturnsToActiveStreamingWindows() {
        var planner = ProgressiveFullScanPlanner(stopGap: 30)

        // Wave 0: 0..<10 empty -> consecutiveEmpty = 10 >= 10 -> enters deep scan immediately
        let w0 = planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false)!
        XCTAssertEqual(w0.externalIndices, Array(0..<10))
        XCTAssertFalse(w0.isDeepScan)
        planner.recordCompletedWave(w0, highestUsedExternalIndex: nil, highestUsedInternalIndex: nil)
        XCTAssertTrue(planner.isInDeepScanPhase)

        // Wave 1 (deep): 10..<30 -> discovers tx at external index 28!
        let w1 = planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false)!
        XCTAssertTrue(w1.isDeepScan)
        XCTAssertEqual(w1.externalIndices, Array(10..<30))
        XCTAssertEqual(w1.internalIndices, Array(10..<30))
        planner.recordCompletedWave(w1, highestUsedExternalIndex: 28, highestUsedInternalIndex: nil)

        // Internal hit stopGap=30 -> done! External has consecutiveEmpty = 29 - 28 = 1 -> back to active streaming!
        XCTAssertTrue(planner.isInternalComplete)
        XCTAssertFalse(planner.isExternalComplete)
        XCTAssertFalse(planner.isInDeepScanPhase)
        XCTAssertEqual(planner.consecutiveEmptyExternal, 1)

        // Next wave queries ONLY external (internal is done), capped to needed=29.
        let w2 = planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false)!
        XCTAssertTrue(w2.internalIndices.isEmpty)
        XCTAssertEqual(w2.externalIndices, Array(30..<59))
        XCTAssertFalse(w2.isDeepScan)
        planner.recordCompletedWave(w2, highestUsedExternalIndex: nil, highestUsedInternalIndex: nil)

        XCTAssertTrue(planner.isComplete)
        // External checked 29..58 = 30 consecutive empty indices after index 28.
        XCTAssertEqual(planner.externalCursor, 59)
        XCTAssertEqual(planner.consecutiveEmptyExternal, 30)
    }

    func testMinCoverageEnsuresAlreadyRevealedIndicesAreScannedOnManualRescan() {
        var planner = ProgressiveFullScanPlanner(stopGap: 10, minExternalCoverage: 25, minInternalCoverage: 12)
        var allExt: [UInt32] = []
        var allInt: [UInt32] = []

        while let wave = planner.nextWave(transport: .esplora, capability: .unknown, torEnabled: false) {
            allExt.append(contentsOf: wave.externalIndices)
            allInt.append(contentsOf: wave.internalIndices)
            planner.recordCompletedWave(wave, highestUsedExternalIndex: nil, highestUsedInternalIndex: nil)
        }

        XCTAssertEqual(allExt, Array(0..<25))
        XCTAssertEqual(allInt, Array(0..<12))
    }

    func testTorAndRetryAttemptRespectConservativeBudgets() {
        var planner = ProgressiveFullScanPlanner(stopGap: 40)

        let w0 = planner.nextWave(transport: .esplora, capability: .unknown, torEnabled: true)!
        XCTAssertEqual(w0.scriptCount, 10)
        planner.recordCompletedWave(w0, highestUsedExternalIndex: 2, highestUsedInternalIndex: nil)

        let w1 = planner.nextWave(transport: .esplora, capability: .unknown, torEnabled: true)!
        XCTAssertEqual(w1.scriptCount, 10, "Tor Esplora active streaming stays compact at 10 scripts")

        var rateLimitedPlanner = ProgressiveFullScanPlanner(stopGap: 40)
        while let wave = rateLimitedPlanner.nextWave(transport: .electrum, capability: .rateLimited, torEnabled: true) {
            XCTAssertLessThanOrEqual(wave.scriptCount, 20, "Tor rate-limited Electrum stays <= 20 scripts")
            rateLimitedPlanner.recordCompletedWave(wave, highestUsedExternalIndex: nil, highestUsedInternalIndex: nil)
        }
        XCTAssertTrue(rateLimitedPlanner.isComplete)

        let retryWave = planner.nextWave(
            transport: .electrum,
            capability: .highThroughput,
            torEnabled: false,
            isRetryAttempt: true
        )!
        XCTAssertLessThanOrEqual(retryWave.scriptCount, Int(SyncOptimizationPolicy.fallbackSafeBatchSize))
    }

    func testTorHighThroughputElectrumUsesPipelinedWavesAndCompletesEmptyScanIn2Waves() {
        var planner = ProgressiveFullScanPlanner(stopGap: 101, minExternalCoverage: 1, minInternalCoverage: 0)
        var waves: [ProgressiveFullScanPlanner.Wave] = []

        while let wave = planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: true) {
            waves.append(wave)
            planner.recordCompletedWave(wave, highestUsedExternalIndex: nil, highestUsedInternalIndex: nil)
        }

        XCTAssertTrue(planner.isComplete)
        XCTAssertEqual(waves.count, 2, "Tor high-throughput Electrum should finish 101-gap empty wallet in 2 pipelined RTTs")
        XCTAssertEqual(waves[0].scriptCount, 20)
        XCTAssertEqual(waves[1].scriptCount, 182)
        XCTAssertTrue(waves[1].isDeepScan)
        XCTAssertEqual(planner.scannedScripts, 202)

        // Incremental over Tor on high-throughput Electrum should fit <= 120 scripts in single shot
        // and chunk > 120 scripts at 120 per chunk (vs 16 for Esplora/rateLimited).
        XCTAssertNil(
            ProgressiveIncrementalSyncPlanner.planChunks(
                nextExternalIndex: 80,
                nextInternalIndex: 40,
                priorityExternalIndices: [0, 79],
                priorityInternalIndices: [39],
                transport: .electrum,
                capability: .highThroughput,
                torEnabled: true,
                hasUnconfirmedTransactions: false
            )
        )
        let torHTChunks = try! XCTUnwrap(
            ProgressiveIncrementalSyncPlanner.planChunks(
                nextExternalIndex: 100,
                nextInternalIndex: 50,
                priorityExternalIndices: [0, 99],
                priorityInternalIndices: [49],
                transport: .electrum,
                capability: .highThroughput,
                torEnabled: true,
                hasUnconfirmedTransactions: false
            )
        )
        XCTAssertEqual(torHTChunks.count, 2)
        XCTAssertEqual(torHTChunks[0].scriptCount, 120)
        XCTAssertEqual(torHTChunks[1].scriptCount, 30)

        let torEsploraChunks = try! XCTUnwrap(
            ProgressiveIncrementalSyncPlanner.planChunks(
                nextExternalIndex: 30,
                nextInternalIndex: 10,
                priorityExternalIndices: [0, 29],
                priorityInternalIndices: [9],
                transport: .esplora,
                capability: .unknown,
                torEnabled: true,
                hasUnconfirmedTransactions: false
            )
        )
        for chunk in torEsploraChunks {
            XCTAssertLessThanOrEqual(chunk.scriptCount, 16)
        }
    }

    func testIncrementalPlannerStaysSingleShotWhenSmallOrUnconfirmedPresent() {
        XCTAssertNil(
            ProgressiveIncrementalSyncPlanner.planChunks(
                nextExternalIndex: 15,
                nextInternalIndex: 5,
                priorityExternalIndices: [0, 14],
                priorityInternalIndices: [4],
                transport: .electrum,
                capability: .highThroughput,
                torEnabled: false,
                hasUnconfirmedTransactions: false
            ),
            "20 scripts should stay single-shot"
        )

        XCTAssertNil(
            ProgressiveIncrementalSyncPlanner.planChunks(
                nextExternalIndex: 80,
                nextInternalIndex: 40,
                priorityExternalIndices: [0, 79],
                priorityInternalIndices: [39],
                transport: .electrum,
                capability: .highThroughput,
                torEnabled: false,
                hasUnconfirmedTransactions: true
            ),
            "Unconfirmed txs require monolithic startSyncWithRevealedSpks for mempool eviction safety"
        )
    }

    func testIncrementalPlannerPrioritizesActiveIndicesAndCoversAllRevealedExactlyOnce() {
        let chunks = ProgressiveIncrementalSyncPlanner.planChunks(
            nextExternalIndex: 45,
            nextInternalIndex: 25,
            priorityExternalIndices: [0, 12, 43, 44],
            priorityInternalIndices: [23, 24],
            transport: .electrum,
            capability: .rateLimited,
            torEnabled: false,
            hasUnconfirmedTransactions: false
        )

        let unwrapped = try! XCTUnwrap(chunks)
        XCTAssertGreaterThan(unwrapped.count, 1)

        // Every priority index must land in Wave 0!
        XCTAssertTrue(Set([0, 12, 43, 44]).isSubset(of: Set(unwrapped[0].externalIndices)))
        XCTAssertTrue(Set([23, 24]).isSubset(of: Set(unwrapped[0].internalIndices)))

        // Rate-limited Electrum chunks never exceed 20 scripts.
        for chunk in unwrapped {
            XCTAssertLessThanOrEqual(chunk.scriptCount, 20)
        }

        // Exact deduplicated union equals all revealed indices 0..<45 and 0..<25.
        let allExt = unwrapped.flatMap(\.externalIndices)
        let allInt = unwrapped.flatMap(\.internalIndices)
        XCTAssertEqual(allExt.count, 45)
        XCTAssertEqual(Set(allExt), Set(0..<45))
        XCTAssertEqual(allInt.count, 25)
        XCTAssertEqual(Set(allInt), Set(0..<25))
    }

    func testHighThroughputIncrementalStaysSingleShotUpTo150ScriptsAndChunksAbove150() {
        // 150 scripts on Fulcrum/electrs fit in one single ~30-90ms RTT -> stay single-shot.
        XCTAssertNil(
            ProgressiveIncrementalSyncPlanner.planChunks(
                nextExternalIndex: 100,
                nextInternalIndex: 50,
                priorityExternalIndices: [0, 99],
                priorityInternalIndices: [49],
                transport: .electrum,
                capability: .highThroughput,
                torEnabled: false,
                hasUnconfirmedTransactions: false
            )
        )

        // > 150 scripts split into chunks of <= 150 with priority indices first.
        let chunks = try! XCTUnwrap(
            ProgressiveIncrementalSyncPlanner.planChunks(
                nextExternalIndex: 120,
                nextInternalIndex: 60,
                priorityExternalIndices: [0, 119],
                priorityInternalIndices: [59],
                transport: .electrum,
                capability: .highThroughput,
                torEnabled: false,
                hasUnconfirmedTransactions: false
            )
        )
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].scriptCount, 150)
        XCTAssertEqual(chunks[1].scriptCount, 30)
        XCTAssertTrue(Set([0, 119]).isSubset(of: Set(chunks[0].externalIndices)))
        XCTAssertTrue(chunks[0].internalIndices.contains(59))
    }
}
