import Foundation

/// Pure, deterministic pause/resume/epoch state machine for `EmbeddedTorManager`.
///
/// Enforces four invariants across actor boundaries:
/// 1. `isPausedForBackground` is ALWAYS `true` while the app is backgrounded — even if
///    backgrounding arrives before `TorThread` spawns or before a queued `prewarmInBackground()`
///    enters the actor — preventing any Tor bootstrap or controller open while backgrounded.
/// 2. `needsResumeOnForeground` is tracked separately from `isPausedForBackground` so
///    foreground resume restarts Tor iff Tor was running, had active work cancelled, or received
///    a prewarm request while backgrounded, without prematurely booting Tor on clean installs.
/// 3. Monotonic `@MainActor` lifecycle epochs (`epoch: UInt64`) reject out-of-order cross-actor
///    delivery (a stale foreground resume can never unpause after a newer background pause, and
///    a stale background pause can never pause after a newer foreground resume).
/// 4. `lifecycleGeneration` invalidates any in-flight bootstrap, recovery, or pause task the
///    instant a superseding lifecycle transition occurs.
public struct TorBackgroundLifecycleState: Equatable, Sendable {
    /// Result of applying a background-pause transition.
    public enum BackgroundTransition: Equatable, Sendable {
        /// Ignored because a strictly newer lifecycle epoch was already applied.
        case ignoredStaleEpoch
        /// Ignored because Tor is already paused for background.
        case alreadyPaused
        /// Paused while no `TorThread` is active yet (no `DisableNetwork=1` needed).
        case pausedWithoutDaemon(generation: UInt64)
        /// Paused while `TorThread` is active (`DisableNetwork=1` should be issued).
        case pausedActiveDaemon(generation: UInt64)
    }

    /// Result of applying a foreground-resume transition.
    public enum ForegroundTransition: Equatable, Sendable {
        /// Ignored because a strictly newer lifecycle epoch was already applied.
        case ignoredStaleEpoch
        /// Unpaused (if paused), but Tor was never started and had no pending prewarm, so do not boot.
        case noOp
        /// Unpaused and should start or verify circuit recovery.
        case shouldResume(wasPaused: Bool)
    }

    /// `true` whenever the app is currently backgrounded/paused.
    public private(set) var isPausedForBackground: Bool = false
    /// `true` when foreground return should resume/start Tor even if `TorThread` is not yet active.
    public private(set) var needsResumeOnForeground: Bool = false
    /// Highest `@MainActor` lifecycle epoch applied so far (`0` if none applied).
    public private(set) var lastAppliedEpoch: UInt64 = 0
    /// Monotonically incremented on every pause or superseding bootstrap/recovery.
    public private(set) var lifecycleGeneration: UInt64 = 0
    /// `true` iff `SETCONF DisableNetwork=1` succeeded during the active background pause.
    public private(set) var didSendDisableNetworkOnPause: Bool = false

    public init() {}

    /// Applies a background-pause transition.
    ///
    /// - Parameters:
    ///   - epoch: Optional `@MainActor`-assigned monotonic lifecycle epoch. When present, any
    ///     epoch `<= lastAppliedEpoch` is rejected as stale.
    ///   - isTorThreadActive: Whether the singleton `TorThread` is currently running.
    ///   - hasActiveWork: Whether an active bootstrap, recovery, or non-idle daemon state was
    ///     present prior to cancellation.
    public mutating func beginBackgroundPause(
        epoch: UInt64?,
        isTorThreadActive: Bool,
        hasActiveWork: Bool
    ) -> BackgroundTransition {
        if let epoch {
            guard epoch > lastAppliedEpoch else {
                return .ignoredStaleEpoch
            }
            lastAppliedEpoch = epoch
        }

        guard !isPausedForBackground else {
            if isTorThreadActive || hasActiveWork {
                needsResumeOnForeground = true
            }
            return .alreadyPaused
        }

        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        isPausedForBackground = true
        didSendDisableNetworkOnPause = false
        if isTorThreadActive || hasActiveWork {
            needsResumeOnForeground = true
        }

        if isTorThreadActive {
            return .pausedActiveDaemon(generation: generation)
        }
        return .pausedWithoutDaemon(generation: generation)
    }

    /// Records a `prewarmInBackground` request.
    ///
    /// Returns `true` if prewarm may proceed immediately, or `false` if paused for background
    /// (in which case `needsResumeOnForeground` is latched so foreground resume starts Tor).
    public mutating func recordPrewarmRequest() -> Bool {
        if isPausedForBackground {
            needsResumeOnForeground = true
            return false
        }
        return true
    }

    /// Applies a foreground-resume transition.
    ///
    /// - Parameters:
    ///   - epoch: Optional `@MainActor`-assigned monotonic lifecycle epoch. When present, any
    ///     epoch `<= lastAppliedEpoch` is rejected as stale.
    ///   - isTorThreadActive: Whether the singleton `TorThread` is currently running.
    ///   - hasActiveState: Whether daemon state is non-idle (e.g. `.starting`, `.ready`, `.failed`).
    public mutating func beginForegroundResume(
        epoch: UInt64?,
        isTorThreadActive: Bool,
        hasActiveState: Bool
    ) -> ForegroundTransition {
        if let epoch {
            guard epoch > lastAppliedEpoch else {
                return .ignoredStaleEpoch
            }
            lastAppliedEpoch = epoch
        }

        let wasPaused = isPausedForBackground
        let shouldResume = needsResumeOnForeground || isTorThreadActive || hasActiveState
        isPausedForBackground = false
        needsResumeOnForeground = false

        guard shouldResume else {
            return .noOp
        }
        return .shouldResume(wasPaused: wasPaused)
    }

    /// Records that `SETCONF DisableNetwork=1` succeeded on C-Tor.
    public mutating func recordDisableNetworkPaused() {
        didSendDisableNetworkOnPause = true
    }

    /// Resets `didSendDisableNetworkOnPause` when spawning a brand-new `TorThread`.
    public mutating func resetDisableNetworkPauseFlag() {
        didSendDisableNetworkOnPause = false
    }

    /// Atomically reads and clears `didSendDisableNetworkOnPause` for a foreground recovery cycle.
    public mutating func consumePausedWithDisableNetwork() -> Bool {
        let wasPausedWithDisableNetwork = didSendDisableNetworkOnPause
        didSendDisableNetworkOnPause = false
        return wasPausedWithDisableNetwork
    }

    /// Increments and returns `lifecycleGeneration` for a new bootstrap or recovery pass.
    @discardableResult
    public mutating func advanceGeneration() -> UInt64 {
        lifecycleGeneration &+= 1
        return lifecycleGeneration
    }

    /// Returns `true` iff `generation` is still current and the daemon is not paused for background.
    public func isForegroundGenerationCurrent(_ generation: UInt64) -> Bool {
        generation == lifecycleGeneration && !isPausedForBackground
    }

    /// Returns `true` iff `generation` is still current and the daemon is still paused for background.
    public func isPauseGenerationCurrent(_ generation: UInt64) -> Bool {
        generation == lifecycleGeneration && isPausedForBackground
    }
}
