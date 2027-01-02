import Foundation
import XCTest
@testable import WalletCore

final class AutoRouteRaceTests: XCTestCase {
    private struct StubProbeHit: AutoRouteProbeHit, Equatable {
        let url: String
        let transport: ServerTransport
        let capability: ElectrumServerCapability
        let latencyMs: Int
    }

    private let testQueue = DispatchQueue(label: "com.artsabintsev.breaker.tests.autorouterace", attributes: .concurrent)

    func testFastElectrumSkipsEsploraFallbackAndPopulatesDiscoveredHintsImmediately() async {
        let completed = expectation(description: "onBothResolved")
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 2,
            esploraPresets: 2,
            probeGeneration: 7,
            highThroughputGraceMilliseconds: 40,
            onBothResolved: { _ in completed.fulfill() }
        )

        let htHit = StubProbeHit(
            url: "ssl://electrum.blockstream.info:50002",
            transport: .electrum,
            capability: .highThroughput,
            latencyMs: 55
        )

        async let fastestResult = race.awaitWinner(preferHighThroughput: false)
        async let htResult = race.awaitWinner(preferHighThroughput: true)

        let outcome = race.recordSuccess(htHit, graceQueue: testQueue)
        XCTAssertEqual(outcome, .init(isFirstElectrum: true, isFirstHighThroughput: true))

        // Esplora fallback must NOT launch once an Electrum peer succeeded.
        XCTAssertFalse(race.claimEsploraFallbackLaunch())

