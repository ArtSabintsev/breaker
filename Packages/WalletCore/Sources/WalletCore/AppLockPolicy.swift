import Foundation

/// Target Apple platform for platform-specific post-authentication handoff windows.
public enum AppLockPlatform: Equatable, Sendable {
    case iOS
    case macOS
}

/// Captures how an in-flight `prepareForUnlock()` relates to an immediately preceding
/// biometric/passcode prompt so post-auth handoff timers start *only after*
/// `prepareForUnlock()` completes and never confuse a post-activation App Switcher
/// swipe or macOS app switch with the auth prompt itself.
public enum PostAuthHandoff: Equatable, Sendable {
    /// No preceding auth prompt (e.g. prewarm reverification) or `didBecomeActive` already arrived.
    case none
    /// Preceding auth prompt resigned active and the OS is still inactive awaiting `didBecomeActive`.
    case awaitingActivation
    /// Preceding auth prompt returned without resigning active; guard against delayed CoreAuth resign.
    case awaitingLateResign

    public var logDescription: String {
        switch self {
        case .none: return "none"
        case .awaitingActivation: return "awaitingActivation"
        case .awaitingLateResign: return "awaitingLateResign"
        }
    }
}

/// Single authoritative authentication & post-auth handoff lifecycle phase.
///
/// Replaces scattered booleans and competing timers so UI visibility (`PrivacyCurtain`,
/// backup sheet dismissal, secret hiding) and unlock preparation share one deterministic
/// state machine.
public enum AppLockAuthPhase: Equatable, Sendable {
    /// No authentication prompt, unlock preparation, or post-auth handoff is in flight.
    case idle
    /// An `LAContext.evaluatePolicy` prompt is actively presented.
    case authenticating(didResignActive: Bool)
    /// `prepareForUnlock()` is running behind the lock overlay; no post-auth expiry timer ticks.
    case preparingUnlock(handoff: PostAuthHandoff, depth: Int)
    /// Our own auth prompt caused `willResignActive` and live OS state is still inactive;
    /// awaiting `didBecomeActive` (backed by a 12s iOS safety watchdog / 650ms macOS window).
    case awaitingPostAuthActivation
    /// Auth returned while live OS state was active (without `willResignActive` firing during auth);
    /// strictly bounded guard (300ms iOS / 250ms macOS) against delayed CoreAuth `willResignActive`.
    /// Never escalates into `.awaitingPostAuthActivation`.
    case awaitingLateResign

    public var isAuthenticating: Bool {
        if case .authenticating = self { return true }
        return false
    }

    public var isUnlocking: Bool {
        if case .preparingUnlock = self { return true }
        return false
    }

    public var isResumingFromAuth: Bool {
        switch self {
        case .awaitingPostAuthActivation, .awaitingLateResign:
            return true
        case .idle, .authenticating, .preparingUnlock:
            return false
        }
    }

    /// True while `prepareForUnlock()` is carrying an unfinished post-auth dismissal handoff
    /// (i.e. `didBecomeActive` has not yet arrived after the auth prompt).
    public var isPreparingAuthHandoff: Bool {
        guard case .preparingUnlock(let handoff, _) = self else { return false }
        return handoff != .none
    }

    /// Secret-free summary string safe for `OSLog` breadcrumbs.
    public var logDescription: String {
        switch self {
        case .idle:
            return "idle"
        case .authenticating(let didResignActive):
            return "authenticating(resigned:\(didResignActive))"
        case .preparingUnlock(let handoff, let depth):
            return "preparingUnlock(\(handoff.logDescription),depth:\(depth))"
        case .awaitingPostAuthActivation:
            return "awaitingPostAuthActivation"
        case .awaitingLateResign:
            return "awaitingLateResign"
        }
    }
}

