import Foundation

/// Controls which wallet network operations route through built-in Tor when available.
public enum TorTrafficPolicy: String, CaseIterable, Codable, Sendable, Equatable {
    /// Hybrid mode: routine syncs, fee estimates, and price lookups use direct encrypted TLS/HTTPS,
    /// while transaction broadcasts and post-broadcast confirmation syncs route over Tor.
    case broadcastOnly
    /// Full-Tor mode (default): wallet syncs, fee estimates, price lookups, post-broadcast syncs,
    /// and transaction broadcasts all attempt built-in Tor whenever available.
    case allTraffic
}

/// Pure, deterministic routing policy for Breaker's Tor and encrypted-TLS networking:
/// - In `.allTraffic` (default) mode: wallet syncs (`sync`), post-broadcast refreshes
///   (`postBroadcastSync`), fee queries (`feeEstimate`), price lookups (`priceQuote`), and
///   transaction broadcasts (`broadcast`) all attempt built-in Tor whenever available.
///   Callers enforce fail-closed semantics for outgoing broadcasts and `.onion` servers, while
///   allowing routine non-broadcast public-server requests to fall back gracefully to direct
///   encrypted TLS if Tor is blocked or fails to connect (upgrading back to Tor automatically
///   once circuits recover).
/// - In `.broadcastOnly` (hybrid) mode: routine wallet sync (`sync`), fee queries (`feeEstimate`),
///   and price lookups (`priceQuote`) route over direct encrypted TLS/HTTPS, while transaction
///   broadcasts (`broadcast`) and `.postBroadcastSync` route over Tor.
/// - Loopback (macOS local node / local Esplora) traffic always routes directly.
public struct TorRoutingPolicy: Equatable, Sendable {
    /// Network operation class used to decide whether to route over Tor or direct TLS.
    public enum Operation: Equatable, Sendable {
        case sync
        case postBroadcastSync
        case feeEstimate
        case priceQuote
        case broadcast
    }

    /// Lifecycle state of the embedded Tor daemon observed by `TorRoutingPolicy`.
    public enum DaemonStatus: Equatable, Sendable {
        case idle
        case starting
        case ready
        case failed
    }

    /// Routing decision produced for a single network request.
    public enum RouteDecision: Equatable, Sendable {
        case useTor
        case waitForTor(budgetSeconds: TimeInterval)
        case useDirect
    }

    /// User-facing privacy/transport status derived from `TorRoutingPolicy` state.
    public enum StatusDisplay: Equatable, Sendable {
        case localNode
        case torActive
        case torConnecting
        case encryptedTLS
    }

    public static let defaultFallbackCooldownSeconds: TimeInterval = 180

    public private(set) var daemonStatus: DaemonStatus = .idle
    public private(set) var didFallbackToDirect: Bool = false
    public private(set) var directFallbackUntil: Date? = nil
    public private(set) var coldStartWaitExhausted: Bool = false
    public var trafficPolicy: TorTrafficPolicy
    public let fallbackCooldownSeconds: TimeInterval

    public init(
        fallbackCooldownSeconds: TimeInterval = Self.defaultFallbackCooldownSeconds,
        trafficPolicy: TorTrafficPolicy = .allTraffic
    ) {
        self.fallbackCooldownSeconds = fallbackCooldownSeconds
        self.trafficPolicy = trafficPolicy
    }

    /// Returns `true` when `operation` should route through built-in Tor under `trafficPolicy`.
    public func shouldUseTor(for operation: Operation) -> Bool {
        switch trafficPolicy {
        case .allTraffic:
            return true
        case .broadcastOnly:
            switch operation {
            case .broadcast, .postBroadcastSync:
                return true
            case .sync, .feeEstimate, .priceQuote:
                return false
            }
        }
    }

    /// Updates policy when the embedded Tor daemon changes state.
    ///
    /// A redundant `.ready -> .ready` callback (for example after a foreground network check)
    /// deliberately preserves `didFallbackToDirect` and `directFallbackUntil` so the UI never
    /// falsely claims Tor is active after a fallback until a Tor request actually succeeds.
    ///
    /// Transitioning to `.failed` keeps `coldStartWaitExhausted = true` so subsequent quiet
    /// background retries (for example on foreground resume) never re-stall user requests or
    /// flicker the UI back to "Connecting to Tor…"; `coldStartWaitExhausted` only resets once
    /// Tor actually reaches `.ready`.
    public mutating func handleDaemonStatusChange(_ newStatus: DaemonStatus) {
        let previous = daemonStatus
        daemonStatus = newStatus
        switch newStatus {
        case .ready:
            coldStartWaitExhausted = false
            if previous != .ready {
                didFallbackToDirect = false
                directFallbackUntil = nil
            }
        case .failed:
            coldStartWaitExhausted = true
        case .idle, .starting:
            break
        }
    }

