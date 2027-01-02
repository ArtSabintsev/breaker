import XCTest
@testable import WalletCore

final class AppLockPolicyTests: XCTestCase {
    // MARK: - Background Lock & Cold-Launch Crest

    func testBackgroundLocksImmediatelyWhenEnabledWithWallet() {
        XCTAssertTrue(
            AppLockPolicy.shouldLockOnBackground(
                isLockEnabled: true,
                hasWallet: true
            )
        )
        XCTAssertTrue(
            AppLockPolicy.shouldLockAfterBackground(
                isLockEnabled: true,
                hasWallet: true
            )
        )
    }

    func testBackgroundNeverLocksWhenDisabled() {
        XCTAssertFalse(
            AppLockPolicy.shouldLockOnBackground(
                isLockEnabled: false,
                hasWallet: true
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldLockAfterBackground(
                isLockEnabled: false,
                hasWallet: true
            )
        )
    }

    func testBackgroundNeverLocksWithoutWallet() {
        XCTAssertFalse(
            AppLockPolicy.shouldLockOnBackground(
                isLockEnabled: true,
                hasWallet: false
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldLockAfterBackground(
                isLockEnabled: true,
                hasWallet: false
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldLockOnBackground(
                isLockEnabled: false,
                hasWallet: false
            )
        )
    }

    func testColdLaunchCrestSuppressedWhenLaunchingLocked() {
        XCTAssertFalse(AppLockPolicy.shouldShowColdLaunchCrest(isLockedOnLaunch: true))
        XCTAssertTrue(AppLockPolicy.shouldShowColdLaunchCrest(isLockedOnLaunch: false))
    }

    // MARK: - Derived Phase Flags & Timer Budgets

    func testDerivedFlagsMatchSingleAuthPhase() {
        XCTAssertFalse(AppLockAuthPhase.idle.isAuthenticating)
        XCTAssertFalse(AppLockAuthPhase.idle.isUnlocking)
        XCTAssertFalse(AppLockAuthPhase.idle.isResumingFromAuth)

        let auth = AppLockAuthPhase.authenticating(didResignActive: true)
        XCTAssertTrue(auth.isAuthenticating)
        XCTAssertFalse(auth.isUnlocking)
        XCTAssertFalse(auth.isResumingFromAuth)

        let prep = AppLockAuthPhase.preparingUnlock(handoff: .awaitingActivation, depth: 1)
        XCTAssertFalse(prep.isAuthenticating)
        XCTAssertTrue(prep.isUnlocking)
        XCTAssertFalse(prep.isResumingFromAuth)
        XCTAssertTrue(prep.isPreparingAuthHandoff)

        let prepNone = AppLockAuthPhase.preparingUnlock(handoff: .none, depth: 1)
        XCTAssertTrue(prepNone.isUnlocking)
        XCTAssertFalse(prepNone.isPreparingAuthHandoff)

        XCTAssertTrue(AppLockAuthPhase.awaitingPostAuthActivation.isResumingFromAuth)
        XCTAssertFalse(AppLockAuthPhase.awaitingPostAuthActivation.isAuthenticating)
        XCTAssertFalse(AppLockAuthPhase.awaitingPostAuthActivation.isUnlocking)

        XCTAssertTrue(AppLockAuthPhase.awaitingLateResign.isResumingFromAuth)
        XCTAssertFalse(AppLockAuthPhase.awaitingLateResign.isAuthenticating)
        XCTAssertFalse(AppLockAuthPhase.awaitingLateResign.isUnlocking)
    }

    func testPostAuthTimerBudgetsNeverTickDuringPreparingUnlock() {
        // No timer in idle, authenticating, or preparingUnlock on either platform.
        for platform in [AppLockPlatform.iOS, AppLockPlatform.macOS] {
            XCTAssertNil(AppLockPolicy.postAuthTimerNanoseconds(for: .idle, platform: platform))
            XCTAssertNil(AppLockPolicy.postAuthTimerNanoseconds(for: .authenticating(didResignActive: true), platform: platform))
            XCTAssertNil(AppLockPolicy.postAuthTimerNanoseconds(for: .preparingUnlock(handoff: .awaitingActivation, depth: 1), platform: platform))
            XCTAssertNil(AppLockPolicy.postAuthTimerNanoseconds(for: .preparingUnlock(handoff: .awaitingLateResign, depth: 1), platform: platform))
        }

        // iOS: 12s watchdog for Dynamic Island teardown, 300ms bounded late-resign guard.
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: .awaitingPostAuthActivation, platform: .iOS),
            12_000_000_000
        )
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: .awaitingLateResign, platform: .iOS),
            300_000_000
        )