/// Pure, deterministic evaluation rules and auth-lifecycle transitions for App Lock.
///
/// App Lock always requires authentication immediately whenever Breaker leaves the
/// foreground (backgrounding, device lock, screen sleep, cold launch, or manual lock) —
/// there is no configurable grace timeout.
public enum AppLockPolicy {
    /// 12-second iOS safety watchdog for `.awaitingPostAuthActivation` (safely above
    /// Dynamic Island's 2–8s inactive teardown while still covering a user who parks
    /// immediately in App Switcher or Control Center).
    public static let iOSPostAuthActivationWatchdogNanoseconds: UInt64 = 12_000_000_000
    /// 300ms strictly bounded iOS guard for delayed CoreAuth `willResignActive`.
    public static let iOSLateResignWindowNanoseconds: UInt64 = 300_000_000
    /// 650ms bounded macOS Touch ID dismissal handoff window (starts *after* `prepareForUnlock`).
    public static let macOSPostAuthActivationWindowNanoseconds: UInt64 = 650_000_000
    /// 250ms strictly bounded macOS guard for delayed CoreAuth `didResignActive`.
    public static let macOSLateResignWindowNanoseconds: UInt64 = 250_000_000

    /// Returns `true` when leaving the foreground should engage App Lock immediately.
    public static func shouldLockOnBackground(
        isLockEnabled: Bool,
        hasWallet: Bool
    ) -> Bool {
        isLockEnabled && hasWallet
    }

    /// Returns `true` when returning from background should engage App Lock.
    ///
    /// Security invariant:
    /// - When App Lock is enabled and a wallet exists, returning from background always
    ///   locks immediately with zero grace window.
    public static func shouldLockAfterBackground(
        isLockEnabled: Bool,
        hasWallet: Bool
    ) -> Bool {
        isLockEnabled && hasWallet
    }

    /// Returns `true` only when the cold-launch crest should be shown.
    /// When the app launches locked behind Face ID / Touch ID / passcode, the lock overlay
    /// is the launch surface and no post-unlock splash interstitial should appear.
    public static func shouldShowColdLaunchCrest(isLockedOnLaunch: Bool) -> Bool {
        !isLockedOnLaunch
    }

    // MARK: - Auth-Lifecycle State Transitions

    /// Timer duration (in nanoseconds) associated with `phase` on `platform`, or `nil`
    /// when no post-auth timer should be running (including during `.preparingUnlock`).
    public static func postAuthTimerNanoseconds(
        for phase: AppLockAuthPhase,
        platform: AppLockPlatform
    ) -> UInt64? {
        switch (phase, platform) {
        case (.awaitingPostAuthActivation, .iOS):
            return iOSPostAuthActivationWatchdogNanoseconds
        case (.awaitingPostAuthActivation, .macOS):
            return macOSPostAuthActivationWindowNanoseconds
        case (.awaitingLateResign, .iOS):
            return iOSLateResignWindowNanoseconds
        case (.awaitingLateResign, .macOS):
            return macOSLateResignWindowNanoseconds
        case (.idle, _), (.authenticating, _), (.preparingUnlock, _):
            return nil
        }
    }

    /// Enters `.authenticating` when `LAContext.evaluatePolicy` starts.
    ///
    /// Preserves `didResignActive = true` if the OS is already inactive or we are still in
    /// `.awaitingPostAuthActivation` (e.g. retrying Face ID / Touch ID on the lock screen or
    /// triggering a second unlocked prompt during Dynamic Island's 2–8s inactive teardown,
    /// where UIKit/AppKit will not post another `willResignActive`).
    public static func phaseOnBeginAuthentication(
        from currentPhase: AppLockAuthPhase = .idle,
        isAppCurrentlyActive: Bool = true
    ) -> AppLockAuthPhase {
        let alreadyResigned = !isAppCurrentlyActive || currentPhase == .awaitingPostAuthActivation
        return .authenticating(didResignActive: alreadyResigned)
    }

    /// Updates `phase` when `willResignActive` / `didResignActive` arrives.
    ///
    /// Invariants:
    /// - Records `didResignActive = true` only while `.authenticating`.
    /// - Never escalates `.awaitingLateResign` into `.awaitingPostAuthActivation` (12s watchdog).
    /// - Never restores an already-completed `.preparingUnlock(handoff: .none, ...)` back to `.awaitingActivation`.
    public static func phaseOnWillResignActive(_ phase: AppLockAuthPhase) -> AppLockAuthPhase {
        switch phase {
        case .authenticating:
            return .authenticating(didResignActive: true)
        case .idle, .preparingUnlock, .awaitingPostAuthActivation, .awaitingLateResign:
            return phase
        }
    }

