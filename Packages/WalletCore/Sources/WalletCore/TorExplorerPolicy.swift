import Foundation

/// Endpoint mode for Breaker's scoped ephemeral `mempool.space` Tor explorer.
public enum TorExplorerEndpointMode: String, CaseIterable, Sendable, Equatable {
    /// Connects to `mempool.space`'s official Tor v3 `.onion` service over `http://`
    /// (end-to-end encrypted by Tor onion routing without leaving the Tor network).
    case onion
    /// Connects to clearnet `https://mempool.space` routed through a Tor exit node.
    case clearnetOverTor

    /// Exact hostname permitted for navigation in this mode.
    public var allowedHost: String {
        switch self {
        case .onion:
            return BitcoinNetwork.mempoolOnionHost
        case .clearnetOverTor:
            return BitcoinNetwork.mempoolClearnetHost
        }
    }

    /// Whether plaintext `http://` is required (`.onion`) instead of `https://` (`.clearnetOverTor`).
    public var allowsHTTP: Bool {
        switch self {
        case .onion:
            return true
        case .clearnetOverTor:
            return false
        }
    }

    /// Compact privacy status badge label displayed in the explorer chrome.
    public var badgeTitle: String {
        switch self {
        case .onion:
            return "Tor \u{00B7} .onion"
        case .clearnetOverTor:
            return "Tor \u{00B7} Exit"
        }
    }
}

/// Target Bitcoin transaction or address opened inside Breaker's scoped Tor explorer.
public enum TorExplorerDestination: Hashable, Sendable, Identifiable {
    /// A Bitcoin transaction identified by its 64-character hexadecimal txid on `network`.
    case transaction(txid: String, network: BitcoinNetwork)
    /// A Bitcoin address on `network`.
    case address(address: String, network: BitcoinNetwork)

    /// Stable identifier combining destination kind, network, and normalized target value.
    public var id: String {
        switch self {
        case .transaction(let txid, let network):
            return "tx|\(network.rawValue)|\(txid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
        case .address(let address, let network):
            return "address|\(network.rawValue)|\(address.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }

    /// Bitcoin network associated with this destination.
    public var network: BitcoinNetwork {
        switch self {
        case .transaction(_, let network), .address(_, let network):
            return network
        }
    }

    /// Human-readable title for the destination kind.
    public var title: String {
        switch self {
        case .transaction:
            return "Transaction"
        case .address:
            return "Address"
        }
    }

    /// Trimmed txid or address string represented by this destination.
    public var identifierValue: String {
        switch self {
        case .transaction(let txid, _):
            return txid.trimmingCharacters(in: .whitespacesAndNewlines)
        case .address(let address, _):
            return address.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Builds a validated `mempool.space` URL for `mode`, or returns `nil` if the identifier
    /// fails strict syntax validation (preventing path, query, fragment, or host injection).
    public func url(for mode: TorExplorerEndpointMode) -> URL? {
        let rawURLString: String
        switch self {
        case .transaction(let txid, let network):
            guard let validatedTxid = Self.validatedTxid(txid) else { return nil }
            let base = mode == .onion
                ? network.explorerOnionTransactionBaseURL
                : network.explorerTransactionBaseURL
            rawURLString = base + validatedTxid

        case .address(let address, let network):
            guard let validatedAddress = Self.validatedAddress(address) else { return nil }
            let base = mode == .onion
                ? network.explorerOnionAddressBaseURL
                : network.explorerAddressBaseURL
            rawURLString = base + validatedAddress
        }

        guard let url = URL(string: rawURLString),
              TorExplorerNavigationPolicy.evaluateNavigation(url: url, mode: mode, isMainFrame: true) == .allow
        else {
            return nil
        }
        return url
    }

    /// Canonical clearnet `https://mempool.space/...` URL for this destination, or `nil` if invalid.
    public var clearnetURL: URL? {
        url(for: .clearnetOverTor)
    }

    /// Official Tor v3 `.onion` URL for this destination, or `nil` if invalid.
    public var onionURL: URL? {
        url(for: .onion)
    }

    /// Validates a 64-character ASCII hexadecimal txid after trimming surrounding whitespace.
    private static func validatedTxid(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 64,
              trimmed.unicodeScalars.allSatisfy(isASCIIHexDigit)
        else {
            return nil
        }
        return trimmed.lowercased()
    }

    /// Validates a Bitcoin address token as non-empty ASCII alphanumeric text up to 128 chars
    /// with no `/`, `?`, `#`, whitespace, or non-ASCII characters.
    private static func validatedAddress(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 128,
              trimmed.unicodeScalars.allSatisfy(isASCIIAlphanumeric)
        else {
            return nil
        }
        return trimmed
    }

    private static func isASCIIHexDigit(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x30...0x39).contains(v)
            || (0x41...0x46).contains(v)
            || (0x61...0x66).contains(v)
    }

    private static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x30...0x39).contains(v)
            || (0x41...0x5A).contains(v)
            || (0x61...0x7A).contains(v)
    }
}

/// Loopback proxy endpoint used by `WKWebsiteDataStore.proxyConfigurations` to route explorer traffic
/// strictly through Tor.
public enum TorExplorerProxyEndpoint: Hashable, Sendable {
    /// Local HTTP `CONNECT` proxy (preferred for Breaker's embedded C-Tor `HTTPTunnelPort`).
    case httpConnect(host: String, port: UInt16)
    /// Local SOCKS5 proxy (fallback when only a SOCKS5 listener is available).
    case socks5(host: String, port: UInt16)