    /// Clears any active fallback cooldown when returning to the foreground so a network change
    /// (e.g., leaving a Tor-blocking Wi-Fi for cellular) gets a fresh Tor attempt on the next
    /// sync without prematurely flipping UI status back to Tor before it succeeds or re-stalling
    /// requests while a failed daemon retries quietly in the background.
    public mutating func handleForegroundResume() {
        directFallbackUntil = nil
    }

    /// Confirms that a network request succeeded over Tor circuits.
    public mutating func recordTorSuccess() {
        didFallbackToDirect = false
        directFallbackUntil = nil
        coldStartWaitExhausted = false
    }

    /// Records a recoverable Tor transport failure and enters direct encrypted-TLS cooldown.
    public mutating func recordTorFailure(now: Date = Date()) {
        didFallbackToDirect = true
        directFallbackUntil = now.addingTimeInterval(fallbackCooldownSeconds)
    }

    /// Marks that an initial cold-start wait timed out while Tor was still bootstrapping.
    /// Subsequent requests skip the wait and route over encrypted TLS until Tor reaches `.ready`.
    public mutating func recordColdStartWaitTimeout() {
        if daemonStatus != .ready {
            coldStartWaitExhausted = true
        }
    }

    /// Decides whether the next network request should use Tor immediately, wait briefly for
    /// cold-start Tor bootstrap, or route directly over encrypted TLS/HTTPS.
    ///
    /// In `.allTraffic` (default) mode, all operations attempt Tor whenever available. In
    /// `.broadcastOnly` (hybrid) mode, routine `.sync`, `.feeEstimate`, and `.priceQuote` route
    /// directly over encrypted TLS while `.broadcast` and `.postBroadcastSync` use Tor. Callers
    /// executing user-confirmed `.broadcast` operations (and `.onion` servers) enforce fail-closed
    /// semantics (never silently downgrading to clearnet without explicit user opt-in).
    ///
    /// Pass `ignoreFallbackCooldown: true` for explicit user Tor broadcasts / "Retry over Tor"
    /// actions so a prior cold-start wait timeout or transport cooldown never short-circuits
    /// waiting for Tor circuits in 0ms.
    public func routeDecision(
        for operation: Operation = .broadcast,
        isEmbeddedTorAvailable: Bool,
        isLoopbackServer: Bool,
        torWaitBudgetSeconds: TimeInterval,
        ignoreFallbackCooldown: Bool = false,
        now: Date = Date()
    ) -> RouteDecision {
        guard isEmbeddedTorAvailable, !isLoopbackServer else {
            return .useDirect
        }

        guard shouldUseTor(for: operation) else {
            return .useDirect
        }

        if !ignoreFallbackCooldown, let until = directFallbackUntil, now < until {
            return .useDirect
        }

        switch daemonStatus {
        case .ready:
            return .useTor
        case .failed:
            if ignoreFallbackCooldown && torWaitBudgetSeconds > 0 {
                return .waitForTor(budgetSeconds: torWaitBudgetSeconds)
            }
            return .useDirect
        case .idle, .starting:
            if (!ignoreFallbackCooldown && coldStartWaitExhausted) || torWaitBudgetSeconds <= 0 {
                return .useDirect
            }
            return .waitForTor(budgetSeconds: torWaitBudgetSeconds)
        }
    }

    /// True only when built-in Tor circuits are ready and actively carrying traffic for `operation`
    /// under `trafficPolicy` (defaults to `.broadcast`).
    public func isTorActive(
        for operation: Operation = .broadcast,
        isEmbeddedTorAvailable: Bool,
        isLoopbackServer: Bool
    ) -> Bool {
        guard shouldUseTor(for: operation),
              isEmbeddedTorAvailable,
              !isLoopbackServer,
              !didFallbackToDirect
        else {
            return false
        }
        return daemonStatus == .ready
    }

    /// User-facing routing state for `operation` under `trafficPolicy` (defaults to `.broadcast`).
    public func statusDisplay(
        for operation: Operation = .broadcast,
        isEmbeddedTorAvailable: Bool,
        isLoopbackServer: Bool
    ) -> StatusDisplay {
        if isLoopbackServer {
            return .localNode
        }
        guard shouldUseTor(for: operation) else {
            return .encryptedTLS
        }
        guard isEmbeddedTorAvailable else {
            return .encryptedTLS
        }
        if didFallbackToDirect {
            return .encryptedTLS
        }
        switch daemonStatus {
        case .ready:
            return .torActive
        case .idle, .starting:
            return coldStartWaitExhausted ? .encryptedTLS : .torConnecting
        case .failed:
            return .encryptedTLS
        }
    }
}
