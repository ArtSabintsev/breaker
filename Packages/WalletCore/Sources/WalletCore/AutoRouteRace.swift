import Foundation

/// Minimal metadata required by `AutoRouteRace` to rank probe hits across Electrum and Esplora transports.
public protocol AutoRouteProbeHit: Sendable {
    /// Canonical server URL that passed genesis-block verification.
    var url: String { get }
    /// Transport protocol used by this peer (`.electrum` or `.esplora`).
    var transport: ServerTransport { get }
    /// Throughput classification inferred from Electrum server banner or Esplora transport.
    var capability: ElectrumServerCapability { get }
    /// Measured round-trip probe latency in milliseconds.
    var latencyMs: Int { get }
}

/// Thread-safe coordinator for a shared concurrent server race across Electrum TLS
/// and staggered Esplora HTTPS fallback presets.
///
/// Key properties:
/// - Both `preferHighThroughput: false` and `preferHighThroughput: true` callers share
///   one set of probes and continuations.
/// - Esplora HTTPS fallback probes are skipped completely when an Electrum peer succeeds
///   within the head-start window, and launched immediately if all Electrum peers fail early.
/// - Every awaited continuation resumes exactly once across success, failure, grace timeout,
///   and `forceTimeout()`.
private final class AutoRouteWaiterCancelState: @unchecked Sendable {
    var cancelled = false
    var installed = false
}

/// Thread-safe coordinator for a shared concurrent server race across Electrum TLS
/// and staggered Esplora HTTPS fallback presets.
///
/// Key properties:
/// - Both `preferHighThroughput: false` and `preferHighThroughput: true` callers share
///   one set of probes and continuations.
/// - Esplora HTTPS fallback probes are skipped completely when an Electrum peer succeeds
///   within the head-start window, and launched immediately if all Electrum peers fail early.
/// - Every awaited continuation resumes exactly once across success, failure, grace timeout,
///   and `forceTimeout()`.
public final class AutoRouteRace<Hit: AutoRouteProbeHit>: @unchecked Sendable {
    /// Fastest Electrum and high-throughput Electrum server URLs discovered during this race.
    public struct DiscoveredHintURLs: Equatable, Sendable {
        /// First verified Electrum peer URL (lowest latency).
        public let fastestElectrumURL: String?
        /// First verified high-throughput Electrum (e.g. Fulcrum) peer URL.
        public let fastestHighThroughputURL: String?

        /// Creates a snapshot of discovered route hint URLs.
        public init(fastestElectrumURL: String?, fastestHighThroughputURL: String?) {
            self.fastestElectrumURL = fastestElectrumURL
            self.fastestHighThroughputURL = fastestHighThroughputURL
        }
    }

    /// Flags indicating whether a newly recorded hit won the fastest-Electrum or high-throughput slot.
    public struct RecordSuccessResult: Equatable, Sendable {
        /// `true` when this hit is the first verified Electrum peer in the race.
        public let isFirstElectrum: Bool
        /// `true` when this hit is the first verified high-throughput Electrum peer in the race.
        public let isFirstHighThroughput: Bool
    }

    /// Monotonic probe generation identifier used to ignore stale callbacks from superseded races.
    public let probeGeneration: UInt64

    private let lock = NSLock()
    private let esploraPresetCount: Int
    private let highThroughputGraceMilliseconds: Int
    private var remainingElectrum: Int
    private var remainingEsplora: Int = 0
    private var esploraLaunched: Bool = false
    private var timedOut: Bool = false

    private var fastestResolved: Bool
    private var fastestWinner: Hit?
    private var fastestWaiters: [UUID: CheckedContinuation<Hit?, Never>] = [:]

    private var htResolved: Bool
    private var htWinner: Hit?
    private var htWaiters: [UUID: CheckedContinuation<Hit?, Never>] = [:]

    private var htGraceScheduled = false
    private var didNotifyComplete: Bool

    private var bestElectrum: Hit?
    private var bestEsplora: Hit?
    private var fastestElectrumURL: String?
    private var fastestHighThroughputURL: String?

    private let onBothResolved: @Sendable (AutoRouteRace<Hit>) -> Void

