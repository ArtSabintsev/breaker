import XCTest
@testable import WalletCore

final class TorRoutingPolicyTests: XCTestCase {
    func testColdStartWaitsOnceAndThenUsesDirectUntilTorReachesReady() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Fresh launch starts in .idle -> displays connecting (no TLS flash) and waits up to budget.
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .torConnecting
        )
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0
            ),
            .waitForTor(budgetSeconds: 6.0)
        )

        // Daemon transitions to .starting; still connecting and waiting.
        policy.handleDaemonStatusChange(.starting)
        XCTAssertFalse(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .torConnecting
        )

        // Cold-start wait times out while still .starting -> subsequent requests do not re-block.
        policy.recordColdStartWaitTimeout()
        XCTAssertTrue(policy.coldStartWaitExhausted)
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(7)
            ),
            .useDirect
        )
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .encryptedTLS
        )

        // Once Tor finishes bootstrapping in background, policy seamlessly upgrades to Tor.
        policy.handleDaemonStatusChange(.ready)
        XCTAssertFalse(policy.coldStartWaitExhausted)
        XCTAssertTrue(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .torActive
        )
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(12)
            ),
            .useTor
        )
    }

    func testTorFailureEntersCooldownAndRedundantReadyCallbackDoesNotResetFallback() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        policy.handleDaemonStatusChange(.starting)
        policy.handleDaemonStatusChange(.ready)
        XCTAssertTrue(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))

        // Tor fails on a Tor-blocking Wi-Fi network.
        policy.recordTorFailure(now: t0)
        XCTAssertFalse(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .encryptedTLS
        )
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(30)
            ),
            .useDirect
        )

        // A redundant .ready -> .ready state refresh MUST NOT wipe out fallback or cooldown.
        policy.handleDaemonStatusChange(.ready)
        XCTAssertTrue(policy.didFallbackToDirect)
        XCTAssertFalse(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(60)
            ),
            .useDirect
        )

        // After cooldown elapses, the next request probes Tor again.
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(180)
            ),
            .useTor
        )

        // Once a Tor request actually succeeds, UI status returns to active Tor.
        policy.recordTorSuccess()
        XCTAssertTrue(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .torActive
        )
    }

    func testForegroundResumeClearsCooldownWithoutPrematurelyClaimingTorActive() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        policy.handleDaemonStatusChange(.ready)
        policy.recordTorFailure(now: t0)
        XCTAssertFalse(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))

        // Returning to foreground clears the cooldown so the next sync tries Tor,
        // while keeping status at Encrypted TLS until Tor actually succeeds.
        policy.handleForegroundResume()
        XCTAssertFalse(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .encryptedTLS
        )
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(10)
            ),
            .useTor
        )

        // Subsequent Tor success confirms recovery.
        policy.recordTorSuccess()
        XCTAssertTrue(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
    }

    func testLoopbackServerAndUnavailableTorAlwaysRouteDirect() {
        var policy = TorRoutingPolicy()
        policy.handleDaemonStatusChange(.ready)

        XCTAssertFalse(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: true))
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: true),
            .localNode
        )
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: true,
                torWaitBudgetSeconds: 6.0
            ),
            .useDirect
        )

        XCTAssertFalse(policy.isTorActive(isEmbeddedTorAvailable: false, isLoopbackServer: false))
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: false, isLoopbackServer: false),
            .encryptedTLS
        )
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: false,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0
            ),
            .useDirect
        )
    }

    func testFailedBootstrapAndForegroundRetryNeverRestallOrFlickerUntilReady() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Cold launch on a Tor-blocking network: initial 6s wait times out.
        policy.handleDaemonStatusChange(.starting)
        policy.recordColdStartWaitTimeout()
        XCTAssertTrue(policy.coldStartWaitExhausted)
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .encryptedTLS
        )

        // 60s Tor bootstrap times out to .failed -> coldStartWaitExhausted MUST stay true.
        policy.handleDaemonStatusChange(.failed)
        XCTAssertTrue(policy.coldStartWaitExhausted)
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(60)
            ),
            .useDirect
        )
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .encryptedTLS
        )

        // Foreground resume retries Tor quietly in background (.failed -> .starting)
        // without re-stalling requests or flickering UI back to .torConnecting.
        policy.handleForegroundResume()
        XCTAssertTrue(policy.coldStartWaitExhausted)
        policy.handleDaemonStatusChange(.starting)
        XCTAssertTrue(policy.coldStartWaitExhausted)
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(90)
            ),
            .useDirect
        )
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .encryptedTLS
        )

        // Repeated failure keeps coldStartWaitExhausted true.
        policy.handleDaemonStatusChange(.failed)
        XCTAssertTrue(policy.coldStartWaitExhausted)

        // User moves to a Tor-friendly network, foregrounds, and background retry succeeds.
        policy.handleForegroundResume()
        policy.handleDaemonStatusChange(.starting)
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(150)
            ),
            .useDirect
        )

        policy.handleDaemonStatusChange(.ready)
        XCTAssertFalse(policy.coldStartWaitExhausted)
        XCTAssertTrue(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .torActive
        )
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(155)
            ),
            .useTor
        )
    }

    func testFastBootstrapFailureMarksColdStartExhaustedSoBackgroundRetryStaysSilent() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Daemon fails immediately before the cold-start timeout fires.
        policy.handleDaemonStatusChange(.starting)
        policy.handleDaemonStatusChange(.failed)
        XCTAssertTrue(policy.coldStartWaitExhausted)

        // Foreground retry moves back to .starting but must not block or flicker.
        policy.handleForegroundResume()
        policy.handleDaemonStatusChange(.starting)
        XCTAssertTrue(policy.coldStartWaitExhausted)
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(20)
            ),
            .useDirect
        )
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .encryptedTLS
        )

        // Only reaching .ready resets coldStartWaitExhausted and activates Tor.
        policy.handleDaemonStatusChange(.ready)
        XCTAssertFalse(policy.coldStartWaitExhausted)
        XCTAssertTrue(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
    }

    func testForegroundResumeFromIdlePreservesColdStartWaitExhausted() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180)

        policy.recordColdStartWaitTimeout()
        XCTAssertTrue(policy.coldStartWaitExhausted)

        policy.handleForegroundResume()
        XCTAssertTrue(policy.coldStartWaitExhausted)
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0
            ),
            .useDirect
        )
    }

    func testFallbackThenDaemonFailureRecoversCleanlyOnlyOnceReady() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        policy.handleDaemonStatusChange(.ready)
        policy.recordTorFailure(now: t0)
        XCTAssertTrue(policy.didFallbackToDirect)

        // Daemon subsequently enters .failed (e.g. control socket / circuit loss).
        policy.handleDaemonStatusChange(.failed)
        XCTAssertTrue(policy.coldStartWaitExhausted)
        XCTAssertTrue(policy.didFallbackToDirect)
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .encryptedTLS
        )

        // Foreground resume retries in background without stalling or flickering.
        policy.handleForegroundResume()
        policy.handleDaemonStatusChange(.starting)
        XCTAssertTrue(policy.coldStartWaitExhausted)
        XCTAssertTrue(policy.didFallbackToDirect)
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(30)
            ),
            .useDirect
        )
        XCTAssertEqual(
            policy.statusDisplay(isEmbeddedTorAvailable: true, isLoopbackServer: false),
            .encryptedTLS
        )

        // Reaching .ready from .starting clears both cold-start exhaustion and prior fallback.
        policy.handleDaemonStatusChange(.ready)
        XCTAssertFalse(policy.coldStartWaitExhausted)
        XCTAssertFalse(policy.didFallbackToDirect)
        XCTAssertNil(policy.directFallbackUntil)
        XCTAssertTrue(policy.isTorActive(isEmbeddedTorAvailable: true, isLoopbackServer: false))
        XCTAssertEqual(
            policy.routeDecision(
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(35)
            ),
            .useTor
        )
    }

    func testSyncAndFeeEstimateAlwaysRouteDirectEncryptedTLSRegardlessOfTorState() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180, trafficPolicy: .broadcastOnly)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let states: [TorRoutingPolicy.DaemonStatus] = [.idle, .starting, .ready, .failed]
        for state in states {
            policy.handleDaemonStatusChange(state)
            for op in [TorRoutingPolicy.Operation.sync, .feeEstimate, .priceQuote] {
                XCTAssertEqual(
                    policy.routeDecision(
                        for: op,
                        isEmbeddedTorAvailable: true,
                        isLoopbackServer: false,
                        torWaitBudgetSeconds: 6.0,
                        now: t0
                    ),
                    .useDirect,
                    "Expected \(op) to route direct when Tor is \(state)"
                )
                XCTAssertFalse(
                    policy.isTorActive(
                        for: op,
                        isEmbeddedTorAvailable: true,
                        isLoopbackServer: false
                    )
                )
                XCTAssertEqual(
                    policy.statusDisplay(
                        for: op,
                        isEmbeddedTorAvailable: true,
                        isLoopbackServer: false
                    ),
                    .encryptedTLS
                )
                XCTAssertEqual(
                    policy.statusDisplay(
                        for: op,
                        isEmbeddedTorAvailable: true,
                        isLoopbackServer: true
                    ),
                    .localNode
                )
            }
        }
    }

    func testBroadcastUsesTorWhileSyncStaysDirectAndPreservesColdStartBudget() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180, trafficPolicy: .broadcastOnly)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Launch starts with Tor warming up in background: sync must go direct immediately
        // without blocking or exhausting the cold-start budget reserved for broadcasts.
        policy.handleDaemonStatusChange(.starting)
        XCTAssertEqual(
            policy.routeDecision(
                for: .sync,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0
            ),
            .useDirect
        )
        XCTAssertFalse(policy.coldStartWaitExhausted)

        // Meanwhile, a broadcast during cold start still waits up to budget for Tor.
        XCTAssertEqual(
            policy.routeDecision(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(1)
            ),
            .waitForTor(budgetSeconds: 6.0)
        )

        // Once Tor finishes warming up, broadcasts route over Tor while sync stays direct TLS.
        policy.handleDaemonStatusChange(.ready)
        XCTAssertEqual(
            policy.routeDecision(
                for: .sync,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(8)
            ),
            .useDirect
        )
        XCTAssertEqual(
            policy.routeDecision(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(8)
            ),
            .useTor
        )
        XCTAssertTrue(
            policy.isTorActive(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false
            )
        )
        XCTAssertFalse(
            policy.isTorActive(
                for: .sync,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false
            )
        )
    }

    func testBroadcastFallbackCooldownAllowsDirectFallbackWhileSyncRemainsDirect() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180, trafficPolicy: .broadcastOnly)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        policy.handleDaemonStatusChange(.ready)
        policy.recordTorFailure(now: t0)

        // Broadcast falls back to direct TLS during cooldown so payments aren't stranded.
        XCTAssertEqual(
            policy.routeDecision(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(30)
            ),
            .useDirect
        )
        XCTAssertEqual(
            policy.routeDecision(
                for: .sync,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(30)
            ),
            .useDirect
        )

        // After foreground resume, broadcast probes Tor again while sync stays direct TLS.
        policy.handleForegroundResume()
        XCTAssertEqual(
            policy.routeDecision(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(45)
            ),
            .useTor
        )
        XCTAssertEqual(
            policy.routeDecision(
                for: .sync,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0,
                now: t0.addingTimeInterval(45)
            ),
            .useDirect
        )
    }

    func testExplicitBroadcastRetryIgnoresExhaustedColdStartAndFallbackCooldown() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Exhaust cold-start wait while still starting.
        policy.handleDaemonStatusChange(.starting)
        policy.recordColdStartWaitTimeout()
        XCTAssertTrue(policy.coldStartWaitExhausted)

        // Default non-explicit check skips waiting, while explicit Tor broadcast/retry waits full budget.
        XCTAssertEqual(
            policy.routeDecision(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 25.0,
                now: t0
            ),
            .useDirect
        )
        XCTAssertEqual(
            policy.routeDecision(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 25.0,
                ignoreFallbackCooldown: true,
                now: t0
            ),
            .waitForTor(budgetSeconds: 25.0)
        )

        // Even after a daemon failure or transport failure cooldown, explicit retry waits for recovery.
        policy.handleDaemonStatusChange(.failed)
        policy.recordTorFailure(now: t0)
        XCTAssertEqual(
            policy.routeDecision(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 25.0,
                ignoreFallbackCooldown: true,
                now: t0.addingTimeInterval(10)
            ),
            .waitForTor(budgetSeconds: 25.0)
        )

        // Once Tor is ready during active cooldown, explicit retry uses Tor immediately.
        policy.handleDaemonStatusChange(.ready)
        policy.recordTorFailure(now: t0)
        XCTAssertEqual(
            policy.routeDecision(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 25.0,
                ignoreFallbackCooldown: true,
                now: t0.addingTimeInterval(10)
            ),
            .useTor
        )
    }

    func testHybridModeRoutesPostBroadcastSyncOverTorWhileKeepingRoutineSyncDirect() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180, trafficPolicy: .broadcastOnly)
        policy.handleDaemonStatusChange(.ready)

        XCTAssertFalse(policy.shouldUseTor(for: .sync))
        XCTAssertFalse(policy.shouldUseTor(for: .feeEstimate))
        XCTAssertTrue(policy.shouldUseTor(for: .broadcast))
        XCTAssertTrue(policy.shouldUseTor(for: .postBroadcastSync))

        XCTAssertEqual(
            policy.routeDecision(
                for: .postBroadcastSync,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0
            ),
            .useTor
        )
        XCTAssertEqual(
            policy.routeDecision(
                for: .sync,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 6.0
            ),
            .useDirect
        )
    }

    func testAllTrafficModeRoutesSyncFeesAndBroadcastsOverTorExceptLoopback() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180, trafficPolicy: .allTraffic)
        policy.handleDaemonStatusChange(.ready)

        for op in [TorRoutingPolicy.Operation.sync, .postBroadcastSync, .feeEstimate, .priceQuote, .broadcast] {
            XCTAssertTrue(policy.shouldUseTor(for: op))
            XCTAssertEqual(
                policy.routeDecision(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: false,
                    torWaitBudgetSeconds: 6.0
                ),
                .useTor,
                "Expected \(op) to use Tor in allTraffic mode"
            )
            XCTAssertTrue(
                policy.isTorActive(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: false
                )
            )
            XCTAssertEqual(
                policy.statusDisplay(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: false
                ),
                .torActive
            )
            // Loopback still routes directly even in allTraffic mode.
            XCTAssertEqual(
                policy.routeDecision(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: true,
                    torWaitBudgetSeconds: 6.0
                ),
                .useDirect
            )
            XCTAssertEqual(
                policy.statusDisplay(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: true
                ),
                .localNode
            )
        }
    }

    func testDefaultPolicyIsAllTrafficWithGracefulFallbackAndRecoveryForNonBroadcastTraffic() {
        var policy = TorRoutingPolicy(fallbackCooldownSeconds: 180)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertEqual(policy.trafficPolicy, .allTraffic)

        let nonBroadcastOps: [TorRoutingPolicy.Operation] = [.sync, .postBroadcastSync, .feeEstimate, .priceQuote]
        let allOps: [TorRoutingPolicy.Operation] = nonBroadcastOps + [.broadcast]

        // Fresh launch waits for Tor across all operations on public servers, while loopback stays direct.
        policy.handleDaemonStatusChange(.starting)
        for op in allOps {
            XCTAssertTrue(policy.shouldUseTor(for: op))
            XCTAssertEqual(
                policy.routeDecision(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: false,
                    torWaitBudgetSeconds: 15.0,
                    now: t0
                ),
                .waitForTor(budgetSeconds: 15.0),
                "Expected \(op) to wait for Tor on cold start by default"
            )
            XCTAssertEqual(
                policy.routeDecision(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: true,
                    torWaitBudgetSeconds: 15.0,
                    now: t0
                ),
                .useDirect,
                "Expected \(op) on loopback server to stay direct"
            )
        }

        // Cold-start wait timeout gracefully falls back to direct TLS for non-broadcast requests,
        // while explicit broadcast retries still wait for Tor.
        policy.recordColdStartWaitTimeout()
        for op in nonBroadcastOps {
            XCTAssertEqual(
                policy.routeDecision(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: false,
                    torWaitBudgetSeconds: 15.0,
                    now: t0.addingTimeInterval(16)
                ),
                .useDirect
            )
        }
        XCTAssertEqual(
            policy.routeDecision(
                for: .broadcast,
                isEmbeddedTorAvailable: true,
                isLoopbackServer: false,
                torWaitBudgetSeconds: 25.0,
                ignoreFallbackCooldown: true,
                now: t0.addingTimeInterval(16)
            ),
            .waitForTor(budgetSeconds: 25.0)
        )

        // Once Tor finishes bootstrapping, all operations seamlessly upgrade to Tor.
        policy.handleDaemonStatusChange(.ready)
        for op in allOps {
            XCTAssertEqual(
                policy.routeDecision(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: false,
                    torWaitBudgetSeconds: 15.0,
                    now: t0.addingTimeInterval(25)
                ),
                .useTor
            )
        }

        // Recoverable Tor failure puts non-broadcast traffic into direct TLS cooldown until
        // foreground resume or cooldown expiry, while explicit broadcast retries still use Tor.
        policy.recordTorFailure(now: t0.addingTimeInterval(30))
        for op in nonBroadcastOps {
            XCTAssertEqual(
                policy.routeDecision(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: false,
                    torWaitBudgetSeconds: 15.0,
                    now: t0.addingTimeInterval(60)
                ),
                .useDirect
            )
        }

        policy.handleForegroundResume()
        for op in nonBroadcastOps {
            XCTAssertEqual(
                policy.routeDecision(
                    for: op,
                    isEmbeddedTorAvailable: true,
                    isLoopbackServer: false,
                    torWaitBudgetSeconds: 15.0,
                    now: t0.addingTimeInterval(65)
                ),
                .useTor
            )
        }
    }

    func testBroadcastOnlyVsAllTrafficRoutingMatrix() {
        let allOperations: [TorRoutingPolicy.Operation] = [
            .sync,
            .postBroadcastSync,
            .feeEstimate,
            .priceQuote,
            .broadcast,
        ]
        let broadcastOnlyTorOps: Set<TorRoutingPolicy.Operation> = [.broadcast, .postBroadcastSync]
        let daemonStates: [TorRoutingPolicy.DaemonStatus] = [.idle, .starting, .ready, .failed]
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        for trafficPolicy in TorTrafficPolicy.allCases {
            for daemonState in daemonStates {
                var policy = TorRoutingPolicy(trafficPolicy: trafficPolicy)
                policy.handleDaemonStatusChange(daemonState)

                for op in allOperations {
                    let expectsTorForOp = (trafficPolicy == .allTraffic) || broadcastOnlyTorOps.contains(op)
                    XCTAssertEqual(
                        policy.shouldUseTor(for: op),
                        expectsTorForOp,
                        "shouldUseTor mismatch for \(trafficPolicy) / \(op)"
                    )

                    // Loopback servers always bypass Tor regardless of traffic policy or daemon state.
                    XCTAssertEqual(
                        policy.routeDecision(
                            for: op,
                            isEmbeddedTorAvailable: true,
                            isLoopbackServer: true,
                            torWaitBudgetSeconds: 10.0,
                            now: now
                        ),
                        .useDirect
                    )
                    XCTAssertFalse(
                        policy.isTorActive(
                            for: op,
                            isEmbeddedTorAvailable: true,
                            isLoopbackServer: true
                        )
                    )
                    XCTAssertEqual(
                        policy.statusDisplay(
                            for: op,
                            isEmbeddedTorAvailable: true,
                            isLoopbackServer: true
                        ),
                        .localNode
                    )

                    // Public server routing decision matrix.
                    let expectedDecision: TorRoutingPolicy.RouteDecision
                    let expectedActive: Bool
                    let expectedStatus: TorRoutingPolicy.StatusDisplay

                    if !expectsTorForOp {
                        expectedDecision = .useDirect
                        expectedActive = false
                        expectedStatus = .encryptedTLS
                    } else {
                        switch daemonState {
                        case .ready:
                            expectedDecision = .useTor
                            expectedActive = true
                            expectedStatus = .torActive
                        case .idle, .starting:
                            expectedDecision = .waitForTor(budgetSeconds: 10.0)
                            expectedActive = false
                            expectedStatus = .torConnecting
                        case .failed:
                            expectedDecision = .useDirect
                            expectedActive = false
                            expectedStatus = .encryptedTLS
                        }
                    }

                    XCTAssertEqual(
                        policy.routeDecision(
                            for: op,
                            isEmbeddedTorAvailable: true,
                            isLoopbackServer: false,
                            torWaitBudgetSeconds: 10.0,
                            now: now
                        ),
                        expectedDecision,
                        "routeDecision mismatch for \(trafficPolicy) / \(daemonState) / \(op)"
                    )
                    XCTAssertEqual(
                        policy.isTorActive(
                            for: op,
                            isEmbeddedTorAvailable: true,
                            isLoopbackServer: false
                        ),
                        expectedActive,
                        "isTorActive mismatch for \(trafficPolicy) / \(daemonState) / \(op)"
                    )
                    XCTAssertEqual(
                        policy.statusDisplay(
                            for: op,
                            isEmbeddedTorAvailable: true,
                            isLoopbackServer: false
                        ),
                        expectedStatus,
                        "statusDisplay mismatch for \(trafficPolicy) / \(daemonState) / \(op)"
                    )
                }
            }
        }
    }
}
