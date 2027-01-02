import Foundation
import Network
import WalletCore
#if os(iOS)
import UIKit
#endif
#if canImport(CTorNoLzma)
import CTorNoLzma
#elseif canImport(CTor)
import CTor
#endif
#if canImport(TorCore)
@preconcurrency import TorCore
#endif

/// Live lifecycle status of Breaker's embedded Tor daemon.
enum TorDaemonState: Equatable, Sendable {
    case idle
    case starting(progress: Int, summary: String)
    case ready(socksPort: UInt16, httpTunnelPort: UInt16)
    case failed(String)
}

/// Lifecycle hook for an embedded Tor daemon (such as `Packages/TorSlim` `CTorNoLzma` / `CTor`).
protocol TorDaemonManaging: Sendable {
    var isEmbeddedDaemonAvailable: Bool { get }
    func currentState() async -> TorDaemonState
    /// Begins bootstrapping Tor in the background (idempotent, never throws).
    func prewarmInBackground(onStateChange: (@Sendable (TorDaemonState) -> Void)?) async
    /// Cleanly pauses Tor networking before iOS suspension / macOS sleep so sockets don't become wedged.
    func handleDidEnterBackground(epoch: UInt64?) async
    /// Synchronously unpauses background suspension and initiates circuit recovery without
    /// blocking the caller for full circuit establishment.
    func beginForegroundResume(epoch: UInt64?, onStateChange: (@Sendable (TorDaemonState) -> Void)?) async
    /// Restores network connectivity and re-verifies listener ports/circuits after foregrounding.
    func handleDidBecomeActive(epoch: UInt64?) async
    /// Verifies live circuits and listener ports, cycling `DisableNetwork=1 -> 0` when needed
    /// (or when `forceRestart` is `true`) to purge revoked/wedged sockets and rebind fresh ports.
    func recoverCircuitsIfNeeded(forceRestart: Bool) async
    /// Suspends without polling until the daemon reaches `.ready` or `.failed`, or `timeoutSeconds` elapses.
    func waitUntilReadyOrFailed(timeoutSeconds: Double, recoverIfFailed: Bool) async -> TorDaemonState
}

extension TorDaemonManaging {
    func handleDidEnterBackground() async {
        await handleDidEnterBackground(epoch: nil)
    }

    func beginForegroundResume(onStateChange: (@Sendable (TorDaemonState) -> Void)? = nil) async {
        await beginForegroundResume(epoch: nil, onStateChange: onStateChange)
    }

    func handleDidBecomeActive() async {
        await handleDidBecomeActive(epoch: nil)
    }
}

/// Fallback implementation when the embedded Tor framework is not linked.
struct ExternalTorProxyManager: TorDaemonManaging {
    var isEmbeddedDaemonAvailable: Bool { false }

    func currentState() async -> TorDaemonState { .idle }
    func prewarmInBackground(onStateChange: (@Sendable (TorDaemonState) -> Void)?) async {}
    func handleDidEnterBackground(epoch: UInt64?) async {}
    func beginForegroundResume(epoch: UInt64?, onStateChange: (@Sendable (TorDaemonState) -> Void)?) async {}
    func handleDidBecomeActive(epoch: UInt64?) async {}
    func recoverCircuitsIfNeeded(forceRestart: Bool) async {}
    func waitUntilReadyOrFailed(timeoutSeconds: Double, recoverIfFailed: Bool) async -> TorDaemonState { .idle }
}

/// Errors raised when validating, bootstrapping, or connecting to a local Tor proxy.
enum TorTransportError: Error, LocalizedError {
    case invalidConfiguration(String)
    case bootstrapFailed(String)
    case proxyUnreachable(host: String, port: UInt16, isEmbedded: Bool)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let detail):
            return SecretRedactor.redact(detail)
        case .bootstrapFailed(let detail):
            return "Couldn't connect to Tor (\(SecretRedactor.redact(detail)))."
        case .proxyUnreachable:
            return "Built-in Tor is still connecting."
        }
    }
}

#if os(iOS)
final class TorBackgroundTaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var id: UIBackgroundTaskIdentifier = .invalid

    @MainActor
    init(name: String) {
        let taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
        lock.lock()
        id = taskID
        lock.unlock()
    }

    func end() {
        lock.lock()
        let current = id
        id = .invalid
        lock.unlock()
        guard current != .invalid else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(current)
            }
        } else {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(current)
            }
        }
    }

    deinit {
        end()
    }
}
#endif

