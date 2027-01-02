import Foundation

/// Configuration for Esplora/Electrum servers and optional Tor / local proxy routing.
public struct TorProxySettings: Equatable, Codable, Sendable {
    public var isEnabled: Bool
    public var host: String
    public var port: UInt16
    /// Separate loopback HTTP CONNECT tunnel port used by built-in Tor for Esplora servers
    /// (`bdk_esplora` expects an HTTP tunnel while `bdk_electrum` expects SOCKS5 on `port`).
    public var httpTunnelPort: UInt16?
    /// When `false` (default), routes through Breaker's embedded Tor daemon with automatic ports.
    /// When `true`, routes through the user-specified external local proxy (`host:port`).
    public var useCustomProxy: Bool
    /// When `true` (default), automatically activates built-in Tor routing as soon as the
    /// background embedded daemon finishes bootstrapping. Cleared when the user explicitly
    /// switches Tor off in Settings.
    public var autoEnableOnWarmup: Bool

    public init(
        isEnabled: Bool = false,
        host: String = "127.0.0.1",
        port: UInt16 = 9080,
        httpTunnelPort: UInt16? = nil,
        useCustomProxy: Bool = false,
        autoEnableOnWarmup: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.host = host
        self.port = port
        self.httpTunnelPort = httpTunnelPort
        self.useCustomProxy = useCustomProxy
        self.autoEnableOnWarmup = autoEnableOnWarmup
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case host
        case port
        case httpTunnelPort
        case useCustomProxy
        case autoEnableOnWarmup
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? "127.0.0.1"
        port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? 9080
        httpTunnelPort = try container.decodeIfPresent(UInt16.self, forKey: .httpTunnelPort)
        useCustomProxy = try container.decodeIfPresent(Bool.self, forKey: .useCustomProxy) ?? false
        autoEnableOnWarmup = try container.decodeIfPresent(Bool.self, forKey: .autoEnableOnWarmup) ?? true
    }

    /// Returns the appropriate local loopback proxy port for the given transport protocol.
    public func proxyPort(for transport: ServerTransport) -> UInt16 {
        if !useCustomProxy, transport == .esplora, let httpTunnelPort, httpTunnelPort > 0 {
            return httpTunnelPort
        }
        return port
    }

    /// Formatted `host:port` loopback proxy endpoint for the given transport protocol,
    /// or `nil` when Tor routing is disabled or incomplete.
    public func proxyEndpointString(for transport: ServerTransport) -> String? {
        guard isEnabled else { return nil }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let activePort = proxyPort(for: transport)
        guard !trimmedHost.isEmpty, activePort > 0 else { return nil }
        if trimmedHost.contains(":") && !trimmedHost.hasPrefix("[") {
            return "[\(trimmedHost)]:\(activePort)"
        }
        return "\(trimmedHost):\(activePort)"
    }

    /// Primary proxy endpoint (`host:port`) when enabled, or `nil` when disabled.
    public var proxyEndpointString: String? {
        proxyEndpointString(for: .electrum)
    }
}

/// Backend protocol inferred from the configured server URL scheme.
public enum ServerTransport: Equatable, Sendable {
    /// Electrum JSON-RPC over TLS (`ssl://host:port`) or local/onion TCP (`tcp://host:port`).
    case electrum
    /// Esplora HTTP REST (`https://...` or local/onion `http://...`).
    case esplora
}

/// Persisted Bitcoin network, per-network Electrum/Esplora server endpoints, and Tor proxy configuration.
public struct ServerConfiguration: Equatable, Codable, Sendable {
    public var network: AppNetwork
    public var esploraURLByNetwork: [AppNetwork: String]
    public var torProxy: TorProxySettings

    public init(
        network: AppNetwork = .mainnet,
        esploraURLByNetwork: [AppNetwork: String] = [:],
        torProxy: TorProxySettings = TorProxySettings()
    ) {
        self.network = network
        self.esploraURLByNetwork = esploraURLByNetwork
        self.torProxy = torProxy
    }

    public var activeEsploraURL: String {
        let configured = esploraURLByNetwork[network]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let configured, !configured.isEmpty {
            return configured
        }
        return network.defaultEsploraURL
    }

