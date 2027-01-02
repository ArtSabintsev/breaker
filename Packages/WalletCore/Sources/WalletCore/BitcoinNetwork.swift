import Foundation
import WalletPriceCore

/// Supported Bitcoin networks for this wallet.
public enum AppNetwork: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Production Bitcoin Mainnet (`bc1…` / `1…` / `3…`).
    case mainnet
    /// Bitcoin Testnet4 (`tb1…` / `m…` / `n…` / `2…`).
    case testnet4
    /// Default Bitcoin Signet (`tb1…` / `m…` / `n…` / `2…`).
    case signet

    /// Compile-time flag indicating mainnet support is enabled.
    public static let isMainnetEnabled = true

    /// Stable identifier matching `rawValue`.
    public var id: String { rawValue }

    /// Human-readable network name for UI badges and prompts.
    public var displayName: String {
        switch self {
        case .mainnet: return "Mainnet"
        case .testnet4: return "Testnet4"
        case .signet: return "Signet"
        }
    }

    /// BIP84 Native SegWit derivation path documented and used by this wallet.
    public var bip84DerivationPath: String {
        switch self {
        case .mainnet:
            return "m/84'/0'/0'"
        case .testnet4, .signet:
            // Both testnet4 and signet use coin type 1' per BIP44/SLIP-0044.
            return "m/84'/1'/0'"
        }
    }

    /// First receive address path (`…/0/0`) shown in the UI so the full path is readable.
    public var bip84ReceivePath: String {
        "\(bip84DerivationPath)/0/0"
    }

    /// Expected leading character(s) for compressed WIF private keys on this network.
    public var wifPrefixHint: String {
        isTestNetwork ? "c\u{2026}" : "K\u{2026} or L\u{2026}"
    }

    /// Well-known public Electrum or Esplora server preset for a Bitcoin network.
    public struct EsploraPreset: Identifiable, Equatable, Hashable, Sendable {
        /// Stable preset identifier.
        public let id: String
        /// Human-readable provider name shown in server status/settings.
        public let name: String
        /// Canonical TLS Electrum (`ssl://`) or HTTPS Esplora (`https://`) endpoint URL.
        public let url: String
        /// Short transport/implementation label (e.g. `"Electrum (TLS)"`, `"Esplora (HTTPS)"`).
        public let subtitle: String

        /// Protocol transport inferred from `url` (`.electrum` or `.esplora`).
        public var transport: ServerTransport {
            ServerConfiguration.transport(for: url)
        }

        /// Creates a verified public server preset.
        public init(id: String, name: String, url: String, subtitle: String) {
            self.id = id
            self.name = name
            self.url = url
            self.subtitle = subtitle
        }
    }

    /// Ordered list of built-in public Electrum TLS and Esplora HTTPS presets for this network.
    public var esploraPresets: [EsploraPreset] {
        switch self {
        case .mainnet:
            return [
                EsploraPreset(
                    id: "electrum-blockstream-mainnet",
                    name: "Blockstream Electrum",
                    url: "ssl://electrum.blockstream.info:50002",
                    subtitle: "Electrum (TLS)"
                ),
                EsploraPreset(
                    id: "electrum-blackie-mainnet",
                    name: "Blackie Fulcrum",
                    url: "ssl://blackie.c3-soft.com:57002",
                    subtitle: "Fulcrum (TLS)"
                ),
                EsploraPreset(
                    id: "electrum-cakewallet-mainnet",
                    name: "Cake Wallet Fulcrum",
                    url: "ssl://btc-electrum.cakewallet.com:50002",
                    subtitle: "Fulcrum (TLS)"
                ),
                EsploraPreset(
                    id: "electrum-stackwallet-mainnet",
                    name: "Stack Wallet Fulcrum",
                    url: "ssl://bitcoin.stackwallet.com:50002",
                    subtitle: "Fulcrum (TLS)"
                ),
                EsploraPreset(
                    id: "electrum-frigate-mainnet",
                    name: "Frigate Electrum",
                    url: "ssl://frigate.2140.dev:50002",
                    subtitle: "Electrum (TLS)"
                ),
                EsploraPreset(
                    id: "electrum-acinq-mainnet",
                    name: "ACINQ Electrum",
                    url: "ssl://electrum.acinq.co:50002",
                    subtitle: "Electrum (TLS)"
                ),
                EsploraPreset(
                    id: "blockstream-mainnet",
                    name: "Blockstream Esplora",
                    url: "https://blockstream.info/api",
                    subtitle: "Esplora (HTTPS)"
                ),
                EsploraPreset(
                    id: "emzy-mainnet",
                    name: "Emzy Esplora",
                    url: "https://mempool.emzy.de/api",
                    subtitle: "Esplora (HTTPS)"
                ),
            ]
        case .testnet4:
            return [
                EsploraPreset(
                    id: "electrum-blackie-testnet4",
                    name: "Blackie Electrum",
                    url: "ssl://blackie.c3-soft.com:57010",
                    subtitle: "Electrum (TLS)"
                ),
                EsploraPreset(
                    id: "electrum-mempool-testnet4",
                    name: "mempool.space Electrum",
                    url: "ssl://mempool.space:40002",
                    subtitle: "Electrum (TLS)"
                ),
                EsploraPreset(
                    id: "blockstream-testnet4",
                    name: "Blockstream Esplora",
                    url: "https://blockstream.info/testnet4/api",
                    subtitle: "Esplora (HTTPS)"
                ),
            ]
        case .signet:
            return [
                EsploraPreset(
                    id: "electrum-mempool-signet",
                    name: "mempool.space Electrum",
                    url: "ssl://mempool.space:60602",
                    subtitle: "Electrum (TLS)"
                ),
                EsploraPreset(
                    id: "blockstream-signet",
                    name: "Blockstream Esplora",
                    url: "https://blockstream.info/signet/api",
                    subtitle: "Esplora (HTTPS)"
                ),
            ]
        }
    }

    /// Primary fallback server URL used when no custom server is configured.
    public var defaultEsploraURL: String {
        switch self {
        case .mainnet:
            return "ssl://electrum.blockstream.info:50002"
        case .testnet4:
            return "ssl://blackie.c3-soft.com:57010"
        case .signet:
            return "ssl://mempool.space:60602"
        }
    }

    /// Sparrow-compatible mempool.space fee endpoint (`/api/v1/fees/precise`), replacing deprecated `/api/fee-estimates`.
    public var mempoolPreciseFeesURL: String {
        switch self {
        case .mainnet:
            return "https://mempool.space/api/v1/fees/precise"
        case .testnet4:
            return "https://mempool.space/testnet4/api/v1/fees/precise"
        case .signet:
            return "https://mempool.space/signet/api/v1/fees/precise"
        }
    }

    /// Public mempool.space BTC/fiat spot price endpoint (Mainnet only; test networks have no real-world value).
    public var mempoolPricesURL: String? {
        switch self {
        case .mainnet:
            return BitcoinPriceQuote.mempoolPricesURL
        case .testnet4, .signet:
            return nil
        }
    }

    /// Canonical clearnet host for `mempool.space`.
    public static let mempoolClearnetHost = "mempool.space"

    /// Official Tor v3 `.onion` host for `mempool.space` (verified via live `onion-location` header).
    public static let mempoolOnionHost = "mempoolhqx4isw62xs7abwphsq7ldayuidyx2v2oethdhhj6mlo2r6ad.onion"

    /// Base URL for viewing a transaction on `mempool.space` (append 64-hex txid).
    public var explorerTransactionBaseURL: String {
        switch self {
        case .mainnet:
            return "https://\(Self.mempoolClearnetHost)/tx/"
        case .testnet4:
            return "https://\(Self.mempoolClearnetHost)/testnet4/tx/"
        case .signet:
            return "https://\(Self.mempoolClearnetHost)/signet/tx/"
        }
    }

    /// Base URL for viewing an address on `mempool.space` (append Bitcoin address).
    public var explorerAddressBaseURL: String {
        switch self {
        case .mainnet:
            return "https://\(Self.mempoolClearnetHost)/address/"
        case .testnet4:
            return "https://\(Self.mempoolClearnetHost)/testnet4/address/"
        case .signet:
            return "https://\(Self.mempoolClearnetHost)/signet/address/"
        }
    }

    /// Base URL for viewing a transaction on `mempool.space`'s official Tor v3 `.onion` service
    /// (append 64-hex txid).
    public var explorerOnionTransactionBaseURL: String {
        switch self {
        case .mainnet:
            return "http://\(Self.mempoolOnionHost)/tx/"
        case .testnet4:
            return "http://\(Self.mempoolOnionHost)/testnet4/tx/"
        case .signet:
            return "http://\(Self.mempoolOnionHost)/signet/tx/"
        }
    }

    /// Base URL for viewing an address on `mempool.space`'s official Tor v3 `.onion` service
    /// (append Bitcoin address).
    public var explorerOnionAddressBaseURL: String {
        switch self {
        case .mainnet:
            return "http://\(Self.mempoolOnionHost)/address/"
        case .testnet4:
            return "http://\(Self.mempoolOnionHost)/testnet4/address/"
        case .signet:
            return "http://\(Self.mempoolOnionHost)/signet/address/"
        }
    }

    /// `true` for non-mainnet networks (`.testnet4` and `.signet`) whose coins have no real value.
    public var isTestNetwork: Bool {
        self != .mainnet
    }

    /// Lowercase hex genesis block hash (as returned by Esplora `GET /block-height/0`).
    ///
    /// The wallet checks the configured server's genesis block before syncing or broadcasting,
    /// so a mistyped or malicious server URL pointing at a different chain is refused.
    public var genesisBlockHash: String {
        switch self {
        case .mainnet:
            return Self.mainnetGenesisBlockHash
        case .testnet4:
            return "00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043"
        case .signet:
            return "00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6"
        }
    }

    /// Genesis hash of Bitcoin mainnet.
    public static let mainnetGenesisBlockHash = "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f"
}

/// Alias matching the file name so callers can reference `AppNetwork` or `BitcoinNetwork` interchangeably.
public typealias BitcoinNetwork = AppNetwork