#if (canImport(CTorNoLzma) || canImport(CTor)) && canImport(TorCore)
/// Embedded in-process C-Tor daemon powered by `Packages/TorSlim` (`CTorNoLzma` / `CTor`).
///
/// Runs Tor on a dedicated background thread inside Breaker's own process (no child binaries,
/// no Orbot or external daemon required), binding both an ephemeral loopback `SocksPort`
/// (for Electrum) and an ephemeral loopback `HTTPTunnelPort` (for Esplora).
///
/// Designed to pre-warm quietly in the background at launch so Tor circuits are already
/// established the instant the user broadcasts a transaction, and to cleanly pause/recover
/// across iOS background suspension without leaving revoked sockets or stale `:auto` ports.
actor EmbeddedTorManager: TorDaemonManaging {
    nonisolated var isEmbeddedDaemonAvailable: Bool { true }

    private struct StateWaiter {
        let requiresFreshResult: Bool
        var sawNonFailed: Bool
        let continuation: CheckedContinuation<TorDaemonState, Never>
        let cancelTimer: @Sendable () -> Void
    }

    private struct CachedControlCredentials: Equatable, Sendable {
        let endpoint: TorControlEndpoint
        let cookie: Data
    }

    private var state: TorDaemonState = .idle
    private var stateObservers: [(id: UUID, handler: @Sendable (TorDaemonState) -> Void)] = []
    private var stateWaiters: [UUID: StateWaiter] = [:]
    private var bootstrapTask: Task<(socksPort: UInt16, httpTunnelPort: UInt16), Error>?
    private var activeRecoveryTask: Task<Void, Never>?
    private var activePauseTask: Task<Void, Never>?
    private var recoveryTaskToken: UInt64 = 0
    private var pauseTaskToken: UInt64 = 0
    private var activeConfig: TorConfiguration?
    private var cachedControlCredentials: CachedControlCredentials?
    private var persistentQueryController: TorController?
    private var persistentQueryCredentials: CachedControlCredentials?
    private var lastForcedRestartAt: TimeInterval = 0
    private static let forcedRestartCooldownSeconds: TimeInterval = 15
    private var lifecycle = TorBackgroundLifecycleState()

    func currentState() async -> TorDaemonState {
        state
    }

    func prewarmInBackground(onStateChange: (@Sendable (TorDaemonState) -> Void)?) async {
        registerObserver(onStateChange)
        guard lifecycle.recordPrewarmRequest() else {
            return
        }
        if activeRecoveryTask != nil {
            return
        }
        switch state {
        case .ready, .starting:
            return
        case .idle, .failed:
            break
        }
        if TorThread.active != nil, activeConfig != nil {
            await recoverCircuitsIfNeeded(forceRestart: false)
        } else {
            _ = try? await ensureBootstrapped()
        }
    }

    func handleDidEnterBackground(epoch: UInt64?) async {
        // Perform all epoch, cancellation, and state-guard mutations synchronously BEFORE any
        // `await` so concurrent/out-of-order callbacks cannot double-enter, a stale background
        // task can never pause a newer foreground session, queued prewarms cannot boot Tor in
        // background, and an in-flight bootstrap never times out into `.failed` while suspended.
        guard !Task.isCancelled else { return }

        let hadActiveWork = (bootstrapTask != nil || activeRecoveryTask != nil || state != .idle)
        let isTorThreadActive = (TorThread.active != nil)
        let transition = lifecycle.beginBackgroundPause(
            epoch: epoch,
            isTorThreadActive: isTorThreadActive,
            hasActiveWork: hadActiveWork
        )

        let myGen: UInt64
        switch transition {
        case .ignoredStaleEpoch, .alreadyPaused:
            return
        case .pausedWithoutDaemon:
            recoveryTaskToken &+= 1
            bootstrapTask?.cancel()
            bootstrapTask = nil
            activeRecoveryTask?.cancel()
            activeRecoveryTask = nil
            if case .ready = state {
                updateState(.idle)
            } else if case .starting = state {
                updateState(.idle)
            }
            resumeAllStateWaiters(with: state)
            return
        case .pausedActiveDaemon(let generation):
            myGen = generation
            recoveryTaskToken &+= 1
            bootstrapTask?.cancel()
            bootstrapTask = nil
            activeRecoveryTask?.cancel()
            activeRecoveryTask = nil
            if case .ready = state {
                updateState(.idle)
            } else if case .starting = state {
                updateState(.idle)
            }
            resumeAllStateWaiters(with: state)
        }

        // Chain onto any still-in-flight prior pause task so rapid BG -> FG -> BG -> FG cycles
        // never orphan an in-flight `DisableNetwork=1` command and foreground recovery awaiting
        // `activePauseTask` transitively waits for every prior `DisableNetwork=1`.
        let previousPause = activePauseTask
        previousPause?.cancel()

        // Prefer cached in-memory credentials so iOS Class A (`FileProtectionType.complete`) lock
        // or post-wipe deletion of `BreakerTor/data` never touches disk or trips `TORController`'s
        // file-reading `NSAssert`.
        let credentials: CachedControlCredentials?
        if let cached = cachedControlCredentials {
            credentials = cached
        } else if let config = activeConfig,
                  let controlPortFile = config.controlPortFile,
                  let diskCredentials = readControlCredentialsFromDisk(controlPortFile: controlPortFile, config: config)
        {
            cachedControlCredentials = diskCredentials
            credentials = diskCredentials
        } else {
            credentials = nil
        }

        guard let credentials else {
            if let previousPause {
                await previousPause.value
            }
            return
        }

        pauseTaskToken &+= 1
        let pauseToken = pauseTaskToken
        let pauseTask = Task<Void, Never> { [weak self] in
            if let previousPause {
                await previousPause.value
            }
            guard let self else { return }
            await self.performBackgroundPause(credentials: credentials, generation: myGen)
            await self.clearPauseTaskIfMatching(token: pauseToken)
        }
        activePauseTask = pauseTask
        await withTaskCancellationHandler {
            await pauseTask.value
        } onCancel: {
            pauseTask.cancel()
        }
    }

    private func clearPauseTaskIfMatching(token: UInt64) {
        if pauseTaskToken == token {
            activePauseTask = nil
        }
    }

    private func performBackgroundPause(
        credentials: CachedControlCredentials,
        generation: UInt64
    ) async {
        guard !Task.isCancelled, lifecycle.isPauseGenerationCurrent(generation) else {
            return
        }
        if lifecycle.didSendDisableNetworkOnPause {
            return
        }

        // Pause Tor cleanly (`DisableNetwork=1`) before iOS suspends the process and revokes
        // TCP sockets. Never call `controller.disconnect()`, which sends `SIGNAL SHUTDOWN`.
        invalidateQueryController()
        TorProxyPreflight.invalidateCache()
        guard let ctrl = try? await openAuthenticatedController(
            endpoint: credentials.endpoint,
            cookie: credentials.cookie,
            allowWhilePaused: true
        ) else {
            return
        }
        defer { ctrl.closeChannel() }

        // Re-check generation and cancellation after awaiting controller connect/auth so a stale
        // pause can NEVER send `DisableNetwork=1` after foreground resume started.
        guard !Task.isCancelled, lifecycle.isPauseGenerationCurrent(generation) else {
            return
        }

        // Once `SETCONF DisableNetwork=1` is dispatched to C-Tor, let it finish (bounded to 1.5s)
        // even if foreground recovery cancels `activePauseTask` so `performCircuitRecovery`
        // awaiting `activePauseTask` guarantees `DisableNetwork=0` is strictly ordered after `1`.
        let paused = await setConf(
            controller: ctrl,
            key: "DisableNetwork",
            value: "1",
            timeoutSeconds: 1.5,
            cancelOnTaskCancellation: false
        )
        if paused {
            lifecycle.recordDisableNetworkPaused()
        }
    }

    func beginForegroundResume(
        epoch: UInt64?,
        onStateChange: (@Sendable (TorDaemonState) -> Void)?
    ) async {
        registerObserver(onStateChange)
        let transition = lifecycle.beginForegroundResume(
            epoch: epoch,
            isTorThreadActive: TorThread.active != nil,
            hasActiveState: state != .idle
        )
        guard case .shouldResume(let wasPaused) = transition else {
            return
        }
        activePauseTask?.cancel()
        if wasPaused, TorThread.active != nil, case .idle = state {
            updateState(.starting(progress: 15, summary: "Reconnecting to Tor"))
        }
        _ = startRecoveryTaskIfNeeded(forceRestart: false, resumingFromBackgroundPause: wasPaused)
    }

    func handleDidBecomeActive(epoch: UInt64?) async {
        guard !Task.isCancelled else { return }
        let transition = lifecycle.beginForegroundResume(
            epoch: epoch,
            isTorThreadActive: TorThread.active != nil,
            hasActiveState: state != .idle
        )
        guard case .shouldResume(let wasPaused) = transition else {
            return
        }
        activePauseTask?.cancel()
        if wasPaused, TorThread.active != nil, case .idle = state {
            updateState(.starting(progress: 15, summary: "Reconnecting to Tor"))
        }
        await recoverCircuitsIfNeeded(forceRestart: false, resumingFromBackgroundPause: wasPaused)
    }

    func recoverCircuitsIfNeeded(forceRestart: Bool) async {
        await recoverCircuitsIfNeeded(forceRestart: forceRestart, resumingFromBackgroundPause: false)
    }

    private func startRecoveryTaskIfNeeded(
        forceRestart: Bool,
        resumingFromBackgroundPause: Bool
    ) -> Task<Void, Never>? {
        guard !lifecycle.isPausedForBackground else {
            return nil
        }
        if let existing = activeRecoveryTask {
            // Never preempt or cancel an in-flight recovery task; coalesce concurrent callers
            // onto the active recovery so simultaneous transport timeouts cannot thrash C-Tor.
            return existing
        }

        let now = ProcessInfo.processInfo.systemUptime
        let effectiveForceRestart: Bool
        if forceRestart && !resumingFromBackgroundPause {
            if lastForcedRestartAt > 0,
               (now - lastForcedRestartAt) < Self.forcedRestartCooldownSeconds
            {
                effectiveForceRestart = false
            } else {
                effectiveForceRestart = true
                lastForcedRestartAt = now
            }
        } else {
            effectiveForceRestart = forceRestart
            if forceRestart {
                lastForcedRestartAt = now
            }
        }

        recoveryTaskToken &+= 1
        let token = recoveryTaskToken
        let recoveryTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performCircuitRecovery(
                forceRestart: effectiveForceRestart,
                resumingFromBackgroundPause: resumingFromBackgroundPause
            )
            await self.completeRecoveryTask(token: token)
        }
        activeRecoveryTask = recoveryTask
        return recoveryTask
    }

    private func completeRecoveryTask(token: UInt64) {
        if recoveryTaskToken == token {
            activeRecoveryTask = nil
        }
        if case .failed = state {
            resumeAllStateWaiters(with: state)
        }
    }

    private func recoverCircuitsIfNeeded(
        forceRestart: Bool,
        resumingFromBackgroundPause: Bool
    ) async {
        guard let recoveryTask = startRecoveryTaskIfNeeded(
            forceRestart: forceRestart,
            resumingFromBackgroundPause: resumingFromBackgroundPause
        ) else {
            return
        }
        await recoveryTask.value
    }

    func waitUntilReadyOrFailed(timeoutSeconds: Double, recoverIfFailed: Bool) async -> TorDaemonState {
        if Task.isCancelled || lifecycle.isPausedForBackground {
            return state
        }
        if case .ready = state {
            return state
        }
        let wasFailed: Bool
        if case .failed = state {
            wasFailed = true
            if !recoverIfFailed {
                return state
            }
        } else {
            wasFailed = false
        }
        guard timeoutSeconds > 0 else {
            return state
        }

        if wasFailed && activeRecoveryTask == nil && !lifecycle.isPausedForBackground {
            _ = startRecoveryTaskIfNeeded(forceRestart: true, resumingFromBackgroundPause: false)
        }

        let waiterID = UUID()
        final class WaiterCancelBox: @unchecked Sendable {
            let lock = NSLock()
            var cancelled = false
            var installed = false
            var timeoutWork: DispatchWorkItem?

            func cancelTimer() {
                lock.lock()
                let work = timeoutWork
                timeoutWork = nil
                lock.unlock()
                work?.cancel()
            }
        }
        let box = WaiterCancelBox()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<TorDaemonState, Never>) in
                box.lock.lock()
                box.installed = true
                let alreadyCancelled = box.cancelled
                box.lock.unlock()
                if alreadyCancelled || lifecycle.isPausedForBackground {
                    continuation.resume(returning: state)
                    return
                }
                if case .ready = state {
                    continuation.resume(returning: state)
                    return
                }
                if !wasFailed, case .failed = state {
                    continuation.resume(returning: state)
                    return
                }

                let timeoutWork = DispatchWorkItem { [weak self] in
                    Task { [weak self] in
                        await self?.resumeStateWaiterIfPresent(id: waiterID)
                    }
                }
                box.lock.lock()
                if box.cancelled {
                    box.lock.unlock()
                    timeoutWork.cancel()
                    continuation.resume(returning: state)
                    return
                }
                box.timeoutWork = timeoutWork
                box.lock.unlock()

                stateWaiters[waiterID] = StateWaiter(
                    requiresFreshResult: wasFailed,
                    sawNonFailed: !wasFailed,
                    continuation: continuation,
                    cancelTimer: { box.cancelTimer() }
                )
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + timeoutSeconds,
                    execute: timeoutWork
                )
            }
        } onCancel: {
            box.lock.lock()
            box.cancelled = true
            let work = box.timeoutWork
            box.timeoutWork = nil
            let wasInstalled = box.installed
            box.lock.unlock()
            work?.cancel()
            if wasInstalled {
                Task { [weak self] in
                    await self?.resumeStateWaiterIfPresent(id: waiterID)
                }
            }
        }
    }

    private func resumeStateWaiterIfPresent(id: UUID) {
        guard let waiter = stateWaiters.removeValue(forKey: id) else { return }
        waiter.cancelTimer()
        waiter.continuation.resume(returning: state)
    }

    private func resumeAllStateWaiters(with resolvedState: TorDaemonState) {
        guard !stateWaiters.isEmpty else { return }
        let waiters = Array(stateWaiters.values)
        stateWaiters.removeAll()
        for waiter in waiters {
            waiter.cancelTimer()
            waiter.continuation.resume(returning: resolvedState)
        }
    }

    // MARK: - Internal Bootstrap & Recovery Pipeline

    private func registerObserver(_ handler: (@Sendable (TorDaemonState) -> Void)?) {
        guard let handler else { return }
        // Evict only the oldest observer if the cap is exceeded, keeping existing live observers intact.
        if stateObservers.count >= 8 {
            stateObservers.removeFirst()
        }
        stateObservers.append((id: UUID(), handler: handler))
        handler(state)
    }

    private func updateState(_ newState: TorDaemonState) {
        guard state != newState else { return }
        state = newState
        let observers = stateObservers.map(\.handler)
        for observer in observers {
            observer(newState)
        }
        guard !stateWaiters.isEmpty else { return }
        switch newState {
        case .ready:
            resumeAllStateWaiters(with: newState)
        case .starting, .idle:
            for id in stateWaiters.keys {
                stateWaiters[id]?.sawNonFailed = true
            }
        case .failed:
            let readyIDs = stateWaiters.compactMap { id, waiter in
                (!waiter.requiresFreshResult || waiter.sawNonFailed) ? id : nil
            }
            for id in readyIDs {
                if let waiter = stateWaiters.removeValue(forKey: id) {
                    waiter.cancelTimer()
                    waiter.continuation.resume(returning: newState)
                }
            }
        }
    }

    /// Updates bootstrap progress only while an active bootstrap or recovery is still in `.starting`,
    /// preventing delayed status callbacks from overwriting `.ready` or `.failed`.
    private func updateBootstrapProgress(progress: Int, summary: String) {
        guard (bootstrapTask != nil || activeRecoveryTask != nil), case .starting = state else { return }
        updateState(.starting(progress: progress, summary: summary))
    }

    private func ensureBootstrapped() async throws -> (socksPort: UInt16, httpTunnelPort: UInt16) {
        try Task.checkCancellation()
        guard !lifecycle.isPausedForBackground else {
            throw CancellationError()
        }
        if case .ready(let socks, let http) = state {
            if await verifyBothListenersReachable(socksPort: socks, httpTunnelPort: http, timeoutSeconds: 1.0) {
                try Task.checkCancellation()
                guard !lifecycle.isPausedForBackground else {
                    throw CancellationError()
                }
                return (socks, http)
            }
        }
        try Task.checkCancellation()
        guard !lifecycle.isPausedForBackground else {
            throw CancellationError()
        }

        if let existing = bootstrapTask {
            return try await existing.value
        }

        let task = Task<(socksPort: UInt16, httpTunnelPort: UInt16), Error> { [weak self] in
            guard let self else {
                throw TorTransportError.bootstrapFailed("Tor manager deallocated")
            }
            return try await self.runBootstrap()
        }
        bootstrapTask = task

        do {
            let ports = try await task.value
            if bootstrapTask == task {
                bootstrapTask = nil
            }
            return ports
        } catch is CancellationError {
            if bootstrapTask == task {
                bootstrapTask = nil
            }
            throw CancellationError()
        } catch {
            let wasActiveTask = (bootstrapTask == task)
            if wasActiveTask {
                bootstrapTask = nil
            }
            if wasActiveTask && !lifecycle.isPausedForBackground {
                let summary: String
                if case TorTransportError.bootstrapFailed(let detail) = error {
                    summary = SecretRedactor.redact(detail)
                } else {
                    summary = SecretRedactor.redact(error.localizedDescription)
                }
                updateState(.failed(summary))
            }
            throw error
        }
    }

    private func performCircuitRecovery(
        forceRestart: Bool,
        resumingFromBackgroundPause: Bool
    ) async {
        guard !Task.isCancelled, !lifecycle.isPausedForBackground else {
            return
        }

        // Serialize against any in-flight background pause task: cancel it if still connecting or
        // authenticating, and wait for it to finish if `DisableNetwork=1` was already sent so
        // `DisableNetwork=0` is strictly ordered after `DisableNetwork=1`.
        if let pendingPause = activePauseTask {
            pendingPause.cancel()
            await pendingPause.value
        }

        guard !Task.isCancelled, !lifecycle.isPausedForBackground else {
            return
        }

        // Cold start: TorThread hasn't been spawned yet.
        guard let config = activeConfig, TorThread.active != nil else {
            _ = try? await ensureBootstrapped()
            return
        }

        // If a fresh bootstrap is already actively running in foreground and we don't need a forced reset,
        // let it complete instead of interrupting or invalidating its lifecycleGeneration.
        if let existingBootstrap = bootstrapTask, !forceRestart, !resumingFromBackgroundPause {
            _ = try? await existingBootstrap.value
            return
        }

        // Only increment lifecycleGeneration once we are genuinely superseding/recovering prior work.
        let myGen = lifecycle.advanceGeneration()

        if forceRestart || resumingFromBackgroundPause {
            bootstrapTask?.cancel()
            bootstrapTask = nil
        }

        let wasPausedWithDisableNetwork = lifecycle.consumePausedWithDisableNetwork()

        guard let controlPortFile = config.controlPortFile else {
            updateState(.failed("Missing Tor control port path"))
            return
        }

        do {
            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }

            let credentials = try await waitForControlFiles(
                controlPortFile: controlPortFile,
                config: config,
                timeoutSeconds: 10
            )
            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }

            // Fast path when resuming without a background pause and without forced restart:
            // verify both circuit establishment AND loopback listeners on the persistent non-event controller.
            if !forceRestart && !resumingFromBackgroundPause {
                if let queryController = try? await acquireQueryController(credentials: credentials),
                   let snapshot = try? await queryControllerInfoWithRetry(
                       controller: queryController,
                       keys: ["status/circuit-established", "net/listeners/socks", "net/listeners/httptunnel"],
                       timeoutSeconds: 3.0
                   ),
                   snapshot.count == 3,
                   snapshot[0].trimmingCharacters(in: .whitespacesAndNewlines) == "1",
                   let socksPort = Self.parseListenerPort(snapshot[1]),
                   let httpPort = Self.parseListenerPort(snapshot[2]),
                   await verifyBothListenersReachable(socksPort: socksPort, httpTunnelPort: httpPort, timeoutSeconds: 1.0)
                {
                    try Task.checkCancellation()
                    guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }
                    updateState(.ready(socksPort: socksPort, httpTunnelPort: httpPort))
                    return
                }
            }

            // Re-check cancellation and generation after the `try?` fast-path block so a
            // swallowed `CancellationError` from backgrounding can never fall through to
            // `DisableNetwork=0` while backgrounded.
            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }

            // Recreate Tor data/cache directories if a full wallet wipe removed them while the
            // singleton `TorThread` stayed alive in-process.
            _ = try? prepareTorDirectories()

            updateState(.starting(progress: 15, summary: "Reconnecting to Tor"))

            // Reuse the persistent non-event controller for `SETCONF` and `GETINFO` so async
            // `650 STATUS_CLIENT` events never collide with `TORController.getInfoForKeys:`.
            let queryController = try await acquireQueryController(credentials: credentials)
            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }

            if forceRestart || !wasPausedWithDisableNetwork {
                // Cycling DisableNetwork 1 -> 0 forces C-Tor to drop half-open/revoked iOS guard
                // sockets and rebuild clean circuits (~1.5s with warm consensus cache).
                TorProxyPreflight.invalidateCache()
                _ = await setConf(controller: queryController, key: "DisableNetwork", value: "1", timeoutSeconds: 2.0)
                try await Task.sleep(nanoseconds: 250_000_000)
                try Task.checkCancellation()
                guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }
            }

            TorProxyPreflight.invalidateCache()
            let enabled = await setConf(controller: queryController, key: "DisableNetwork", value: "0", timeoutSeconds: 3.0)
            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }
            guard enabled else {
                invalidateQueryController()
                throw TorTransportError.bootstrapFailed("Couldn't re-enable Tor networking")
            }

            // CRITICAL: `DisableNetwork=1 -> 0` closes and rebinds `SocksPort 127.0.0.1:auto` and
            // `HTTPTunnelPort 127.0.0.1:auto` to NEW ephemeral ports. Always re-query both ports!
            let (socksPort, httpTunnelPort) = try await fetchListenerPortsWithRetry(
                controller: queryController,
                timeoutSeconds: 5.0
            )
            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }

            // Attach bootstrap/circuit observers on an ephemeral controller closed deterministically
            // via `closeChannel()` so `queryController` stays event-free and zero FDs leak.
            let eventController = try await openAuthenticatedController(
                endpoint: credentials.endpoint,
                cookie: credentials.cookie
            )
            defer { eventController.closeChannel() }
            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }

            try await waitForCircuitEstablished(
                eventController: eventController,
                queryController: queryController,
                timeoutSeconds: 45
            )

            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }
            try await requireBothListenersReachable(socksPort: socksPort, httpTunnelPort: httpTunnelPort)
            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }
            updateState(.ready(socksPort: socksPort, httpTunnelPort: httpTunnelPort))
        } catch is CancellationError {
            // Cancelled cleanly by backgrounding or a superseding recovery.
            return
        } catch {
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { return }
            let summary: String
            if case TorTransportError.bootstrapFailed(let detail) = error {
                summary = SecretRedactor.redact(detail)
            } else {
                summary = SecretRedactor.redact(error.localizedDescription)
            }
            updateState(.failed(summary))
        }
    }

    private func runBootstrap() async throws -> (socksPort: UInt16, httpTunnelPort: UInt16) {
        try Task.checkCancellation()
        guard !lifecycle.isPausedForBackground else {
            throw CancellationError()
        }
        let myGen = lifecycle.advanceGeneration()
        updateState(.starting(progress: 5, summary: "Starting Tor"))

        let (dataDir, cacheDir) = try prepareTorDirectories()

        let config: TorConfiguration
        let spawnedFreshThread: Bool
        if let existingConfig = activeConfig, TorThread.active != nil {
            config = existingConfig
            spawnedFreshThread = false
        } else {
            invalidateQueryController()
            TorProxyPreflight.invalidateCache()
            cachedControlCredentials = nil
            lifecycle.resetDisableNetworkPauseFlag()
            // Clear stale control files from prior runs before spawning a fresh TorThread.
            let fm = FileManager.default
            try? fm.removeItem(at: dataDir.appendingPathComponent("controlport"))
            try? fm.removeItem(at: dataDir.appendingPathComponent("control_auth_cookie"))

            let newConfig = TorConfiguration()
            newConfig.ignoreMissingTorrc = true
            newConfig.cookieAuthentication = true
            newConfig.autoControlPort = true
            newConfig.avoidDiskWrites = false
            newConfig.clientOnly = true
            newConfig.dataDirectory = dataDir
            newConfig.cacheDirectory = cacheDir
            // SECURITY INVARIANT (`Packages/TorSlim` loopback pinning & VLA defense-in-depth):
            // 1. Both `SocksPort` and `HTTPTunnelPort` MUST remain pinned strictly to `127.0.0.1:auto`
            //    (never `0.0.0.0`) because macOS App Sandbox requires `com.apple.security.network.server`.
            // 2. `IsolateDestAddr` is appended inside each existing option value string so each entry
            //    compiles to 2 `argv` slots (`--Key`, `Value`), isolating circuits per destination host.
            // 3. `Packages/TorSlim` patches upstream `TORThread.m`'s VLA off-by-one (`char *argv[argc + 1]`);
            //    keeping `compile().count` EVEN remains as defense-in-depth for arm64 stack alignment.
            var options: [String: String] = [
                "SocksPort": "127.0.0.1:auto IsolateDestAddr",
                "HTTPTunnelPort": "127.0.0.1:auto IsolateDestAddr",
                "KeepalivePeriod": "60",
                "NewCircuitPeriod": "30",
                "MaxCircuitDirtiness": "600",
                "ReducedConnectionPadding": "1",
            ]
            #if os(iOS)
            options["MaxMemInQueues"] = "16 MB"
            #endif
            newConfig.options = NSMutableDictionary(dictionary: options)
            let compiledArgCount = newConfig.compile().count
            guard compiledArgCount.isMultiple(of: 2) else {
                throw TorTransportError.bootstrapFailed("Invalid Tor configuration argument alignment")
            }
            activeConfig = newConfig
            config = newConfig

            if TorThread.active == nil {
                let thread = TorThread(configuration: config)
                thread.start()
                spawnedFreshThread = true
            } else {
                spawnedFreshThread = false
            }
        }

        // Wait for Tor to write its ephemeral control port & authentication cookie.
        guard let controlPortFile = config.controlPortFile else {
            throw TorTransportError.bootstrapFailed("Missing Tor control port path")
        }

        let credentials = try await waitForControlFiles(
            controlPortFile: controlPortFile,
            config: config,
            timeoutSeconds: 15
        )
        try Task.checkCancellation()
        guard lifecycle.isForegroundGenerationCurrent(myGen) else { throw CancellationError() }

        // Reuse a persistent non-event controller for `GETINFO`/`SETCONF` queries (and a separate
        // ephemeral event controller for `SETEVENTS STATUS_CLIENT`) to avoid `TORController.m:530`'s
        // async `650` event collision where `getInfoForKeys:` sets `*stop = YES` and returns `@[]`.
        // Never call `controller?.disconnect()`, which sends `SIGNAL SHUTDOWN` to TorThread.
        let queryController = try await acquireQueryController(credentials: credentials)
        try Task.checkCancellation()
        guard lifecycle.isForegroundGenerationCurrent(myGen) else { throw CancellationError() }

        // Freshly spawned `TorThread` already starts with `DisableNetwork=0`; only send `SETCONF`
        // when reusing an existing `TorThread` that may have survived a prior background pause.
        if !spawnedFreshThread {
            _ = await setConf(controller: queryController, key: "DisableNetwork", value: "0", timeoutSeconds: 3.0)
            try Task.checkCancellation()
            guard lifecycle.isForegroundGenerationCurrent(myGen) else { throw CancellationError() }
        }

        updateState(.starting(progress: 15, summary: "Connecting to Tor relays"))

        // Query both dynamically bound loopback ports (`SocksPort` + `HTTPTunnelPort`).
        let (socksPort, httpTunnelPort) = try await fetchListenerPortsWithRetry(
            controller: queryController,
            timeoutSeconds: 5.0
        )
        try Task.checkCancellation()
        guard lifecycle.isForegroundGenerationCurrent(myGen) else { throw CancellationError() }

        let eventController = try await openAuthenticatedController(
            endpoint: credentials.endpoint,
            cookie: credentials.cookie
        )
        defer { eventController.closeChannel() }
        try Task.checkCancellation()
        guard lifecycle.isForegroundGenerationCurrent(myGen) else { throw CancellationError() }

        // Wait until Tor finishes bootstrapping circuits (0 -> 100%).
        try await waitForCircuitEstablished(
            eventController: eventController,
            queryController: queryController,
            timeoutSeconds: 60
        )

        try Task.checkCancellation()
        guard lifecycle.isForegroundGenerationCurrent(myGen) else { throw CancellationError() }
        try await requireBothListenersReachable(socksPort: socksPort, httpTunnelPort: httpTunnelPort)
        try Task.checkCancellation()
        guard lifecycle.isForegroundGenerationCurrent(myGen) else { throw CancellationError() }

        updateState(.ready(socksPort: socksPort, httpTunnelPort: httpTunnelPort))
        return (socksPort, httpTunnelPort)
    }

    private func acquireQueryController(
        credentials: CachedControlCredentials,
        allowWhilePaused: Bool = false
    ) async throws -> TorController {
        if let existing = persistentQueryController,
           persistentQueryCredentials == credentials,
           existing.isConnected
        {
            return existing
        }
        invalidateQueryController()
        let fresh = try await openAuthenticatedController(
            endpoint: credentials.endpoint,
            cookie: credentials.cookie,
            allowWhilePaused: allowWhilePaused
        )
        persistentQueryController = fresh
        persistentQueryCredentials = credentials
        return fresh
    }

    private func invalidateQueryController() {
        persistentQueryController?.closeChannel()
        persistentQueryController = nil
        persistentQueryCredentials = nil
    }

    private func openAuthenticatedController(
        endpoint: TorControlEndpoint,
        cookie: Data,
        allowWhilePaused: Bool = false
    ) async throws -> TorController {
        try Task.checkCancellation()
        if !allowWhilePaused, lifecycle.isPausedForBackground {
            throw CancellationError()
        }
        guard TorControlPortParser.isValidLoopbackHost(endpoint.host), endpoint.port > 0 else {
            throw TorTransportError.bootstrapFailed("Invalid Tor control endpoint")
        }
        // Always open via `TorController(socketHost:port:)` (never `TorController(controlPortFile:)`):
        // `TORController.m:99` trips `NSAssert(!error, ...)` (active in Release builds) if
        // `controlport` is unreadable due to iOS Class A (`FileProtectionType.complete`) lock or wipe.
        // Do not call `disconnect()` on any controller — in `Packages/TorSlim` that sends
        // `SIGNAL SHUTDOWN` and permanently terminates the singleton `TorThread`.
        // Use `closeChannel()` to close `dispatch_io` cleanly without shutting down Tor.
        let created = TorController(socketHost: endpoint.host, port: endpoint.port)
        // `TorController(socketHost:port:)` connects inside `init`; calling `connect()`
        // when already connected returns `NO` with a nil NSError (`_GenericObjCError 0`).
        if !created.isConnected {
            var lastError: Error?
            for attempt in 0..<4 {
                try Task.checkCancellation()
                if !allowWhilePaused, lifecycle.isPausedForBackground {
                    created.closeChannel()
                    throw CancellationError()
                }
                do {
                    try created.connect()
                    lastError = nil
                    break
                } catch {
                    lastError = error
                    if created.isConnected {
                        lastError = nil
                        break
                    }
                    if attempt < 3 {
                        try await Task.sleep(nanoseconds: 80_000_000)
                    }
                }
            }
            if !created.isConnected {
                created.closeChannel()
                let detail = lastError.map { SecretRedactor.redact($0.localizedDescription) } ?? "Unable to open Tor control socket"
                throw TorTransportError.bootstrapFailed("Control port connect failed: \(detail)")
            }
        }
        do {
            try Task.checkCancellation()
            if !allowWhilePaused, lifecycle.isPausedForBackground {
                throw CancellationError()
            }
            try await authenticate(controller: created, cookie: cookie)
            return created
        } catch {
            created.closeChannel()
            throw error
        }
    }

    private func setConf(
        controller: TorController,
        key: String,
        value: String,
        timeoutSeconds: Double,
        cancelOnTaskCancellation: Bool = true
    ) async -> Bool {
        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var resumed = false
            var continuation: CheckedContinuation<Bool, Never>?
            var timeoutWork: DispatchWorkItem?
        }
        let gate = Gate()
        let finish: @Sendable (Bool) -> Void = { ok in
            gate.lock.lock()
            guard !gate.resumed else {
                gate.lock.unlock()
                return
            }
            gate.resumed = true
            let cont = gate.continuation
            let work = gate.timeoutWork
            gate.continuation = nil
            gate.timeoutWork = nil
            gate.lock.unlock()
            work?.cancel()
            cont?.resume(returning: ok)
        }
        let ok = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let timeoutWork = DispatchWorkItem {
                    finish(false)
                }
                gate.lock.lock()
                if gate.resumed {
                    gate.lock.unlock()
                    timeoutWork.cancel()
                    continuation.resume(returning: false)
                    return
                }
                gate.continuation = continuation
                gate.timeoutWork = timeoutWork
                gate.lock.unlock()
                controller.setConfForKey(key, withValue: value) { success, _ in
                    finish(success)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeoutSeconds,
                    execute: timeoutWork
                )
            }
        } onCancel: {
            if cancelOnTaskCancellation {
                finish(false)
            }
        }
        if !ok && controller === persistentQueryController {
            invalidateQueryController()
        }
        return ok
    }

    private func prepareTorDirectories() throws -> (dataDir: URL, cacheDir: URL) {
        let fm = FileManager.default
        let appSupport = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let caches = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)

        var dataDir = appSupport.appendingPathComponent("BreakerTor/data", isDirectory: true)
        var cacheDir = caches.appendingPathComponent("BreakerTor/cache", isDirectory: true)

        var attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS)
        attrs[.protectionKey] = FileProtectionType.complete
        #endif
        try fm.createDirectory(at: dataDir, withIntermediateDirectories: true, attributes: attrs)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true, attributes: attrs)
        try? fm.setAttributes(attrs, ofItemAtPath: dataDir.path)
        try? fm.setAttributes(attrs, ofItemAtPath: cacheDir.path)

        var excludeValues = URLResourceValues()
        excludeValues.isExcludedFromBackup = true
        try? dataDir.setResourceValues(excludeValues)
        try? cacheDir.setResourceValues(excludeValues)

        return (dataDir, cacheDir)
    }

    private func readControlCredentialsFromDisk(
        controlPortFile: URL,
        config: TorConfiguration
    ) -> CachedControlCredentials? {
        guard let portText = try? String(contentsOf: controlPortFile, encoding: .utf8),
              let endpoint = TorControlPortParser.parse(portText),
              let cookie = config.cookie,
              !cookie.isEmpty
        else {
            return nil
        }
        return CachedControlCredentials(endpoint: endpoint, cookie: cookie)
    }

    private func waitForControlFiles(
        controlPortFile: URL,
        config: TorConfiguration,
        timeoutSeconds: Double
    ) async throws -> CachedControlCredentials {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let backoffMs: [UInt64] = [20, 40, 80, 150]
        var attempt = 0
        while true {
            try Task.checkCancellation()
            if let diskCredentials = readControlCredentialsFromDisk(controlPortFile: controlPortFile, config: config) {
                cachedControlCredentials = diskCredentials
                return diskCredentials
            }
            // C-Tor keeps its control port and cookie stable for the entire lifetime of `TorThread`
            // (including across `DisableNetwork=1 -> 0` and after `clearAllLocalStateOnFullWipe()`
            // removes `BreakerTor/data`), so fall back to cached credentials immediately if disk
            // files are locked or deleted.
            if TorThread.active != nil, let cached = cachedControlCredentials {
                return cached
            }
            guard Date() < deadline else { break }
            let delayMs = backoffMs[min(attempt, backoffMs.count - 1)]
            attempt += 1
            try await Task.sleep(nanoseconds: delayMs * 1_000_000)
        }
        throw TorTransportError.bootstrapFailed("Timed out waiting for Tor control port")
    }

    private func authenticate(controller: TorController, cookie: Data, timeoutSeconds: Double = 5.0) async throws {
        try Task.checkCancellation()
        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var continuation: CheckedContinuation<Void, Error>?
            var timeoutWork: DispatchWorkItem?
        }
        let gate = Gate()
        let finish: @Sendable (Result<Void, Error>) -> Void = { result in
            gate.lock.lock()
            guard !gate.finished else {
                gate.lock.unlock()
                return
            }
            gate.finished = true
            let cont = gate.continuation
            let work = gate.timeoutWork
            gate.continuation = nil
            gate.timeoutWork = nil
            gate.lock.unlock()
            work?.cancel()
            cont?.resume(with: result)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let timeoutWork = DispatchWorkItem {
                    finish(.failure(TorTransportError.bootstrapFailed("Timed out authenticating Tor control port")))
                }
                gate.lock.lock()
                if gate.finished {
                    gate.lock.unlock()
                    timeoutWork.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                gate.continuation = continuation
                gate.timeoutWork = timeoutWork
                gate.lock.unlock()

                controller.authenticate(with: cookie) { success, error in
                    if success {
                        finish(.success(()))
                    } else {
                        finish(
                            .failure(
                                TorTransportError.bootstrapFailed(
                                    error.map { SecretRedactor.redact($0.localizedDescription) } ?? "Tor control authentication failed"
                                )
                            )
                        )
                    }
                }

                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeoutSeconds,
                    execute: timeoutWork
                )
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }

    private func queryControllerInfo(
        controller: TorController,
        keys: [String],
        timeoutSeconds: Double = 5.0
    ) async throws -> [String] {
        try Task.checkCancellation()
        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var continuation: CheckedContinuation<[String], Error>?
            var timeoutWork: DispatchWorkItem?
        }
        let gate = Gate()
        let finish: @Sendable (Result<[String], Error>) -> Void = { result in
            gate.lock.lock()
            guard !gate.finished else {
                gate.lock.unlock()
                return
            }
            gate.finished = true
            let cont = gate.continuation
            let work = gate.timeoutWork
            gate.continuation = nil
            gate.timeoutWork = nil
            gate.lock.unlock()
            work?.cancel()
            cont?.resume(with: result)
        }

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String], Error>) in
                    let timeoutWork = DispatchWorkItem {
                        finish(.failure(TorTransportError.bootstrapFailed("Timed out querying Tor control port")))
                    }
                    gate.lock.lock()
                    if gate.finished {
                        gate.lock.unlock()
                        timeoutWork.cancel()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    gate.continuation = continuation
                    gate.timeoutWork = timeoutWork
                    gate.lock.unlock()

                    controller.getInfoForKeys(keys) { results in
                        finish(.success(results))
                    }

                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + timeoutSeconds,
                        execute: timeoutWork
                    )
                }
            } onCancel: {
                finish(.failure(CancellationError()))
            }
        } catch {
            if controller === persistentQueryController {
                invalidateQueryController()
            }
            throw error
        }
    }

    /// Retries `getInfoForKeys` up to 3 times if `Packages/TorSlim` returns an empty array `[]`
    /// (defense-in-depth against `TORController.m:530` observer collisions).
    private func queryControllerInfoWithRetry(
        controller: TorController,
        keys: [String],
        timeoutSeconds: Double = 5.0,
        maxAttempts: Int = 3
    ) async throws -> [String] {
        var lastResults: [String] = []
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let results = try await queryControllerInfo(
                controller: controller,
                keys: keys,
                timeoutSeconds: timeoutSeconds
            )
            if results.count == keys.count {
                return results
            }
            lastResults = results
            if attempt + 1 < maxAttempts {
                try await Task.sleep(nanoseconds: 120_000_000)
            }
        }
        if lastResults.count != keys.count, controller === persistentQueryController {
            invalidateQueryController()
        }
        return lastResults
    }

    private func fetchListenerPortsWithRetry(
        controller: TorController,
        timeoutSeconds: Double
    ) async throws -> (socksPort: UInt16, httpTunnelPort: UInt16) {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lastValues: [String] = []
        let backoffMs: [UInt64] = [20, 40, 80, 150]
        var attempt = 0

        while Date() < deadline {
            try Task.checkCancellation()
            let values = try await queryControllerInfoWithRetry(
                controller: controller,
                keys: ["net/listeners/socks", "net/listeners/httptunnel"],
                timeoutSeconds: min(3.0, max(1.0, deadline.timeIntervalSinceNow))
            )
            lastValues = values
            let socksPort = values.indices.contains(0) ? Self.parseListenerPort(values[0]) : nil
            let httpPort = values.indices.contains(1) ? Self.parseListenerPort(values[1]) : nil
            if let socksPort, let httpPort {
                return (socksPort, httpPort)
            }
            let delayMs = backoffMs[min(attempt, backoffMs.count - 1)]
            attempt += 1
            try await Task.sleep(nanoseconds: delayMs * 1_000_000)
        }

        throw TorTransportError.bootstrapFailed(
            "Couldn't read Tor listener ports (\(lastValues.joined(separator: ", ")))"
        )
    }

    private func verifyBothListenersReachable(
        socksPort: UInt16,
        httpTunnelPort: UInt16,
        timeoutSeconds: Double = 1.5
    ) async -> Bool {
        let probe = TorProxySettings(
            isEnabled: true,
            host: "127.0.0.1",
            port: socksPort,
            httpTunnelPort: httpTunnelPort,
            useCustomProxy: false
        )
        async let socksOK: Bool = (try? await TorProxyPreflight.verifyReachable(
            settings: probe,
            transport: .electrum,
            timeoutSeconds: timeoutSeconds
        )) != nil
        async let httpOK: Bool = (try? await TorProxyPreflight.verifyReachable(
            settings: probe,
            transport: .esplora,
            timeoutSeconds: timeoutSeconds
        )) != nil
        let (socks, http) = await (socksOK, httpOK)
        return socks && http
    }

    private func requireBothListenersReachable(
        socksPort: UInt16,
        httpTunnelPort: UInt16
    ) async throws {
        guard await verifyBothListenersReachable(socksPort: socksPort, httpTunnelPort: httpTunnelPort, timeoutSeconds: 1.5) else {
            throw TorTransportError.proxyUnreachable(host: "127.0.0.1", port: socksPort, isEmbedded: true)
        }
    }

    private static func parseListenerPort(_ raw: String) -> UInt16? {
        // Tor returns e.g. `"127.0.0.1:54321"` or `127.0.0.1:54321` (possibly space-separated).
        let tokens = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
        for token in tokens {
            let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if let colonIdx = cleaned.lastIndex(of: ":") {
                let portPart = cleaned[cleaned.index(after: colonIdx)...]
                if let port = UInt16(portPart), port > 0 {
                    return port
                }
            }
        }
        return nil
    }

    private func waitForCircuitEstablished(
        eventController: TorController,
        queryController: TorController,
        timeoutSeconds: Double
    ) async throws {
        // Fast path: check on the dedicated non-event controller whether circuits are already up.
        let initialStatus = try await queryControllerInfoWithRetry(
            controller: queryController,
            keys: ["status/circuit-established", "status/bootstrap-phase"],
            timeoutSeconds: 3.0
        )
        if initialStatus.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
            return
        }
        if initialStatus.count > 1,
           let (progress, summary) = Self.parseBootstrapInfo(initialStatus[1]),
           progress < 100
        {
            updateBootstrapProgress(progress: max(15, min(99, progress)), summary: summary)
        }

        final class WaitBox: @unchecked Sendable {
            let lock = NSLock()
            let eventController: TorController
            let queryController: TorController
            var finished = false
            var statusToken: Any?
            var circuitToken: Any?
            var pollTask: Task<Void, Never>?
            var timeoutWork: DispatchWorkItem?
            var continuation: CheckedContinuation<Void, Error>?

            init(eventController: TorController, queryController: TorController) {
                self.eventController = eventController
                self.queryController = queryController
            }
        }
        let box = WaitBox(eventController: eventController, queryController: queryController)

        let complete: @Sendable (Result<Void, Error>) -> Void = { result in
            box.lock.lock()
            guard !box.finished else {
                box.lock.unlock()
                return
            }
            box.finished = true
            let st = box.statusToken
            let ct = box.circuitToken
            let poll = box.pollTask
            let timeout = box.timeoutWork
            let cont = box.continuation
            box.statusToken = nil
            box.circuitToken = nil
            box.pollTask = nil
            box.timeoutWork = nil
            box.continuation = nil
            box.lock.unlock()

            timeout?.cancel()
            poll?.cancel()
            box.eventController.removeObserver(st)
            box.eventController.removeObserver(ct)
            cont?.resume(with: result)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.lock.lock()
                if box.finished {
                    box.lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                box.continuation = continuation
                box.lock.unlock()

                let statusToken = eventController.addObserver { [weak self] type, _, action, arguments in
                    guard type == "STATUS_CLIENT" else { return false }
                    if action == "CIRCUIT_ESTABLISHED" {
                        complete(.success(()))
                        return true
                    }
                    guard action == "BOOTSTRAP" else { return false }
                    let progress = Int(arguments?["PROGRESS"] ?? "") ?? 0
                    if progress >= 100 {
                        complete(.success(()))
                        return true
                    }
                    let rawSummary = arguments?["SUMMARY"]?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) ?? "Connecting to Tor"
                    Task {
                        await self?.updateBootstrapProgress(progress: max(10, min(99, progress)), summary: rawSummary)
                    }
                    return false
                }
                eventController.listen(forEvents: ["STATUS_CLIENT"], completion: nil)
                let circuitToken: Any? = nil

                // Fallback 1s poll on the event-free `queryController` so upstream `TORController.m:330`
                // (which silently removes its circuit observer if a `650` event collides with its
                // initial `GETINFO` query) can never strand bootstrap at 95%.
                let pollTask = Task<Void, Never> { [weak self, box] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        guard !Task.isCancelled, let self else { break }
                        if let vals = try? await self.queryControllerInfoWithRetry(
                            controller: box.queryController,
                            keys: ["status/circuit-established", "status/bootstrap-phase"],
                            timeoutSeconds: 2.0,
                            maxAttempts: 2
                        ) {
                            if vals.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                                complete(.success(()))
                                break
                            }
                            if vals.count > 1,
                               let (progress, summary) = Self.parseBootstrapInfo(vals[1]),
                               progress < 100
                            {
                                await self.updateBootstrapProgress(progress: max(15, min(99, progress)), summary: summary)
                            }
                        }
                    }
                }

                let timeoutWork = DispatchWorkItem {
                    complete(.failure(TorTransportError.bootstrapFailed("Timed out bootstrapping Tor circuits")))
                }

                box.lock.lock()
                if box.finished {
                    box.lock.unlock()
                    timeoutWork.cancel()
                    pollTask.cancel()
                    eventController.removeObserver(statusToken)
                    eventController.removeObserver(circuitToken)
                    return
                }
                box.statusToken = statusToken
                box.circuitToken = circuitToken
                box.pollTask = pollTask
                box.timeoutWork = timeoutWork
                box.lock.unlock()

                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeoutSeconds,
                    execute: timeoutWork
                )
            }
        } onCancel: {
            complete(.failure(CancellationError()))
        }
    }

    private static func parseBootstrapInfo(_ line: String) -> (Int, String)? {
        guard let progressRange = line.range(of: "PROGRESS=") else { return nil }
        let afterProgress = line[progressRange.upperBound...]
        let digits = afterProgress.prefix { $0.isNumber }
        guard let progress = Int(digits) else { return nil }

        var summary = "Connecting to Tor"
        if let summaryRange = line.range(of: "SUMMARY=\"") {
            let afterSummary = line[summaryRange.upperBound...]
            if let endQuote = afterSummary.firstIndex(of: "\"") {
                summary = String(afterSummary[..<endQuote])
            } else {
                // `TORController.getInfoForKeys:` trims trailing double quotes from the value.
                let trailing = String(afterSummary).trimmingCharacters(in: .whitespacesAndNewlines)
                if !trailing.isEmpty {
                    summary = trailing
                }
            }
        }
        return (progress, summary)
    }
}
#else
typealias EmbeddedTorManager = ExternalTorProxyManager
#endif