    /// Updates `phase` when `didBecomeActive` arrives.
    ///
    /// Invariants:
    /// - Immediately ends `.awaitingPostAuthActivation` and `.awaitingLateResign` -> `.idle`.
    /// - Marks `.preparingUnlock` handoff as `.none` so any subsequent App Switcher swipe or
    ///   macOS app switch during `prepareForUnlock()` is treated as genuine user departure.
    /// - Keeps `.authenticating(didResignActive:)` intact so completion knows resign+activate
    ///   already completed when checking live OS state.
    public static func phaseOnDidBecomeActive(_ phase: AppLockAuthPhase) -> AppLockAuthPhase {
        switch phase {
        case .idle, .awaitingPostAuthActivation, .awaitingLateResign:
            return .idle
        case .authenticating:
            return phase
        case .preparingUnlock(_, let depth):
            return .preparingUnlock(handoff: .none, depth: depth)
        }
    }

    /// Updates `phase` when backgrounding, device lock/sleep, protected data unavailable,
    /// `lockNow()`, `lockIfEnabled(force: true)`, or fresh-install reset interrupts the app.
    ///
    /// Invariants:
    /// - Immediately resets `.awaitingPostAuthActivation` and `.awaitingLateResign` to `.idle`.
    /// - Preserves `.authenticating` (blocking overlapping `LAContext` prompts) and
    ///   `.preparingUnlock` depth, while clearing any pending post-auth handoff so completion
    ///   can never enter a grace window.
    public static func phaseOnBackgroundOrForceLock(_ phase: AppLockAuthPhase) -> AppLockAuthPhase {
        switch phase {
        case .idle, .awaitingPostAuthActivation, .awaitingLateResign:
            return .idle
        case .authenticating:
            return .authenticating(didResignActive: false)
        case .preparingUnlock(_, let depth):
            return .preparingUnlock(handoff: .none, depth: depth)
        }
    }

    /// Computes the next phase when `LAContext.evaluatePolicy` finishes without transitioning
    /// directly into `prepareForUnlock()` (used for cancelled/failed prompts, unlocked-screen
    /// re-auth on Send/Settings/Backup/Watch-Only, and unlock when no prepare hook is set).
    public static func phaseOnFinishAuthentication(
        from currentPhase: AppLockAuthPhase,
        promptMayHavePresented: Bool,
        isAppCurrentlyActive: Bool,
        isSceneBackgrounded: Bool,
        wasInvalidated: Bool
    ) -> AppLockAuthPhase {
        let didResignDuringAuth: Bool
        if case .authenticating(let resigned) = currentPhase {
            didResignDuringAuth = resigned
        } else {
            didResignDuringAuth = false
        }

        guard !isSceneBackgrounded, !wasInvalidated else {
            return .idle
        }
        guard promptMayHavePresented || didResignDuringAuth else {
            return .idle
        }
        if didResignDuringAuth {
            return isAppCurrentlyActive ? .idle : .awaitingPostAuthActivation
        }
        return .awaitingLateResign
    }

    /// Transitions into `.preparingUnlock` (either atomically from `.authenticating` on unlock
    /// success, or standalone during prewarm reverification / App-Lock-off launch).
    /// No post-auth expiry timer ticks while in `.preparingUnlock`.
    public static func phaseOnBeginPreparingUnlock(
        from currentPhase: AppLockAuthPhase,
        isAppCurrentlyActive: Bool,
        isSceneBackgrounded: Bool,
        wasInvalidated: Bool
    ) -> AppLockAuthPhase {
        switch currentPhase {
        case .authenticating(let didResignActive):
            let handoff: PostAuthHandoff
            if isSceneBackgrounded || wasInvalidated {
                handoff = .none
            } else if didResignActive {
                handoff = isAppCurrentlyActive ? .none : .awaitingActivation
            } else {
                handoff = .awaitingLateResign
            }
            return .preparingUnlock(handoff: handoff, depth: 1)
        case .preparingUnlock(let existingHandoff, let depth):
            let nextHandoff: PostAuthHandoff = (isSceneBackgrounded || wasInvalidated) ? .none : existingHandoff
            return .preparingUnlock(handoff: nextHandoff, depth: depth + 1)
        case .idle, .awaitingPostAuthActivation, .awaitingLateResign:
            return .preparingUnlock(handoff: .none, depth: 1)
        }
    }