    /// Returns `true` when Breaker should automatically benchmark and route to the fastest
    /// verified public Electrum or Esplora server for `targetNetwork` (default).
    public func isAutomaticServer(for targetNetwork: AppNetwork? = nil) -> Bool {
        let resolvedNetwork = targetNetwork ?? network
        let raw = esploraURLByNetwork[resolvedNetwork]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw == nil || raw?.isEmpty == true
    }

    /// Returns the user-pinned built-in preset for `targetNetwork`, or `nil` when Automatic
    /// routing or a custom/local URL is active.
    public func pinnedEsploraPreset(for targetNetwork: AppNetwork? = nil) -> AppNetwork.EsploraPreset? {
        let resolvedNetwork = targetNetwork ?? network
        guard !isAutomaticServer(for: resolvedNetwork) else { return nil }
        return activeEsploraPreset(for: resolvedNetwork)
    }

    /// Returns the matching built-in Esplora preset for `network`, or `nil` when a custom URL is configured.
    public func activeEsploraPreset(for targetNetwork: AppNetwork? = nil) -> AppNetwork.EsploraPreset? {
        let resolvedNetwork = targetNetwork ?? network
        let raw = esploraURLByNetwork[resolvedNetwork]?.trimmingCharacters(in: .whitespacesAndNewlines)
        var current = (raw.flatMap { $0.isEmpty ? nil : $0 }) ?? resolvedNetwork.defaultEsploraURL
        while current.hasSuffix("/") { current.removeLast() }
        return resolvedNetwork.esploraPresets.first { $0.url.caseInsensitiveCompare(current) == .orderedSame }
    }

    public mutating func setAutomaticServer(for network: AppNetwork) {
        esploraURLByNetwork.removeValue(forKey: network)
    }

    public mutating func setEsploraURL(_ url: String, for network: AppNetwork) throws {
        let validated = try Self.validateEsploraURL(url, torEnabled: torProxy.isEnabled)
        esploraURLByNetwork[network] = validated
    }

    /// Migrates persisted configurations from earlier builds to Breaker's automatic defaults:
    /// Bitcoin Mainnet, automatic fastest-server routing (optionally preserving a macOS
    /// localhost Esplora endpoint), and built-in Tor privacy by default.
    ///
    /// Returns `true` if any persisted field was changed.
    @discardableResult
    public mutating func normalizeForAutomaticDefaults(allowLocalhost: Bool) -> Bool {
        var changed = false

        if network != .mainnet {
            network = .mainnet
            changed = true
        }

        for (entryNetwork, url) in esploraURLByNetwork {
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            let isAllowedLocalhost = allowLocalhost
                && entryNetwork == .mainnet
                && Self.isLoopbackURL(trimmed)

            if !isAllowedLocalhost {
                esploraURLByNetwork.removeValue(forKey: entryNetwork)
                changed = true
            }
        }

        if torProxy.useCustomProxy {
            torProxy.useCustomProxy = false
            changed = true
        }
        if !torProxy.autoEnableOnWarmup {
            torProxy.autoEnableOnWarmup = true
            changed = true
        }

        return changed
    }

    /// Returns `true` when the active (non-automatic) server URL resolves to a local loopback host
    /// (`127.0.0.1`, `localhost`, or `::1`).
    public var isLoopbackServer: Bool {
        guard !isAutomaticServer() else { return false }
        return Self.isLoopbackURL(activeEsploraURL)
    }

    /// Returns `true` when the active (non-automatic) server URL resolves to a `.onion` host.
    public var isOnionServer: Bool {
        guard !isAutomaticServer() else { return false }
        return Self.isOnionURL(activeEsploraURL)
    }