/// Fail-closed preflight check verifying the configured local Tor proxy accepts TCP connections
/// before `BDKWalletEngine` creates an `ElectrumClient` or `EsploraClient`.
enum TorProxyPreflight {
    private static let preflightQueue = DispatchQueue(
        label: "com.artsabintsev.breaker.torpreflight",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static let cacheTTLSeconds: TimeInterval = 2.0

    private final class LivenessCache: @unchecked Sendable {
        private let lock = NSLock()
        private var lastHealthyUptimeByEndpoint: [String: TimeInterval] = [:]

        func isFresh(key: String, now: TimeInterval, ttl: TimeInterval) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard let ts = lastHealthyUptimeByEndpoint[key] else { return false }
            return (now - ts) < ttl
        }

        func recordHealthy(key: String, now: TimeInterval) {
            lock.lock()
            lastHealthyUptimeByEndpoint[key] = now
            lock.unlock()
        }

        func remove(key: String) {
            lock.lock()
            lastHealthyUptimeByEndpoint.removeValue(forKey: key)
            lock.unlock()
        }

        func removeAll() {
            lock.lock()
            lastHealthyUptimeByEndpoint.removeAll()
            lock.unlock()
        }
    }

    private static let livenessCache = LivenessCache()

    /// Clears cached loopback reachability probes (called on Tor pause, port rotation, or errors).
    static func invalidateCache() {
        livenessCache.removeAll()
    }