    /// Loopback hostname or IPv4 address for this proxy endpoint.
    public var host: String {
        switch self {
        case .httpConnect(let host, _), .socks5(let host, _):
            return host
        }
    }

    /// TCP port for this proxy endpoint.
    public var port: UInt16 {
        switch self {
        case .httpConnect(_, let port), .socks5(_, let port):
            return port
        }
    }

    /// Resolves the preferred loopback Tor proxy endpoint from live embedded C-Tor listener ports
    /// or a validated custom loopback proxy configuration.
    ///
    /// Resolution order:
    /// 1. Embedded `httpTunnelPort` on `127.0.0.1` when non-zero (`.httpConnect`).
    /// 2. Embedded `socksPort` on `127.0.0.1` when `httpTunnelPort == 0` and `socksPort != 0` (`.socks5`).
    /// 3. Custom loopback proxy when `customProxy.useCustomProxy` is `true` and the host passes
    ///    `ServerConfiguration.validateTorProxy` IPv4 loopback checks, preferring non-zero
    ///    `customProxy.httpTunnelPort` (`.httpConnect`) over non-zero `customProxy.port` (`.socks5`).
    /// 4. Returns `nil` if no valid loopback Tor proxy is available (fail-closed).
    public static func resolve(
        embeddedPorts: (socksPort: UInt16, httpTunnelPort: UInt16)?,
        customProxy: TorProxySettings
    ) -> TorExplorerProxyEndpoint? {
        if let embeddedPorts {
            if embeddedPorts.httpTunnelPort > 0 {
                return .httpConnect(host: "127.0.0.1", port: embeddedPorts.httpTunnelPort)
            }
            if embeddedPorts.socksPort > 0 {
                return .socks5(host: "127.0.0.1", port: embeddedPorts.socksPort)
            }
        }

        guard customProxy.useCustomProxy else {
            return nil
        }

        let trimmedHost = customProxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let httpPort = customProxy.httpTunnelPort, httpPort > 0 {
            let candidate = TorProxySettings(
                isEnabled: true,
                host: trimmedHost,
                port: httpPort,
                httpTunnelPort: httpPort,
                useCustomProxy: true,
                autoEnableOnWarmup: customProxy.autoEnableOnWarmup
            )
            if (try? ServerConfiguration.validateTorProxy(candidate)) != nil {
                return .httpConnect(host: trimmedHost.lowercased(), port: httpPort)
            }
            return nil
        }

        if customProxy.port > 0 {
            let candidate = TorProxySettings(
                isEnabled: true,
                host: trimmedHost,
                port: customProxy.port,
                httpTunnelPort: nil,
                useCustomProxy: true,
                autoEnableOnWarmup: customProxy.autoEnableOnWarmup
            )
            if (try? ServerConfiguration.validateTorProxy(candidate)) != nil {
                return .socks5(host: trimmedHost.lowercased(), port: customProxy.port)
            }
        }

        return nil
    }
}

/// Outcome of evaluating a candidate WebKit navigation against the explorer's origin lock policy.
public enum TorExplorerNavigationDecision: Equatable, Sendable {
    /// Navigation targets the exact allowed `mempool.space` origin for the active mode.
    case allow
    /// Main-frame `http`/`https` navigation targets an external host outside the active origin;
    /// cancel the load and optionally allow the user to copy the blocked URL.
    case blockExternal(URL?)
    /// Navigation is disallowed silently (subframe, non-HTTP(S) scheme, userinfo, wrong scheme,
    /// or non-standard port on the allowed host).
    case blockDisallowed
}

/// Pure, deterministic navigation and URL-mapping policy enforcing origin isolation for Breaker's
/// scoped ephemeral `mempool.space` Tor explorer.
public enum TorExplorerNavigationPolicy: Sendable {
    /// Evaluates whether a WebKit navigation to `url` is permitted under `mode`.
    ///
    /// Security invariants:
    /// - Subframes (`!isMainFrame`) are always rejected with `.blockDisallowed`.
    /// - `nil` URLs, URLs carrying userinfo (`user` / `password`), and non-`http`/`https` schemes
    ///   (such as `javascript:`, `data:`, `blob:`, `file:`, `tel:`, `mailto:`, `bitcoin:`, `about:`)
    ///   are always rejected with `.blockDisallowed`.
    /// - Main-frame `http`/`https` URLs whose host does not exactly match `mode.allowedHost`
    ///   (case-insensitively, rejecting subdomains like `evil.mempool.space` and cross-mode hosts)
    ///   return `.blockExternal(url)`.
    /// - On the allowed host, `.onion` requires `http` on port `nil`/`80` and `.clearnetOverTor`
    ///   requires `https` on port `nil`/`443`; any mismatch returns `.blockDisallowed`.
    public static func evaluateNavigation(
        url: URL?,
        mode: TorExplorerEndpointMode,
        isMainFrame: Bool
    ) -> TorExplorerNavigationDecision {
        guard isMainFrame, let url else {
            return .blockDisallowed
        }

        guard !hasUserinfo(url) else {
            return .blockDisallowed
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              !hasUserinfo(components),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return .blockDisallowed
        }

        if let port = components.port, !(1...65535).contains(port) {
            return .blockDisallowed
        }

        let expectedHost = mode.allowedHost.lowercased()
        guard host == expectedHost else {
            return .blockExternal(url)
        }

        if mode.allowsHTTP {
            guard scheme == "http" else { return .blockDisallowed }
            if let port = components.port, port != 80 {
                return .blockDisallowed
            }
            return .allow
        } else {
            guard scheme == "https" else { return .blockDisallowed }
            if let port = components.port, port != 443 {
                return .blockDisallowed
            }
            return .allow
        }
    }