    /// Transitions out of `.preparingUnlock` once `prepareForUnlock()` finishes, consulting
    /// live OS active state to decide whether a post-auth handoff timer should start *now*.
    public static func phaseOnFinishPreparingUnlock(
        from currentPhase: AppLockAuthPhase,
        isAppCurrentlyActive: Bool,
        isSceneBackgrounded: Bool,
        wasInvalidated: Bool
    ) -> AppLockAuthPhase {
        guard case .preparingUnlock(let handoff, let depth) = currentPhase else {
            return currentPhase
        }
        if depth > 1 {
            let nextHandoff: PostAuthHandoff = (isSceneBackgrounded || wasInvalidated) ? .none : handoff
            return .preparingUnlock(handoff: nextHandoff, depth: depth - 1)
        }
        guard !isSceneBackgrounded, !wasInvalidated else {
            return .idle
        }
        switch handoff {
        case .none:
            return .idle
        case .awaitingActivation:
            return isAppCurrentlyActive ? .idle : .awaitingPostAuthActivation
        case .awaitingLateResign:
            return .awaitingLateResign
        }
    }

    // MARK: - Visibility & Authorization Predicates

    /// Returns `true` when `PrivacyCurtain` should cover unlocked content (e.g. App Switcher
    /// snapshot, background state, or unfocused macOS window).
    public static func shouldShowPrivacyCover(
        isLocked: Bool,
        authPhase: AppLockAuthPhase,
        isSceneBackgrounded: Bool,
        isSceneInactive: Bool,
        hasActivatedAtLeastOnce: Bool,
        hasPresentedSystemPanel: Bool = false
    ) -> Bool {
        guard !isLocked else { return false }
        if isSceneBackgrounded {
            return true
        }
        if hasPresentedSystemPanel {
            return false
        }
        switch authPhase {
        case .authenticating, .awaitingPostAuthActivation, .awaitingLateResign:
            return false
        case .idle, .preparingUnlock:
            return isSceneInactive && hasActivatedAtLeastOnce
        }
    }

    /// Canonical predicate for hiding/dismissing sensitive surfaces (recovery word reveal,
    /// WIF private key backup sheet, watch-only key export, onboarding secret reveal).
    ///
    /// Security invariants:
    /// - Always `true` when locked or backgrounded (even when App Lock is OFF).
    /// - Suppressed only during our own auth prompt or its bounded post-auth dismissal handoff
    ///   (or while a macOS `NSOpenPanel`/`NSSavePanel` is presented frontmost).
    /// - Always `true` whenever `shouldShowPrivacyCover` is `true`.
    public static func shouldHideSensitiveContent(
        isLocked: Bool,
        authPhase: AppLockAuthPhase,
        isSceneBackgrounded: Bool,
        isSceneInactive: Bool,
        hasPresentedSystemPanel: Bool = false
    ) -> Bool {
        if isLocked || isSceneBackgrounded {
            return true
        }
        if hasPresentedSystemPanel {
            return false
        }
        switch authPhase {
        case .authenticating, .awaitingPostAuthActivation, .awaitingLateResign:
            return false
        case .idle, .preparingUnlock:
            return isSceneInactive
        }
    }

    /// Returns `true` while an authorization captured at `capturedGeneration` has not been
    /// invalidated by locking, backgrounding, sleep, or leaving the foreground.
    public static func isAuthorizationStillValid(
        capturedGeneration: UInt64,
        currentGeneration: UInt64,
        isLocked: Bool,
        authPhase: AppLockAuthPhase,
        isSceneBackgrounded: Bool,
        isSceneInactive: Bool
    ) -> Bool {
        guard capturedGeneration == currentGeneration,
              !isLocked,
              !isSceneBackgrounded else {
            return false
        }
        if isSceneInactive {
            return authPhase.isResumingFromAuth
        }
        return true
    }

    /// On macOS, returns `true` if the app is no longer active after `prepareForUnlock()`
    /// and no post-auth dismissal handoff is active (e.g. `didBecomeActive` already arrived
    /// and the user then switched to another app while cold-launch wallet open was running),
    /// so Breaker must remain locked.
    public static func shouldAbortMacUnlockWhenInactive(
        authPhase: AppLockAuthPhase,
        isSceneInactive: Bool,
        hasPresentedSystemPanel: Bool
    ) -> Bool {
        !authPhase.isResumingFromAuth && isSceneInactive && !hasPresentedSystemPanel
    }
}