    static func verifyReachable(
        settings: TorProxySettings,
        transport: ServerTransport = .electrum,
        timeoutSeconds: Double = 1.5,
        bypassCache: Bool = false
    ) async throws {
        guard settings.isEnabled else { return }

        do {
            try ServerConfiguration.validateTorProxy(settings)
        } catch {
            throw TorTransportError.invalidConfiguration(SecretRedactor.redact(error.localizedDescription))
        }

        let targetPort = settings.proxyPort(for: transport)
        guard let nwPort = NWEndpoint.Port(rawValue: targetPort) else {
            throw TorTransportError.invalidConfiguration("Invalid proxy port \(targetPort).")
        }

        let trimmed = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostText: String
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count > 2 {
            hostText = String(trimmed.dropFirst().dropLast())
        } else {
            hostText = trimmed
        }
        let cacheKey = "\(hostText):\(targetPort)"
        if !bypassCache,
           livenessCache.isFresh(
               key: cacheKey,
               now: ProcessInfo.processInfo.systemUptime,
               ttl: Self.cacheTTLSeconds
           )
        {
            return
        }
        let isEmbedded = !settings.useCustomProxy
        let host = NWEndpoint.Host(hostText)
        let connection = NWConnection(host: host, port: nwPort, using: .tcp)

        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var continuation: CheckedContinuation<Void, Error>?
            var timeoutWork: DispatchWorkItem?
        }
        let gate = Gate()
        let finish: @Sendable (Result<Void, Error>) -> Void = { result in
            gate.lock.lock()
            guard !gate.finished else {
                gate.lock.unlock()
                return
            }
            gate.finished = true
            let cont = gate.continuation
            let work = gate.timeoutWork
            gate.continuation = nil
            gate.timeoutWork = nil
            gate.lock.unlock()
            work?.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            switch result {
            case .success:
                livenessCache.recordHealthy(key: cacheKey, now: ProcessInfo.processInfo.systemUptime)
            case .failure:
                livenessCache.remove(key: cacheKey)
            }
            cont?.resume(with: result)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let timeoutWork = DispatchWorkItem {
                    finish(.failure(TorTransportError.proxyUnreachable(host: hostText, port: targetPort, isEmbedded: isEmbedded)))
                }
                gate.lock.lock()
                if gate.finished {
                    gate.lock.unlock()
                    timeoutWork.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                gate.continuation = continuation
                gate.timeoutWork = timeoutWork
                gate.lock.unlock()

                let queue = Self.preflightQueue
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        finish(.success(()))
                    case .waiting(let error):
                        if case .posix(let code) = error,
                           code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH
                        {
                            finish(.failure(TorTransportError.proxyUnreachable(host: hostText, port: targetPort, isEmbedded: isEmbedded)))
                        }
                    case .failed, .cancelled:
                        finish(.failure(TorTransportError.proxyUnreachable(host: hostText, port: targetPort, isEmbedded: isEmbedded)))
                    default:
                        break
                    }
                }

                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }
}