    /// Maps any valid `mempool.space` clearnet or official `.onion` URL to `targetMode`,
    /// preserving path, query, and fragment safely.
    ///
    /// Returns `nil` if `currentURL` has userinfo, uses an unrecognized host, has an invalid scheme
    /// for its host, or specifies a non-standard port.
    public static func equivalentURL(
        from currentURL: URL,
        to targetMode: TorExplorerEndpointMode
    ) -> URL? {
        guard !hasUserinfo(currentURL),
              let source = URLComponents(url: currentURL, resolvingAgainstBaseURL: true),
              !hasUserinfo(source),
              let scheme = source.scheme?.lowercased(),
              let host = source.host?.lowercased()
        else {
            return nil
        }

        let isValidClearnet = host == BitcoinNetwork.mempoolClearnetHost.lowercased()
            && scheme == "https"
            && (source.port == nil || source.port == 443)
        let isValidOnion = host == BitcoinNetwork.mempoolOnionHost.lowercased()
            && scheme == "http"
            && (source.port == nil || source.port == 80)

        guard isValidClearnet || isValidOnion else {
            return nil
        }

        var target = URLComponents()
        target.scheme = targetMode.allowsHTTP ? "http" : "https"
        target.host = targetMode.allowedHost
        target.port = nil
        target.percentEncodedPath = source.percentEncodedPath
        target.percentEncodedQuery = source.percentEncodedQuery
        target.percentEncodedFragment = source.percentEncodedFragment

        guard let mappedURL = target.url,
              evaluateNavigation(url: mappedURL, mode: targetMode, isMainFrame: true) == .allow
        else {
            return nil
        }
        return mappedURL
    }

    /// Resolves the best clearnet `https://mempool.space/...` URL for Safari handoff or copying,
    /// preserving the currently viewed `mempool.space` page when valid and falling back to
    /// `destination.clearnetURL` otherwise.
    public static func clearnetFallbackURL(
        currentURL: URL?,
        destination: TorExplorerDestination
    ) -> URL? {
        if let currentURL,
           let mapped = equivalentURL(from: currentURL, to: .clearnetOverTor)
        {
            return mapped
        }
        return destination.clearnetURL
    }

    /// Resolves the best official `.onion` URL for copying, preserving the currently viewed
    /// `mempool.space` page when valid and falling back to `destination.onionURL` otherwise.
    public static func onionCopyURL(
        currentURL: URL?,
        destination: TorExplorerDestination
    ) -> URL? {
        if let currentURL,
           let mapped = equivalentURL(from: currentURL, to: .onion)
        {
            return mapped
        }
        return destination.onionURL
    }

    private static func hasUserinfo(_ url: URL) -> Bool {
        url.user != nil || url.password != nil
    }

    private static func hasUserinfo(_ components: URLComponents) -> Bool {
        components.user != nil
            || components.password != nil
            || components.percentEncodedUser != nil
            || components.percentEncodedPassword != nil
    }
}