    /// Creates a new server-selection race coordinator for the given Electrum and Esplora preset counts.
    ///
    /// - Parameters:
    ///   - electrumPresets: Number of concurrent Electrum TLS probes scheduled.
    ///   - esploraPresets: Number of staggered Esplora HTTPS fallback probes available.
    ///   - probeGeneration: Monotonic generation token identifying this race.
    ///   - highThroughputGraceMilliseconds: Maximum extra milliseconds to wait for a high-throughput
    ///     Electrum server after a standard Electrum server responds first.
    ///   - onBothResolved: Callback invoked at most once when both fastest and high-throughput slots settle.
    public init(
        electrumPresets: Int,
        esploraPresets: Int,
        probeGeneration: UInt64 = 0,
        highThroughputGraceMilliseconds: Int = SyncOptimizationPolicy.highThroughputRaceGraceMilliseconds,
        onBothResolved: @escaping @Sendable (AutoRouteRace<Hit>) -> Void = { _ in }
    ) {
        let safeElectrum = max(0, electrumPresets)
        let safeEsplora = max(0, esploraPresets)
        self.remainingElectrum = safeElectrum
        self.esploraPresetCount = safeEsplora
        self.probeGeneration = probeGeneration
        self.highThroughputGraceMilliseconds = max(0, highThroughputGraceMilliseconds)
        self.onBothResolved = onBothResolved
        let empty = (safeElectrum == 0 && safeEsplora == 0)
        self.fastestResolved = empty
        self.htResolved = empty
        self.didNotifyComplete = empty
    }

    /// Suspends until the race resolves a winning peer for the requested mode, or returns `nil`
    /// if the race times out, all probes fail, or the awaiting task is cancelled.
    public func awaitWinner(preferHighThroughput: Bool) async -> Hit? {
        if Task.isCancelled {
            return nil
        }
        let waiterID = UUID()
        let cancelState = AutoRouteWaiterCancelState()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var immediate: Hit??
                lock.lock()
                cancelState.installed = true
                if cancelState.cancelled {
                    immediate = .some(nil)
                } else if preferHighThroughput {
                    if htResolved {
                        immediate = htWinner
                    } else {
                        htWaiters[waiterID] = continuation
                    }
                } else {
                    if fastestResolved {
                        immediate = fastestWinner
                    } else {
                        fastestWaiters[waiterID] = continuation
                    }
                }
                lock.unlock()
                if let result = immediate {
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            var removed: CheckedContinuation<Hit?, Never>?
            lock.lock()
            cancelState.cancelled = true
            if cancelState.installed {
                if preferHighThroughput {
                    removed = htWaiters.removeValue(forKey: waiterID)
                } else {
                    removed = fastestWaiters.removeValue(forKey: waiterID)
                }
            }
            lock.unlock()
            removed?.resume(returning: nil)
        }
    }

    /// Snapshot of the fastest Electrum and high-throughput Electrum URLs discovered so far in this race.
    public func currentDiscoveredHintURLs() -> DiscoveredHintURLs {
        lock.lock()
        defer { lock.unlock() }
        return DiscoveredHintURLs(
            fastestElectrumURL: fastestElectrumURL,
            fastestHighThroughputURL: fastestHighThroughputURL
        )
    }

    /// Snapshot of the resolved winners for both low-latency (`fastest`) and high-throughput
    /// (`highThroughput`) modes once resolved (or `nil` if unresolved/failed).
    public func resolvedWinners() -> (fastest: Hit?, highThroughput: Hit?) {
        lock.lock()
        defer { lock.unlock() }
        return (
            fastest: fastestResolved ? fastestWinner : nil,
            highThroughput: htResolved ? htWinner : nil
        )
    }