// MARK: - Local Bitcoin Node Auto-Discovery & Bitcoin Core RPC

/// Sync status snapshot returned by a connected local loopback Bitcoin Core node (`getblockchaininfo`).
struct LocalBitcoinCoreStatus: Equatable, Sendable {
    let network: AppNetwork
    let host: String
    let port: UInt16
    let blocks: UInt64
    let headers: UInt64
    let verificationProgress: Double
    let isPruned: Bool
    let pruneHeight: UInt64?
    let isInitialBlockDownload: Bool

    var endpointLabel: String {
        "\(host):\(port)"
    }
}

/// Discovery output from probing standard loopback ports for local Bitcoin Core and Esplora instances.
struct LocalNodeScanResult: Equatable, Sendable {
    /// Detected local Bitcoin Core JSON-RPC ports mapped by likely network.
    var detectedCoreRPC: [AppNetwork: UInt16] = [:]
    /// Detected local Esplora HTTP endpoints verified by genesis block hash.
    var detectedEsplora: [AppNetwork: String] = [:]
}

/// Errors raised while discovering, configuring, or querying a local loopback Bitcoin Core node.
enum LocalBitcoinCoreError: Error, LocalizedError {
    case nonLoopbackHostRejected
    case invalidCredentials
    case unreachable(String)
    case wrongNetwork(expected: AppNetwork, detectedChain: String)
    case rpcError(String)
    case configParseFailed(String)