        let (fastest, ht) = await (fastestResult, htResult)
        XCTAssertEqual(fastest, htHit)
        XCTAssertEqual(ht, htHit)
        XCTAssertEqual(race.probeGeneration, 7)
        XCTAssertEqual(
            race.currentDiscoveredHintURLs(),
            .init(
                fastestElectrumURL: htHit.url,
                fastestHighThroughputURL: htHit.url
            )
        )
        await fulfillment(of: [completed], timeout: 1.0)
    }

    func testRateLimitedWinsFastestWhileHighThroughputWinsHeavyWithinGraceWindow() async {
        let completed = expectation(description: "onBothResolved")
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 2,
            esploraPresets: 2,
            highThroughputGraceMilliseconds: 300,
            onBothResolved: { _ in completed.fulfill() }
        )

        let acinq = StubProbeHit(
            url: "ssl://electrum.acinq.co:50002",
            transport: .electrum,
            capability: .rateLimited,
            latencyMs: 35
        )
        let blockstream = StubProbeHit(
            url: "ssl://electrum.blockstream.info:50002",
            transport: .electrum,
            capability: .highThroughput,
            latencyMs: 110
        )

        async let fastestResult = race.awaitWinner(preferHighThroughput: false)
        async let htResult = race.awaitWinner(preferHighThroughput: true)

        let firstOutcome = race.recordSuccess(acinq, graceQueue: testQueue)
        XCTAssertEqual(firstOutcome, .init(isFirstElectrum: true, isFirstHighThroughput: false))
        XCTAssertFalse(race.claimEsploraFallbackLaunch())

        let fastest = await fastestResult
        XCTAssertEqual(fastest, acinq)
        XCTAssertEqual(
            race.currentDiscoveredHintURLs(),
            .init(fastestElectrumURL: acinq.url, fastestHighThroughputURL: nil)
        )

        let secondOutcome = race.recordSuccess(blockstream, graceQueue: testQueue)
        XCTAssertEqual(secondOutcome, .init(isFirstElectrum: false, isFirstHighThroughput: true))

        let ht = await htResult
        XCTAssertEqual(ht, blockstream)
        XCTAssertEqual(
            race.currentDiscoveredHintURLs(),
            .init(fastestElectrumURL: acinq.url, fastestHighThroughputURL: blockstream.url)
        )
        await fulfillment(of: [completed], timeout: 1.0)
    }

    func testHighThroughputResolvesImmediatelyWhenNoElectrumPeersRemain() async {
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 2,
            esploraPresets: 1,
            highThroughputGraceMilliseconds: 5_000
        )

        let rateLimited = StubProbeHit(
            url: "ssl://electrum.acinq.co:50002",
            transport: .electrum,
            capability: .rateLimited,
            latencyMs: 40
        )

        async let htResult = race.awaitWinner(preferHighThroughput: true)

        _ = race.recordSuccess(rateLimited, graceQueue: testQueue)
        // Second Electrum peer fails -> HT waiter must NOT wait 5 seconds!
        let shouldLaunchEsplora = race.recordFailure(transport: .electrum)
        XCTAssertFalse(shouldLaunchEsplora, "Must not launch Esplora when an Electrum winner already exists")

        let ht = await htResult
        XCTAssertEqual(ht, rateLimited)
    }

    func testHighThroughputFallsBackAfterGraceTimeoutWhenOtherElectrumPeerHangs() async {
        let completed = expectation(description: "onBothResolved")
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 2,
            esploraPresets: 1,
            highThroughputGraceMilliseconds: 40,
            onBothResolved: { _ in completed.fulfill() }
        )

        let rateLimited = StubProbeHit(
            url: "ssl://electrum.acinq.co:50002",
            transport: .electrum,
            capability: .rateLimited,
            latencyMs: 30
        )

        async let htResult = race.awaitWinner(preferHighThroughput: true)
        _ = race.recordSuccess(rateLimited, graceQueue: testQueue)

        let ht = await htResult
        XCTAssertEqual(ht, rateLimited)
        let winners = race.resolvedWinners()
        XCTAssertEqual(winners.fastest, rateLimited)
        XCTAssertEqual(winners.highThroughput, rateLimited)
        await fulfillment(of: [completed], timeout: 1.0)
    }

    func testAllElectrumFailuresTriggerImmediateEsploraFallbackLaunch() async {
        let completed = expectation(description: "onBothResolved")
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 2,
            esploraPresets: 2,
            highThroughputGraceMilliseconds: 40,
            onBothResolved: { _ in completed.fulfill() }
        )

        async let fastestResult = race.awaitWinner(preferHighThroughput: false)
        async let htResult = race.awaitWinner(preferHighThroughput: true)

        XCTAssertFalse(race.recordFailure(transport: .electrum), "Still 1 Electrum peer remaining")
        XCTAssertTrue(race.recordFailure(transport: .electrum), "All Electrum peers failed -> launch Esplora immediately")
        // Subsequent delayed timer attempt must NOT double-launch Esplora.
        XCTAssertFalse(race.claimEsploraFallbackLaunch())

        let esplora = StubProbeHit(
            url: "https://blockstream.info/api",
            transport: .esplora,
            capability: .unknown,
            latencyMs: 85
        )
        _ = race.recordSuccess(esplora, graceQueue: testQueue)

        let (fastest, ht) = await (fastestResult, htResult)
        XCTAssertEqual(fastest, esplora)
        XCTAssertEqual(ht, esplora)
        let winners = race.resolvedWinners()
        XCTAssertEqual(winners.fastest, esplora)
        XCTAssertEqual(winners.highThroughput, esplora)
        await fulfillment(of: [completed], timeout: 1.0)
    }

    func testDelayedEsploraFallbackWhenElectrumPeersAreFirewalled() async {
        let completed = expectation(description: "onBothResolved")
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 2,
            esploraPresets: 1,
            highThroughputGraceMilliseconds: 40,
            onBothResolved: { _ in completed.fulfill() }
        )

        async let fastestResult = race.awaitWinner(preferHighThroughput: false)
        async let htResult = race.awaitWinner(preferHighThroughput: true)

        // Simulate head-start window expiring while Electrum peers are blackholed.
        XCTAssertTrue(race.claimEsploraFallbackLaunch())
        XCTAssertFalse(race.claimEsploraFallbackLaunch(), "Launch claim must be strictly one-shot")

        let esplora = StubProbeHit(
            url: "https://blockstream.info/api",
            transport: .esplora,
            capability: .unknown,
            latencyMs: 90
        )
        _ = race.recordSuccess(esplora, graceQueue: testQueue)

        let (fastest, ht) = await (fastestResult, htResult)
        XCTAssertEqual(fastest, esplora)
        XCTAssertEqual(ht, esplora)
        let winners = race.resolvedWinners()
        XCTAssertEqual(winners.fastest, esplora)
        XCTAssertEqual(winners.highThroughput, esplora)
        await fulfillment(of: [completed], timeout: 1.0)
    }

    func testElectrumBeatingLaunchedEsploraRetainsElectrumForBothModes() async {
        let completed = expectation(description: "onBothResolved")
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 1,
            esploraPresets: 1,
            highThroughputGraceMilliseconds: 40,
            onBothResolved: { _ in completed.fulfill() }
        )

        async let fastestResult = race.awaitWinner(preferHighThroughput: false)
        async let htResult = race.awaitWinner(preferHighThroughput: true)

        // Simulate delayed Esplora launch while Electrum is still in flight.
        XCTAssertTrue(race.claimEsploraFallbackLaunch())
        XCTAssertNil(race.resolvedWinners().fastest)
        XCTAssertNil(race.resolvedWinners().highThroughput)

        let electrum = StubProbeHit(
            url: "ssl://electrum.acinq.co:50002",
            transport: .electrum,
            capability: .rateLimited,
            latencyMs: 390
        )
        let esplora = StubProbeHit(
            url: "https://blockstream.info/api",
            transport: .esplora,
            capability: .unknown,
            latencyMs: 120
        )

        // Electrum finishes first -> resolves both fastest and HT (last remaining Electrum peer).
        _ = race.recordSuccess(electrum, graceQueue: testQueue)
        // Late Esplora response must NOT override Electrum winners.
        _ = race.recordSuccess(esplora, graceQueue: testQueue)

        let (fastest, ht) = await (fastestResult, htResult)
        XCTAssertEqual(fastest, electrum)
        XCTAssertEqual(ht, electrum)
        XCTAssertEqual(race.resolvedWinners().fastest, electrum)
        XCTAssertEqual(race.resolvedWinners().highThroughput, electrum)
        await fulfillment(of: [completed], timeout: 1.0)
    }

    func testAllElectrumAndEsploraFailuresResolveNilWithoutHanging() async {
        let completed = expectation(description: "onBothResolved")
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 1,
            esploraPresets: 2,
            onBothResolved: { _ in completed.fulfill() }
        )

        async let fastestResult = race.awaitWinner(preferHighThroughput: false)
        async let htResult = race.awaitWinner(preferHighThroughput: true)

        XCTAssertTrue(race.recordFailure(transport: .electrum))
        XCTAssertFalse(race.recordFailure(transport: .esplora))
        XCTAssertFalse(race.recordFailure(transport: .esplora))

        let (fastest, ht) = await (fastestResult, htResult)
        XCTAssertNil(fastest)
        XCTAssertNil(ht)
        await fulfillment(of: [completed], timeout: 1.0)
    }

    func testForceTimeoutSuppressesFutureEsploraLaunchAndResumesAllWaiters() async {
        let completed = expectation(description: "onBothResolved")
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 2,
            esploraPresets: 2,
            onBothResolved: { _ in completed.fulfill() }
        )

        async let fastestResult = race.awaitWinner(preferHighThroughput: false)
        async let htResult = race.awaitWinner(preferHighThroughput: true)

        race.forceTimeout()
        XCTAssertFalse(race.claimEsploraFallbackLaunch(), "Must not launch Esplora after forceTimeout")

        let (fastest, ht) = await (fastestResult, htResult)
        XCTAssertNil(fastest)
        XCTAssertNil(ht)
        await fulfillment(of: [completed], timeout: 1.0)
    }

    func testZeroPresetsResolvesImmediatelyToNil() async {
        let race = AutoRouteRace<StubProbeHit>(electrumPresets: 0, esploraPresets: 0)
        XCTAssertFalse(race.claimEsploraFallbackLaunch())
        let fastest = await race.awaitWinner(preferHighThroughput: false)
        let ht = await race.awaitWinner(preferHighThroughput: true)
        XCTAssertNil(fastest)
        XCTAssertNil(ht)
    }

    func testCancellingOneWaiterResumesNilImmediatelyWithoutDisturbingOtherWaiters() async {
        let race = AutoRouteRace<StubProbeHit>(
            electrumPresets: 2,
            esploraPresets: 1,
            highThroughputGraceMilliseconds: 5_000
        )

        let cancelledTask = Task<StubProbeHit?, Never> {
            await race.awaitWinner(preferHighThroughput: true)
        }
        let survivingTask = Task<StubProbeHit?, Never> {
            await race.awaitWinner(preferHighThroughput: true)
        }

        // Let both tasks register their continuations.
        try? await Task.sleep(nanoseconds: 25_000_000)

        cancelledTask.cancel()
        let cancelledValue = await cancelledTask.value
        XCTAssertNil(cancelledValue, "Cancelled waiter must resume nil immediately without waiting on race")

        // Pre-cancelled task must also return nil immediately.
        let preCancelledTask = Task<StubProbeHit?, Never> {
            await Task.yield()
            return await race.awaitWinner(preferHighThroughput: false)
        }
        preCancelledTask.cancel()
        let preCancelledValue = await preCancelledTask.value
        XCTAssertNil(preCancelledValue)

        let winner = StubProbeHit(
            url: "ssl://electrum.blockstream.info:50002",
            transport: .electrum,
            capability: .highThroughput,
            latencyMs: 90
        )
        _ = race.recordSuccess(winner, graceQueue: testQueue)

        let survivingValue = await survivingTask.value
        XCTAssertEqual(survivingValue, winner, "Uncancelled waiter must still receive the race winner")
    }

    func testPersistedAutoRouteHintMergingPreservesFreshHintsAndDiscardsStaleOnes() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // Fresh merge from empty state.
        let step1 = PersistedAutoRouteHint.merged(
            existing: nil,
            fastestElectrumURL: "ssl://electrum.acinq.co:50002",
            fastestHighThroughputURL: nil,
            now: now
        )
        XCTAssertEqual(step1?.fastestURL, "ssl://electrum.acinq.co:50002")
        XCTAssertNil(step1?.fastestHighThroughputURL)

        // Adding high-throughput preserves fastestURL.
        let step2 = PersistedAutoRouteHint.merged(
            existing: step1,
            fastestElectrumURL: nil,
            fastestHighThroughputURL: "ssl://electrum.blockstream.info:50002",
            now: now.addingTimeInterval(1)
        )
        XCTAssertEqual(step2?.fastestURL, "ssl://electrum.acinq.co:50002")
        XCTAssertEqual(step2?.fastestHighThroughputURL, "ssl://electrum.blockstream.info:50002")

        // Reverse order (fastest arrives after HT) converges to the exact same state.
        let reverse1 = PersistedAutoRouteHint.merged(
            existing: nil,
            fastestElectrumURL: nil,
            fastestHighThroughputURL: "ssl://electrum.blockstream.info:50002",
            now: now
        )
        let reverse2 = PersistedAutoRouteHint.merged(
            existing: reverse1,
            fastestElectrumURL: "ssl://electrum.acinq.co:50002",
            fastestHighThroughputURL: nil,
            now: now.addingTimeInterval(1)
        )
        XCTAssertEqual(reverse2?.fastestURL, "ssl://electrum.acinq.co:50002")
        XCTAssertEqual(reverse2?.fastestHighThroughputURL, "ssl://electrum.blockstream.info:50002")

        // Stale existing hint (>24h old) must NOT leak its old HT URL into a fresh hint.
        let stale = PersistedAutoRouteHint(
            fastestURL: "ssl://old-fast.example:50002",
            fastestHighThroughputURL: "ssl://old-ht.example:50002",
            updatedAt: now.addingTimeInterval(-30 * 60 * 60)
        )
        let refreshed = PersistedAutoRouteHint.merged(
            existing: stale,
            fastestElectrumURL: "ssl://electrum.acinq.co:50002",
            fastestHighThroughputURL: nil,
            now: now
        )
        XCTAssertEqual(refreshed?.fastestURL, "ssl://electrum.acinq.co:50002")
        XCTAssertNil(refreshed?.fastestHighThroughputURL)

        // Merging nil/nil discards an expired stale hint instead of returning it,
        // while preserving a fresh existing hint.
        XCTAssertNil(
            PersistedAutoRouteHint.merged(
                existing: stale,
                fastestElectrumURL: nil,
                fastestHighThroughputURL: nil,
                now: now
            )
        )
        XCTAssertEqual(
            PersistedAutoRouteHint.merged(
                existing: step2,
                fastestElectrumURL: nil,
                fastestHighThroughputURL: nil,
                now: now.addingTimeInterval(10)
            ),
            step2
        )
    }
}