        // macOS: 650ms bounded Touch ID handoff, 250ms bounded late-resign guard.
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: .awaitingPostAuthActivation, platform: .macOS),
            650_000_000
        )
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: .awaitingLateResign, platform: .macOS),
            250_000_000
        )
    }

    // MARK: - Dynamic Island 2–8s Slow Activation & 12s Watchdog Recovery

    func testDynamicIslandSlowActivationNeverFlashesPrivacyCurtain() {
        // 1. Face ID starts, SpringBoard resigns active.
        var phase = AppLockPolicy.phaseOnBeginAuthentication()
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        XCTAssertEqual(phase, .authenticating(didResignActive: true))

        // 2. Face ID succeeds while live UIApplication.applicationState == .inactive;
        //    enters .preparingUnlock with zero timer ticking during cold-launch bootstrap.
        phase = AppLockPolicy.phaseOnBeginPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .preparingUnlock(handoff: .awaitingActivation, depth: 1))
        XCTAssertNil(AppLockPolicy.postAuthTimerNanoseconds(for: phase, platform: .iOS))

        // 3. prepareForUnlock() finishes while Dynamic Island still holds applicationState == .inactive.
        //    Transitions to .awaitingPostAuthActivation (12s safety watchdog).
        phase = AppLockPolicy.phaseOnFinishPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingPostAuthActivation)
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: phase, platform: .iOS),
            AppLockPolicy.iOSPostAuthActivationWatchdogNanoseconds
        )

        // 4. Throughout the 2–8s Dynamic Island teardown while unlocked & inactive:
        //    ZERO PrivacyCurtain flash, ZERO sensitive-content dismissal, auth remains valid.
        XCTAssertFalse(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldHideSensitiveContent(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
        XCTAssertTrue(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 7,
                currentGeneration: 7,
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )

        // 5. At t=6s, didBecomeActive arrives -> immediately clears back to .idle.
        phase = AppLockPolicy.phaseOnDidBecomeActive(phase)
        XCTAssertEqual(phase, .idle)

        // 6. Genuine App Switcher swipe 50ms later immediately covers with PrivacyCurtain
        //    and hides sensitive surfaces with 0ms delay.
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        XCTAssertEqual(phase, .idle)
        XCTAssertTrue(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true
            )
        )
        XCTAssertTrue(
            AppLockPolicy.shouldHideSensitiveContent(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
    }

    func testTwelveSecondWatchdogCoversUserParkedInAppSwitcher() {
        // User authenticates (resigned active), unlock finishes into .awaitingPostAuthActivation,
        // and user immediately parks in App Switcher / Control Center without backgrounding.
        var phase = AppLockPolicy.phaseOnBeginAuthentication()
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        phase = AppLockPolicy.phaseOnFinishAuthentication(
            from: phase,
            promptMayHavePresented: true,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingPostAuthActivation)

        // When the 12s watchdog expires and live OS is still inactive, manager transitions to .idle.
        phase = .idle
        XCTAssertTrue(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true
            )
        )
        XCTAssertTrue(
            AppLockPolicy.shouldHideSensitiveContent(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
        XCTAssertFalse(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 1,
                currentGeneration: 1,
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
    }

    // MARK: - Bounded Late-Resign Window Never Escalates to 12s Watchdog

    func testBoundedLateResignWindowNeverEscalatesToWatchdog() {
        // evaluatePolicy returns while OS is still .active and willResignActive hasn't fired yet.
        var phase = AppLockPolicy.phaseOnBeginAuthentication()
        phase = AppLockPolicy.phaseOnFinishAuthentication(
            from: phase,
            promptMayHavePresented: true,
            isAppCurrentlyActive: true,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingLateResign)
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: phase, platform: .iOS),
            300_000_000
        )
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: phase, platform: .macOS),
            250_000_000
        )

        // Delayed CoreAuth willResignActive arrives 80ms later:
        // MUST stay in .awaitingLateResign and NEVER escalate to .awaitingPostAuthActivation!
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        XCTAssertEqual(phase, .awaitingLateResign)

        // During the remaining bounded window, PrivacyCurtain & sensitive dismissal stay suppressed.
        XCTAssertFalse(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldHideSensitiveContent(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )

        // didBecomeActive cancels .awaitingLateResign immediately -> .idle.
        phase = AppLockPolicy.phaseOnDidBecomeActive(phase)
        XCTAssertEqual(phase, .idle)
    }

    func testAuthCompletingAfterBothResignAndActivateReturnsDirectlyToIdle() {
        // willResignActive AND didBecomeActive already occurred before evaluatePolicy resumed.
        var phase = AppLockPolicy.phaseOnBeginAuthentication()
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        phase = AppLockPolicy.phaseOnDidBecomeActive(phase)
        XCTAssertEqual(phase, .authenticating(didResignActive: true))

        phase = AppLockPolicy.phaseOnFinishAuthentication(
            from: phase,
            promptMayHavePresented: true,
            isAppCurrentlyActive: true,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        // Live OS is already active after resign+activate -> goes straight to .idle (zero grace).
        XCTAssertEqual(phase, .idle)
    }

    func testPromptNeverPresentedErrorReturnsDirectlyToIdle() {
        // e.g. LAError.passcodeNotSet or .biometryNotAvailable where no system sheet appeared.
        let phase = AppLockPolicy.phaseOnBeginAuthentication()
        let next = AppLockPolicy.phaseOnFinishAuthentication(
            from: phase,
            promptMayHavePresented: false,
            isAppCurrentlyActive: true,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(next, .idle)
    }

    // MARK: - Slow prepareForUnlock() on iOS & macOS (Build 54 Regression Fix)

    func testSlowPrepareForUnlockOnMacDoesNotAbortTouchIDUnlock() {
        // 1. macOS Touch ID prompt runs and resigns active.
        var phase = AppLockPolicy.phaseOnBeginAuthentication()
        phase = AppLockPolicy.phaseOnWillResignActive(phase)

        // 2. Touch ID succeeds -> enters .preparingUnlock; NO 650ms timer ticks during bootstrap!
        phase = AppLockPolicy.phaseOnBeginPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .preparingUnlock(handoff: .awaitingActivation, depth: 1))
        XCTAssertNil(AppLockPolicy.postAuthTimerNanoseconds(for: phase, platform: .macOS))

        // 3. Even if prepareForUnlock() took 1.5s (> 650ms) and Touch ID sheet is still dismissing:
        //    Finishing prepareForUnlock() transitions to .awaitingPostAuthActivation (starts 650ms NOW),
        //    so macOS does NOT falsely abort the unlock!
        phase = AppLockPolicy.phaseOnFinishPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingPostAuthActivation)
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: phase, platform: .macOS),
            650_000_000
        )
        XCTAssertFalse(
            AppLockPolicy.shouldAbortMacUnlockWhenInactive(
                authPhase: phase,
                isSceneInactive: true,
                hasPresentedSystemPanel: false
            )
        )
    }

    func testGenuineAppSwitchAfterActivationDuringPrepareForUnlockCoversImmediately() {
        // 1. Auth resigned active -> entered .preparingUnlock(.awaitingActivation).
        var phase = AppLockPolicy.phaseOnBeginAuthentication()
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        phase = AppLockPolicy.phaseOnBeginPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )

        // 2. didBecomeActive arrives mid-prepareForUnlock -> handoff becomes .none.
        phase = AppLockPolicy.phaseOnDidBecomeActive(phase)
        XCTAssertEqual(phase, .preparingUnlock(handoff: .none, depth: 1))
        XCTAssertFalse(phase.isPreparingAuthHandoff)

        // 3. User genuinely swipes to App Switcher (iOS) or switches to Safari (macOS)
        //    while prepareForUnlock() is still running. willResignActive MUST NOT re-arm handoff!
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        XCTAssertEqual(phase, .preparingUnlock(handoff: .none, depth: 1))

        // 4. prepareForUnlock() finishes while OS is inactive -> transitions directly to .idle!
        phase = AppLockPolicy.phaseOnFinishPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .idle)

        // iOS immediately shows PrivacyCurtain on frame 0; macOS immediately aborts unlock!
        XCTAssertTrue(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true
            )
        )
        XCTAssertTrue(
            AppLockPolicy.shouldAbortMacUnlockWhenInactive(
                authPhase: phase,
                isSceneInactive: true,
                hasPresentedSystemPanel: false
            )
        )
    }

    func testWarmUnlockWithoutResignPreservesLateResignGuardAcrossFastPrepare() {
        // Warm unlock where prepareForUnlock returns immediately while live OS is active
        // and delayed CoreAuth willResignActive hasn't fired yet.
        var phase = AppLockPolicy.phaseOnBeginAuthentication()
        phase = AppLockPolicy.phaseOnBeginPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: true,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .preparingUnlock(handoff: .awaitingLateResign, depth: 1))

        phase = AppLockPolicy.phaseOnFinishPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: true,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingLateResign)
    }

    func testReentrantPrepareForUnlockTracksDepthSafely() {
        var phase = AppLockPolicy.phaseOnBeginAuthentication()
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        phase = AppLockPolicy.phaseOnBeginPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        // Overlapping standalone prepareForUnlock increments depth and preserves .awaitingActivation.
        phase = AppLockPolicy.phaseOnBeginPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .preparingUnlock(handoff: .awaitingActivation, depth: 2))

        // First exit drops depth to 1, stays in .preparingUnlock.
        phase = AppLockPolicy.phaseOnFinishPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .preparingUnlock(handoff: .awaitingActivation, depth: 1))
        XCTAssertTrue(phase.isUnlocking)

        // Final exit enters .awaitingPostAuthActivation.
        phase = AppLockPolicy.phaseOnFinishPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingPostAuthActivation)
        XCTAssertFalse(phase.isUnlocking)
    }

    // MARK: - Cancelled / Failed Face ID on Unlocked Screens

    func testCancelledOrFailedAuthOnUnlockedScreenUsesCleanHandoffWithoutFlash() {
        // Simulates Send / Settings / Backup / Watch-Only Face ID prompt cancelled or failed
        // while Dynamic Island still keeps applicationState == .inactive.
        var phase = AppLockPolicy.phaseOnBeginAuthentication()
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        phase = AppLockPolicy.phaseOnFinishAuthentication(
            from: phase,
            promptMayHavePresented: true,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingPostAuthActivation)
        XCTAssertFalse(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldHideSensitiveContent(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
    }

    func testRetryOnLockScreenWhileStillInactivePreservesPostAuthActivationWatchdog() {
        // 1. First Face ID / Touch ID attempt on cold launch resigns active, then is cancelled/fails.
        var phase = AppLockPolicy.phaseOnBeginAuthentication(from: .idle, isAppCurrentlyActive: true)
        phase = AppLockPolicy.phaseOnWillResignActive(phase)
        phase = AppLockPolicy.phaseOnFinishAuthentication(
            from: phase,
            promptMayHavePresented: true,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingPostAuthActivation)

        // 2. User immediately taps "Unlock" while OS is STILL inactive (no second willResignActive fires).
        phase = AppLockPolicy.phaseOnBeginAuthentication(from: phase, isAppCurrentlyActive: false)
        XCTAssertEqual(phase, .authenticating(didResignActive: true))

        // 3. Second prompt succeeds and enters prepareForUnlock -> finishes while OS is still inactive.
        //    MUST enter .awaitingPostAuthActivation (12s iOS / 650ms macOS), NOT .awaitingLateResign (300ms / 250ms)!
        phase = AppLockPolicy.phaseOnBeginPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .preparingUnlock(handoff: .awaitingActivation, depth: 1))

        phase = AppLockPolicy.phaseOnFinishPreparingUnlock(
            from: phase,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingPostAuthActivation)
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: phase, platform: .iOS),
            12_000_000_000
        )
        XCTAssertEqual(
            AppLockPolicy.postAuthTimerNanoseconds(for: phase, platform: .macOS),
            650_000_000
        )
        XCTAssertFalse(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true
            )
        )
    }

    func testConsecutiveUnlockedPromptDuringDynamicIslandTeardownDoesNotFlashOrDismissSecrets() {
        // User just unlocked (still in .awaitingPostAuthActivation while Dynamic Island holds .inactive)
        // and immediately taps Recovery Words / Watch-Only Keys / Send.
        var phase = AppLockAuthPhase.awaitingPostAuthActivation

        // Starting the second prompt while already inactive preserves didResignActive = true
        // even though UIKit does not deliver a duplicate willResignActiveNotification.
        phase = AppLockPolicy.phaseOnBeginAuthentication(from: phase, isAppCurrentlyActive: false)
        XCTAssertEqual(phase, .authenticating(didResignActive: true))

        // Second prompt finishes while Dynamic Island still holds applicationState == .inactive ->
        // returns to .awaitingPostAuthActivation (12s watchdog), NOT .awaitingLateResign (300ms).
        phase = AppLockPolicy.phaseOnFinishAuthentication(
            from: phase,
            promptMayHavePresented: true,
            isAppCurrentlyActive: false,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(phase, .awaitingPostAuthActivation)
        XCTAssertFalse(
            AppLockPolicy.shouldHideSensitiveContent(
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
        XCTAssertTrue(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 5,
                currentGeneration: 5,
                isLocked: false,
                authPhase: phase,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )

        // If OS instead became .active before the second prompt finished, transitions straight to .idle.
        let activeFinish = AppLockPolicy.phaseOnFinishAuthentication(
            from: .authenticating(didResignActive: true),
            promptMayHavePresented: true,
            isAppCurrentlyActive: true,
            isSceneBackgrounded: false,
            wasInvalidated: false
        )
        XCTAssertEqual(activeFinish, .idle)
    }

    // MARK: - Background, Protected Data Unavailable, and Force Lock / lockNow()

    func testBackgroundAndForceLockCancelPostAuthPhasesImmediately() {
        XCTAssertEqual(
            AppLockPolicy.phaseOnBackgroundOrForceLock(.awaitingPostAuthActivation),
            .idle
        )
        XCTAssertEqual(
            AppLockPolicy.phaseOnBackgroundOrForceLock(.awaitingLateResign),
            .idle
        )
        // While evaluatePolicy is still awaiting, keep .authenticating (blocking re-entry)
        // but clear didResignActive so completion can never escalate to the watchdog.
        XCTAssertEqual(
            AppLockPolicy.phaseOnBackgroundOrForceLock(.authenticating(didResignActive: true)),
            .authenticating(didResignActive: false)
        )
        // While prepareForUnlock is still running, keep depth but clear handoff.
        XCTAssertEqual(
            AppLockPolicy.phaseOnBackgroundOrForceLock(.preparingUnlock(handoff: .awaitingActivation, depth: 2)),
            .preparingUnlock(handoff: .none, depth: 2)
        )

        // Completion after backgrounding/invalidation always returns .idle.
        XCTAssertEqual(
            AppLockPolicy.phaseOnFinishAuthentication(
                from: .authenticating(didResignActive: true),
                promptMayHavePresented: true,
                isAppCurrentlyActive: false,
                isSceneBackgrounded: true,
                wasInvalidated: false
            ),
            .idle
        )
        XCTAssertEqual(
            AppLockPolicy.phaseOnFinishAuthentication(
                from: .authenticating(didResignActive: true),
                promptMayHavePresented: true,
                isAppCurrentlyActive: false,
                isSceneBackgrounded: false,
                wasInvalidated: true
            ),
            .idle
        )
    }

    // MARK: - Unified Privacy Cover, Sensitive Content, and Authorization Validity

    func testPrivacyCoverAndSensitiveContentPredicatesStayAligned() {
        // Locked: LockOverlayView covers content -> PrivacyCurtain false, SensitiveContent true.
        XCTAssertFalse(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: true,
                authPhase: .idle,
                isSceneBackgrounded: true,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true
            )
        )
        XCTAssertTrue(
            AppLockPolicy.shouldHideSensitiveContent(
                isLocked: true,
                authPhase: .idle,
                isSceneBackgrounded: false,
                isSceneInactive: false
            )
        )

        // Backgrounded while unlocked (App Lock OFF): ALWAYS covers & hides, even if
        // an auth prompt was mid-flight when the user backgrounded the app!
        XCTAssertTrue(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: .authenticating(didResignActive: true),
                isSceneBackgrounded: true,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true
            )
        )
        XCTAssertTrue(
            AppLockPolicy.shouldHideSensitiveContent(
                isLocked: false,
                authPhase: .authenticating(didResignActive: true),
                isSceneBackgrounded: true,
                isSceneInactive: true
            )
        )

        // Cold launch before first activation: PrivacyCurtain suppressed over launch crest.
        XCTAssertFalse(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: .idle,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: false
            )
        )

        // macOS NSOpenPanel / NSSavePanel while frontmost suppresses both predicates.
        XCTAssertFalse(
            AppLockPolicy.shouldShowPrivacyCover(
                isLocked: false,
                authPhase: .idle,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasActivatedAtLeastOnce: true,
                hasPresentedSystemPanel: true
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldHideSensitiveContent(
                isLocked: false,
                authPhase: .idle,
                isSceneBackgrounded: false,
                isSceneInactive: true,
                hasPresentedSystemPanel: true
            )
        )

        // Invariant: whenever shouldShowPrivacyCover is true, shouldHideSensitiveContent MUST be true.
        let phases: [AppLockAuthPhase] = [
            .idle,
            .authenticating(didResignActive: false),
            .authenticating(didResignActive: true),
            .preparingUnlock(handoff: .none, depth: 1),
            .preparingUnlock(handoff: .awaitingActivation, depth: 1),
            .awaitingPostAuthActivation,
            .awaitingLateResign,
        ]
        for isLocked in [false, true] {
            for phase in phases {
                for bg in [false, true] {
                    for inactive in [false, true] {
                        for activated in [false, true] {
                            for panel in [false, true] {
                                let cover = AppLockPolicy.shouldShowPrivacyCover(
                                    isLocked: isLocked,
                                    authPhase: phase,
                                    isSceneBackgrounded: bg,
                                    isSceneInactive: inactive,
                                    hasActivatedAtLeastOnce: activated,
                                    hasPresentedSystemPanel: panel
                                )
                                let hide = AppLockPolicy.shouldHideSensitiveContent(
                                    isLocked: isLocked,
                                    authPhase: phase,
                                    isSceneBackgrounded: bg,
                                    isSceneInactive: inactive,
                                    hasPresentedSystemPanel: panel
                                )
                                if cover {
                                    XCTAssertTrue(
                                        hide,
                                        "PrivacyCover implies HideSensitiveContent (locked=\(isLocked), phase=\(phase), bg=\(bg), inactive=\(inactive), panel=\(panel))"
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testAuthorizationValidityRespectsGenerationLockBackgroundAndAuthPhase() {
        // Active foreground with matching generation -> valid.
        XCTAssertTrue(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 3,
                currentGeneration: 3,
                isLocked: false,
                authPhase: .idle,
                isSceneBackgrounded: false,
                isSceneInactive: false
            )
        )
        // Inactive during post-auth Dynamic Island teardown -> still valid.
        XCTAssertTrue(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 3,
                currentGeneration: 3,
                isLocked: false,
                authPhase: .awaitingPostAuthActivation,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
        // Inactive during bounded late-resign window -> still valid.
        XCTAssertTrue(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 3,
                currentGeneration: 3,
                isLocked: false,
                authPhase: .awaitingLateResign,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
        // Inactive in .idle (App Switcher swipe) -> INVALID.
        XCTAssertFalse(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 3,
                currentGeneration: 3,
                isLocked: false,
                authPhase: .idle,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
        // Generation mismatch -> INVALID.
        XCTAssertFalse(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 3,
                currentGeneration: 4,
                isLocked: false,
                authPhase: .idle,
                isSceneBackgrounded: false,
                isSceneInactive: false
            )
        )
        // Backgrounded or locked -> INVALID even if generation matches.
        XCTAssertFalse(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 3,
                currentGeneration: 3,
                isLocked: true,
                authPhase: .awaitingPostAuthActivation,
                isSceneBackgrounded: false,
                isSceneInactive: true
            )
        )
        XCTAssertFalse(
            AppLockPolicy.isAuthorizationStillValid(
                capturedGeneration: 3,
                currentGeneration: 3,
                isLocked: false,
                authPhase: .awaitingPostAuthActivation,
                isSceneBackgrounded: true,
                isSceneInactive: true
            )
        )
    }

    func testMacUnlockAbortsWhenInactiveWithoutActiveHandoff() {
        XCTAssertTrue(
            AppLockPolicy.shouldAbortMacUnlockWhenInactive(
                authPhase: .idle,
                isSceneInactive: true,
                hasPresentedSystemPanel: false
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldAbortMacUnlockWhenInactive(
                authPhase: .awaitingPostAuthActivation,
                isSceneInactive: true,
                hasPresentedSystemPanel: false
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldAbortMacUnlockWhenInactive(
                authPhase: .awaitingLateResign,
                isSceneInactive: true,
                hasPresentedSystemPanel: false
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldAbortMacUnlockWhenInactive(
                authPhase: .idle,
                isSceneInactive: false,
                hasPresentedSystemPanel: false
            )
        )
        XCTAssertFalse(
            AppLockPolicy.shouldAbortMacUnlockWhenInactive(
                authPhase: .idle,
                isSceneInactive: true,
                hasPresentedSystemPanel: true
            )
        )
    }
}