    var errorDescription: String? {
        switch self {
        case .nonLoopbackHostRejected:
            return "Local Bitcoin Core RPC connections are restricted to this Mac (127.0.0.1, localhost, or ::1)."
        case .invalidCredentials:
            return "Bitcoin Core rejected the RPC username or password (HTTP 401). Load your bitcoin.conf/.cookie file or check your credentials."
        case .unreachable(let detail):
            return "Couldn't reach local Bitcoin Core. Make sure bitcoind is running with server=1. (\(SecretRedactor.redact(detail)))"
        case .wrongNetwork(let expected, let detectedChain):
            return "Your local Bitcoin Core node is running on '\(detectedChain)', not \(expected.displayName)."
        case .rpcError(let message):
            return "Local Bitcoin Core RPC error: \(SecretRedactor.redact(message))"
        case .configParseFailed(let message):
            return SecretRedactor.redact(message)
        }
    }
}

/// Hardened ephemeral HTTP helper for loopback-only local node discovery & Bitcoin Core RPC.
///
/// Security invariants:
/// - Denies ALL HTTP redirects (`willPerformHTTPRedirection` -> `nil`), preventing a rogue local
///   service from redirecting RPC Basic Auth headers to an external or unintended endpoint.
/// - Enforces a strict response body byte cap (default 1 MiB) while streaming so a malicious local
///   server cannot cause unbounded memory allocation (OOM DoS).
private enum LoopbackHTTPClient {
    static let maxResponseBytes = 1_048_576 // 1 MiB

