import XCTest
@testable import WalletCore

final class TorBackgroundLifecycleStateTests: XCTestCase {
    func testEarlyBackgroundBlocksQueuedPrewarmAndResumesOnForeground() {
        var state = TorBackgroundLifecycleState()

        // Background arrives BEFORE `prewarmInBackground` enters the actor and before TorThread spawns.
        let pauseResult = state.beginBackgroundPause(
            epoch: 1,
            isTorThreadActive: false,
            hasActiveWork: false
        )
        XCTAssertEqual(pauseResult, .pausedWithoutDaemon(generation: 1))
        XCTAssertTrue(state.isPausedForBackground)
        XCTAssertFalse(state.needsResumeOnForeground)

        // Queued `prewarmInBackground()` arrives while backgrounded: MUST be blocked,
        // and MUST latch `needsResumeOnForeground` so foreground resume starts Tor.
        XCTAssertFalse(state.recordPrewarmRequest())
        XCTAssertTrue(state.isPausedForBackground)
        XCTAssertTrue(state.needsResumeOnForeground)

        // Foreground resume unpauses and triggers Tor startup.
        let resumeResult = state.beginForegroundResume(
            epoch: 2,
            isTorThreadActive: false,
            hasActiveState: false
        )
        XCTAssertEqual(resumeResult, .shouldResume(wasPaused: true))
        XCTAssertFalse(state.isPausedForBackground)
        XCTAssertFalse(state.needsResumeOnForeground)
    }

    func testEarlyBackgroundWithoutPrewarmOrDaemonDoesNotBootTorOnForeground() {
        var state = TorBackgroundLifecycleState()

        let pauseResult = state.beginBackgroundPause(
            epoch: 1,
            isTorThreadActive: false,
            hasActiveWork: false
        )
        XCTAssertEqual(pauseResult, .pausedWithoutDaemon(generation: 1))
        XCTAssertTrue(state.isPausedForBackground)

        let resumeResult = state.beginForegroundResume(
            epoch: 2,
            isTorThreadActive: false,
            hasActiveState: false
        )
        XCTAssertEqual(resumeResult, .noOp)
        XCTAssertFalse(state.isPausedForBackground)
        XCTAssertFalse(state.needsResumeOnForeground)
    }

    func testStaleForegroundEpochCannotUnpauseAfterNewerBackground() {
        var state = TorBackgroundLifecycleState()

        // BG #1 (epoch 1) with live TorThread.
        XCTAssertEqual(
            state.beginBackgroundPause(epoch: 1, isTorThreadActive: true, hasActiveWork: true),
            .pausedActiveDaemon(generation: 1)
        )
        // BG #2 (epoch 3) arrives on actor BEFORE stale FG #1 (epoch 2).
        XCTAssertEqual(
            state.beginBackgroundPause(epoch: 3, isTorThreadActive: true, hasActiveWork: false),
            .alreadyPaused
        )
        XCTAssertEqual(state.lastAppliedEpoch, 3)

        // Stale FG #1 (epoch 2) arrives out-of-order: MUST be ignored!
        XCTAssertEqual(
            state.beginForegroundResume(epoch: 2, isTorThreadActive: true, hasActiveState: false),
            .ignoredStaleEpoch
        )
        XCTAssertTrue(state.isPausedForBackground)
        XCTAssertEqual(state.lastAppliedEpoch, 3)

        // Genuine FG #2 (epoch 4) succeeds.
        XCTAssertEqual(
            state.beginForegroundResume(epoch: 4, isTorThreadActive: true, hasActiveState: false),
            .shouldResume(wasPaused: true)
        )
        XCTAssertFalse(state.isPausedForBackground)
        XCTAssertEqual(state.lastAppliedEpoch, 4)
    }

    func testStaleBackgroundEpochCannotPauseAfterNewerForeground() {
        var state = TorBackgroundLifecycleState()

        // FG #1 (epoch 2) reaches actor before stale BG #1 (epoch 1).
        XCTAssertEqual(
            state.beginForegroundResume(epoch: 2, isTorThreadActive: true, hasActiveState: true),
            .shouldResume(wasPaused: false)
        )
        XCTAssertFalse(state.isPausedForBackground)

        // Stale BG #1 (epoch 1) arrives late: MUST be ignored!
        XCTAssertEqual(
            state.beginBackgroundPause(epoch: 1, isTorThreadActive: true, hasActiveWork: true),
            .ignoredStaleEpoch
        )
        XCTAssertFalse(state.isPausedForBackground)
        XCTAssertEqual(state.lastAppliedEpoch, 2)
    }

    func testGenerationInvalidatesForegroundRecoveryOnPauseAndSupersede() {
        var state = TorBackgroundLifecycleState()
        let gen1 = state.advanceGeneration()
        XCTAssertTrue(state.isForegroundGenerationCurrent(gen1))

        let pauseResult = state.beginBackgroundPause(
            epoch: 1,
            isTorThreadActive: true,
            hasActiveWork: true
        )
        guard case .pausedActiveDaemon(let pauseGen) = pauseResult else {
            return XCTFail("Expected pausedActiveDaemon")
        }
        XCTAssertFalse(state.isForegroundGenerationCurrent(gen1))
        XCTAssertTrue(state.isPauseGenerationCurrent(pauseGen))

        XCTAssertEqual(
            state.beginForegroundResume(epoch: 2, isTorThreadActive: true, hasActiveState: false),
            .shouldResume(wasPaused: true)
        )
        XCTAssertFalse(state.isPauseGenerationCurrent(pauseGen))

        let gen2 = state.advanceGeneration()
        XCTAssertTrue(state.isForegroundGenerationCurrent(gen2))
        XCTAssertFalse(state.isForegroundGenerationCurrent(gen1))
    }

    func testDisableNetworkPauseFlagTracksAndConsumesCleanly() {
        var state = TorBackgroundLifecycleState()

        XCTAssertEqual(
            state.beginBackgroundPause(epoch: 1, isTorThreadActive: true, hasActiveWork: true),
            .pausedActiveDaemon(generation: 1)
        )
        XCTAssertFalse(state.didSendDisableNetworkOnPause)

        state.recordDisableNetworkPaused()
        XCTAssertTrue(state.didSendDisableNetworkOnPause)

        XCTAssertEqual(
            state.beginForegroundResume(epoch: 2, isTorThreadActive: true, hasActiveState: false),
            .shouldResume(wasPaused: true)
        )
        XCTAssertTrue(state.consumePausedWithDisableNetwork())
        XCTAssertFalse(state.consumePausedWithDisableNetwork())
    }

    func testEpochlessDirectCallsWorkCorrectly() {
        var state = TorBackgroundLifecycleState()

        XCTAssertEqual(
            state.beginBackgroundPause(epoch: nil, isTorThreadActive: true, hasActiveWork: true),
            .pausedActiveDaemon(generation: 1)
        )
        XCTAssertTrue(state.isPausedForBackground)

        XCTAssertEqual(
            state.beginForegroundResume(epoch: nil, isTorThreadActive: true, hasActiveState: false),
            .shouldResume(wasPaused: true)
        )
        XCTAssertFalse(state.isPausedForBackground)
    }
}