    /// Atomically claims the one-time launch of Esplora HTTPS fallback probes.
    /// Returns `true` at most once, and only if no Electrum peer has succeeded and the race has not timed out.
    public func claimEsploraFallbackLaunch() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !esploraLaunched,
              !timedOut,
              esploraPresetCount > 0,
              bestElectrum == nil,
              !fastestResolved
        else {
            return false
        }
        esploraLaunched = true
        remainingEsplora = esploraPresetCount
        return true
    }

    /// Records a verified probe hit. Returns `(isFirstElectrum, isFirstHighThroughput)` so the
    /// engine can cache every verified peer while only promoting the fastest peers as route hints.
    public func recordSuccess(
        _ hit: Hit,
        graceQueue: DispatchQueue
    ) -> RecordSuccessResult {
        var resumeFastest: ([CheckedContinuation<Hit?, Never>], Hit?)?
        var resumeHT: ([CheckedContinuation<Hit?, Never>], Hit?)?
        var scheduleHTGrace = false
        var isFirstElectrum = false
        var isFirstHighThroughput = false
        var shouldNotifyComplete = false

        lock.lock()
        if hit.transport == .electrum {
            remainingElectrum = max(0, remainingElectrum - 1)
            if let existing = bestElectrum {
                if hit.latencyMs < existing.latencyMs {
                    bestElectrum = hit
                }
            } else {
                isFirstElectrum = true
                bestElectrum = hit
                fastestElectrumURL = hit.url
            }
            if !fastestResolved {
                fastestResolved = true
                fastestWinner = hit
                resumeFastest = (Array(fastestWaiters.values), hit)
                fastestWaiters.removeAll()
            }
            if hit.capability == .highThroughput && fastestHighThroughputURL == nil {
                fastestHighThroughputURL = hit.url
                isFirstHighThroughput = true
            }
            if !htResolved {
                if hit.capability == .highThroughput {
                    htResolved = true
                    htWinner = hit
                    resumeHT = (Array(htWaiters.values), hit)
                    htWaiters.removeAll()
                } else if remainingElectrum == 0 {
                    // No other Electrum peers remain in flight; skip the high-throughput grace window.
                    htResolved = true
                    htWinner = bestElectrum
                    resumeHT = (Array(htWaiters.values), bestElectrum)
                    htWaiters.removeAll()
                } else if !htGraceScheduled {
                    htGraceScheduled = true
                    scheduleHTGrace = true
                }
            }
        } else {
            remainingEsplora = max(0, remainingEsplora - 1)
            if bestEsplora.map({ hit.latencyMs < $0.latencyMs }) ?? true {
                bestEsplora = hit
            }
            // Esplora probes only launch after Electrum's head-start window or after all Electrum
            // probes fail, so resolve immediately when no Electrum peer has answered.
            if bestElectrum == nil {
                if !fastestResolved {
                    fastestResolved = true
                    fastestWinner = hit
                    resumeFastest = (Array(fastestWaiters.values), hit)
                    fastestWaiters.removeAll()
                }
                if !htResolved {
                    htResolved = true
                    htWinner = hit
                    resumeHT = (Array(htWaiters.values), hit)
                    htWaiters.removeAll()
                }
            }
        }

        if fastestResolved && htResolved && !didNotifyComplete {
            didNotifyComplete = true
            shouldNotifyComplete = true
        }
        lock.unlock()

        if let (waiters, winner) = resumeFastest {
            for w in waiters { w.resume(returning: winner) }
        }
        if let (waiters, winner) = resumeHT {
            for w in waiters { w.resume(returning: winner) }
        }
        if shouldNotifyComplete {
            onBothResolved(self)
        }
        if scheduleHTGrace {
            let graceMs = highThroughputGraceMilliseconds
            graceQueue.asyncAfter(deadline: .now() + .milliseconds(graceMs)) { [self] in
                self.resolveHTGraceTimeout()
            }
        }
        return RecordSuccessResult(
            isFirstElectrum: isFirstElectrum,
            isFirstHighThroughput: isFirstHighThroughput
        )
    }

    /// Records a failed probe. Returns `true` if all Electrum peers have failed with no Electrum
    /// winner and the caller should immediately launch Esplora fallback probes right now.
    @discardableResult
    public func recordFailure(transport: ServerTransport) -> Bool {
        var resumeFastest: ([CheckedContinuation<Hit?, Never>], Hit?)?
        var resumeHT: ([CheckedContinuation<Hit?, Never>], Hit?)?
        var shouldNotifyComplete = false
        var shouldLaunchEsploraNow = false

        lock.lock()
        if transport == .electrum {
            remainingElectrum = max(0, remainingElectrum - 1)
        } else {
            remainingEsplora = max(0, remainingEsplora - 1)
        }

        if remainingElectrum == 0 {
            if let electrumFallback = bestElectrum {
                if !fastestResolved {
                    fastestResolved = true
                    fastestWinner = electrumFallback
                    resumeFastest = (Array(fastestWaiters.values), electrumFallback)
                    fastestWaiters.removeAll()
                }
                if !htResolved {
                    htResolved = true
                    htWinner = electrumFallback
                    resumeHT = (Array(htWaiters.values), electrumFallback)
                    htWaiters.removeAll()
                }
            } else if !esploraLaunched && !timedOut && esploraPresetCount > 0 {
                esploraLaunched = true
                remainingEsplora = esploraPresetCount
                shouldLaunchEsploraNow = true
            } else if let esploraFallback = bestEsplora {
                if !fastestResolved {
                    fastestResolved = true
                    fastestWinner = esploraFallback
                    resumeFastest = (Array(fastestWaiters.values), esploraFallback)
                    fastestWaiters.removeAll()
                }
                if !htResolved {
                    htResolved = true
                    htWinner = esploraFallback
                    resumeHT = (Array(htWaiters.values), esploraFallback)
                    htWaiters.removeAll()
                }
            } else if !esploraLaunched || remainingEsplora == 0 {
                if !fastestResolved {
                    fastestResolved = true
                    fastestWinner = nil
                    resumeFastest = (Array(fastestWaiters.values), nil)
                    fastestWaiters.removeAll()
                }
                if !htResolved {
                    htResolved = true
                    htWinner = nil
                    resumeHT = (Array(htWaiters.values), nil)
                    htWaiters.removeAll()
                }
            }
        }

        if fastestResolved && htResolved && !didNotifyComplete {
            didNotifyComplete = true
            shouldNotifyComplete = true
        }
        lock.unlock()

        if let (waiters, winner) = resumeFastest {
            for w in waiters { w.resume(returning: winner) }
        }
        if let (waiters, winner) = resumeHT {
            for w in waiters { w.resume(returning: winner) }
        }
        if shouldNotifyComplete {
            onBothResolved(self)
        }
        return shouldLaunchEsploraNow
    }

    /// Forces all unresolved waiters to settle immediately with the best available peer (or `nil`).
    public func forceTimeout() {
        var resumeFastest: ([CheckedContinuation<Hit?, Never>], Hit?)?
        var resumeHT: ([CheckedContinuation<Hit?, Never>], Hit?)?
        var shouldNotifyComplete = false

        lock.lock()
        timedOut = true
        let fallback = bestElectrum ?? bestEsplora
        if !fastestResolved {
            fastestResolved = true
            fastestWinner = fallback
            resumeFastest = (Array(fastestWaiters.values), fallback)
            fastestWaiters.removeAll()
        }
        if !htResolved {
            htResolved = true
            htWinner = fallback
            resumeHT = (Array(htWaiters.values), fallback)
            htWaiters.removeAll()
        }
        if !didNotifyComplete {
            didNotifyComplete = true
            shouldNotifyComplete = true
        }
        lock.unlock()

        if let (waiters, winner) = resumeFastest {
            for w in waiters { w.resume(returning: winner) }
        }
        if let (waiters, winner) = resumeHT {
            for w in waiters { w.resume(returning: winner) }
        }
        if shouldNotifyComplete {
            onBothResolved(self)
        }
    }

    private func resolveHTGraceTimeout() {
        var resumeHT: ([CheckedContinuation<Hit?, Never>], Hit?)?
        var shouldNotifyComplete = false

        lock.lock()
        if !htResolved, let fallback = bestElectrum {
            htResolved = true
            htWinner = fallback
            resumeHT = (Array(htWaiters.values), fallback)
            htWaiters.removeAll()
        }
        if fastestResolved && htResolved && !didNotifyComplete {
            didNotifyComplete = true
            shouldNotifyComplete = true
        }
        lock.unlock()

        if let (waiters, winner) = resumeHT {
            for w in waiters { w.resume(returning: winner) }
        }
        if shouldNotifyComplete {
            onBothResolved(self)
        }
    }
}