    private final class BoundedLoopbackSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private final class TaskState {
            let maxBytes: Int
            var response: HTTPURLResponse?
            var buffer = Data()
            var exceededLimit = false
            var finished = false
            let continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>

            init(maxBytes: Int, continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
                self.maxBytes = maxBytes
                self.continuation = continuation
            }
        }

        private let lock = NSLock()
        private var states: [Int: TaskState] = [:]

        func register(
            task: URLSessionDataTask,
            maxBytes: Int,
            continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>
        ) {
            lock.lock()
            states[task.taskIdentifier] = TaskState(maxBytes: maxBytes, continuation: continuation)
            lock.unlock()
        }

        func cancel(taskIdentifier: Int) {
            lock.lock()
            guard let state = states.removeValue(forKey: taskIdentifier), !state.finished else {
                lock.unlock()
                return
            }
            state.finished = true
            lock.unlock()
            state.continuation.resume(throwing: CancellationError())
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                return
            }
            lock.lock()
            guard let state = states[dataTask.taskIdentifier] else {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > Int64(state.maxBytes) {
                state.exceededLimit = true
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            state.response = http
            if http.expectedContentLength > 0 {
                state.buffer.reserveCapacity(min(Int(http.expectedContentLength), state.maxBytes))
            }
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            guard let state = states[dataTask.taskIdentifier], !state.finished else {
                lock.unlock()
                dataTask.cancel()
                return
            }
            if state.buffer.count + data.count > state.maxBytes {
                state.exceededLimit = true
                lock.unlock()
                dataTask.cancel()
                return
            }
            state.buffer.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            guard let state = states.removeValue(forKey: task.taskIdentifier), !state.finished else {
                lock.unlock()
                return
            }
            state.finished = true
            let exceeded = state.exceededLimit
            let maxBytes = state.maxBytes
            let http = state.response
            let data = state.buffer
            lock.unlock()

            if exceeded {
                state.continuation.resume(
                    throwing: LocalBitcoinCoreError.rpcError("Local node response exceeded \(maxBytes) byte safety limit.")
                )
            } else if let error {
                state.continuation.resume(throwing: error)
            } else if let http {
                state.continuation.resume(returning: (data, http))
            } else {
                state.continuation.resume(throwing: LocalBitcoinCoreError.unreachable("No HTTP response."))
            }
        }
    }

    private static let sharedDelegate = BoundedLoopbackSessionDelegate()

    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config, delegate: sharedDelegate, delegateQueue: nil)
    }()

    static func send(
        _ request: URLRequest,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        maxBytes: Int = maxResponseBytes
    ) async throws -> (Data, HTTPURLResponse) {
        var sizedRequest = request
        sizedRequest.timeoutInterval = min(requestTimeout, resourceTimeout)
        let dataTask = sharedSession.dataTask(with: sizedRequest)
        let taskID = dataTask.taskIdentifier
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sharedDelegate.register(task: dataTask, maxBytes: maxBytes, continuation: continuation)
                if Task.isCancelled {
                    dataTask.cancel()
                    sharedDelegate.cancel(taskIdentifier: taskID)
                    return
                }
                dataTask.resume()
            }
        } onCancel: {
            dataTask.cancel()
            sharedDelegate.cancel(taskIdentifier: taskID)
        }
    }
}

/// Probes loopback ports on macOS to discover running local Bitcoin Core (`bitcoind`)
/// and local Esplora (`electrs` / `esplora`) instances automatically.
enum LocalNodeDiscovery {
    static let standardCoreRPCPorts: [(AppNetwork, UInt16)] = [
        (.mainnet, 8332),
        (.testnet4, 48332),
        (.signet, 38332),
    ]

    static let standardEsploraPorts: [UInt16] = [3000, 3002, 3004, 50000]

    static func scan() async -> LocalNodeScanResult {
        var result = LocalNodeScanResult()

        await withTaskGroup(of: (String, AppNetwork?, String?, UInt16?).self) { group in
            for (network, port) in standardCoreRPCPorts {
                group.addTask {
                    let isCore = await probeBitcoinCoreRPC(port: port)
                    return ("core", isCore ? network : nil, nil, isCore ? port : nil)
                }
            }

            for port in standardEsploraPorts {
                group.addTask {
                    if let (network, url) = await probeLocalEsplora(port: port) {
                        return ("esplora", network, url, port)
                    }
                    return ("esplora", nil, nil, nil)
                }
            }

            for await (kind, network, url, port) in group {
                if kind == "core", let network, let port {
                    result.detectedCoreRPC[network] = port
                } else if kind == "esplora", let network, let url {
                    result.detectedEsplora[network] = url
                }
            }
        }

        return result
    }

    private static func probeBitcoinCoreRPC(port: UInt16) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 1.2
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"jsonrpc":"1.0","id":"probe","method":"getblockchaininfo","params":[]}"#.utf8)

        do {
            let (_, http) = try await LoopbackHTTPClient.send(
                request,
                requestTimeout: 1.2,
                resourceTimeout: 1.5,
                maxBytes: LoopbackHTTPClient.maxResponseBytes
            )
            if http.statusCode == 401 {
                let auth = (http.value(forHTTPHeaderField: "WWW-Authenticate") ?? "").lowercased()
                return auth.contains("jsonrpc") || auth.contains("basic")
            }
            return http.statusCode == 200
        } catch {
            return false
        }
    }

    private static func probeLocalEsplora(port: UInt16) async -> (AppNetwork, String)? {
        let baseURL = "http://127.0.0.1:\(port)"
        guard let url = URL(string: "\(baseURL)/block-height/0") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.2

        do {
            let (data, http) = try await LoopbackHTTPClient.send(
                request,
                requestTimeout: 1.2,
                resourceTimeout: 1.5,
                maxBytes: LoopbackHTTPClient.maxResponseBytes
            )
            guard http.statusCode == 200,
                  let hash = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            else { return nil }

            for network in AppNetwork.allCases where network.genesisBlockHash == hash {
                return (network, baseURL)
            }
            return nil
        } catch {
            return nil
        }
    }
}

/// Parses a user-selected `bitcoin.conf` or `.cookie` file (via macOS NSOpenPanel)
/// to extract loopback RPC credentials cleanly.
enum BitcoinConfParser {
    /// Maximum size (1 MiB) read from a user-selected `bitcoin.conf` or `.cookie` file before UTF-8 decoding.
    static let maxConfigFileBytes: Int = 1 * 1_024 * 1_024

    static func parse(fileURL: URL, defaultPort: UInt16) throws -> LocalNodeRPCCredentials {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { fileURL.stopAccessingSecurityScopedResource() }
        }

        guard fileURL.isFileURL else {
            throw LocalBitcoinCoreError.configParseFailed("The selected configuration path isn't a local file.")
        }