    /// Returns `true` when `rawURL` targets a loopback host (`127.0.0.1`, `localhost`, `::1`).
    public static func isLoopbackURL(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URLComponents(string: trimmed)?.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    /// Returns `true` when `rawURL` targets a `.onion` host (including trailing-dot FQDN forms).
    public static func isOnionURL(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URLComponents(string: trimmed)?.host?.lowercased() else {
            return false
        }
        let cleaned = host.hasSuffix(".") ? String(host.dropLast()) : host
        return cleaned.hasSuffix(".onion") && cleaned.count > 6
    }

    /// Returns `.electrum` for `ssl://` / `tcp://` URLs and `.esplora` for `https://` / `http://`.
    public static func transport(for url: String) -> ServerTransport {
        let lower = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("ssl://") || lower.hasPrefix("tcp://") {
            return .electrum
        }
        return .esplora
    }

    public var activeTransport: ServerTransport {
        Self.transport(for: activeEsploraURL)
    }

    public enum ValidationError: Error, Equatable, LocalizedError {
        case emptyURL
        case invalidURL
        case insecureClearnetHTTP
        case onionRequiresTor
        case onionServerBlocksTorOff(networkName: String)
        case credentialsNotAllowed
        case invalidProxyHost
        case invalidProxyPort

        public var errorDescription: String? {
            switch self {
            case .emptyURL:
                return "Enter a server address."
            case .invalidURL:
                return "That isn't a valid server address. Use an Electrum URL like ssl://electrum.blockstream.info:50002 or an Esplora URL like https://blockstream.info/api"
            case .insecureClearnetHTTP:
                return "For your privacy and safety, clearnet servers must use ssl:// or https://. Plain tcp:// and http:// are only allowed for .onion servers over Tor or a server on this device (localhost)."
            case .onionRequiresTor:
                return ".onion servers only work over Tor. Turn on Tor first. The wallet will never try to reach a .onion server without it."
            case .onionServerBlocksTorOff(let networkName):
                return "Tor can't be turned off while the \(networkName) server is a .onion address. Select \(networkName) in Settings if needed, then use the default server for that network."
            case .credentialsNotAllowed:
                return "Server addresses that contain a username or password aren't supported, because server settings are not kept in secure storage."
            case .invalidProxyHost:
                return "The Tor proxy must be on this device (127.0.0.1 or localhost), without http:// or a port in the host field."
            case .invalidProxyPort:
                return "Enter a proxy port number between 1 and 65535."
            }
        }
    }

    /// Validates and normalizes an Esplora server URL.
    public static func validateEsploraURL(_ raw: String, torEnabled: Bool) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ValidationError.emptyURL }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            throw ValidationError.invalidURL
        }

        // Credentials embedded in the URL would be persisted in plaintext UserDefaults
        // (which is included in device backups) and shown in the UI.
        if components.user != nil || components.password != nil {
            throw ValidationError.credentialsNotAllowed
        }

        // Reject query strings and fragments on all backend URLs (never valid for Electrum
        // sockets or Esplora base URLs, and could inject parameters into Esplora REST paths).
        if components.query != nil || components.fragment != nil {
            throw ValidationError.invalidURL
        }

        let onionHost = host.hasSuffix(".") ? String(host.dropLast()) : host
        let isOnion = onionHost.hasSuffix(".onion") && onionHost.count > 6
        let isLocalhost = host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"

        if isOnion && !torEnabled {
            throw ValidationError.onionRequiresTor
        }

        switch scheme {
        case "https":
            break
        case "http":
            guard isOnion || isLocalhost else {
                throw ValidationError.insecureClearnetHTTP
            }
        case "ssl":
            guard let port = components.port, (1...65535).contains(port), components.path.isEmpty else {
                throw ValidationError.invalidURL
            }
        case "tcp":
            guard let port = components.port, (1...65535).contains(port), components.path.isEmpty else {
                throw ValidationError.invalidURL
            }
            guard isOnion || isLocalhost else {
                throw ValidationError.insecureClearnetHTTP
            }
        default:
            throw ValidationError.invalidURL
        }

        // Remove trailing slashes so paths like /api/tx don't double-slash
        var normalized = trimmed
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    /// Validates Tor proxy host/port when Tor mode is enabled.
    ///
    /// Restricts the proxy host to IPv4 loopback (`127.0.0.1` or `localhost`). IPv6 loopback
    /// (`::1` / `[::1]`) is rejected explicitly because `minreq` (used by `bdk_esplora` for HTTP
    /// proxy tunneling) cannot parse bracketed IPv6 proxy host strings.
    public static func validateTorProxy(_ settings: TorProxySettings) throws {
        guard settings.isEnabled else { return }
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              !host.contains(where: \.isWhitespace),
              !host.contains("://"),
              !host.contains("/"),
              !host.contains(":"),
              !host.contains("["),
              !host.contains("]")
        else {
            throw ValidationError.invalidProxyHost
        }
        guard settings.port > 0 else {
            throw ValidationError.invalidProxyPort
        }
        let lowered = host.lowercased()
        let isLoopback = lowered == "localhost" || lowered == "127.0.0.1"
        guard isLoopback else {
            throw ValidationError.invalidProxyHost
        }
    }
}