        let content: String
        do {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else {
                throw LocalBitcoinCoreError.configParseFailed("\(fileURL.lastPathComponent) isn't a regular file.")
            }
            if let fileSize = values.fileSize, fileSize > maxConfigFileBytes {
                throw LocalBitcoinCoreError.configParseFailed("\(fileURL.lastPathComponent) exceeds the 1 MB size limit.")
            }
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: maxConfigFileBytes + 1) ?? Data()
            guard data.count <= maxConfigFileBytes else {
                throw LocalBitcoinCoreError.configParseFailed("\(fileURL.lastPathComponent) exceeds the 1 MB size limit.")
            }
            guard let decoded = String(data: data, encoding: .utf8) else {
                throw LocalBitcoinCoreError.configParseFailed("\(fileURL.lastPathComponent) isn't valid UTF-8 text.")
            }
            content = decoded
        } catch let coreError as LocalBitcoinCoreError {
            throw coreError
        } catch {
            throw LocalBitcoinCoreError.configParseFailed("Couldn't read \(fileURL.lastPathComponent): \(SecretRedactor.redact(error.localizedDescription))")
        }

        // Case 1: Bitcoin Core `.cookie` file (`__cookie__:<hex-token>`)
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if fileURL.lastPathComponent == ".cookie" || trimmed.hasPrefix("__cookie__:") {
            let parts = trimmed.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw LocalBitcoinCoreError.configParseFailed("The selected .cookie file wasn't in the expected username:password format.")
            }
            return LocalNodeRPCCredentials(
                host: "127.0.0.1",
                port: defaultPort,
                username: String(parts[0]),
                password: String(parts[1])
            )
        }

        // Case 2: `bitcoin.conf` (`rpcuser=...`, `rpcpassword=...`, optional `rpcport=...`)
        var rpcUser: String?
        var rpcPassword: String?
        var rpcPort: UInt16 = defaultPort

        for rawLine in content.components(separatedBy: .newlines) {
            let withoutComment = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let line = withoutComment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            switch key {
            case "rpcuser":
                rpcUser = value
            case "rpcpassword":
                rpcPassword = value
            case "rpcport":
                if let parsed = UInt16(value), parsed > 0 {
                    rpcPort = parsed
                }
            default:
                break
            }
        }

        guard let user = rpcUser, !user.isEmpty, let pass = rpcPassword, !pass.isEmpty else {
            throw LocalBitcoinCoreError.configParseFailed(
                "No rpcuser/rpcpassword found in \(fileURL.lastPathComponent). If Bitcoin Core uses cookie auth, select the .cookie file inside your .bitcoin folder, or enter your RPC credentials manually."
            )
        }

        return LocalNodeRPCCredentials(
            host: "127.0.0.1",
            port: rpcPort,
            username: user,
            password: pass
        )
    }
}

/// Strictly loopback-only Bitcoin Core JSON-RPC 1.0 client for status verification,
/// live fee estimation (`estimatesmartfee`), and private transaction broadcast (`sendrawtransaction`).
enum BitcoinCoreRPCClient {
    static func fetchStatus(
        credentials: LocalNodeRPCCredentials,
        expectedNetwork: AppNetwork
    ) async throws -> LocalBitcoinCoreStatus {
        async let infoTuple: (String, UInt64, UInt64, Double, Bool, UInt64?, Bool) = {
            let infoResult = try await call(
                method: "getblockchaininfo",
                params: [],
                credentials: credentials,
                timeout: 8
            )
            guard let info = infoResult as? [String: Any] else {
                throw LocalBitcoinCoreError.rpcError("Unexpected getblockchaininfo response.")
            }
            let chainName = (info["chain"] as? String) ?? "unknown"
            let blocks = (info["blocks"] as? NSNumber)?.uint64Value ?? 0
            let headers = (info["headers"] as? NSNumber)?.uint64Value ?? blocks
            let progress = (info["verificationprogress"] as? NSNumber)?.doubleValue ?? 0
            let pruned = (info["pruned"] as? Bool) ?? false
            let pruneHeight = (info["pruneheight"] as? NSNumber)?.uint64Value
            let ibd = (info["initialblockdownload"] as? Bool) ?? false
            return (chainName, blocks, headers, progress, pruned, pruneHeight, ibd)
        }()
        async let genesisTask: String = {
            let genesisResult = try await call(
                method: "getblockhash",
                params: [0],
                credentials: credentials,
                timeout: 8
            )
            guard let genesis = (genesisResult as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                throw LocalBitcoinCoreError.rpcError("Unexpected getblockhash response.")
            }
            return genesis
        }()

        let ((chainName, blocks, headers, progress, pruned, pruneHeight, ibd), genesis) = try await (infoTuple, genesisTask)
        guard genesis == expectedNetwork.genesisBlockHash else {
            throw LocalBitcoinCoreError.wrongNetwork(expected: expectedNetwork, detectedChain: chainName)
        }

        return LocalBitcoinCoreStatus(
            network: expectedNetwork,
            host: credentials.host,
            port: credentials.port,
            blocks: blocks,
            headers: headers,
            verificationProgress: progress,
            isPruned: pruned,
            pruneHeight: pruneHeight,
            isInitialBlockDownload: ibd
        )
    }

    static func fetchFeeSuggestions(
        credentials: LocalNodeRPCCredentials
    ) async throws -> FeeRateSuggestions {
        let targets: [UInt16] = [1, 6, 24]
        let estimates: [UInt16: Double] = try await withThrowingTaskGroup(of: (UInt16, Double?).self) { group in
            for target in targets {
                group.addTask {
                    let result = try await call(
                        method: "estimatesmartfee",
                        params: [Int(target)],
                        credentials: credentials,
                        timeout: 8
                    )
                    if let dict = result as? [String: Any],
                       let btcPerKvB = (dict["feerate"] as? NSNumber)?.doubleValue,
                       btcPerKvB.isFinite, btcPerKvB > 0
                    {
                        // 1 BTC/kvB = 100,000,000 sats / 1,000 vB = 100,000 sat/vB
                        return (target, btcPerKvB * 100_000.0)
                    }
                    return (target, nil)
                }
            }
            var collected: [UInt16: Double] = [:]
            for try await (target, rate) in group {
                if let rate {
                    collected[target] = rate
                }
            }
            return collected
        }

        guard !estimates.isEmpty,
              let suggestions = FeeRateSuggestions.fromEsploraEstimates(estimates)
        else {
            throw LocalBitcoinCoreError.rpcError("Local node did not return fee estimates yet.")
        }
        return suggestions
    }

    static func broadcastTransaction(
        rawHex: String,
        credentials: LocalNodeRPCCredentials
    ) async throws -> String {
        let result = try await call(
            method: "sendrawtransaction",
            params: [rawHex],
            credentials: credentials,
            timeout: 15
        )
        guard let txid = result as? String, !txid.isEmpty else {
            throw LocalBitcoinCoreError.rpcError("Unexpected sendrawtransaction response.")
        }
        return txid
    }

    /// Queries Bitcoin Core's `getmempoolentry` RPC for an unconfirmed transaction's exact base fee
    /// (in satoshis) and virtual size (in vBytes) when local BDK state lacks external prevouts.
    static func fetchMempoolEntryFee(
        txid: String,
        credentials: LocalNodeRPCCredentials
    ) async throws -> (feeSatoshis: UInt64, vsize: UInt64) {
        let result = try await call(
            method: "getmempoolentry",
            params: [txid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()],
            credentials: credentials,
            timeout: 8
        )
        guard let dict = result as? [String: Any] else {
            throw LocalBitcoinCoreError.rpcError("Unexpected getmempoolentry response.")
        }
        let vsize = (dict["vsize"] as? NSNumber)?.uint64Value ?? 0
        let feeBTC: Double?
        if let fees = dict["fees"] as? [String: Any],
           let base = (fees["base"] as? NSNumber)?.doubleValue
        {
            feeBTC = base
        } else if let legacyFee = (dict["fee"] as? NSNumber)?.doubleValue {
            feeBTC = legacyFee
        } else {
            feeBTC = nil
        }
        guard let feeBTC, feeBTC.isFinite, feeBTC >= 0, vsize > 0 else {
            throw LocalBitcoinCoreError.rpcError("Mempool entry fee data was unavailable.")
        }
        let scaledFee = (feeBTC * Double(BitcoinAmount.satoshisPerBTC)).rounded()
        guard scaledFee.isFinite,
              scaledFee >= 0,
              scaledFee <= Double(BitcoinAmount.maxSupplySatoshis)
        else {
            throw LocalBitcoinCoreError.rpcError("Mempool entry fee value was out of valid range.")
        }
        let feeSatoshis = UInt64(scaledFee)
        return (feeSatoshis: feeSatoshis, vsize: vsize)
    }

    private static func call(
        method: String,
        params: [Any],
        credentials: LocalNodeRPCCredentials,
        timeout: TimeInterval
    ) async throws -> Any {
        let host = credentials.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        guard isLoopback else {
            throw LocalBitcoinCoreError.nonLoopbackHostRejected
        }

        let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
        guard let url = URL(string: "http://\(formattedHost):\(credentials.port)/") else {
            throw LocalBitcoinCoreError.unreachable("Invalid loopback endpoint.")
        }

        let payload: [String: Any] = [
            "jsonrpc": "1.0",
            "id": "breaker",
            "method": method,
            "params": params,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let authString = "\(credentials.username):\(credentials.password)"
        let authHeader = "Basic \(Data(authString.utf8).base64EncodedString())"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.httpBody = body

        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await LoopbackHTTPClient.send(
                request,
                requestTimeout: timeout,
                resourceTimeout: timeout + 2,
                maxBytes: LoopbackHTTPClient.maxResponseBytes
            )
        } catch let error as LocalBitcoinCoreError {
            throw error
        } catch {
            throw LocalBitcoinCoreError.unreachable(SecretRedactor.redact(error.localizedDescription))
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw LocalBitcoinCoreError.invalidCredentials
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalBitcoinCoreError.rpcError("HTTP \(http.statusCode)")
        }

        if let rpcErr = json["error"] as? [String: Any] {
            let msg = (rpcErr["message"] as? String) ?? "RPC error \(rpcErr["code"] ?? -1)"
            throw LocalBitcoinCoreError.rpcError(msg)
        }

        guard let result = json["result"], !(result is NSNull) else {
            throw LocalBitcoinCoreError.rpcError("Empty RPC result for \(method).")
        }
        return result
    }
}
