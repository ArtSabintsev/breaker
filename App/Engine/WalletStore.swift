import Darwin
import Foundation
import OSLog
import SwiftUI
import WalletCore

/// Exact network transport actually used to broadcast a signed Bitcoin transaction.
enum BroadcastRoute: Sendable, Equatable {
    case tor
    case directTLS
    case localNode

    var label: String {
        switch self {
        case .tor: return "Tor"
        case .directTLS: return "Direct TLS"
        case .localNode: return "Local Node"
        }
    }
}

/// Non-secret local UI display entry for a cold-vault address pinned under Travel Lock.
///
/// Stored ONLY in backup-excluded local app storage (`travel-lock-display.v1.json`) and ALWAYS
/// cryptographically verified against the Keychain-pinned `TravelLockPolicy.pinnedVaultScriptHashes`
/// before being displayed or selected in Send. Tampered disk entries are silently dropped.
struct PinnedVaultDisplayEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String { "\(network.rawValue)|\(SavedAddress.normalizedAddressKey(for: address))" }
    let label: String
    let address: String
    let network: AppNetwork
}

/// User-facing errors raised by `WalletStore` during wallet management, send preflight,
/// and Travel Lock enforcement.
enum WalletManagementError: Error, Equatable, LocalizedError {
    case duplicateWallet(existingName: String)
    case balanceSyncInProgress(isSyncing: Bool)
    case busy
    case travelLockActive(String)

    var errorDescription: String? {
        switch self {
        case .duplicateWallet(let existingName):
            return "This wallet is already on this device as \"\(existingName)\". Switch to it from the wallet switcher instead."
        case .balanceSyncInProgress(let isSyncing):
            return isSyncing
                ? "Wait for the wallet scan to finish before sending."
                : "Refresh your wallet to finish syncing before sending."
        case .busy:
            return "Another wallet task is still finishing. Wait a moment, then try again."
        case .travelLockActive(let message):
            return message
        }
    }
}

/// Where the app is in opening the wallet stored on this device.
enum WalletLoadState: Equatable {
    /// Reading secure storage / opening the wallet. Never show onboarding in this state.
    case loading
    /// Secure storage was read successfully and contains no wallet.
    case noWallet
    /// A wallet is open.
    case ready
    /// Opening failed. A wallet may still exist, so onboarding must NOT be offered.
    case failed(String)
}

/// Converts any error into a short, redacted, plain-language message for display.
enum UserFacingError {
    static func message(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return SecretRedactor.redact(description)
        }
        let detail = SecretRedactor.redact(error.localizedDescription)
        return "Something went wrong. Please try again.\n\nDetails: \(detail)"
    }
}

/// Compatibility view exposing only non-secret booleans so existing views compile unchanged.
struct PendingSecretFlags: Equatable, Sendable {
    let isImportedWIF: Bool
    let hasPassphrase: Bool
}

/// Holds a validated wallet that has not been saved yet. Secrets stay here, not in navigation.
struct PendingWalletConfirmation: Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var source: WalletDescriptorSource
    var firstAddress: String
    var isNewWallet: Bool

    var kind: WalletKind { source.kind }
    var isWatchOnly: Bool { source.isWatchOnly }
    var isSingleKey: Bool { source.isSingleKey }
    var hasPassphrase: Bool { source.hasPassphrase }
    var watchOnlyConfig: WatchOnlyWalletConfig? { source.watchOnlyConfig }
    var scriptType: WatchOnlyScriptType { source.scriptType }
    var accountIndex: UInt32 { source.accountIndex }

    /// Compatibility shim for untouched views; prefer `kind`, `isWatchOnly`, `isSingleKey`, and `hasPassphrase`.
    var secret: PendingSecretFlags {
        PendingSecretFlags(isImportedWIF: isSingleKey, hasPassphrase: hasPassphrase)
    }

    init(source: WalletDescriptorSource, firstAddress: String, isNewWallet: Bool) {
        self.source = source
        self.firstAddress = firstAddress
        self.isNewWallet = isNewWallet
    }

    init(
        secret: WalletSecret,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        accountIndex: UInt32 = 0,
        firstAddress: String,
        isNewWallet: Bool
    ) {
        self.init(
            source: .secret(secret, scriptType: scriptType, accountIndex: accountIndex),
            firstAddress: firstAddress,
            isNewWallet: isNewWallet
        )
    }

    var description: String {
        "PendingWalletConfirmation(kind: \(kind.rawValue), scriptType: \(scriptType.rawValue), accountIndex: \(accountIndex), firstAddress: \(firstAddress), isNewWallet: \(isNewWallet), material: [REDACTED])"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [
            "kind": kind.rawValue,
            "scriptType": scriptType.rawValue,
            "accountIndex": accountIndex,
            "firstAddress": firstAddress,
            "isNewWallet": isNewWallet,
            "material": "[REDACTED]",
        ])
    }
}

/// Isolated observable wrapper for `TorDaemonState` bootstrap progress ticks so fine-grained
/// `0% -> 100%` daemon progress updates only re-render views that explicitly display live Tor
/// bootstrap status (e.g. `TorExplorerSheet`), avoiding app-wide `WalletStore` invalidation churn.
@MainActor
final class TorDaemonStateObserver: ObservableObject {
    @Published var state: TorDaemonState = .idle
}

/// Main-actor view model coordinating Keychain seed storage, `BDKWalletEngine`,
/// server/Tor settings, and SwiftUI views across iOS and macOS.
///
/// Concurrency & session-generation invariants:
/// - `sessionGeneration`: Increments whenever the active sync session is invalidated (wallet switch,
///   activation, wipe, or server URL change). Guards stale sync snapshots,
///   partial updates, fee fetches, and post-broadcast state mutations.
/// - `walletIdentityGeneration`: Increments *only* when the active wallet identity itself changes
///   (wallet switch, activation, or wipe — never on server/Tor config changes). Guards `switchWallet`
///   and `generateNextReceiveAddress` across suspensions so server-config updates can never leave
///   `BDKWalletEngine` and `WalletStore` pointing at different wallets (split-brain).
/// - `addressSessionGeneration`: Increments only when the opened BDK wallet/network changes; guards
///   deferred revealed-address derivation.
/// - `currentSyncAttemptID`: Increments per sync attempt (including fallback attempts) so out-of-order
///   progressive partial updates from prior attempts are dropped.
/// - `isBroadcasting`: Exclusive in-flight broadcast lock preventing concurrent sign/broadcast calls
///   and blocking wallet switches, activations, wipes, and server/Tor reconfigurations while a payment
///   is being authorized, signed, or transmitted.
@MainActor
final class WalletStore: ObservableObject {
    private static let installInitializedKey = "breaker.installInitialized"
    private static let serverConfigKey = "breaker.serverConfiguration"
    private static let walletProfilesKey = "breaker.walletProfiles"
    private static let activeWalletIDKey = "breaker.activeWalletID"
    private static let legacyCompletedFullScansKey = "breaker.completedFullScans"
    private static let completedFullScansKey = "breaker.completedFullScans.gap101"
    private static let lastSyncedAtByKey = "breaker.lastSyncedAtByKey"
    private static let autoRouteHintsKey = "breaker.autoRouteHints.v1"
    nonisolated static let fiatCurrencyKey = "breaker.fiatCurrency"
    private nonisolated static let cachedBTCPriceQuoteKey = "breaker.cachedBTCPriceQuote.v1"
    private static let feeCacheTTLSeconds: TimeInterval = 60
    private let logger = Logger(subsystem: "com.artsabintsev.breaker", category: "WalletStore")

    @Published private(set) var loadState: WalletLoadState = .loading
    @Published private(set) var wallets: [WalletProfile] = []
    @Published private(set) var activeWalletID: UUID?
    @Published private(set) var activeWalletKind: WalletKind = .seed
    @Published private(set) var activeWatchOnlyConfig: WatchOnlyWalletConfig?
    @Published private(set) var isSwitchingWallet: Bool = false
    @Published private(set) var isActivatingWallet: Bool = false
    @Published private(set) var isBroadcasting: Bool = false
    @Published private(set) var hasPassphrase: Bool = false
    @Published private(set) var isImportedKeyWallet: Bool = false {
        didSet {
            recomputeConsecutiveUnusedReceiveCount()
        }
    }
    @Published private(set) var isWipingWallet: Bool = false
    @Published private(set) var serverConfig: ServerConfiguration {
        didSet {
            if oldValue.network != serverConfig.network {
                chainTipHeight = nil
                chainTipNetwork = nil
                resetCelebrationTracking()
            }
            refreshTorExplorerProxyEndpoint()
        }
    }
    @Published private(set) var torRoutingPolicy: TorRoutingPolicy
    @Published private(set) var balance: WalletBalanceSummary = .zero
    @Published private(set) var receiveAddress: String = ""
    @Published private(set) var receiveAddressIndex: UInt32 = 0
    @Published private(set) var firstReceiveAddress: String = ""
    @Published private(set) var isGeneratingReceiveAddress: Bool = false
    @Published var receiveAddressError: String?
    @Published private(set) var transactions: [WalletTransactionItem] = []
    @Published private(set) var transactionsRevision: UInt64 = 0
    /// Number of queued live transaction celebration modals (`.received` / `.confirmed`) awaiting
    /// presentation in FIFO order for the active wallet and network.
    @Published private(set) var pendingCelebrationCount: Int = 0
    @Published private(set) var utxos: [WalletUTXO] = [] {
        didSet {
            utxosRevision &+= 1
        }
    }
    /// Monotonic revision incremented on every `utxos` mutation for O(1) send-assessment cache keys.
    private(set) var utxosRevision: UInt64 = 0
    enum AddressLoadState: Equatable {
        case notLoaded
        case loading
        case loaded
        case failed
    }

    @Published private(set) var addresses: [WalletAddressItem] = [] {
        didSet {
            recomputeConsecutiveUnusedReceiveCount()
        }
    }
    @Published private(set) var addressLoadState: AddressLoadState = .notLoaded
    @Published private(set) var savedAddresses: [SavedAddress] = [] {
        didSet {
            recomputeSavedAddressNamesByKey()
        }
    }
    /// O(1) dictionary of saved recipient names keyed by normalized address for the active network.
    private(set) var savedAddressNamesByKey: [String: String] = [:]
    /// Per-wallet, per-network transaction/UTXO/address notes and frozen outpoints.
    @Published private(set) var walletLabels: WalletLabels = WalletLabels()
    /// Monotonic revision incremented on every `walletLabels` change for O(1) UI cache keys.
    @Published private(set) var walletLabelsRevision: UInt64 = 0
    /// In-memory per-`(walletID, network)` cache of `WalletLabels` preventing stale disk reads
    /// and main-thread JSON decoding on rapid wallet/network switches.
    private var walletLabelsCache: [String: WalletLabels] = [:]
    /// Scope key (`walletID|network`) whose `walletLabels` have finished loading from disk.
    /// Sends, accelerations, and label persistence gate on this so frozen coins are never bypassed.
    private var loadedWalletLabelsScopeKey: String?
    /// Scope key whose most recent `WalletMetadataStore` read failed (e.g., locked file / I/O error).
    /// Fails closed against overwriting on-disk notes/frozen flags until a clean load succeeds.
    private var failedWalletLabelsScopeKey: String?
    private var activeMetadataLoadTask: Task<Void, Never>?
    private var pendingMetadataMutationsByKey: [String: [(inout WalletLabels) -> Void]] = [:]
    /// Unmodified BDK balance snapshot prior to subtracting live frozen UTXOs.
    private var rawBalance: WalletBalanceSummary = .zero
    private var metadataPersistenceTask: Task<Void, Never>?
    private var metadataLoadGeneration: UInt64 = 0
    private var isBatchActivatingWallets = false
    private nonisolated static let pricePersistenceQueue = DispatchQueue(label: "com.artsabintsev.breaker.pricecache", qos: .utility)
    private var lastPendingBroadcastRecipient: (address: String, network: AppNetwork)?
    @Published private(set) var chainTipHeight: UInt32?
    /// Bitcoin network corresponding to `chainTipHeight`, ensuring cross-network tip heights
    /// can never satisfy a Travel Lock anchored to a different network.
    @Published private(set) var chainTipNetwork: AppNetwork?
    /// Active Keychain-authoritative Travel Lock policy, or `nil` when Travel Lock is inactive.
    @Published private(set) var travelLockPolicy: TravelLockPolicy?
    /// `true` when reading the Travel Lock policy from Keychain failed; forces fail-closed UI/store behavior.
    @Published private(set) var travelLockLoadFailed: Bool = false
    /// Cryptographically verified local display entries for the pinned cold-vault destinations
    /// (every entry is verified against `travelLockPolicy.pinnedVaultScriptHashes`).
    @Published private(set) var pinnedVaultDisplayEntries: [PinnedVaultDisplayEntry] = []
    @Published private(set) var feeSuggestions: FeeRateSuggestions = .mainnetFallback
    @Published private(set) var fiatCurrency: FiatCurrency = .default
    @Published private(set) var btcPriceQuotesByCurrency: [FiatCurrency: BitcoinPriceQuote] = [:]
    @Published private(set) var selectedPriceTimeframe: BitcoinPriceTimeframe = .day
    @Published private(set) var btcPriceHistoriesByCurrency: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]] = [:]
    @Published private(set) var isLoadingPriceHistory: Bool = false
    @Published private(set) var priceHistoryError: String?
    private(set) var isRefreshingBTCPrice: Bool = false
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var isFullScanning: Bool = false
    @Published private(set) var isAwaitingInitialSync: Bool = false
    @Published private(set) var hasProvisionalSyncData: Bool = false
    private(set) var syncStage: WalletSyncStage = .idle
    private(set) var syncProgress: WalletSyncProgress?
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var pendingConfirmation: PendingWalletConfirmation?
    @Published private(set) var sendBlockedUntilRefresh: Bool = false
    @Published private(set) var localNodeScan = LocalNodeScanResult()
    @Published private(set) var localCoreStatus: LocalBitcoinCoreStatus?
    @Published private(set) var isScanningLocalNode: Bool = false
    @Published private(set) var isConnectingLocalCore: Bool = false
    @Published var errorBanner: String?
    @Published var shouldPromptAppLock: Bool = false

    /// Isolated observable holder for fine-grained Tor daemon progress ticks.
    let torDaemonStateObserver = TorDaemonStateObserver()
    private(set) var torDaemonState: TorDaemonState {
        get { torDaemonStateObserver.state }
        set {
            if torDaemonStateObserver.state != newValue {
                torDaemonStateObserver.state = newValue
            }
        }
    }
    /// Active local Tor loopback proxy endpoint for the scoped ephemeral block explorer,
    /// or `nil` whenever Tor is idle, starting, paused for background, unavailable, or failed.
    ///
    /// Publishes immediately on daemon readiness, background pause, and foreground `:auto`
    /// listener port rotation so an open `TorExplorerSheet` can rebuild its `WKWebView`
    /// ephemeral data store against the rotated port without stalling or leaking.
    @Published private(set) var torExplorerProxyEndpoint: TorExplorerProxyEndpoint?
    private var activeEmbeddedTorPorts: (socksPort: UInt16, httpTunnelPort: UInt16)?
    private var cachedConsecutiveUnusedReceiveCount: Int = 0
    private var lastSnapshotRevealedScriptCount: Int = 0
    private nonisolated static let torBroadcastWaitBudgetSeconds: Double = 25.0
    private nonisolated static let torSyncWaitBudgetSeconds: Double = 15.0
    private nonisolated static let torPostBroadcastSyncWaitBudgetSeconds: Double = 10.0
    private nonisolated static let torFeeAndPriceWaitBudgetSeconds: Double = 10.0
    private var hasRegisteredTorObserver: Bool = false
    private var preferredUnusedReceiveAddress: String?
    /// Changes only when the opened BDK wallet/network changes (not on server URL changes).
    private var addressSessionGeneration: UInt64 = 0
    private var addressesLoadedForAddressGeneration: UInt64?
    private var pendingAddressLoadGeneration: UInt64?
    private var pendingAddressLoadToken: UUID?
    private var pendingAddressLoadTask: Task<Void, Never>?
    private var deferredAddressScheduleTask: Task<Void, Never>?

    private let secretStore: SecretStoring
    private let localNodeAuthStore: KeychainLocalNodeAuthStore
    private let installSentinel: InstallSentinel
    private let travelLockStore: KeychainTravelLockStore
    private let engine: BDKWalletEngine
    private let torManager: TorDaemonManaging
    private var travelLockDisplayPersistenceTask: Task<Void, Never>?
    private var cachedLocalCoreCredentials: LocalNodeRPCCredentials?
    private var localNodeGeneration: UInt64 = 0
    private var activeLocalCoreTask: Task<Void, Never>?
    private var didInitialFullScanForKey: Set<String> = []
    private var completedFullScanKeys: Set<String> = []
    private var persistedLastSyncedAt: [String: Date] = [:]
    private var lastSuccessfulSyncAtByKey: [String: Date] = [:]
    private var persistedAutoRouteHints: [AppNetwork: PersistedAutoRouteHint] = [:]
    private var backgroundEnteredAt: Date?
    /// True between `handleTorAppDidBecomeActive()` clearing `backgroundEnteredAt` and
    /// `torManager.beginForegroundResume(...)` + `currentState()` confirming post-resume ports.
    /// Prevents rapid BG→FG transitions from re-publishing stale pre-background `:auto` ports.
    private var isResumingTorFromBackground: Bool = false
    private var activeTorForegroundResumeTask: Task<Void, Never>?
    private var backgroundPauseTask: Task<Void, Never>?
    private var torLifecycleEpoch: UInt64 = 0
    private var hasMutatedSavedAddressesInMemory: Bool = false
    private var savedAddressPersistenceTask: Task<Void, Never>?
    private var lastFeeFetchAtByNetwork: [AppNetwork: Date] = [:]
    private var hasBootstrapped: Bool = false
    private var activeBootstrapTask: Task<Void, Never>?
    /// True between `bootstrapOnLaunch()` finishing and its scheduled `.launch` sync starting on `@MainActor`,
    /// preventing foreground-resume hooks from racing or stealing the initial launch sync.
    private(set) var isLaunchSyncPending: Bool = false
    private var sessionGeneration: UInt64 = 0
    /// Changes only when the active wallet itself is switched, replaced, or removed. Network switches keep it.
    private var walletIdentityGeneration: UInt64 = 0
    private var pendingFollowUpSync: SyncOptimizationPolicy.PendingFollowUp?
    private var activeSyncEngineTask: Task<WalletSnapshot, Error>?
    private var activeSyncToken: UUID?
    private struct PriceHistoryTaskKey: Hashable {
        let currency: FiatCurrency
        let timeframe: BitcoinPriceTimeframe
    }

    private var priceRefreshTask: (currency: FiatCurrency, task: Task<Void, Never>)?
    private var lastBTCPriceFetchAtByCurrency: [FiatCurrency: Date] = [:]
    private var lastPersistedBTCPriceQuoteAtByCurrency: [FiatCurrency: Date] = [:]
    private var btcPriceConsecutiveFailures: Int = 0
    private var priceHistoryTasks: [PriceHistoryTaskKey: (token: UUID, task: Task<Void, Never>)] = [:]
    private nonisolated static let btcPriceQuoteDiskPersistIntervalSeconds: TimeInterval = 60
    private nonisolated static let btcPriceQuoteTimestampRefreshSeconds: TimeInterval = 300
    private var currentSyncAttemptID: UInt64 = 0
    private var latestAppliedPartialSequence: UInt64 = 0
    private var hasDeliveredImmediatePartialForCurrentSync: Bool = false
    private var lastPartialApplyTime: TimeInterval?
    private var pendingCoalescedPartialUpdate: (attemptID: UInt64, update: WalletSyncPartialUpdate)?
    private var partialCoalesceTask: Task<Void, Never>?
    private var postBroadcastFollowUpTask: Task<Void, Never>?
    private var postBroadcastFollowUpAttempt: Int = 0
    private var hasUnindexedLocalBroadcasts: Bool = false
    private var didCompleteSyncSinceLastBroadcast: Bool = true
    private var needsFullScanRetry: Bool = false
    private var celebrationDetector = TransactionCelebrationDetector()
    private static let partialUpdateCoalesceInterval: TimeInterval = 0.12

    var hasWallet: Bool {
        loadState == .ready
    }

    /// `true` when a Travel Lock policy is active OR could not be read from Keychain (fail-closed).
    var isTravelLockActive: Bool {
        travelLockPolicy != nil || travelLockLoadFailed
    }

    /// Synced Bitcoin tip height strictly scoped to the active Travel Lock policy's network.
    /// Returns `nil` (fail-closed) whenever Travel Lock is inactive/unreadable or `chainTipNetwork`
    /// / `serverConfig.network` do not match `policy.network`.
    var travelLockSyncedTipHeight: UInt32? {
        guard !travelLockLoadFailed,
              let policy = travelLockPolicy,
              serverConfig.network == policy.network,
              chainTipNetwork == policy.network
        else { return nil }
        return chainTipHeight
    }

    /// Synced Bitcoin tip height strictly scoped to the currently active `serverConfig.network`.
    var activeNetworkSyncedTipHeight: UInt32? {
        guard chainTipNetwork == serverConfig.network else { return nil }
        return chainTipHeight
    }

    /// Remaining Bitcoin blocks until Travel Lock expires, or `nil` when inactive, offline, or mismatched network.
    var travelLockRemainingBlocks: UInt32? {
        travelLockPolicy?.remainingBlocks(currentTipHeight: travelLockSyncedTipHeight)
    }

    /// `true` only when Travel Lock is active and the synced tip height on `policy.network`
    /// has reached `unlockBlockHeight`.
    var isTravelLockTimeLockSatisfied: Bool {
        travelLockPolicy?.isTimeLockSatisfied(currentTipHeight: travelLockSyncedTipHeight) ?? false
    }

    /// Non-watch-only signing wallets on this device whose offline backup has not yet been verified.
    var unverifiedSigningWallets: [WalletProfile] {
        wallets.filter { !$0.isWatchOnly && !$0.isBackupVerified }
    }

    /// `true` when every non-watch-only signing wallet on this device has a verified backup.
    var hasAllSigningBackupsVerified: Bool {
        unverifiedSigningWallets.isEmpty
    }

    /// Recommended delay before the next foreground live BTC/fiat price poll.
    var nextBTCPricePollDelaySeconds: TimeInterval {
        BitcoinPriceQuote.nextLivePollDelaySeconds(
            consecutiveFailures: btcPriceConsecutiveFailures,
            usingFallbackSource: btcPriceQuotesByCurrency[fiatCurrency]?.source == "mempool.space"
        )
    }

    /// Live BTC/fiat quote in the user's selected `fiatCurrency` when the active network is
    /// Bitcoin Mainnet and the quote is within the maximum cached age (24h).
    /// Always `nil` on test networks (Testnet4/Signet) or if no quote for `fiatCurrency` exists yet.
    var activeFiatPriceQuote: BitcoinPriceQuote? {
        guard serverConfig.network == .mainnet,
              let quote = btcPriceQuotesByCurrency[fiatCurrency],
              quote.currency == fiatCurrency
        else {
            return nil
        }
        #if DEBUG
        if ScreenshotLaunch.isDemo { return quote }
        #endif
        guard !quote.isStale(maxAge: BitcoinPriceQuote.maxCachedAgeSeconds) else { return nil }
        return quote
    }

    private final class ActivePriceHistoryCache {
        struct Key: Equatable {
            let network: AppNetwork
            let currency: FiatCurrency
            let timeframe: BitcoinPriceTimeframe
            let historyFetchedAt: Date
            let historyPointCount: Int
            let historyLastPrice: Double?
            let quoteFetchedAt: Date?
            let quotePrice: Double?
        }

        var key: Key?
        var value: BitcoinPriceHistory?
    }

    private let activePriceHistoryCache = ActivePriceHistoryCache()
    private var lastTorFallbackTriggeredAt: TimeInterval = 0
    private static let torFallbackDebounceSeconds: TimeInterval = 15

    /// Active historical BTC/fiat series for `(fiatCurrency, selectedPriceTimeframe)` on Bitcoin Mainnet.
    /// Always `nil` on test networks (Testnet4/Signet) or while a newly selected currency has no cached series.
    /// Automatically merges `activeFiatPriceQuote` into the latest point when fresher and matching currency
    /// so spot price and chart tip stay synchronized without ever mixing currencies.
    /// Memoized per `(history, liveQuote)` snapshot so 60–120Hz chart scrubbing allocates zero arrays.
    var activeBTCPriceHistory: BitcoinPriceHistory? {
        guard serverConfig.network == .mainnet,
              let history = btcPriceHistoriesByCurrency[fiatCurrency]?[selectedPriceTimeframe],
              history.currency == fiatCurrency
        else {
            return nil
        }
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            return history
        }
        #endif
        guard !history.isStale(maxAge: selectedPriceTimeframe.maxCachedAgeSeconds) else {
            return nil
        }
        let matchingQuote: BitcoinPriceQuote? = {
            guard let quote = activeFiatPriceQuote, quote.currency == history.currency else {
                return nil
            }
            return quote
        }()
        let cacheKey = ActivePriceHistoryCache.Key(
            network: serverConfig.network,
            currency: fiatCurrency,
            timeframe: selectedPriceTimeframe,
            historyFetchedAt: history.fetchedAt,
            historyPointCount: history.points.count,
            historyLastPrice: history.points.last?.pricePerBTC,
            quoteFetchedAt: matchingQuote?.fetchedAt,
            quotePrice: matchingQuote?.pricePerBTC
        )
        if activePriceHistoryCache.key == cacheKey, let cached = activePriceHistoryCache.value {
            return cached
        }
        let merged = matchingQuote.map { history.mergingLiveQuote($0) } ?? history
        activePriceHistoryCache.key = cacheKey
        activePriceHistoryCache.value = merged
        return merged
    }

    /// True while the displayed spendable balance may be provisional or incomplete (during or after
    /// an interrupted full scan, or before an initial scan completes) and must not be spent yet.
    var isBalanceProvisionalForSend: Bool {
        hasProvisionalSyncData
            || isFullScanning
            || (lastSyncedAt == nil && isAwaitingInitialSync)
    }

    var activeWallet: WalletProfile? {
        guard let activeWalletID else { return wallets.first }
        return wallets.first(where: { $0.id == activeWalletID }) ?? wallets.first
    }

    var activeWalletName: String {
        activeWallet?.name ?? activeWalletKind.defaultFirstWalletName
    }

    var activeWalletCapabilities: WalletCapabilities {
        WalletCapabilities(kind: activeWalletKind)
    }

    var isWatchOnlyWallet: Bool {
        activeWalletKind == .watchOnly
    }

    var canSign: Bool {
        activeWalletCapabilities.canSign
    }

    var canSend: Bool {
        activeWalletCapabilities.canSend
    }

    var canExportSeed: Bool {
        activeWalletCapabilities.canExportSeed
    }

    var canExportWIF: Bool {
        activeWalletCapabilities.canExportWIF
    }

    /// True when exporting watch-only keys reads a private key from Keychain (seed or WIF)
    /// and should prompt biometric/passcode authentication first. False for already-watch-only wallets.
    var requiresAuthenticationForWatchOnlyExport: Bool {
        activeWalletCapabilities.storesPrivateKeyInKeychain
    }

    var activeScriptType: WatchOnlyScriptType {
        if let watchOnly = activeWatchOnlyConfig {
            return watchOnly.scriptType
        }
        return activeWallet?.scriptType ?? .bip84NativeSegwit
    }

    var activeAccountIndex: UInt32 {
        activeWallet?.accountIndex ?? 0
    }

    var activeDerivationPath: String? {
        switch activeWalletKind {
        case .seed:
            return activeScriptType.accountDerivationPath(
                for: serverConfig.network,
                account: activeAccountIndex
            )
        case .singleKey:
            return nil
        case .watchOnly:
            return activeWatchOnlyConfig?.derivationPathLabel(for: serverConfig.network)
        }
    }

    var activeWalletTypeLabel: String {
        activeWallet?.typeLabel ?? activeWalletKind.shortLabel
    }

    var hasMultipleWallets: Bool {
        wallets.count > 1
    }

    var confirmedUTXOs: [WalletUTXO] {
        utxos.filter(\.isConfirmed)
    }

    var unconfirmedUTXOs: [WalletUTXO] {
        utxos.filter(\.isUnconfirmed)
    }

    var spendableUTXOs: [WalletUTXO] {
        utxos.filter(\.isSpendable)
    }

    /// Unfrozen consensus-spendable UTXOs eligible for Coin Control selection and automatic spending.
    var unfrozenSpendableUTXOs: [WalletUTXO] {
        utxos.filter { $0.isSpendable && !walletLabels.isFrozen($0.outpoint) }
    }

    /// Unfrozen confirmed UTXOs eligible for automatic spending and Send Max.
    var unfrozenConfirmedUTXOs: [WalletUTXO] {
        utxos.filter { $0.isConfirmed && !walletLabels.isFrozen($0.outpoint) }
    }

    /// Currently live UTXOs marked frozen in Coin Control.
    var frozenUTXOs: [WalletUTXO] {
        utxos.filter { walletLabels.isFrozen($0.outpoint) }
    }

    /// Currently live frozen outpoints (ignoring outpoints spent externally).
    var activeFrozenOutpoints: Set<UTXOOutpoint> {
        walletLabels.activeFrozenOutpoints(in: utxos)
    }

    func isUTXOFrozen(_ outpoint: UTXOOutpoint) -> Bool {
        walletLabels.isFrozen(outpoint)
    }

    func utxo(for outpoint: UTXOOutpoint) -> WalletUTXO? {
        utxos.first { $0.outpoint == outpoint }
    }

    /// True when built-in Tor circuits are ready and actively routing public-server traffic.
    var isTorRoutingActive: Bool {
        torRoutingPolicy.isTorActive(
            isEmbeddedTorAvailable: torManager.isEmbeddedDaemonAvailable,
            isLoopbackServer: serverConfig.isLoopbackServer
        )
    }

    var isEmbeddedTorAvailable: Bool {
        torManager.isEmbeddedDaemonAvailable
    }

    var isLocalCoreConnected: Bool {
        localCoreStatus?.network == serverConfig.network && cachedLocalCoreCredentials != nil
    }

    var activeLocalCoreCredentials: LocalNodeRPCCredentials? {
        guard isLocalCoreConnected else { return nil }
        return cachedLocalCoreCredentials
    }

    var detectedCorePortForActiveNetwork: UInt16? {
        localNodeScan.detectedCoreRPC[serverConfig.network]
    }

    var detectedEsploraURLForActiveNetwork: String? {
        localNodeScan.detectedEsplora[serverConfig.network]
    }

    var receiveGapLimit: Int {
        WalletAddressBook.standardGapLimit
    }

    var consecutiveUnusedReceiveCount: Int {
        isImportedKeyWallet ? 0 : cachedConsecutiveUnusedReceiveCount
    }

    /// Saved recipient addresses scoped strictly to the currently active `AppNetwork`,
    /// sorted by `SavedAddressBook.sortOrder` (most recently used first, then alphabetical).
    var savedAddressesForActiveNetwork: [SavedAddress] {
        SavedAddressBook.entries(in: savedAddresses, for: serverConfig.network)
    }

    /// Next queued live transaction celebration event in FIFO order without removing it.
    var nextPendingCelebration: TransactionCelebrationEvent? {
        celebrationDetector.nextPendingEvent
    }

    /// Pops and returns the next queued live transaction celebration event in FIFO order if it
    /// still belongs to the currently active wallet and network, discarding stale cross-scope items.
    func dequeueNextCelebration() -> TransactionCelebrationEvent? {
        defer { syncPendingCelebrationCount() }
        while let next = celebrationDetector.dequeueNext() {
            if next.walletID == activeWalletID && next.network == serverConfig.network {
                return next
            }
        }
        return nil
    }

    /// Clears queued live transaction celebrations without resetting the active baseline or
    /// session-level deduplication history.
    func clearPendingCelebrations() {
        celebrationDetector.clearPendingQueue()
        syncPendingCelebrationCount()
    }

    private func syncPendingCelebrationCount() {
        setIfChanged(\.pendingCelebrationCount, to: celebrationDetector.pendingEvents.count)
    }

    private func resetCelebrationTracking(
        clearAll: Bool = false,
        removedWalletID: UUID? = nil
    ) {
        if clearAll {
            celebrationDetector.resetAll()
        } else if let removedWalletID {
            celebrationDetector.resetWallet(removedWalletID)
        } else {
            celebrationDetector.resetActiveScope()
        }
        syncPendingCelebrationCount()
    }

    private func handleSyncedTransactionsForCelebration(
        walletID: UUID?,
        network: AppNetwork,
        transactions: [WalletTransactionItem],
        forceSeedBaseline: Bool
    ) {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard let walletID else { return }
        let scope = TransactionCelebrationScope(walletID: walletID, network: network)
        if forceSeedBaseline || !celebrationDetector.isBaselineSeeded(for: scope) {
            celebrationDetector.seedBaseline(scope: scope, transactions: transactions)
        } else {
            _ = celebrationDetector.processSnapshot(scope: scope, transactions: transactions)
        }
        syncPendingCelebrationCount()
    }

    private func observePostBroadcastSnapshotForCelebration(
        walletID: UUID?,
        network: AppNetwork,
        transactions: [WalletTransactionItem]
    ) {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard let walletID else { return }
        let scope = TransactionCelebrationScope(walletID: walletID, network: network)
        guard celebrationDetector.isBaselineSeeded(for: scope) else { return }
        _ = celebrationDetector.processSnapshot(scope: scope, transactions: transactions)
        syncPendingCelebrationCount()
    }

    private func recomputeConsecutiveUnusedReceiveCount() {
        cachedConsecutiveUnusedReceiveCount = isImportedKeyWallet
            ? 0
            : WalletAddressBook.consecutiveUnusedCount(addresses, chain: .receive)
    }

    private func setIfChanged<T: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<WalletStore, T>,
        to value: T
    ) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    init(
        secretStore: SecretStoring = KeychainSecretStore(),
        localNodeAuthStore: KeychainLocalNodeAuthStore = KeychainLocalNodeAuthStore(),
        installSentinel: InstallSentinel = InstallSentinel(),
        travelLockStore: KeychainTravelLockStore = KeychainTravelLockStore(),
        engine: BDKWalletEngine? = nil,
        torManager: TorDaemonManaging = EmbeddedTorManager()
    ) {
        self.secretStore = secretStore
        self.localNodeAuthStore = localNodeAuthStore
        self.installSentinel = installSentinel
        self.travelLockStore = travelLockStore
        self.torManager = torManager
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            self.engine = engine ?? BDKWalletEngine(travelLockStore: travelLockStore)
            self.serverConfig = ServerConfiguration(network: .mainnet)
            self.torRoutingPolicy = TorRoutingPolicy(trafficPolicy: .allTraffic)
            self.completedFullScanKeys = []
            self.persistedLastSyncedAt = [:]
            self.feeSuggestions = FeeRateSuggestions(
                fastSatPerVb: 12,
                normalSatPerVb: 6,
                economySatPerVb: 2,
                isLiveEstimate: true
            )
            return
        }
        #endif
        let loadedHints = Self.loadPersistedAutoRouteHints()
        self.persistedAutoRouteHints = loadedHints
        if let injectedEngine = engine {
            self.engine = injectedEngine
            if !loadedHints.isEmpty {
                Task { await injectedEngine.seedRouteHints(loadedHints) }
            }
        } else {
            // Seed persisted route hints synchronously before any prewarm task can run.
            self.engine = BDKWalletEngine(
                initialRouteHints: loadedHints,
                travelLockStore: travelLockStore
            )
        }
        self.torRoutingPolicy = TorRoutingPolicy(trafficPolicy: .allTraffic)
        self.serverConfig = Self.loadServerConfiguration()
        self.fiatCurrency = Self.loadFiatCurrencyPreference()
        self.completedFullScanKeys = Self.loadCompletedFullScanKeys()
        self.persistedLastSyncedAt = Self.loadPersistedLastSyncedAt()
        self.feeSuggestions = FeeRateSuggestions.fallback(for: self.serverConfig.network)
        refreshTorExplorerProxyEndpoint()
    }

    func handleAppDidEnterBackground() {
        guard backgroundEnteredAt == nil else { return }
        backgroundEnteredAt = Date()
        flushPendingBTCPriceQuoteCacheIfNeeded()
        cancelPostBroadcastFollowUpSync(resetAttempts: false)
        isResumingTorFromBackground = false
        torLifecycleEpoch &+= 1
        let epoch = torLifecycleEpoch
        refreshTorExplorerProxyEndpoint()
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard torManager.isEmbeddedDaemonAvailable else { return }
        let manager = torManager
        #if os(iOS)
        // Acquire the iOS background execution assertion synchronously on @MainActor BEFORE
        // hopping to a detached task so iOS cannot suspend the process before DisableNetwork=1 runs.
        let bgTask = TorBackgroundTaskHolder(name: "BreakerTorPause")
        backgroundPauseTask = Task.detached(priority: .userInitiated) {
            await manager.handleDidEnterBackground(epoch: epoch)
            await MainActor.run {
                bgTask.end()
            }
        }
        #else
        backgroundPauseTask = Task.detached(priority: .userInitiated) {
            await manager.handleDidEnterBackground(epoch: epoch)
        }
        #endif
    }

    func prewarmSyncConnection(preferHighThroughput: Bool = false) {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        let config = serverConfig
        // Never prewarm a clearnet TLS socket when embedded Tor is available for a non-loopback
        // server or when a `.onion` server is active.
        guard !config.isOnionServer,
              !(torManager.isEmbeddedDaemonAvailable && !config.isLoopbackServer)
        else { return }
        let directConfig = directConfiguration(from: config)
        let engineRef = engine
        Task.detached(priority: .userInitiated) {
            await engineRef.prewarmConnection(
                configuration: directConfig,
                preferHighThroughput: preferHighThroughput
            )
        }
    }

    func prewarmEmbeddedTorInBackground() {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard backgroundEnteredAt == nil else { return }
        guard torManager.isEmbeddedDaemonAvailable else { return }
        let manager = torManager
        let stateHandler: (@Sendable (TorDaemonState) -> Void)?
        if !hasRegisteredTorObserver {
            hasRegisteredTorObserver = true
            stateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.handleTorDaemonStateChange(state)
                }
            }
        } else {
            stateHandler = nil
        }
        Task.detached(priority: .userInitiated) {
            await manager.prewarmInBackground(onStateChange: stateHandler)
        }
    }

    func handleTorAppDidBecomeActive() async {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        let backgroundDuration = backgroundEnteredAt.map { max(0, Date().timeIntervalSince($0)) }
        btcPriceConsecutiveFailures = 0
        let shouldHoldEmbeddedExplorerPublish = torManager.isEmbeddedDaemonAvailable
            && !serverConfig.torProxy.useCustomProxy
        isResumingTorFromBackground = shouldHoldEmbeddedExplorerPublish
        backgroundEnteredAt = nil
        torLifecycleEpoch &+= 1
        let epoch = torLifecycleEpoch
        if serverConfig.torProxy.useCustomProxy {
            refreshTorExplorerProxyEndpoint()
        }
        if let pendingPause = backgroundPauseTask {
            pendingPause.cancel()
            backgroundPauseTask = nil
        }

        let resumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.torLifecycleEpoch == epoch, self.isResumingTorFromBackground {
                    self.isResumingTorFromBackground = false
                    self.refreshTorExplorerProxyEndpoint()
                }
            }
            await self.engine.handleForegroundResume(backgroundDuration: backgroundDuration)
            guard self.torLifecycleEpoch == epoch, self.backgroundEnteredAt == nil else { return }
            guard self.torManager.isEmbeddedDaemonAvailable else { return }
            self.updateTorRoutingPolicy { $0.handleForegroundResume() }

            let stateHandler: (@Sendable (TorDaemonState) -> Void)?
            if !self.hasRegisteredTorObserver {
                self.hasRegisteredTorObserver = true
                stateHandler = { [weak self] state in
                    Task { @MainActor [weak self] in
                        self?.handleTorDaemonStateChange(state)
                    }
                }
            } else {
                stateHandler = nil
            }

            // Unpause and start circuit recovery synchronously on `EmbeddedTorManager` BEFORE
            // returning so an immediate post-resume `syncWallet` or `TorExplorerSheet` sees
            // `isPausedForBackground == false` and waits cleanly within its bounded budget.
            await self.torManager.beginForegroundResume(epoch: epoch, onStateChange: stateHandler)
            guard self.torLifecycleEpoch == epoch, self.backgroundEnteredAt == nil else { return }
            let current = await self.torManager.currentState()
            guard self.torLifecycleEpoch == epoch, self.backgroundEnteredAt == nil else { return }
            self.isResumingTorFromBackground = false
            self.handleTorDaemonStateChange(current)
            if self.hasBootstrapped && self.loadState != .loading && current == .idle {
                self.prewarmEmbeddedTorInBackground()
            }
        }
        activeTorForegroundResumeTask = resumeTask
        await resumeTask.value
        if activeTorForegroundResumeTask == resumeTask {
            activeTorForegroundResumeTask = nil
        }
    }

    private func updateTorRoutingPolicy(_ mutate: (inout TorRoutingPolicy) -> Void) {
        var next = torRoutingPolicy
        mutate(&next)
        if next != torRoutingPolicy {
            torRoutingPolicy = next
        }
    }

    private static func policyDaemonStatus(for state: TorDaemonState) -> TorRoutingPolicy.DaemonStatus {
        switch state {
        case .idle: return .idle
        case .starting: return .starting
        case .ready: return .ready
        case .failed: return .failed
        }
    }

    /// Ensures Tor is booted/resumed and returns the active loopback proxy endpoint for the
    /// scoped in-app block explorer, or `nil` when Tor is unavailable, paused, or failed.
    ///
    /// Strictly fail-closed: this method never falls back to direct clearnet routing.
    func ensureTorReadyForExplorer() async -> TorExplorerProxyEndpoint? {
        guard backgroundEnteredAt == nil else {
            refreshTorExplorerProxyEndpoint()
            return nil
        }

        if serverConfig.torProxy.useCustomProxy {
            refreshTorExplorerProxyEndpoint()
            guard let endpoint = torExplorerProxyEndpoint else { return nil }
            let transport: ServerTransport
            switch endpoint {
            case .httpConnect:
                transport = .esplora
            case .socks5:
                transport = .electrum
            }
            var probeSettings = serverConfig.torProxy
            probeSettings.isEnabled = true
            do {
                try await TorProxyPreflight.verifyReachable(
                    settings: probeSettings,
                    transport: transport,
                    timeoutSeconds: 2.0
                )
                return endpoint
            } catch {
                return nil
            }
        }

        guard torManager.isEmbeddedDaemonAvailable else {
            refreshTorExplorerProxyEndpoint()
            return nil
        }

        // Wait for any in-flight foreground Tor resume to unpause the embedded daemon before
        // probing `torManager`, preventing a 0ms `.idle` flash while `DisableNetwork=0` is queued.
        if let resumeTask = activeTorForegroundResumeTask {
            await resumeTask.value
            guard !Task.isCancelled, backgroundEnteredAt == nil else {
                refreshTorExplorerProxyEndpoint()
                return nil
            }
        }

        let liveState = await torManager.currentState()
        guard !Task.isCancelled, backgroundEnteredAt == nil else {
            refreshTorExplorerProxyEndpoint()
            return nil
        }
        if liveState != torDaemonState {
            handleTorDaemonStateChange(liveState)
        } else {
            refreshTorExplorerProxyEndpoint()
        }
        if let readyEndpoint = torExplorerProxyEndpoint {
            return readyEndpoint
        }

        let wasFailed: Bool
        if case .failed = torDaemonState {
            wasFailed = true
        } else {
            wasFailed = false
        }

        if !wasFailed || !hasRegisteredTorObserver {
            prewarmEmbeddedTorInBackground()
        }

        let finalState = await torManager.waitUntilReadyOrFailed(
            timeoutSeconds: 30.0,
            recoverIfFailed: wasFailed
        )
        guard !Task.isCancelled, backgroundEnteredAt == nil else {
            refreshTorExplorerProxyEndpoint()
            return nil
        }

        handleTorDaemonStateChange(finalState)
        return torExplorerProxyEndpoint
    }

    private func computeTorExplorerProxyEndpoint() -> TorExplorerProxyEndpoint? {
        guard backgroundEnteredAt == nil else { return nil }
        let readyEmbeddedPorts: (socksPort: UInt16, httpTunnelPort: UInt16)?
        if torManager.isEmbeddedDaemonAvailable,
           !isResumingTorFromBackground,
           case .ready(let socksPort, let httpTunnelPort) = torDaemonState
        {
            readyEmbeddedPorts = activeEmbeddedTorPorts ?? (socksPort: socksPort, httpTunnelPort: httpTunnelPort)
        } else {
            readyEmbeddedPorts = nil
        }
        return TorExplorerProxyEndpoint.resolve(
            embeddedPorts: readyEmbeddedPorts,
            customProxy: serverConfig.torProxy
        )
    }

    private func refreshTorExplorerProxyEndpoint() {
        let next = computeTorExplorerProxyEndpoint()
        if torExplorerProxyEndpoint != next {
            torExplorerProxyEndpoint = next
        }
    }

    private func handleTorDaemonStateChange(_ state: TorDaemonState) {
        torDaemonState = state
        updateTorRoutingPolicy { $0.handleDaemonStatusChange(Self.policyDaemonStatus(for: state)) }
        guard case .ready(let socksPort, let httpTunnelPort) = state,
              torManager.isEmbeddedDaemonAvailable
        else {
            refreshTorExplorerProxyEndpoint()
            return
        }

        // Keep ephemeral `:auto` loopback ports in a non-@Published property instead of mutating
        // `@Published var serverConfig` and writing UserDefaults on every foreground rebind.
        let previousPorts = activeEmbeddedTorPorts
        let portsChanged = previousPorts?.socksPort != socksPort
            || previousPorts?.httpTunnelPort != httpTunnelPort
        activeEmbeddedTorPorts = (socksPort: socksPort, httpTunnelPort: httpTunnelPort)
        refreshTorExplorerProxyEndpoint()

        // Evict cached Tor sockets whenever listener ports rotate after DisableNetwork 1 -> 0,
        // while keeping already-ranked remote server choices warm (`clearRouteCache: false`).
        if portsChanged && previousPorts != nil {
            Task { await engine.invalidateTorClients(clearRouteCache: false) }
        }
    }

    /// Probes the local embedded Tor `HTTPTunnelPort` directly (bypassing the preflight liveness
    /// cache) to distinguish a dead local Tor proxy from a slow/rate-limited upstream clearnet exit.
    private func isEmbeddedTorHTTPProxyDead(_ proxy: TorProxySettings) async -> Bool {
        guard proxy.isEnabled, proxy.httpTunnelPort != nil else { return true }
        do {
            try await TorProxyPreflight.verifyReachable(
                settings: proxy,
                transport: .esplora,
                timeoutSeconds: 1.0,
                bypassCache: true
            )
            return false
        } catch {
            return true
        }
    }

    private func recordTorTransportFallback() {
        // Never record Tor transport failures or spawn circuit recovery while backgrounded
        // (`DisableNetwork=1` intentionally tears down in-flight Tor streams on suspension).
        guard backgroundEnteredAt == nil else { return }
        updateTorRoutingPolicy { $0.recordTorFailure() }

        let now = ProcessInfo.processInfo.systemUptime
        guard lastTorFallbackTriggeredAt == 0
                || (now - lastTorFallbackTriggeredAt) >= Self.torFallbackDebounceSeconds
        else {
            return
        }
        lastTorFallbackTriggeredAt = now

        TorProxyPreflight.invalidateCache()
        Task { await engine.invalidateTorClients(clearRouteCache: true) }
        if torManager.isEmbeddedDaemonAvailable {
            let manager = torManager
            Task.detached(priority: .utility) { [weak self] in
                await manager.recoverCircuitsIfNeeded(forceRestart: true)
                let current = await manager.currentState()
                Task { @MainActor [weak self] in
                    self?.handleTorDaemonStateChange(current)
                }
            }
        }
    }

    private func directConfiguration(from config: ServerConfiguration) -> ServerConfiguration {
        var direct = config
        direct.torProxy.isEnabled = false
        direct.torProxy.useCustomProxy = false
        return direct
    }

    /// Resolves the transport configuration for `operation`:
    /// - Under `.allTraffic` (default): `.sync`, `.postBroadcastSync`, `.feeEstimate`, `.priceQuote`,
    ///   and `.broadcast` all attempt built-in Tor whenever available (loopback local nodes always
    ///   route directly).
    /// - Callers enforce fail-closed semantics for outgoing broadcasts and `.onion` servers, while
    ///   non-broadcast public-server traffic gracefully falls back to direct encrypted TLS if Tor
    ///   is blocked or times out.
    /// Throws `CancellationError` if the calling task is cancelled mid-wait so cancelled tasks
    /// never leak clearnet requests while Tor is still bootstrapping.
    private func resolvedServerConfiguration(
        for config: ServerConfiguration,
        operation: TorRoutingPolicy.Operation,
        torWaitBudgetSeconds: Double = WalletStore.torBroadcastWaitBudgetSeconds,
        ignoreFallbackCooldown: Bool = false
    ) async throws -> ServerConfiguration {
        let loopback = config.isLoopbackServer
        guard torManager.isEmbeddedDaemonAvailable, !loopback else {
            return directConfiguration(from: config)
        }

        let effectiveOperation: TorRoutingPolicy.Operation = config.isOnionServer ? .broadcast : operation
        if !torRoutingPolicy.shouldUseTor(for: effectiveOperation) {
            return directConfiguration(from: config)
        }
        guard backgroundEnteredAt == nil else {
            throw CancellationError()
        }

        let liveState = await torManager.currentState()
        try Task.checkCancellation()
        guard backgroundEnteredAt == nil else {
            throw CancellationError()
        }
        if liveState != torDaemonState {
            handleTorDaemonStateChange(liveState)
        }

        switch torRoutingPolicy.routeDecision(
            for: effectiveOperation,
            isEmbeddedTorAvailable: torManager.isEmbeddedDaemonAvailable,
            isLoopbackServer: loopback,
            torWaitBudgetSeconds: torWaitBudgetSeconds,
            ignoreFallbackCooldown: ignoreFallbackCooldown
        ) {
        case .useTor:
            if case .ready(let socksPort, let httpTunnelPort) = torDaemonState {
                return torConfiguration(from: config, socksPort: socksPort, httpTunnelPort: httpTunnelPort)
            }
            return directConfiguration(from: config)

        case .useDirect:
            if case .idle = torDaemonState {
                prewarmEmbeddedTorInBackground()
            }
            return directConfiguration(from: config)

        case .waitForTor(let budgetSeconds):
            let wasFailed: Bool
            if case .failed = torDaemonState {
                wasFailed = true
            } else {
                wasFailed = false
            }

            if !wasFailed || !hasRegisteredTorObserver {
                prewarmEmbeddedTorInBackground()
            }

            let finalState = await torManager.waitUntilReadyOrFailed(
                timeoutSeconds: budgetSeconds,
                recoverIfFailed: wasFailed
            )
            try Task.checkCancellation()
            guard backgroundEnteredAt == nil else {
                throw CancellationError()
            }

            if finalState != torDaemonState {
                handleTorDaemonStateChange(finalState)
            }
            if case .ready(let socksPort, let httpTunnelPort) = finalState {
                return torConfiguration(from: config, socksPort: socksPort, httpTunnelPort: httpTunnelPort)
            }
            // Only let primary `.sync` (not short background `.priceQuote`/`.feeEstimate` waits)
            // latch global `coldStartWaitExhausted`.
            if operation == .sync {
                updateTorRoutingPolicy { $0.recordColdStartWaitTimeout() }
            }
            return directConfiguration(from: config)
        }
    }

    private func torConfiguration(
        from config: ServerConfiguration,
        socksPort: UInt16,
        httpTunnelPort: UInt16
    ) -> ServerConfiguration {
        var resolved = config
        resolved.torProxy = TorProxySettings(
            isEnabled: true,
            host: "127.0.0.1",
            port: socksPort,
            httpTunnelPort: httpTunnelPort,
            useCustomProxy: false,
            autoEnableOnWarmup: true
        )
        return resolved
    }

    private func likelyNeedsFullScanOnLaunch(for profile: WalletProfile?) -> Bool {
        let network = serverConfig.network
        if completedFullScanKeys.isEmpty {
            return true
        }
        if let profile {
            if profile.isWatchOnly {
                let prefix = "\(network.rawValue)|wo|\(profile.id.uuidString.lowercased())|"
                return !completedFullScanKeys.contains(where: { $0.hasPrefix(prefix) })
            }
            if let fingerprint = profile.fingerprint,
               (network == .mainnet || profile.isImportedKey)
            {
                let expectedKey = "\(network.rawValue)|\(fingerprint)"
                return !completedFullScanKeys.contains(expectedKey)
            }
        }
        let networkPrefix = "\(network.rawValue)|"
        return !completedFullScanKeys.contains(where: { $0.hasPrefix(networkPrefix) })
    }

    // MARK: - Startup

    func bootstrapOnLaunch() async {
        if let activeBootstrapTask {
            await activeBootstrapTask.value
            return
        }
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        let task = Task { @MainActor in
            await self.performBootstrapOnLaunch()
        }
        activeBootstrapTask = task
        await task.value
        if activeBootstrapTask == task {
            activeBootstrapTask = nil
        }
    }

    private func performBootstrapOnLaunch() async {
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            applyScreenshotDemoState()
            return
        }
        #endif
        setIfChanged(\.loadState, to: .loading)
        prewarmEmbeddedTorInBackground()
        #if os(macOS)
        Task { await self.scanLocalNodesAndAutoConnect() }
        #endif

        let fastLocalCachesTask = Task.detached(priority: .userInitiated) {
            (
                quotes: Self.loadCachedBTCPriceQuotes(),
                savedAddresses: Self.loadSavedAddresses()
            )
        }
        let priceHistoriesCacheTask = Task.detached(priority: .utility) {
            Self.loadCachedBTCPriceHistories()
        }
        defer {
            fastLocalCachesTask.cancel()
        }

        let installInitialized = UserDefaults.standard.bool(forKey: Self.installInitializedKey)
        let savedProfiles = Self.loadWalletProfiles()
        let savedActiveID = Self.loadActiveWalletID()
        let likelyActiveProfile = savedProfiles.first(where: { $0.id == savedActiveID }) ?? savedProfiles.first

        // On returning installs that already have wallet profiles, start warming the direct TLS
        // Electrum connection (selecting high-throughput if a full scan is still pending) AND
        // speculatively load the likely active Keychain secret ONLY when that wallet stores a secret.
        let preloadedAccount: String?
        let preloadedSecretTask: Task<WalletSecret?, Error>?
        if installInitialized, let likelyActiveProfile {
            prewarmSyncConnection(preferHighThroughput: likelyNeedsFullScanOnLaunch(for: likelyActiveProfile))
            if let account = likelyActiveProfile.secretKeychainAccount {
                let store = secretStore
                preloadedAccount = account
                preloadedSecretTask = Task.detached(priority: .userInitiated) {
                    try store.loadSecret(account: account)
                }
            } else {
                preloadedAccount = nil
                preloadedSecretTask = nil
            }
        } else {
            preloadedAccount = nil
            preloadedSecretTask = nil
        }
        defer {
            preloadedSecretTask?.cancel()
        }

        do {
            // Run Keychain account listing, fresh-install sentinel check, and Travel Lock policy
            // read concurrently off `@MainActor` instead of serially.
            async let storedAccountsAsync = listStoredAccountsOffMainActor()
            async let isVerifiedFreshReinstallAsync = evaluateIsVerifiedFreshInstall()
            async let travelLockLoadResultAsync = loadTravelLockPolicyResultOffMainActor()

            let (storedAccounts, isVerifiedFreshReinstall, preloadedTravelLockResult) = try await (
                storedAccountsAsync,
                isVerifiedFreshReinstallAsync,
                travelLockLoadResultAsync
            )
            let savedWatchOnlyProfiles = savedProfiles.filter { $0.isWatchOnly && $0.watchOnly != nil }

            // Triple-redundant install check: auto-wipe surviving Keychain items (seeds, local RPC
            // credentials, Travel Lock policy/nonce, App Lock flag) ONLY when ALL three local install
            // markers (UserDefaults, Application Support/Breaker/install.sentinel, and BDK .sqlite DBs)
            // are absent AND the container filesystem is cleanly accessible.
            if isVerifiedFreshReinstall {
                priceHistoriesCacheTask.cancel()
                let travelLockPresence = await travelLockPolicyPresenceOffMainActor()
                if !storedAccounts.isEmpty || travelLockPresence != .absent {
                    try await wipeSurvivingKeychainOnFreshReinstall(accounts: storedAccounts)
                } else {
                    try? await deleteLocalNodeCredentialsOffMainActor()
                    try? await clearTravelLockOffMainActor()
                    await deleteAppLockKeychainFlagsOffMainActor()
                }
                setIfChanged(\.travelLockPolicy, to: nil)
                setIfChanged(\.travelLockLoadFailed, to: false)
                setIfChanged(\.pinnedVaultDisplayEntries, to: [])
                deletePersistedTravelLockDisplayEntries()
                markInstallInitialized()
                prewarmEmbeddedTorInBackground()
                setIfChanged(\.wallets, to: [])
                setIfChanged(\.activeWalletID, to: nil)
                persistWalletProfiles()
                setIfChanged(\.activeWalletKind, to: .seed)
                setIfChanged(\.activeWatchOnlyConfig, to: nil)
                setIfChanged(\.hasPassphrase, to: false)
                setIfChanged(\.isImportedKeyWallet, to: false)
                setIfChanged(\.loadState, to: .noWallet)
                return
            }

            guard !storedAccounts.isEmpty || !savedWatchOnlyProfiles.isEmpty else {
                priceHistoriesCacheTask.cancel()
                try? await clearTravelLockOffMainActor()
                setIfChanged(\.travelLockPolicy, to: nil)
                setIfChanged(\.travelLockLoadFailed, to: false)
                setIfChanged(\.pinnedVaultDisplayEntries, to: [])
                deletePersistedTravelLockDisplayEntries()
                markInstallInitialized()
                prewarmEmbeddedTorInBackground()
                setIfChanged(\.wallets, to: [])
                setIfChanged(\.activeWalletID, to: nil)
                persistWalletProfiles()
                setIfChanged(\.activeWalletKind, to: .seed)
                setIfChanged(\.activeWatchOnlyConfig, to: nil)
                setIfChanged(\.hasPassphrase, to: false)
                setIfChanged(\.isImportedKeyWallet, to: false)
                setIfChanged(\.loadState, to: .noWallet)
                return
            }

            markInstallInitialized()

            // Apply the concurrently fetched Travel Lock policy (fail closed on read error).
            applyTravelLockPolicyResult(preloadedTravelLockResult, savedAddressesOverride: nil)

            // If we didn't already prewarm at t=0 (e.g. upgrading from a legacy single-wallet install),
            // start warming the direct TLS connection now in parallel with Keychain/SQLite startup.
            if preloadedSecretTask == nil && !installInitialized {
                prewarmSyncConnection(preferHighThroughput: likelyNeedsFullScanOnLaunch(for: likelyActiveProfile))
            }

            // Reconcile persisted profiles: keep valid watch-only profiles and Keychain-backed profiles.
            var reconciled: [WalletProfile] = []
            for profile in savedProfiles {
                if profile.isWatchOnly {
                    if profile.watchOnly != nil {
                        reconciled.append(profile)
                    }
                } else if let account = profile.secretKeychainAccount, storedAccounts.contains(account) {
                    reconciled.append(profile)
                }
            }
            let knownAccounts = Set(reconciled.compactMap(\.secretKeychainAccount))
            for account in storedAccounts where !knownAccounts.contains(account) {
                guard let secret = try await loadSecretOffMainActor(account: account) else { continue }
                let restoredScriptType: WatchOnlyScriptType
                let restoredAccountIndex: UInt32
                if case .mnemonic(let seedPayload) = secret {
                    restoredScriptType = seedPayload.scriptType ?? .bip84NativeSegwit
                    restoredAccountIndex = seedPayload.accountIndex ?? 0
                } else {
                    restoredScriptType = .bip84NativeSegwit
                    restoredAccountIndex = 0
                }
                let fingerprint = try? engine.walletFingerprint(
                    source: .secret(secret, scriptType: restoredScriptType, accountIndex: restoredAccountIndex),
                    preferredNetwork: serverConfig.network
                )
                let name = WalletProfile.defaultName(
                    existingNames: reconciled.map(\.name),
                    kind: secret.isImportedWIF ? .singleKey : .seed
                )
                reconciled.append(
                    WalletProfile(
                        name: name,
                        keychainAccount: account,
                        isImportedKey: secret.isImportedWIF,
                        hasPassphrase: secret.hasPassphrase,
                        scriptType: restoredScriptType,
                        accountIndex: restoredAccountIndex,
                        fingerprint: fingerprint
                    )
                )
            }

            guard !reconciled.isEmpty else {
                setIfChanged(\.wallets, to: [])
                setIfChanged(\.activeWalletID, to: nil)
                persistWalletProfiles()
                setIfChanged(\.activeWalletKind, to: .seed)
                setIfChanged(\.activeWatchOnlyConfig, to: nil)
                setIfChanged(\.hasPassphrase, to: false)
                setIfChanged(\.isImportedKeyWallet, to: false)
                setIfChanged(\.loadState, to: .noWallet)
                return
            }

            let initialCandidate = reconciled.first(where: { $0.id == savedActiveID }) ?? reconciled[0]
            let chosenProfile: WalletProfile
            let activeSource: WalletDescriptorSource
            if let lockedNetwork = travelLockPolicy?.network {
                // When Travel Lock is active, prefer a wallet compatible with `lockedNetwork` so
                // a network-pinned WIF/watch-only profile cannot force launch onto another network.
                let orderedCandidates = [initialCandidate] + reconciled.filter { $0.id != initialCandidate.id }
                var resolvedMatch: (WalletProfile, WalletDescriptorSource)?
                var fallbackFirst: (WalletProfile, WalletDescriptorSource)?
                for candidate in orderedCandidates {
                    let source: WalletDescriptorSource
                    if candidate.isWatchOnly {
                        guard let config = candidate.watchOnly else { continue }
                        source = .watchOnly(config)
                    } else if let preloadedSecretTask, candidate.secretKeychainAccount == preloadedAccount {
                        guard let secret = try await preloadedSecretTask.value else { continue }
                        source = .secret(secret, scriptType: candidate.scriptType, accountIndex: candidate.accountIndex)
                    } else {
                        guard let account = candidate.secretKeychainAccount,
                              let secret = try await loadSecretOffMainActor(account: account)
                        else { continue }
                        source = .secret(secret, scriptType: candidate.scriptType, accountIndex: candidate.accountIndex)
                    }
                    if fallbackFirst == nil {
                        fallbackFirst = (candidate, source)
                    }
                    if engine.compatibleNetwork(for: source, preferred: lockedNetwork) == lockedNetwork {
                        resolvedMatch = (candidate, source)
                        break
                    }
                }
                guard let selected = resolvedMatch ?? fallbackFirst else {
                    throw SecretStoreError.notFound
                }
                chosenProfile = selected.0
                activeSource = selected.1
            } else {
                chosenProfile = initialCandidate
                if chosenProfile.isWatchOnly {
                    preloadedSecretTask?.cancel()
                    guard let config = chosenProfile.watchOnly else {
                        throw WalletEngineError.invalidExtendedPublicKey
                    }
                    activeSource = .watchOnly(config)
                } else {
                    let loadedSecret: WalletSecret?
                    if let preloadedSecretTask, chosenProfile.secretKeychainAccount == preloadedAccount {
                        loadedSecret = try await preloadedSecretTask.value
                    } else {
                        preloadedSecretTask?.cancel()
                        guard let account = chosenProfile.secretKeychainAccount else {
                            throw SecretStoreError.notFound
                        }
                        loadedSecret = try await loadSecretOffMainActor(account: account)
                    }
                    guard let activeSecret = loadedSecret else {
                        throw SecretStoreError.notFound
                    }
                    activeSource = .secret(
                        activeSecret,
                        scriptType: chosenProfile.scriptType,
                        accountIndex: chosenProfile.accountIndex
                    )
                }
            }

            // Backfill missing fingerprints on migrated profiles.
            if let idx = reconciled.firstIndex(where: { $0.id == chosenProfile.id }),
               reconciled[idx].fingerprint == nil,
               let fp = try? engine.walletFingerprint(source: activeSource, preferredNetwork: serverConfig.network) {
                reconciled[idx].fingerprint = fp
            }

            setIfChanged(\.wallets, to: reconciled)
            setIfChanged(\.activeWalletID, to: chosenProfile.id)
            persistWalletProfiles()

            let preferredLaunchNetwork = travelLockPolicy?.network ?? serverConfig.network
            let targetNetwork = engine.compatibleNetwork(for: activeSource, preferred: preferredLaunchNetwork)
            if targetNetwork != serverConfig.network {
                cancelPriceRefresh()
                invalidateLocalCoreOperations(clearCredentials: false)
                serverConfig.network = targetNetwork
                persistServerConfiguration()
                setIfChanged(\.feeSuggestions, to: FeeRateSuggestions.fallback(for: targetNetwork))
            }

            setIfChanged(\.activeWalletKind, to: activeSource.kind)
            setIfChanged(\.activeWatchOnlyConfig, to: activeSource.watchOnlyConfig)
            setIfChanged(\.hasPassphrase, to: activeSource.hasPassphrase)
            setIfChanged(\.isImportedKeyWallet, to: activeSource.isSingleKey)
            sessionGeneration &+= 1
            addressSessionGeneration &+= 1
            resetDeferredAddressState(clearAddresses: true)
            resetCelebrationTracking()
            // Defer full revealed-address derivation until after `loadState = .ready` so cold launch
            // doesn't block the home screen on 200+ secp256k1 `peekAddress` derivations.
            let snapshot = try await engine.openWallet(
                source: activeSource,
                network: targetNetwork,
                walletID: chosenProfile.id,
                initialLastSyncedAt: nil,
                includeAddresses: false
            )
            let fastCaches = await fastLocalCachesTask.value
            applyLoadedLocalCaches(
                quotes: fastCaches.quotes,
                histories: [:],
                savedAddresses: fastCaches.savedAddresses
            )
            if let activePolicy = travelLockPolicy {
                refreshVerifiedPinnedVaultDisplayEntries(for: activePolicy)
            } else if travelLockLoadFailed {
                // Retry once after Keychain secrets and caches succeeded in case protected data
                // settled right as bootstrap started.
                await refreshTravelLockState()
            }
            loadWalletLabels(for: chosenProfile.id, network: targetNetwork)
            let scanKey = fullScanKey(
                network: snapshot.network,
                firstAddress: snapshot.firstReceiveAddress,
                walletID: chosenProfile.id,
                isWatchOnly: chosenProfile.isWatchOnly
            )
            if snapshot.didRecoverCorruptCache {
                clearScanHistoryForRecoveredCache(scanKey: scanKey)
            }
            let cachedSyncDate = persistedLastSyncedAt[scanKey]
            applySnapshot(snapshot, fallbackLastSyncedAt: cachedSyncDate)
            setIfChanged(\.isAwaitingInitialSync, to: lastSyncedAt == nil)
            // Paint cached balance and transactions immediately without blocking on decoding the
            // multi-megabyte price history JSON cache, then sync over built-in Tor.
            setIfChanged(\.loadState, to: .ready)
            let generation = sessionGeneration
            Task { @MainActor [weak self] in
                let loadedHistories = await priceHistoriesCacheTask.value
                guard let self,
                      !Task.isCancelled,
                      generation == self.sessionGeneration,
                      self.hasWallet,
                      !self.isWipingWallet
                else { return }
                self.applyLoadedLocalCaches(quotes: [:], histories: loadedHistories, savedAddresses: [])
            }
            scheduleDeferredAddressLoad(forAddressGeneration: addressSessionGeneration)
            prewarmEmbeddedTorInBackground()
            isLaunchSyncPending = true
            Task {
                guard generation == self.sessionGeneration else {
                    self.isLaunchSyncPending = false
                    return
                }
                self.isLaunchSyncPending = false
                await self.syncWallet(fullScan: false, preferFastActiveSync: true, trigger: .launch)
            }
        } catch is CancellationError {
            priceHistoriesCacheTask.cancel()
            hasBootstrapped = false
        } catch {
            priceHistoriesCacheTask.cancel()
            hasBootstrapped = false
            loadState = .failed(UserFacingError.message(for: error))
        }
    }

    func retryBootstrap() async {
        guard case .failed = loadState else { return }
        hasBootstrapped = false
        await bootstrapOnLaunch()
    }

    /// Automatically wipes all surviving Keychain secrets, local RPC credentials, Travel Lock
    /// items, App Lock flags, and stray local files upon a verified fresh reinstall so uninstalling
    /// and reinstalling Breaker always produces a clean slate and can never bypass Travel Lock.
    private func wipeSurvivingKeychainOnFreshReinstall(accounts: [String]) async throws {
        for account in accounts {
            do {
                try await deleteSecretOffMainActor(account: account)
            } catch {
                let secretStillPresent: Bool
                do {
                    secretStillPresent = LocalSecretDeletion.secretStillPresent(
                        loadThrew: false,
                        loadedSecret: try await loadSecretOffMainActor(account: account) != nil
                    )
                } catch {
                    secretStillPresent = LocalSecretDeletion.secretStillPresent(loadThrew: true, loadedSecret: false)
                }
                if secretStillPresent {
                    throw error
                }
            }
        }
        invalidateLocalCoreOperations(clearCredentials: true)
        try? await deleteLocalNodeCredentialsOffMainActor()
        try await clearTravelLockOffMainActor()
        await deleteAppLockKeychainFlagsOffMainActor()
        cancelPriceRefresh()
        clearAllLocalStateOnFullWipe()
        lastPendingBroadcastRecipient = nil
        savedAddresses = []
        hasMutatedSavedAddressesInMemory = true
        deletePersistedSavedAddresses()
        deletePersistedTravelLockDisplayEntries()
        clearAllWalletMetadataOnWipe()
        await engine.invalidateNetworkClients()
        try? await engine.deleteAllLocalDatabases()
        await awaitPendingWipePersistenceTasks()
        QRCodeGenerator.clearCache()
    }

    private func evaluateIsVerifiedFreshInstall() async -> Bool {
        #if os(iOS)
        // Fast short-circuit on returning launches before touching disk or BDK's SQLite folder.
        if UserDefaults.standard.bool(forKey: Self.installInitializedKey) {
            return false
        }
        let hasExternalDB = await engine.hasAnyLocalDatabase()
        if hasExternalDB {
            return false
        }
        let sentinel = installSentinel
        return await Task.detached(priority: .userInitiated) {
            sentinel.isVerifiedFreshInstall(hasExternalLocalDatabase: false)
        }.value
        #else
        // On macOS, Data Protection Keychain is isolated from user-writable Application Support
        // and Preferences files. Never auto-wipe Keychain seeds or Travel Lock without explicit
        // authenticated user confirmation.
        return false
        #endif
    }

    private func markInstallInitialized() {
        UserDefaults.standard.set(true, forKey: Self.installInitializedKey)
        let sentinel = installSentinel
        Task.detached(priority: .utility) {
            sentinel.markInstallInitialized()
            sentinel.ensureBreakerStorageExcludedFromBackup()
        }
    }

    // MARK: - Onboarding (Create / Import)

    func generateNewMnemonic(wordCount: Int) -> String {
        engine.generateMnemonic(wordCount: wordCount)
    }

    func previewFirstAddress(
        mnemonic: String,
        passphrase: String?,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        accountIndex: UInt32 = 0
    ) throws -> String {
        let normalized = try BIP39Validator.validate(mnemonic)
        let payload = SeedPayload(mnemonic: normalized, passphrase: passphrase)
        return try engine.previewFirstReceiveAddress(
            secret: .mnemonic(payload),
            scriptType: scriptType,
            accountIndex: accountIndex,
            network: serverConfig.network
        )
    }

    func previewFirstAddress(wif: String) throws -> String {
        let validated = try WIFKey.validate(wif, for: serverConfig.network)
        return try engine.previewFirstReceiveAddress(
            secret: .importedWIF(WIFPayload(wif: validated)),
            network: serverConfig.network
        )
    }

    /// Validates an extended public key (`xpub`/`ypub`/`zpub` or test-network `tpub`/`upub`/`vpub`)
    /// for the active network and returns its derived first receive address without saving anything.
    func previewFirstAddress(
        extendedPublicKey: String,
        scriptType: WatchOnlyScriptType? = nil
    ) throws -> String {
        let validated = try ExtendedPublicKey.validate(
            extendedPublicKey,
            for: serverConfig.network,
            scriptType: scriptType
        )
        return try engine.previewFirstReceiveAddress(
            watchOnly: validated.watchOnlyConfig(),
            network: serverConfig.network
        )
    }

    /// Validates a single-sig public output descriptor (`tr(...)`, `wpkh(...)`, `sh(wpkh(...))`, or
    /// `pkh(...)`, including `<0;1>/*` multipath) for the active network and returns its derived
    /// first receive address without saving anything.
    func previewFirstAddress(publicDescriptor: String) throws -> String {
        let validated = try OutputDescriptorValidator.validate(
            publicDescriptor,
            for: serverConfig.network
        )
        return try engine.previewFirstReceiveAddress(
            watchOnly: validated.watchOnlyConfig(),
            network: serverConfig.network
        )
    }

    func stagePendingConfirmation(
        mnemonic: String,
        passphrase: String?,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        accountIndex: UInt32 = 0,
        firstAddress: String,
        isNewWallet: Bool
    ) throws {
        let normalized = try BIP39Validator.validate(mnemonic)
        let payload = SeedPayload(
            mnemonic: normalized,
            passphrase: passphrase,
            scriptType: scriptType,
            accountIndex: accountIndex
        )
        let derivedFirstAddress = try engine.previewFirstReceiveAddress(
            secret: .mnemonic(payload),
            scriptType: scriptType,
            accountIndex: accountIndex,
            network: serverConfig.network
        )
        guard firstAddress == derivedFirstAddress else {
            throw WalletEngineError.invalidMnemonic
        }
        pendingConfirmation = PendingWalletConfirmation(
            secret: .mnemonic(payload),
            scriptType: scriptType,
            accountIndex: accountIndex,
            firstAddress: derivedFirstAddress,
            isNewWallet: isNewWallet
        )
    }

    func stagePendingWIFConfirmation(wif: String, firstAddress: String) throws {
        let validated = try WIFKey.validate(wif, for: serverConfig.network)
        let payload = WIFPayload(wif: validated)
        let derivedFirstAddress = try engine.previewFirstReceiveAddress(
            secret: .importedWIF(payload),
            network: serverConfig.network
        )
        guard firstAddress == derivedFirstAddress else {
            throw WalletEngineError.invalidPrivateKey
        }
        pendingConfirmation = PendingWalletConfirmation(
            secret: .importedWIF(payload),
            firstAddress: derivedFirstAddress,
            isNewWallet: false
        )
    }

    /// Validates and stages a watch-only wallet for confirmation before saving.
    /// Never writes anything to Keychain.
    func stagePendingWatchOnlyConfirmation(
        extendedPublicKey: String,
        scriptType: WatchOnlyScriptType? = nil,
        firstAddress: String? = nil
    ) throws {
        let validated = try ExtendedPublicKey.validate(
            extendedPublicKey,
            for: serverConfig.network,
            scriptType: scriptType
        )
        let config = validated.watchOnlyConfig()
        let derivedFirstAddress = try engine.previewFirstReceiveAddress(
            watchOnly: config,
            network: serverConfig.network
        )
        if let firstAddress, firstAddress != derivedFirstAddress {
            throw WalletEngineError.invalidExtendedPublicKey
        }
        pendingConfirmation = PendingWalletConfirmation(
            source: .watchOnly(config),
            firstAddress: derivedFirstAddress,
            isNewWallet: false
        )
    }

    /// Validates and stages a watch-only wallet from a single-sig public output descriptor
    /// (`tr(...)`, `wpkh(...)`, `sh(wpkh(...))`, `pkh(...)`). Never writes anything to Keychain.
    func stagePendingWatchOnlyDescriptorConfirmation(
        publicDescriptor: String,
        firstAddress: String? = nil
    ) throws {
        let validated = try OutputDescriptorValidator.validate(
            publicDescriptor,
            for: serverConfig.network
        )
        let config = validated.watchOnlyConfig()
        let derivedFirstAddress = try engine.previewFirstReceiveAddress(
            watchOnly: config,
            network: serverConfig.network
        )
        if let firstAddress, firstAddress != derivedFirstAddress {
            throw WalletEngineError.invalidExtendedPublicKey
        }
        pendingConfirmation = PendingWalletConfirmation(
            source: .watchOnly(config),
            firstAddress: derivedFirstAddress,
            isNewWallet: false
        )
    }

    /// Probes the first 5 external receive addresses across BIP84, BIP86, BIP49, and BIP44 in
    /// ephemeral public-only wallets over Breaker's active Tor / Electrum / Esplora route so
    /// recovery-phrase imports automatically discover funds across script types.
    func probeSeedScriptTypes(
        mnemonic: String,
        passphrase: String?,
        accountIndex: UInt32 = 0
    ) async throws -> SeedScriptProbeReport {
        let normalized = try BIP39Validator.validate(mnemonic)
        let payload = SeedPayload(mnemonic: normalized, passphrase: passphrase)
        let targetConfig = serverConfig
        let mustStayOnTor = targetConfig.isOnionServer && !targetConfig.isLoopbackServer
        let torWaitBudget = targetConfig.isOnionServer
            ? Self.torBroadcastWaitBudgetSeconds
            : Self.torSyncWaitBudgetSeconds

        let resolvedConfig = try await resolvedServerConfiguration(
            for: targetConfig,
            operation: .sync,
            torWaitBudgetSeconds: torWaitBudget,
            ignoreFallbackCooldown: mustStayOnTor
        )
        try Task.checkCancellation()

        if mustStayOnTor && !resolvedConfig.torProxy.isEnabled {
            let results = try WatchOnlyScriptType.seedRecoveryProbeOrder.map { scriptType in
                let firstAddress = try engine.previewFirstReceiveAddress(
                    secret: .mnemonic(payload),
                    scriptType: scriptType,
                    accountIndex: accountIndex,
                    network: targetConfig.network
                )
                return SeedScriptProbeResult(
                    scriptType: scriptType,
                    accountIndex: accountIndex,
                    firstAddress: firstAddress,
                    balanceSatoshis: 0,
                    transactionCount: 0
                )
            }
            return SeedScriptProbeReport(
                network: targetConfig.network,
                accountIndex: accountIndex,
                results: results,
                didReachNetwork: false,
                errorMessage: "Built-in Tor isn't ready yet."
            )
        }

        let report = await engine.probeSeedScriptTypes(
            payload: payload,
            accountIndex: accountIndex,
            configuration: resolvedConfig
        )
        try Task.checkCancellation()

        if report.didReachNetwork {
            if resolvedConfig.torProxy.isEnabled {
                updateTorRoutingPolicy { $0.recordTorSuccess() }
            }
            return report
        }

        // If Tor timed out or failed on a non-.onion config, fall back cleanly to direct TLS.
        if resolvedConfig.torProxy.isEnabled && !mustStayOnTor && backgroundEnteredAt == nil {
            recordTorTransportFallback()
            let fallbackReport = await engine.probeSeedScriptTypes(
                payload: payload,
                accountIndex: accountIndex,
                configuration: directConfiguration(from: targetConfig)
            )
            try Task.checkCancellation()
            return fallbackReport
        }

        return report
    }

    /// Imports multiple selected script formats for the same recovery phrase as distinct
    /// `WalletProfile` entries in Breaker's multi-wallet switcher, saving sibling entries first
    /// (with rollback if primary activation fails) and keeping `isActivatingWallet` held across
    /// the entire batch so mid-import dismissal or wipes cannot leave zombie profiles.
    func importMultipleSeedFormats(
        mnemonic: String,
        passphrase: String?,
        scriptTypes: [WatchOnlyScriptType],
        accountIndex: UInt32 = 0
    ) async throws {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive("New wallets cannot be added while Travel Lock is active.")
        }
        if await travelLockPolicyPresenceOffMainActor() != .absent {
            throw WalletManagementError.travelLockActive("New wallets cannot be added while Travel Lock is active.")
        }
        if isWipingWallet || isSwitchingWallet || isActivatingWallet || isBroadcasting {
            throw WalletManagementError.busy
        }
        let normalized = try BIP39Validator.validate(mnemonic)

        // Preserve canonical order while deduplicating.
        var orderedUnique: [WatchOnlyScriptType] = []
        for scriptType in scriptTypes where !orderedUnique.contains(scriptType) {
            orderedUnique.append(scriptType)
        }
        guard !orderedUnique.isEmpty else {
            throw WalletEngineError.invalidMnemonic
        }

        isBatchActivatingWallets = true
        setIfChanged(\.isActivatingWallet, to: true)
        defer {
            isBatchActivatingWallets = false
            setIfChanged(\.isActivatingWallet, to: false)
        }

        let batchGeneration = walletIdentityGeneration
        let wasFirstWallet = wallets.isEmpty
        let targetNetwork = serverConfig.network

        // Pre-validate every requested script format and detect duplicates before mutating state.
        struct PlannedImport {
            let scriptType: WatchOnlyScriptType
            let source: WalletDescriptorSource
            let secret: WalletSecret
            let payload: SeedPayload
            let fingerprint: String
            let suggestedName: String
        }
        var planned: [PlannedImport] = []
        var reservedNames = wallets.map(\.name)
        var existingFingerprints = Set(wallets.compactMap(\.fingerprint))
        var lastDuplicateError: Error?

        for scriptType in orderedUnique {
            let payload = SeedPayload(
                mnemonic: normalized,
                passphrase: passphrase,
                scriptType: scriptType,
                accountIndex: accountIndex
            )
            let secret = WalletSecret.mnemonic(payload)
            let source: WalletDescriptorSource = .secret(
                secret,
                scriptType: scriptType,
                accountIndex: accountIndex
            )
            let fingerprint = try engine.walletFingerprint(
                source: source,
                preferredNetwork: targetNetwork
            )
            if existingFingerprints.contains(fingerprint),
               let existing = wallets.first(where: { $0.fingerprint == fingerprint })
            {
                lastDuplicateError = WalletManagementError.duplicateWallet(existingName: existing.name)
                continue
            }
            existingFingerprints.insert(fingerprint)

            let suffix = accountIndex > 0 ? "\(scriptType.shortName) #\(accountIndex)" : scriptType.shortName
            let baseName = WalletProfile.defaultName(existingNames: reservedNames, kind: .seed)
            let suggestedName = WalletProfile.normalizedName("\(baseName) (\(suffix))", fallback: baseName)
            reservedNames.append(suggestedName)
            planned.append(PlannedImport(
                scriptType: scriptType,
                source: source,
                secret: secret,
                payload: payload,
                fingerprint: fingerprint,
                suggestedName: suggestedName
            ))
        }

        guard let primary = planned.first else {
            if let lastDuplicateError { throw lastDuplicateError }
            throw WalletEngineError.invalidMnemonic
        }

        // Persist sibling Keychain secrets BEFORE activating the primary wallet so any Keychain
        // error surfaces cleanly while the sheet is still presented, and roll back on failure.
        let siblings = Array(planned.dropFirst())
        var savedSiblings: [(account: String, profile: WalletProfile)] = []
        do {
            for item in siblings {
                try Task.checkCancellation()
                guard !isWipingWallet, walletIdentityGeneration == batchGeneration else {
                    throw WalletEngineError.staleSession
                }
                let siblingID = UUID()
                let siblingAccount = WalletProfile.keychainAccount(for: siblingID)
                try await saveSecretOffMainActor(item.secret, account: siblingAccount)
                let siblingProfile = WalletProfile(
                    id: siblingID,
                    name: item.suggestedName,
                    keychainAccount: siblingAccount,
                    isImportedKey: false,
                    hasPassphrase: item.payload.hasPassphrase,
                    scriptType: item.scriptType,
                    accountIndex: accountIndex,
                    fingerprint: item.fingerprint
                )
                savedSiblings.append((account: siblingAccount, profile: siblingProfile))
            }

            guard !isWipingWallet, walletIdentityGeneration == batchGeneration else {
                throw WalletEngineError.staleSession
            }

            try await activate(
                source: primary.source,
                fullScan: true,
                customName: primary.suggestedName,
                promptAppLockOnReady: wasFirstWallet,
                allowActiveBatch: true
            )

            guard !isWipingWallet else {
                for saved in savedSiblings {
                    try? await deleteSecretOffMainActor(account: saved.account)
                }
                throw WalletEngineError.staleSession
            }

            for saved in savedSiblings {
                if !wallets.contains(where: { $0.fingerprint == saved.profile.fingerprint }) {
                    wallets.append(saved.profile)
                }
            }
            if !savedSiblings.isEmpty {
                persistWalletProfiles()
            }
        } catch {
            for saved in savedSiblings {
                try? await deleteSecretOffMainActor(account: saved.account)
            }
            throw error
        }

        pendingConfirmation = nil
    }

    func clearPendingConfirmation() {
        pendingConfirmation = nil
    }

    func confirmPendingWallet(walletName: String? = nil) async throws {
        guard let pending = pendingConfirmation else {
            throw SecretStoreError.notFound
        }
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive("New wallets cannot be added while Travel Lock is active.")
        }
        if await travelLockPolicyPresenceOffMainActor() != .absent {
            throw WalletManagementError.travelLockActive("New wallets cannot be added while Travel Lock is active.")
        }
        let wasFirstWallet = wallets.isEmpty
        let trimmedName = walletName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        try await activate(
            source: pending.source,
            fullScan: !pending.isNewWallet,
            customName: resolvedName,
            promptAppLockOnReady: wasFirstWallet,
            backupVerified: pending.isNewWallet && !pending.isWatchOnly
        )
        pendingConfirmation = nil
    }

    func loadSeedForBackupDisplay(expectedWalletID: UUID? = nil) async throws -> SeedPayload {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive(
                "Recovery words cannot be viewed while Travel Lock is active."
            )
        }
        if await travelLockPolicyPresenceOffMainActor() != .absent {
            throw WalletManagementError.travelLockActive(
                "Recovery words cannot be viewed while Travel Lock is active."
            )
        }
        if let expectedWalletID, activeWalletID != expectedWalletID {
            throw WalletEngineError.staleSession
        }
        guard canExportSeed,
              let account = activeWallet?.secretKeychainAccount
        else {
            throw SecretStoreError.notFound
        }
        guard let payload = try await loadSecretOffMainActor(account: account)?.mnemonicPayload else {
            throw SecretStoreError.notFound
        }
        if let expectedWalletID, activeWalletID != expectedWalletID {
            throw WalletEngineError.staleSession
        }
        return payload
    }

    func loadWIFForBackupDisplay(expectedWalletID: UUID? = nil) async throws -> WIFPayload {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive(
                "Private keys cannot be viewed while Travel Lock is active."
            )
        }
        if await travelLockPolicyPresenceOffMainActor() != .absent {
            throw WalletManagementError.travelLockActive(
                "Private keys cannot be viewed while Travel Lock is active."
            )
        }
        if let expectedWalletID, activeWalletID != expectedWalletID {
            throw WalletEngineError.staleSession
        }
        guard canExportWIF,
              let account = activeWallet?.secretKeychainAccount
        else {
            throw SecretStoreError.notFound
        }
        guard let payload = try await loadSecretOffMainActor(account: account)?.wifPayload else {
            throw SecretStoreError.notFound
        }
        if let expectedWalletID, activeWalletID != expectedWalletID {
            throw WalletEngineError.staleSession
        }
        return payload
    }

    /// Exports watch-only keys asynchronously without blocking `@MainActor` on Keychain reads.
    /// For watch-only wallets, returns directly from non-secret metadata without touching Keychain.
    func exportWatchOnlyKeysAsync() async throws -> WatchOnlyExport {
        if activeWalletKind == .watchOnly, let config = activeWatchOnlyConfig {
            return try engine.exportWatchOnlyKeys(source: .watchOnly(config), network: serverConfig.network)
        }
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive(
                "Key export for signing wallets is disabled while Travel Lock is active."
            )
        }
        if await travelLockPolicyPresenceOffMainActor() != .absent {
            throw WalletManagementError.travelLockActive(
                "Key export for signing wallets is disabled while Travel Lock is active."
            )
        }
        guard let account = activeWallet?.secretKeychainAccount,
              let secret = try await loadSecretOffMainActor(account: account)
        else {
            throw SecretStoreError.notFound
        }
        return try engine.exportWatchOnlyKeys(
            secret: secret,
            scriptType: activeScriptType,
            accountIndex: activeAccountIndex,
            network: serverConfig.network
        )
    }

    // MARK: - Multi-Wallet Switching & Management

    /// Switches the active wallet to `walletID`, loading its public descriptors or secret
    /// off the main actor, reconciling network state, and scheduling an incremental sync.
    func switchWallet(to walletID: UUID) async {
        guard hasWallet,
              walletID != activeWalletID,
              !isSwitchingWallet,
              !isActivatingWallet,
              !isWipingWallet,
              !isBroadcasting,
              let target = wallets.first(where: { $0.id == walletID })
        else {
            return
        }

        setIfChanged(\.isSwitchingWallet, to: true)
        defer {
            setIfChanged(\.isSwitchingWallet, to: false)
        }
        invalidateSyncSession(clearProvisionalData: true)
        resetCelebrationTracking()
        walletIdentityGeneration &+= 1
        lastPendingBroadcastRecipient = nil
        let targetIdentityGeneration = walletIdentityGeneration
        cancelPendingDeferredAddressTasks()
        let generation = sessionGeneration
        setIfChanged(\.errorBanner, to: nil)
        setIfChanged(\.receiveAddressError, to: nil)

        do {
            let source = try await loadDescriptorSource(for: target)
            let targetNetwork = engine.compatibleNetwork(for: source, preferred: serverConfig.network)
            if isTravelLockActive {
                guard !travelLockLoadFailed, let lockedNetwork = travelLockPolicy?.network, targetNetwork == lockedNetwork else {
                    throw WalletManagementError.travelLockActive(
                        "Cannot switch to a wallet on a different Bitcoin network while Travel Lock is active."
                    )
                }
            }
            let snapshot = try await engine.openWallet(
                source: source,
                network: targetNetwork,
                walletID: target.id,
                includeAddresses: false
            )
            // Guard strictly on `walletIdentityGeneration` (NOT `sessionGeneration`) so a
            // concurrent server/Tor config invalidation can never leave `BDKWalletEngine` on the
            // new wallet while `WalletStore` stays on the previous wallet (split-brain).
            guard targetIdentityGeneration == walletIdentityGeneration, hasWallet else { return }

            // Backfill missing fingerprints on migrated profiles whenever switched to.
            if let idx = wallets.firstIndex(where: { $0.id == target.id }),
               wallets[idx].fingerprint == nil,
               let fp = try? engine.walletFingerprint(source: source, preferredNetwork: targetNetwork) {
                wallets[idx].fingerprint = fp
            }

            if targetNetwork != serverConfig.network {
                cancelPriceRefresh()
                invalidateLocalCoreOperations(clearCredentials: false)
                serverConfig.network = targetNetwork
                persistServerConfiguration()
                setIfChanged(\.feeSuggestions, to: FeeRateSuggestions.fallback(for: targetNetwork))
                lastFeeFetchAtByNetwork.removeValue(forKey: targetNetwork)
            }

            setIfChanged(\.activeWalletID, to: target.id)
            persistWalletProfiles()
            loadWalletLabels(for: target.id, network: targetNetwork)
            setIfChanged(\.activeWalletKind, to: source.kind)
            setIfChanged(\.activeWatchOnlyConfig, to: source.watchOnlyConfig)
            setIfChanged(\.hasPassphrase, to: source.hasPassphrase)
            setIfChanged(\.isImportedKeyWallet, to: source.isSingleKey)
            setIfChanged(\.sendBlockedUntilRefresh, to: false)

            addressSessionGeneration &+= 1
            resetDeferredAddressState(clearAddresses: true)
            let scanKey = fullScanKey(
                network: targetNetwork,
                firstAddress: snapshot.firstReceiveAddress,
                walletID: target.id,
                isWatchOnly: target.isWatchOnly
            )
            if snapshot.didRecoverCorruptCache {
                clearScanHistoryForRecoveredCache(scanKey: scanKey)
            }
            applySnapshot(snapshot, fallbackLastSyncedAt: persistedLastSyncedAt[scanKey])
            setIfChanged(\.isAwaitingInitialSync, to: lastSyncedAt == nil)
            scheduleDeferredAddressLoad(forAddressGeneration: addressSessionGeneration)
            #if os(macOS)
            Task { await self.refreshLocalCoreStatusIfConfigured() }
            #endif
        } catch {
            if targetIdentityGeneration == walletIdentityGeneration {
                errorBanner = UserFacingError.message(for: error)
            }
            return
        }

        // Return immediately so WalletSwitcherSheet dismisses and HomeView streams progressive
        // transactions asynchronously (while also allowing the user to switch wallets mid-sync).
        Task { @MainActor [weak self] in
            guard let self,
                  targetIdentityGeneration == self.walletIdentityGeneration,
                  generation == self.sessionGeneration
            else { return }
            let synced = await self.syncWallet(fullScan: false, preferFastActiveSync: true, trigger: .walletSwitch)
            if synced,
               targetIdentityGeneration == self.walletIdentityGeneration,
               generation == self.sessionGeneration,
               !self.feeSuggestions.isLiveEstimate
            {
                await self.refreshFeeEstimates(force: true)
            }
        }
    }

    func renameWallet(id: UUID, to rawName: String) {
        guard let index = wallets.firstIndex(where: { $0.id == id }) else { return }
        let normalized = WalletProfile.normalizedName(rawName, fallback: wallets[index].name)
        guard normalized != wallets[index].name else { return }
        wallets[index].name = normalized
        persistWalletProfiles()
    }

    /// Removes the active wallet from this device.
    /// If other wallets remain on this device, switches cleanly to the next wallet and keeps App Lock active.
    /// Returns `true` if the device now has no remaining wallets (caller should reset App Lock),
    /// or `false` if another wallet remains and was switched to.
    @discardableResult
    func wipeWallet(expectedWalletID: UUID? = nil) async throws -> Bool {
        if isSwitchingWallet || isWipingWallet || isActivatingWallet || isBroadcasting {
            throw WalletManagementError.busy
        }
        if let expectedWalletID, activeWalletID != expectedWalletID {
            throw WalletEngineError.staleSession
        }
        let targetProfile = activeWallet
        let targetID = targetProfile?.id
        let targetSecretAccount = targetProfile?.secretKeychainAccount
        let remainingWallets = wallets.filter { profile in
            if let targetID, profile.id == targetID { return false }
            if let targetSecretAccount, profile.secretKeychainAccount == targetSecretAccount { return false }
            return true
        }
        let removingLastWallet = remainingWallets.isEmpty
        let travelLockPresence = await travelLockPolicyPresenceOffMainActor()
        if isTravelLockActive || travelLockPresence != .absent {
            if removingLastWallet {
                try await wipeDeviceNow()
                return true
            }
            throw WalletManagementError.travelLockActive(
                "Use \"Emergency Wipe Device\" in Settings to erase all wallets and Travel Lock together."
            )
        }

        isWipingWallet = true
        defer {
            isWipingWallet = false
        }
        invalidateSyncSession(clearProvisionalData: true)
        resetCelebrationTracking(
            clearAll: removingLastWallet,
            removedWalletID: removingLastWallet ? nil : targetID
        )
        walletIdentityGeneration &+= 1
        lastPendingBroadcastRecipient = nil
        cancelPendingDeferredAddressTasks()
        receiveAddressError = nil

        let targetSource: WalletDescriptorSource?
        if let targetProfile, targetProfile.isWatchOnly {
            targetSource = targetProfile.watchOnly.map { .watchOnly($0) }
        } else if let targetSecretAccount {
            targetSource = (try? await loadSecretOffMainActor(account: targetSecretAccount)).map {
                .secret(
                    $0,
                    scriptType: targetProfile?.scriptType ?? .bip84NativeSegwit,
                    accountIndex: targetProfile?.accountIndex ?? 0
                )
            }
        } else {
            targetSource = nil
        }

        // Collect scan/sync metadata keys across ALL networks for this wallet so removing a
        // non-last wallet never leaves orphaned scan/sync entries for non-active networks.
        var removedScanKeys = Set<String>([
            fullScanKey(
                network: serverConfig.network,
                firstAddress: firstReceiveAddress,
                walletID: targetID,
                isWatchOnly: targetProfile?.isWatchOnly ?? isWatchOnlyWallet
            ),
        ])
        if let targetSource {
            for network in AppNetwork.allCases {
                if let addr = try? engine.previewFirstReceiveAddress(source: targetSource, network: network) {
                    removedScanKeys.insert(
                        fullScanKey(
                            network: network,
                            firstAddress: addr,
                            walletID: targetID,
                            isWatchOnly: targetSource.isWatchOnly
                        )
                    )
                }
            }
        }
        if let targetID, targetProfile?.isWatchOnly == true {
            let woTag = "|wo|\(targetID.uuidString.lowercased())|"
            for key in completedFullScanKeys where key.contains(woTag) {
                removedScanKeys.insert(key)
            }
            for key in persistedLastSyncedAt.keys where key.contains(woTag) {
                removedScanKeys.insert(key)
            }
        }

        // Watch-only wallets store zero private keys in Keychain; skip Keychain deletion entirely.
        if let targetSecretAccount {
            do {
                try await deleteSecretOffMainActor(account: targetSecretAccount)
            } catch {
                let secretStillPresent: Bool
                do {
                    secretStillPresent = LocalSecretDeletion.secretStillPresent(
                        loadThrew: false,
                        loadedSecret: try await loadSecretOffMainActor(account: targetSecretAccount) != nil
                    )
                } catch {
                    secretStillPresent = LocalSecretDeletion.secretStillPresent(loadThrew: true, loadedSecret: false)
                }
                if secretStillPresent {
                    if hasWallet {
                        Task { await self.syncWallet(fullScan: false) }
                    }
                    throw error
                }
            }
        }

        QRCodeGenerator.clearCache()

        if removingLastWallet {
            cancelPriceRefresh()
            clearAllLocalStateOnFullWipe()
            // Full device wipe clears saved contacts as well so no user address-book metadata remains on disk.
            // Deleting a single wallet while other wallets remain preserves saved contacts.
            savedAddresses = []
            hasMutatedSavedAddressesInMemory = true
            deletePersistedSavedAddresses()
            clearAllWalletMetadataOnWipe()
            invalidateLocalCoreOperations(clearCredentials: true)
            try? await deleteLocalNodeCredentialsOffMainActor()
            try? await clearTravelLockOffMainActor()
            setIfChanged(\.travelLockPolicy, to: nil)
            setIfChanged(\.travelLockLoadFailed, to: false)
            setIfChanged(\.pinnedVaultDisplayEntries, to: [])
            deletePersistedTravelLockDisplayEntries()

            await engine.invalidateNetworkClients()
            await engine.closeWallet()
            wallets = []
            activeWalletID = nil
            persistWalletProfiles()
            activeWalletKind = .seed
            activeWatchOnlyConfig = nil
            hasPassphrase = false
            isImportedKeyWallet = false
            isSyncing = false
            sendBlockedUntilRefresh = false
            rawBalance = .zero
            balance = .zero
            receiveAddress = ""
            receiveAddressIndex = 0
            firstReceiveAddress = ""
            transactions = []
            transactionsRevision &+= 1
            utxos = []
            addressSessionGeneration &+= 1
            resetDeferredAddressState(clearAddresses: true)
            chainTipHeight = nil
            chainTipNetwork = nil
            lastSyncedAt = nil
            feeSuggestions = FeeRateSuggestions.fallback(for: serverConfig.network)
            errorBanner = nil
            pendingConfirmation = nil
            shouldPromptAppLock = false
            hasBootstrapped = true
            loadState = .noWallet

            do {
                try await engine.deleteAllLocalDatabases()
            } catch {
                logger.error("Local wallet cache cleanup failed after wipe")
            }
            await awaitPendingWipePersistenceTasks()
            return true
        }

        // Other wallets remain on this device: delete this wallet's local SQLite cache
        // and per-wallet metadata across all networks, then switch cleanly.
        if let targetID {
            deleteWalletMetadata(for: targetID)
        }
        try? await engine.deleteLocalDatabases(
            for: targetSource,
            walletID: targetID,
            includeActiveDatabase: true
        )
        var didModifyCompletedScans = false
        var didModifySyncedDates = false
        for key in removedScanKeys {
            didInitialFullScanForKey.remove(key)
            if completedFullScanKeys.remove(key) != nil {
                didModifyCompletedScans = true
            }
            if persistedLastSyncedAt.removeValue(forKey: key) != nil {
                didModifySyncedDates = true
            }
            lastSuccessfulSyncAtByKey.removeValue(forKey: key)
        }
        if didModifyCompletedScans {
            persistCompletedFullScanKeys()
        }
        if didModifySyncedDates {
            persistLastSyncedAt()
        }

        wallets = remainingWallets
        let nextProfile = remainingWallets[0]
        activeWalletID = nextProfile.id
        persistWalletProfiles()

        sendBlockedUntilRefresh = false
        errorBanner = nil

        do {
            let nextSource = try await loadDescriptorSource(for: nextProfile)
            let targetNetwork = engine.compatibleNetwork(for: nextSource, preferred: serverConfig.network)
            if targetNetwork != serverConfig.network {
                cancelPriceRefresh()
                invalidateLocalCoreOperations(clearCredentials: false)
                serverConfig.network = targetNetwork
                persistServerConfiguration()
                setIfChanged(\.feeSuggestions, to: FeeRateSuggestions.fallback(for: targetNetwork))
            }
            let snapshot = try await engine.openWallet(
                source: nextSource,
                network: targetNetwork,
                walletID: nextProfile.id,
                includeAddresses: false
            )
            loadWalletLabels(for: nextProfile.id, network: targetNetwork)
            addressSessionGeneration &+= 1
            resetDeferredAddressState(clearAddresses: true)
            activeWalletKind = nextSource.kind
            activeWatchOnlyConfig = nextSource.watchOnlyConfig
            hasPassphrase = nextSource.hasPassphrase
            isImportedKeyWallet = nextSource.isSingleKey
            let scanKey = fullScanKey(
                network: targetNetwork,
                firstAddress: snapshot.firstReceiveAddress,
                walletID: nextProfile.id,
                isWatchOnly: nextProfile.isWatchOnly
            )
            if snapshot.didRecoverCorruptCache {
                clearScanHistoryForRecoveredCache(scanKey: scanKey)
            }
            applySnapshot(snapshot, fallbackLastSyncedAt: persistedLastSyncedAt[scanKey])
            isAwaitingInitialSync = (lastSyncedAt == nil)
            scheduleDeferredAddressLoad(forAddressGeneration: addressSessionGeneration)
            let generation = sessionGeneration
            Task {
                guard generation == self.sessionGeneration else { return }
                await self.syncWallet(fullScan: false, trigger: .walletSwitch)
            }
        } catch {
            loadState = .failed(UserFacingError.message(for: error))
        }
        return false
    }

    // MARK: - Sync & Fees

    /// Synchronizes the active wallet's chain state over Tor (falling back to direct TLS on
    /// non-`.onion` configs when Tor is unavailable) and refreshes fee and price metadata.
    @discardableResult
    func syncWallet(
        fullScan: Bool = false,
        preferFastActiveSync: Bool = false,
        trigger: SyncTrigger = .userInitiated
    ) async -> Bool {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return true }
        #endif
        guard hasWallet, !isWipingWallet, !isActivatingWallet, !isSwitchingWallet, !isBroadcasting else { return false }
        let generation = sessionGeneration
        let targetConfig = serverConfig
        let scanWalletID = activeWallet?.id
        let scanIsWatchOnly = isWatchOnlyWallet
        let scanKey = fullScanKey(
            network: targetConfig.network,
            firstAddress: firstReceiveAddress,
            walletID: scanWalletID,
            isWatchOnly: scanIsWatchOnly
        )
        let shouldFullScan = fullScan
            || needsFullScanRetry
            || (!didInitialFullScanForKey.contains(scanKey)
                && !completedFullScanKeys.contains(scanKey))

        switch SyncOptimizationPolicy.coalescingDecision(
            trigger: trigger,
            fullScan: shouldFullScan,
            isSyncing: isSyncing,
            isFullScanning: isFullScanning,
            lastSuccessfulSyncAt: lastSuccessfulSyncAtByKey[scanKey]
        ) {
        case .skip:
            if !isSyncing {
                setIfChanged(\.isAwaitingInitialSync, to: false)
            }
            return false
        case .queueFollowUp(let queueFullScan):
            if var existing = pendingFollowUpSync {
                existing.merge(fullScan: queueFullScan, trigger: trigger)
                pendingFollowUpSync = existing
            } else {
                pendingFollowUpSync = SyncOptimizationPolicy.PendingFollowUp(
                    fullScan: queueFullScan,
                    trigger: trigger
                )
            }
            return false
        case .start:
            break
        }

        let preSyncBalance = balance
        let preSyncReceiveAddress = receiveAddress
        let preSyncReceiveIndex = receiveAddressIndex
        let preSyncRevealedScriptCount = lastSnapshotRevealedScriptCount
        let preSyncAddressRelevantTxs = Self.addressRelevantTransactionSummary(transactions)

        setIfChanged(\.isSyncing, to: true)
        setIfChanged(\.isFullScanning, to: shouldFullScan)
        setIfChanged(\.isAwaitingInitialSync, to: false)
        syncStage = .connecting
        syncProgress = nil
        resetPartialSyncTracking(clearProvisionalFlag: false)
        setIfChanged(\.errorBanner, to: nil)

        if targetConfig.network == .mainnet {
            let forcePriceRefresh = (trigger == .userInitiated)
            let timeframe = selectedPriceTimeframe
            Task { [weak self] in
                await self?.refreshBTCPrice(force: forcePriceRefresh)
            }
            Task { [weak self] in
                await self?.refreshBTCPriceHistory(for: timeframe, force: forcePriceRefresh)
            }
        }

        let syncToken = UUID()
        activeSyncToken = syncToken
        defer {
            if activeSyncToken == syncToken {
                activeSyncEngineTask = nil
                activeSyncToken = nil
            }
            if generation == sessionGeneration {
                cancelPendingPartialCoalesce()
                setIfChanged(\.isSyncing, to: false)
                setIfChanged(\.isFullScanning, to: false)
                setIfChanged(\.isAwaitingInitialSync, to: false)
                syncStage = .idle
                syncProgress = nil
                if let followUp = pendingFollowUpSync {
                    pendingFollowUpSync = nil
                    let preferFastActive = !followUp.fullScan && followUp.trigger != .userInitiated
                    Task {
                        guard generation == self.sessionGeneration else { return }
                        await self.syncWallet(
                            fullScan: followUp.fullScan,
                            preferFastActiveSync: preferFastActive,
                            trigger: followUp.trigger
                        )
                    }
                }
            }
        }

        do {
            let useFastActive = (preferFastActiveSync || trigger != .userInitiated) && !shouldFullScan
            let torOperation: TorRoutingPolicy.Operation =
                (trigger == .postBroadcast || sendBlockedUntilRefresh)
                ? .postBroadcastSync
                : .sync
            let mustStayOnTor = targetConfig.isOnionServer && !targetConfig.isLoopbackServer
            let torWaitBudget: Double = {
                if targetConfig.isOnionServer {
                    return Self.torBroadcastWaitBudgetSeconds
                }
                return torOperation == .postBroadcastSync
                    ? Self.torPostBroadcastSyncWaitBudgetSeconds
                    : Self.torSyncWaitBudgetSeconds
            }()
            let engineTask = Task<WalletSnapshot, Error> { @MainActor [weak self] in
                guard let self else { throw CancellationError() }
                let resolvedConfig = try await self.resolvedServerConfiguration(
                    for: targetConfig,
                    operation: torOperation,
                    torWaitBudgetSeconds: torWaitBudget,
                    ignoreFallbackCooldown: mustStayOnTor
                )
                try Task.checkCancellation()
                guard generation == self.sessionGeneration, self.hasWallet, !self.isWipingWallet else {
                    throw CancellationError()
                }
                if mustStayOnTor && !resolvedConfig.torProxy.isEnabled {
                    let detail: String
                    switch self.torDaemonState {
                    case .failed(let reason):
                        detail = reason
                    case .starting(let progress, let summary):
                        detail = "Tor is still connecting (\(progress)% — \(summary))."
                    case .idle, .ready:
                        detail = "Tor circuits are not ready yet."
                    }
                    throw WalletEngineError.torSyncUnavailable(detail)
                }

                let stageHandler: @Sendable (WalletSyncStage) async -> Void = { [weak self] stage in
                    guard let self else { return }
                    await self.handleSyncStage(stage, generation: generation)
                }

                func makePartialHandler(attemptID: UInt64) -> (@Sendable (WalletSyncPartialUpdate) async -> Void) {
                    { [weak self] partialUpdate in
                        guard let self else { return }
                        await self.handlePartialUpdate(
                            partialUpdate,
                            generation: generation,
                            attemptID: attemptID
                        )
                    }
                }

                let includeUnusedSet = (self.preferredUnusedReceiveAddress != nil)
                let firstAttemptID = self.beginPartialSyncAttempt()
                do {
                    let result = try await self.engine.sync(
                        configuration: resolvedConfig,
                        fullScan: shouldFullScan,
                        stopGap: UInt64(WalletAddressBook.fullScanStopGap),
                        preferFastActiveSync: useFastActive,
                        trigger: trigger,
                        includeUnusedReceiveAddresses: includeUnusedSet,
                        onStageChange: stageHandler,
                        onPartialUpdate: makePartialHandler(attemptID: firstAttemptID)
                    )
                    if resolvedConfig.torProxy.isEnabled {
                        self.updateTorRoutingPolicy { $0.recordTorSuccess() }
                    }
                    return result
                } catch let error where resolvedConfig.torProxy.isEnabled && Self.isRecoverableTorFailure(error) {
                    try Task.checkCancellation()
                    guard generation == self.sessionGeneration,
                          self.hasWallet,
                          !self.isWipingWallet,
                          self.backgroundEnteredAt == nil
                    else {
                        throw CancellationError()
                    }
                    self.recordTorTransportFallback()
                    // Fail closed for `.onion` servers; gracefully fall back to direct encrypted
                    // TLS for routine public-server syncs so Tor-blocking Wi-Fi never bricks the wallet.
                    if mustStayOnTor {
                        throw WalletEngineError.torSyncUnavailable(
                            UserFacingError.message(for: error)
                        )
                    }
                    let fallbackAttemptID = self.beginPartialSyncAttempt()
                    return try await self.engine.sync(
                        configuration: self.directConfiguration(from: targetConfig),
                        fullScan: shouldFullScan,
                        stopGap: UInt64(WalletAddressBook.fullScanStopGap),
                        preferFastActiveSync: useFastActive,
                        trigger: trigger,
                        includeUnusedReceiveAddresses: includeUnusedSet,
                        onStageChange: stageHandler,
                        onPartialUpdate: makePartialHandler(attemptID: fallbackAttemptID)
                    )
                }
            }
            activeSyncEngineTask = engineTask
            let snapshot = try await withTaskCancellationHandler {
                try await engineTask.value
            } onCancel: {
                engineTask.cancel()
            }

            guard generation == sessionGeneration,
                  hasWallet,
                  snapshot.network == serverConfig.network
            else {
                return false
            }
            cancelPendingPartialCoalesce()
            let hadProvisionalData = hasProvisionalSyncData
            setIfChanged(\.hasProvisionalSyncData, to: false)
            applySnapshot(snapshot)
            let forceCelebrationBaseline = shouldFullScan
                || trigger == .launch
                || trigger == .walletSwitch
            handleSyncedTransactionsForCelebration(
                walletID: scanWalletID,
                network: snapshot.network,
                transactions: transactions,
                forceSeedBaseline: forceCelebrationBaseline
            )
            if snapshot.addresses == nil {
                let postSyncAddressRelevantTxs = Self.addressRelevantTransactionSummary(transactions)
                let addressesMayHaveChanged = shouldFullScan
                    || hadProvisionalData
                    || preSyncBalance != snapshot.balance
                    || preSyncReceiveAddress != snapshot.currentReceiveAddress
                    || preSyncReceiveIndex != snapshot.currentReceiveIndex
                    || preSyncRevealedScriptCount != snapshot.revealedScriptCount
                    || preSyncAddressRelevantTxs != postSyncAddressRelevantTxs
                if addressesMayHaveChanged {
                    refreshAddressesInBackground(forAddressGeneration: addressSessionGeneration)
                }
            }
            if shouldFullScan {
                needsFullScanRetry = false
                markFullScanCompleted(
                    network: targetConfig.network,
                    firstAddress: snapshot.firstReceiveAddress,
                    walletID: scanWalletID,
                    isWatchOnly: scanIsWatchOnly
                )
            } else {
                didInitialFullScanForKey.insert(scanKey)
            }
            if let syncedAt = snapshot.lastSyncedAt {
                recordLastSyncedAt(
                    syncedAt,
                    network: targetConfig.network,
                    firstAddress: snapshot.firstReceiveAddress,
                    walletID: scanWalletID,
                    isWatchOnly: scanIsWatchOnly
                )
                lastSuccessfulSyncAtByKey[scanKey] = syncedAt
            }
            if let routeHint = await engine.currentRouteHint(for: targetConfig.network) {
                recordAutoRouteHint(routeHint, for: targetConfig.network)
            }
            if travelLockLoadFailed {
                await refreshTravelLockState()
            }
            setIfChanged(\.sendBlockedUntilRefresh, to: false)
            hasUnindexedLocalBroadcasts = snapshot.hasUnindexedLocalBroadcasts
            didCompleteSyncSinceLastBroadcast = true
            if snapshot.hasUnindexedLocalBroadcasts {
                schedulePostBroadcastFollowUpSyncIfNeeded(
                    generation: generation,
                    identityGeneration: walletIdentityGeneration
                )
            } else {
                cancelPostBroadcastFollowUpSync(resetAttempts: true)
            }

            // Refresh fee estimates asynchronously on launch, wallet switch, manual refresh, and
            // post-broadcast syncs — skipping redundant 60s fee fetches during idle background polls
            // on HomeView (SendView refreshes fees directly in its own `.task`).
            if trigger != .automatic {
                let feeNetwork = targetConfig.network
                Task { [weak self] in
                    guard let self else { return }
                    guard generation == self.sessionGeneration, feeNetwork == self.serverConfig.network else { return }
                    await self.refreshFeeEstimates(force: false)
                }
            }

            return generation == sessionGeneration
        } catch is CancellationError {
            if generation == sessionGeneration, shouldFullScan, hasProvisionalSyncData {
                needsFullScanRetry = true
            }
            return false
        } catch WalletEngineError.staleSession {
            return false
        } catch {
            if generation == sessionGeneration {
                flushPendingPartialUpdate(generation: generation)
                if shouldFullScan && hasProvisionalSyncData {
                    needsFullScanRetry = true
                }
                if backgroundEnteredAt == nil {
                    errorBanner = UserFacingError.message(for: error)
                    if hasUnindexedLocalBroadcasts && pendingFollowUpSync == nil {
                        schedulePostBroadcastFollowUpSyncIfNeeded(
                            generation: generation,
                            identityGeneration: walletIdentityGeneration
                        )
                    }
                }
            }
            return false
        }
    }

    func refreshFeeEstimates(force: Bool = false) async {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard hasWallet, !isWipingWallet, !isActivatingWallet, !isSwitchingWallet, !isBroadcasting else { return }
        let generation = sessionGeneration
        let targetConfig = serverConfig
        let network = targetConfig.network
        if !force,
           feeSuggestions.isLiveEstimate,
           let lastFetch = lastFeeFetchAtByNetwork[network],
           Date().timeIntervalSince(lastFetch) < Self.feeCacheTTLSeconds {
            return
        }
        let localCredentials = activeLocalCoreCredentials
        let mustStayOnTor = targetConfig.isOnionServer && !targetConfig.isLoopbackServer
        do {
            let resolvedConfig: ServerConfiguration
            if localCredentials != nil {
                resolvedConfig = directConfiguration(from: targetConfig)
            } else {
                resolvedConfig = try await resolvedServerConfiguration(
                    for: targetConfig,
                    operation: .feeEstimate,
                    torWaitBudgetSeconds: Self.torFeeAndPriceWaitBudgetSeconds,
                    ignoreFallbackCooldown: mustStayOnTor
                )
            }
            if mustStayOnTor && !resolvedConfig.torProxy.isEnabled {
                return
            }
            let fees: FeeRateSuggestions
            do {
                fees = try await engine.fetchFeeSuggestions(
                    configuration: resolvedConfig,
                    localNodeCredentials: localCredentials
                )
                if resolvedConfig.torProxy.isEnabled && fees.isLiveEstimate {
                    updateTorRoutingPolicy { $0.recordTorSuccess() }
                }
            } catch let error where resolvedConfig.torProxy.isEnabled && Self.isRecoverableTorFailure(error) {
                try Task.checkCancellation()
                guard generation == sessionGeneration,
                      hasWallet,
                      !isWipingWallet,
                      backgroundEnteredAt == nil
                else {
                    return
                }
                if await isEmbeddedTorHTTPProxyDead(resolvedConfig.torProxy) {
                    recordTorTransportFallback()
                }
                if mustStayOnTor {
                    return
                }
                fees = try await engine.fetchFeeSuggestions(
                    configuration: directConfiguration(from: targetConfig),
                    localNodeCredentials: localCredentials
                )
            }
            if generation == sessionGeneration, hasWallet, !isWipingWallet, network == serverConfig.network {
                // Never clobber previously fetched live fee rates with hardcoded offline fallbacks.
                if fees.isLiveEstimate || !feeSuggestions.isLiveEstimate {
                    setIfChanged(\.feeSuggestions, to: fees)
                }
                if fees.isLiveEstimate {
                    lastFeeFetchAtByNetwork[network] = Date()
                }
            }
        } catch {
            // Keep existing suggestions on failure
        }
    }

    /// Refreshes the BTC/USD spot price (Kraken primary with `mempool.space` fallback) on Bitcoin Mainnet.
    ///
    /// Routes through built-in Tor's loopback HTTP tunnel by default when embedded Tor is available.
    /// Fails closed for `.onion` server configurations and gracefully falls back to direct encrypted
    /// TLS on public/local server configurations if Tor is blocked or unreachable.
    /// Updates the user's preferred Mainnet fiat display currency, persisting to `UserDefaults`
    /// (defaulting to `USD`), cancelling in-flight fetches for the previous currency, immediately
    /// swapping to any valid currency-isolated cached data (never flashing the old currency's
    /// numeric value under the new currency's symbol), and triggering fresh spot + chart fetches.
    func setFiatCurrency(_ newCurrency: FiatCurrency) {
        guard newCurrency != fiatCurrency else { return }
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        flushPendingBTCPriceQuoteCacheIfNeeded()
        cancelPriceRefresh()
        btcPriceConsecutiveFailures = 0
        setIfChanged(\.priceHistoryError, to: nil)
        UserDefaults.standard.set(newCurrency.rawValue, forKey: Self.fiatCurrencyKey)
        fiatCurrency = newCurrency
        updatePriceHistoryLoadingState()

        guard serverConfig.network == .mainnet, !isWipingWallet else { return }
        let timeframe = selectedPriceTimeframe
        Task { [weak self] in
            await self?.refreshBTCPrice(force: false)
        }
        Task { [weak self] in
            await self?.refreshBTCPriceHistory(for: timeframe, force: false)
        }
    }

    /// Refreshes the public BTC/fiat spot price for the active `fiatCurrency` on Bitcoin Mainnet.
    ///
    /// Routes through built-in Tor's loopback HTTP tunnel by default when embedded Tor is available.
    /// Fails closed for `.onion` server configurations and gracefully falls back to direct encrypted
    /// TLS on public/local server configurations if Tor is blocked or unreachable.
    func refreshBTCPrice(force: Bool = false) async {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard serverConfig.network == .mainnet,
              !isWipingWallet,
              backgroundEnteredAt == nil
        else { return }

        let targetCurrency = fiatCurrency

        if !force {
            let now = Date()
            if let lastFetchAt = lastBTCPriceFetchAtByCurrency[targetCurrency] {
                let age = now.timeIntervalSince(lastFetchAt)
                if age >= -60 && age < BitcoinPriceQuote.refreshIntervalSeconds {
                    return
                }
            } else if let existing = btcPriceQuotesByCurrency[targetCurrency], existing.isFresh(now: now) {
                return
            }
        }

        if let existing = priceRefreshTask {
            if existing.currency == targetCurrency {
                await existing.task.value
                return
            }
            existing.task.cancel()
            priceRefreshTask = nil
        }

        let targetConfig = serverConfig
        let mustStayOnTor = targetConfig.isOnionServer

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isRefreshingBTCPrice = true
            defer {
                self.isRefreshingBTCPrice = false
                if self.priceRefreshTask?.currency == targetCurrency {
                    self.priceRefreshTask = nil
                }
            }

            if let resumeTask = self.activeTorForegroundResumeTask {
                await resumeTask.value
            }

            guard !Task.isCancelled,
                  self.serverConfig.network == .mainnet,
                  self.fiatCurrency == targetCurrency,
                  !self.isWipingWallet,
                  self.backgroundEnteredAt == nil
            else {
                return
            }

            if mustStayOnTor && !self.torManager.isEmbeddedDaemonAvailable {
                return
            }

            let proxySettings: TorProxySettings
            if self.torManager.isEmbeddedDaemonAvailable {
                // Price lookups always target external HTTPS price endpoints, even if the user's wallet
                // sync server is a local loopback node. Construct a non-loopback config so
                // `resolvedServerConfiguration` routes over Tor rather than treating it as loopback.
                let externalConfig = ServerConfiguration(network: .mainnet)
                let priceOperation: TorRoutingPolicy.Operation = mustStayOnTor ? .broadcast : .priceQuote
                do {
                    let resolved = try await self.resolvedServerConfiguration(
                        for: externalConfig,
                        operation: priceOperation,
                        torWaitBudgetSeconds: Self.torFeeAndPriceWaitBudgetSeconds,
                        ignoreFallbackCooldown: mustStayOnTor
                    )
                    if resolved.torProxy.isEnabled, resolved.torProxy.httpTunnelPort != nil {
                        proxySettings = resolved.torProxy
                    } else if mustStayOnTor {
                        // Fail closed: never leak clearnet price requests for `.onion` servers.
                        self.btcPriceConsecutiveFailures = min(self.btcPriceConsecutiveFailures + 1, 10)
                        return
                    } else {
                        proxySettings = TorProxySettings()
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if mustStayOnTor {
                        self.btcPriceConsecutiveFailures = min(self.btcPriceConsecutiveFailures + 1, 10)
                        return
                    }
                    proxySettings = TorProxySettings()
                }
            } else {
                proxySettings = TorProxySettings()
            }

            guard !Task.isCancelled,
                  self.serverConfig.network == .mainnet,
                  self.fiatCurrency == targetCurrency,
                  !self.isWipingWallet,
                  self.backgroundEnteredAt == nil
            else {
                return
            }

            let quote: BitcoinPriceQuote?
            let usedTor: Bool
            if proxySettings.isEnabled {
                do {
                    if let torQuote = try await self.engine.fetchBTCPriceQuote(
                        currency: targetCurrency,
                        torProxy: proxySettings
                    ) {
                        quote = torQuote
                        usedTor = true
                    } else {
                        quote = nil
                        usedTor = false
                    }
                } catch is CancellationError {
                    return
                } catch is BDKWalletEngine.TorHTTPProxyUnavailableOnOSError {
                    // OS version lacks URLSession `ProxyConfiguration` (macOS < 14 / iOS < 17):
                    // do not penalize Tor SOCKS5 traffic with a global fallback cooldown.
                    let requiresTorNow = mustStayOnTor || self.serverConfig.isOnionServer
                    guard !Task.isCancelled,
                          !requiresTorNow,
                          self.serverConfig.network == .mainnet,
                          self.fiatCurrency == targetCurrency,
                          !self.isWipingWallet,
                          self.backgroundEnteredAt == nil
                    else {
                        return
                    }
                    quote = try? await self.engine.fetchBTCPriceQuote(
                        currency: targetCurrency,
                        torProxy: TorProxySettings()
                    )
                    usedTor = false
                } catch let error where Self.isRecoverableTorFailure(error) {
                    guard !Task.isCancelled, self.backgroundEnteredAt == nil else {
                        return
                    }
                    // Only trigger global Tor fallback/restart if local HTTPTunnelPort itself is dead;
                    // a slow/blocked upstream Kraken/mempool exit falls back locally for this quote only.
                    if await self.isEmbeddedTorHTTPProxyDead(proxySettings) {
                        self.recordTorTransportFallback()
                    }
                    let requiresTorNow = mustStayOnTor || self.serverConfig.isOnionServer
                    guard !Task.isCancelled,
                          !requiresTorNow,
                          self.serverConfig.network == .mainnet,
                          self.fiatCurrency == targetCurrency,
                          !self.isWipingWallet,
                          self.backgroundEnteredAt == nil
                    else {
                        return
                    }
                    quote = try? await self.engine.fetchBTCPriceQuote(
                        currency: targetCurrency,
                        torProxy: TorProxySettings()
                    )
                    usedTor = false
                } catch {
                    quote = nil
                    usedTor = false
                }
            } else {
                guard !mustStayOnTor, !self.serverConfig.isOnionServer else {
                    return
                }
                quote = try? await self.engine.fetchBTCPriceQuote(
                    currency: targetCurrency,
                    torProxy: TorProxySettings()
                )
                usedTor = false
            }

            guard !Task.isCancelled,
                  self.serverConfig.network == .mainnet,
                  self.fiatCurrency == targetCurrency,
                  !self.isWipingWallet,
                  self.backgroundEnteredAt == nil
            else {
                return
            }

            if let quote, quote.currency == targetCurrency {
                if usedTor {
                    self.updateTorRoutingPolicy { $0.recordTorSuccess() }
                }
                self.btcPriceConsecutiveFailures = 0
                self.lastBTCPriceFetchAtByCurrency[targetCurrency] = quote.fetchedAt

                let shouldPublishUpdate: Bool
                if let existing = self.btcPriceQuotesByCurrency[targetCurrency] {
                    let priceChanged = existing.pricePerBTC != quote.pricePerBTC
                    let sourceChanged = existing.source != quote.source
                    let timestampRefreshDue = quote.fetchedAt.timeIntervalSince(existing.fetchedAt)
                        >= Self.btcPriceQuoteTimestampRefreshSeconds
                    shouldPublishUpdate = priceChanged || sourceChanged || timestampRefreshDue
                } else {
                    shouldPublishUpdate = true
                }

                if shouldPublishUpdate {
                    var updated = self.btcPriceQuotesByCurrency
                    updated[targetCurrency] = quote
                    self.btcPriceQuotesByCurrency = updated
                }

                let shouldPersistToDisk: Bool
                if let lastPersisted = self.lastPersistedBTCPriceQuoteAtByCurrency[targetCurrency] {
                    shouldPersistToDisk = quote.fetchedAt.timeIntervalSince(lastPersisted)
                        >= Self.btcPriceQuoteDiskPersistIntervalSeconds
                } else {
                    shouldPersistToDisk = true
                }
                if shouldPersistToDisk {
                    self.lastPersistedBTCPriceQuoteAtByCurrency[targetCurrency] = quote.fetchedAt
                    var toPersist = self.btcPriceQuotesByCurrency
                    toPersist[targetCurrency] = quote
                    Self.persistCachedBTCPriceQuotes(toPersist)
                }
            } else {
                self.btcPriceConsecutiveFailures = min(self.btcPriceConsecutiveFailures + 1, 10)
            }
        }
        priceRefreshTask = (currency: targetCurrency, task: task)
        await task.value
    }

    private func flushPendingBTCPriceQuoteCacheIfNeeded() {
        var needsPersist = false
        for (currency, quote) in btcPriceQuotesByCurrency {
            if let lastPersisted = lastPersistedBTCPriceQuoteAtByCurrency[currency],
               quote.fetchedAt <= lastPersisted
            {
                continue
            }
            lastPersistedBTCPriceQuoteAtByCurrency[currency] = quote.fetchedAt
            needsPersist = true
        }
        guard needsPersist, !btcPriceQuotesByCurrency.isEmpty else { return }
        Self.persistCachedBTCPriceQuotes(btcPriceQuotesByCurrency)
    }

    private func cancelPriceRefresh() {
        priceRefreshTask?.task.cancel()
        priceRefreshTask = nil
        isRefreshingBTCPrice = false
        for entry in priceHistoryTasks.values {
            entry.task.cancel()
        }
        priceHistoryTasks.removeAll()
        setIfChanged(\.isLoadingPriceHistory, to: false)
    }

    private func updatePriceHistoryLoadingState() {
        let key = PriceHistoryTaskKey(currency: fiatCurrency, timeframe: selectedPriceTimeframe)
        setIfChanged(\.isLoadingPriceHistory, to: priceHistoryTasks[key] != nil)
    }

    /// Switches the active historical price chart timeframe, immediately showing any valid cached
    /// series for the active `fiatCurrency` and triggering a background refresh when stale or missing on Mainnet.
    func selectPriceTimeframe(_ timeframe: BitcoinPriceTimeframe) {
        let changed = selectedPriceTimeframe != timeframe
        setIfChanged(\.selectedPriceTimeframe, to: timeframe)
        if activeBTCPriceHistory != nil || changed {
            setIfChanged(\.priceHistoryError, to: nil)
        }
        updatePriceHistoryLoadingState()

        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard serverConfig.network == .mainnet, !isWipingWallet else { return }

        Task { [weak self] in
            await self?.refreshBTCPriceHistory(for: timeframe, force: false)
        }
    }

    /// Refreshes historical BTC/fiat prices for `timeframe` (defaults to `selectedPriceTimeframe`)
    /// in the active `fiatCurrency` on Bitcoin Mainnet.
    ///
    /// Routes through built-in Tor's loopback HTTP tunnel by default when embedded Tor is available.
    /// Fails closed for `.onion` server configurations and gracefully falls back to direct encrypted
    /// TLS on public/local server configurations if Tor is blocked or unreachable.
    func refreshBTCPriceHistory(
        for timeframe: BitcoinPriceTimeframe? = nil,
        force: Bool = false
    ) async {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard serverConfig.network == .mainnet,
              !isWipingWallet
        else { return }

        let targetCurrency = fiatCurrency
        let targetTimeframe = timeframe ?? selectedPriceTimeframe
        let taskKey = PriceHistoryTaskKey(currency: targetCurrency, timeframe: targetTimeframe)

        if !force,
           let existing = btcPriceHistoriesByCurrency[targetCurrency]?[targetTimeframe],
           existing.currency == targetCurrency,
           existing.isFresh()
        {
            if targetCurrency == fiatCurrency && targetTimeframe == selectedPriceTimeframe {
                setIfChanged(\.priceHistoryError, to: nil)
            }
            return
        }

        if let existing = priceHistoryTasks[taskKey] {
            await existing.task.value
            return
        }

        let targetConfig = serverConfig
        let mustStayOnTor = targetConfig.isOnionServer
        let taskToken = UUID()

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.priceHistoryTasks[taskKey]?.token == taskToken {
                    self.priceHistoryTasks.removeValue(forKey: taskKey)
                }
                self.updatePriceHistoryLoadingState()
            }

            if targetCurrency == self.fiatCurrency && targetTimeframe == self.selectedPriceTimeframe {
                self.setIfChanged(\.priceHistoryError, to: nil)
            }

            if mustStayOnTor && !self.torManager.isEmbeddedDaemonAvailable {
                if targetCurrency == self.fiatCurrency
                    && targetTimeframe == self.selectedPriceTimeframe
                    && self.activeBTCPriceHistory == nil
                {
                    self.setIfChanged(\.priceHistoryError, to: "Couldn't load price history over Tor.")
                }
                return
            }

            let proxySettings: TorProxySettings
            if self.torManager.isEmbeddedDaemonAvailable {
                // Historical price lookups always target external HTTPS APIs, even when syncing
                // against a local loopback node. Construct a non-loopback config so
                // `resolvedServerConfiguration` routes over Tor rather than treating it as loopback.
                let externalConfig = ServerConfiguration(network: .mainnet)
                let priceOperation: TorRoutingPolicy.Operation = mustStayOnTor ? .broadcast : .priceQuote
                do {
                    let resolved = try await self.resolvedServerConfiguration(
                        for: externalConfig,
                        operation: priceOperation,
                        torWaitBudgetSeconds: Self.torFeeAndPriceWaitBudgetSeconds,
                        ignoreFallbackCooldown: mustStayOnTor
                    )
                    if resolved.torProxy.isEnabled, resolved.torProxy.httpTunnelPort != nil {
                        proxySettings = resolved.torProxy
                    } else if mustStayOnTor {
                        if targetCurrency == self.fiatCurrency
                            && targetTimeframe == self.selectedPriceTimeframe
                            && self.activeBTCPriceHistory == nil
                        {
                            self.setIfChanged(\.priceHistoryError, to: "Couldn't load price history over Tor.")
                        }
                        return
                    } else {
                        proxySettings = TorProxySettings()
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if mustStayOnTor {
                        if targetCurrency == self.fiatCurrency
                            && targetTimeframe == self.selectedPriceTimeframe
                            && self.activeBTCPriceHistory == nil
                        {
                            self.setIfChanged(\.priceHistoryError, to: "Couldn't load price history over Tor.")
                        }
                        return
                    }
                    proxySettings = TorProxySettings()
                }
            } else {
                proxySettings = TorProxySettings()
            }

            guard !Task.isCancelled,
                  self.serverConfig.network == .mainnet,
                  self.fiatCurrency == targetCurrency,
                  !self.isWipingWallet,
                  self.backgroundEnteredAt == nil
            else {
                return
            }

            let fetchResult: BDKWalletEngine.BTCPriceHistoryFetchResult?
            let usedTor: Bool
            if proxySettings.isEnabled {
                do {
                    if let torResult = try await self.engine.fetchBTCPriceHistory(
                        for: targetTimeframe,
                        currency: targetCurrency,
                        torProxy: proxySettings
                    ) {
                        fetchResult = torResult
                        usedTor = true
                    } else {
                        fetchResult = nil
                        usedTor = false
                    }
                } catch is CancellationError {
                    return
                } catch is BDKWalletEngine.TorHTTPProxyUnavailableOnOSError {
                    // OS version lacks URLSession `ProxyConfiguration` (macOS < 14 / iOS < 17):
                    // skip global Tor SOCKS5 cooldown while still failing closed for `.onion`.
                    let requiresTorNow = mustStayOnTor || self.serverConfig.isOnionServer
                    guard !Task.isCancelled,
                          !requiresTorNow,
                          self.serverConfig.network == .mainnet,
                          self.fiatCurrency == targetCurrency,
                          !self.isWipingWallet,
                          self.backgroundEnteredAt == nil
                    else {
                        if requiresTorNow
                            && targetCurrency == self.fiatCurrency
                            && targetTimeframe == self.selectedPriceTimeframe
                            && self.activeBTCPriceHistory == nil
                        {
                            self.setIfChanged(\.priceHistoryError, to: "Couldn't load price history over Tor.")
                        }
                        return
                    }
                    fetchResult = try? await self.engine.fetchBTCPriceHistory(
                        for: targetTimeframe,
                        currency: targetCurrency,
                        torProxy: TorProxySettings()
                    )
                    usedTor = false
                } catch let error where Self.isRecoverableTorFailure(error) {
                    guard !Task.isCancelled, self.backgroundEnteredAt == nil else {
                        return
                    }
                    // Only trigger global Tor fallback/restart if local HTTPTunnelPort itself is dead;
                    // a slow/blocked upstream Kraken/mempool exit falls back locally for this chart fetch only.
                    if await self.isEmbeddedTorHTTPProxyDead(proxySettings) {
                        self.recordTorTransportFallback()
                    }
                    let requiresTorNow = mustStayOnTor || self.serverConfig.isOnionServer
                    guard !Task.isCancelled,
                          !requiresTorNow,
                          self.serverConfig.network == .mainnet,
                          self.fiatCurrency == targetCurrency,
                          !self.isWipingWallet,
                          self.backgroundEnteredAt == nil
                    else {
                        if requiresTorNow
                            && targetCurrency == self.fiatCurrency
                            && targetTimeframe == self.selectedPriceTimeframe
                            && self.activeBTCPriceHistory == nil
                        {
                            self.setIfChanged(\.priceHistoryError, to: "Couldn't load price history over Tor.")
                        }
                        return
                    }
                    fetchResult = try? await self.engine.fetchBTCPriceHistory(
                        for: targetTimeframe,
                        currency: targetCurrency,
                        torProxy: TorProxySettings()
                    )
                    usedTor = false
                } catch {
                    fetchResult = nil
                    usedTor = false
                }
            } else {
                guard !mustStayOnTor, !self.serverConfig.isOnionServer else {
                    if targetCurrency == self.fiatCurrency
                        && targetTimeframe == self.selectedPriceTimeframe
                        && self.activeBTCPriceHistory == nil
                    {
                        self.setIfChanged(\.priceHistoryError, to: "Couldn't load price history over Tor.")
                    }
                    return
                }
                fetchResult = try? await self.engine.fetchBTCPriceHistory(
                    for: targetTimeframe,
                    currency: targetCurrency,
                    torProxy: TorProxySettings()
                )
                usedTor = false
            }

            guard !Task.isCancelled,
                  self.serverConfig.network == .mainnet,
                  self.fiatCurrency == targetCurrency,
                  !self.isWipingWallet,
                  self.backgroundEnteredAt == nil
            else {
                return
            }

            if let fetchResult, fetchResult.primary.currency == targetCurrency {
                if usedTor {
                    self.updateTorRoutingPolicy { $0.recordTorSuccess() }
                }
                var allByCurrency = self.btcPriceHistoriesByCurrency
                var currencyHistories = allByCurrency[targetCurrency] ?? [:]
                currencyHistories[targetTimeframe] = fetchResult.primary
                for (siblingTimeframe, siblingHistory) in fetchResult.siblingHistories
                    where siblingTimeframe != targetTimeframe && siblingHistory.currency == targetCurrency
                {
                    if let existing = currencyHistories[siblingTimeframe], existing.isFresh() {
                        continue
                    }
                    currencyHistories[siblingTimeframe] = siblingHistory
                }
                allByCurrency[targetCurrency] = currencyHistories
                self.btcPriceHistoriesByCurrency = allByCurrency
                if targetCurrency == self.fiatCurrency && targetTimeframe == self.selectedPriceTimeframe {
                    self.setIfChanged(\.priceHistoryError, to: nil)
                }
                Self.persistCachedBTCPriceHistories(allByCurrency)
            } else if targetCurrency == self.fiatCurrency
                && targetTimeframe == self.selectedPriceTimeframe
                && self.activeBTCPriceHistory == nil
            {
                let message = mustStayOnTor
                    ? "Couldn't load price history over Tor."
                    : "Couldn't load price history. Check your connection and try again."
                self.setIfChanged(\.priceHistoryError, to: message)
            }
        }
        priceHistoryTasks[taskKey] = (token: taskToken, task: task)
        updatePriceHistoryLoadingState()
        await task.value
    }

    // MARK: - Receive & Addresses

    /// Ensures the full revealed-address list is derived and populated in `addresses` for the
    /// active wallet session. Deduplicates concurrent callers and skips work if a sync snapshot
    /// has already populated `addresses`.
    func ensureAddressesLoaded() async {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard hasWallet, !isWipingWallet, !isActivatingWallet, !isSwitchingWallet else { return }
        let addressGeneration = addressSessionGeneration
        if let existingTask = pendingAddressLoadTask,
           pendingAddressLoadGeneration == addressGeneration {
            await existingTask.value
            return
        }
        if addressesLoadedForAddressGeneration == addressGeneration {
            return
        }

        let loadTask = startAddressLoad(forAddressGeneration: addressGeneration, forceRefresh: false)
        await loadTask.value
    }

    /// Refreshes the full revealed-address list asynchronously after a sync completes so
    /// `HomeView` exits syncing state immediately without waiting on 200+ secp256k1 derivations.
    ///
    /// Runs at `.userInitiated` priority and registers `pendingAddressLoadTask` synchronously so
    /// immediate callers (`generateNextReceiveAddress()`, `WalletAddressesView`) share the in-flight
    /// refresh without priority inversion, and preserves `.loaded` state when addresses are already
    /// populated so background polls never flicker the UI.
    private func refreshAddressesInBackground(forAddressGeneration addressGeneration: UInt64) {
        guard addressGeneration == addressSessionGeneration,
              hasWallet,
              !isWipingWallet,
              !isActivatingWallet,
              !isSwitchingWallet
        else { return }
        deferredAddressScheduleTask?.cancel()
        deferredAddressScheduleTask = nil
        pendingAddressLoadTask?.cancel()
        pendingAddressLoadTask = nil
        pendingAddressLoadGeneration = nil
        pendingAddressLoadToken = nil
        addressesLoadedForAddressGeneration = nil
        _ = startAddressLoad(forAddressGeneration: addressGeneration, forceRefresh: true)
    }

    @discardableResult
    private func startAddressLoad(
        forAddressGeneration addressGeneration: UInt64,
        forceRefresh: Bool
    ) -> Task<Void, Never> {
        let loadToken = UUID()
        let preserveExistingLoadedState = forceRefresh && addressLoadState == .loaded && !addresses.isEmpty
        if !preserveExistingLoadedState && addressLoadState != .loading {
            addressLoadState = .loading
        }

        let loadTask = Task(priority: .userInitiated) { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.pendingAddressLoadToken == loadToken {
                    if self.addressLoadState == .loading {
                        self.addressLoadState = self.addressesLoadedForAddressGeneration == addressGeneration
                            ? .loaded
                            : .failed
                    }
                    self.pendingAddressLoadTask = nil
                    self.pendingAddressLoadGeneration = nil
                    self.pendingAddressLoadToken = nil
                }
            }
            do {
                let loaded = try await self.engine.loadAddresses()
                guard !Task.isCancelled,
                      self.pendingAddressLoadToken == loadToken,
                      addressGeneration == self.addressSessionGeneration,
                      self.hasWallet,
                      !self.isWipingWallet
                else {
                    return
                }
                if forceRefresh || self.addressesLoadedForAddressGeneration != addressGeneration {
                    if self.addresses != loaded {
                        self.addresses = loaded
                    }
                    self.addressesLoadedForAddressGeneration = addressGeneration
                    if self.addressLoadState != .loaded {
                        self.addressLoadState = .loaded
                    }
                    if let preferred = self.preferredUnusedReceiveAddress,
                       !loaded.contains(where: {
                           $0.chain == .receive && $0.address == preferred && $0.isRevealed && !$0.isUsed
                       }) {
                        self.preferredUnusedReceiveAddress = nil
                        if let fallbackUnused = loaded.last(where: { $0.chain == .receive && $0.isRevealed && !$0.isUsed }) {
                            if self.receiveAddress != fallbackUnused.address { self.receiveAddress = fallbackUnused.address }
                            if self.receiveAddressIndex != fallbackUnused.index { self.receiveAddressIndex = fallbackUnused.index }
                        }
                    }
                }
            } catch {
                if self.pendingAddressLoadToken == loadToken,
                   addressGeneration == self.addressSessionGeneration,
                   !preserveExistingLoadedState,
                   self.addressesLoadedForAddressGeneration != addressGeneration {
                    self.addressLoadState = .failed
                }
            }
        }
        pendingAddressLoadGeneration = addressGeneration
        pendingAddressLoadToken = loadToken
        pendingAddressLoadTask = loadTask
        return loadTask
    }

    private func scheduleDeferredAddressLoad(forAddressGeneration addressGeneration: UInt64) {
        deferredAddressScheduleTask?.cancel()
        // Brief yield so the launch/switch sync kicks off network I/O on the engine actor first,
        // then populate `addresses` in the background (crucial when offline or sync is slow).
        deferredAddressScheduleTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self else { return }
            guard addressGeneration == self.addressSessionGeneration,
                  self.addressesLoadedForAddressGeneration != addressGeneration
            else {
                return
            }
            await self.ensureAddressesLoaded()
        }
    }

    private func cancelPendingDeferredAddressTasks() {
        deferredAddressScheduleTask?.cancel()
        deferredAddressScheduleTask = nil
        pendingAddressLoadTask?.cancel()
        pendingAddressLoadTask = nil
        pendingAddressLoadGeneration = nil
        pendingAddressLoadToken = nil
        if addressLoadState == .loading {
            addressLoadState = addressesLoadedForAddressGeneration == addressSessionGeneration
                ? .loaded
                : .notLoaded
        }
    }

    private func resetDeferredAddressState(clearAddresses: Bool) {
        deferredAddressScheduleTask?.cancel()
        deferredAddressScheduleTask = nil
        pendingAddressLoadTask?.cancel()
        pendingAddressLoadTask = nil
        pendingAddressLoadGeneration = nil
        pendingAddressLoadToken = nil
        addressesLoadedForAddressGeneration = nil
        setIfChanged(\.addressLoadState, to: .notLoaded)
        if clearAddresses {
            preferredUnusedReceiveAddress = nil
            setIfChanged(\.addresses, to: [])
        }
    }

    /// Reveals a new receive address up to `receiveGapLimit` (20) consecutive unused addresses.
    /// Once at the gap limit, cycles through existing unused addresses instead of deriving past the limit.
    /// Fails closed if existing addresses cannot be loaded so the 20-address gap limit is never bypassed.
    /// Returns `true` if a new address was derived, or `false` if cycled at the limit or failed.
    @discardableResult
    func generateNextReceiveAddress() async -> Bool {
        guard hasWallet,
              !isImportedKeyWallet,
              !isWipingWallet,
              !isSwitchingWallet,
              !isActivatingWallet,
              !isBroadcasting,
              !isGeneratingReceiveAddress
        else {
            return false
        }
        setIfChanged(\.receiveAddressError, to: nil)
        setIfChanged(\.isGeneratingReceiveAddress, to: true)
        defer { setIfChanged(\.isGeneratingReceiveAddress, to: false) }

        let startIdentityGeneration = walletIdentityGeneration
        await ensureAddressesLoaded()
        guard startIdentityGeneration == walletIdentityGeneration,
              hasWallet,
              !isImportedKeyWallet,
              !isWipingWallet,
              !isSwitchingWallet,
              !isActivatingWallet,
              !isBroadcasting
        else {
            return false
        }
        guard addressLoadState == .loaded else {
            let message = "Couldn't load your existing addresses to verify the gap limit. Try again in a moment."
            receiveAddressError = message
            errorBanner = message
            return false
        }
        if consecutiveUnusedReceiveCount >= receiveGapLimit,
           let cycled = WalletAddressBook.nextCycledUnusedAddress(
               addresses,
               chain: .receive,
               after: receiveAddressIndex
           ) {
            preferredUnusedReceiveAddress = cycled.address
            setIfChanged(\.receiveAddress, to: cycled.address)
            setIfChanged(\.receiveAddressIndex, to: cycled.index)
            return false
        }

        let addressGeneration = addressSessionGeneration
        do {
            let (address, index) = try await engine.revealFreshReceiveAddress()
            guard startIdentityGeneration == walletIdentityGeneration,
                  hasWallet
            else {
                return false
            }
            preferredUnusedReceiveAddress = nil
            setIfChanged(\.receiveAddress, to: address)
            setIfChanged(\.receiveAddressIndex, to: index)
            if let snapshot = try? await engine.currentSnapshot(),
               startIdentityGeneration == walletIdentityGeneration,
               hasWallet,
               snapshot.network == serverConfig.network {
                if let snapshotAddresses = snapshot.addresses {
                    setIfChanged(\.addresses, to: snapshotAddresses)
                    if addressGeneration == addressSessionGeneration {
                        addressesLoadedForAddressGeneration = addressGeneration
                        setIfChanged(\.addressLoadState, to: .loaded)
                    }
                }
            }
            return true
        } catch {
            guard startIdentityGeneration == walletIdentityGeneration,
                  hasWallet
            else {
                return false
            }
            let message = UserFacingError.message(for: error)
            receiveAddressError = message
            errorBanner = message
            return false
        }
    }

    // MARK: - Send

    /// Constructs an unsigned transaction preview for the user to review before biometric
    /// authorization and signing. Fails closed for watch-only wallets or stale sync states.
    func prepareSend(
        recipientAddress: String,
        amountSatoshis: UInt64?,
        isDrainMax: Bool,
        feeRateSatPerVb: UInt64,
        coinSelection: CoinSelectionMode = .automatic(policy: .confirmedOnly)
    ) async throws -> PreparedSendPreview {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet || isBroadcasting {
            throw WalletManagementError.busy
        }
        if sendBlockedUntilRefresh {
            throw WalletEngineError.sendBlockedUntilRefresh
        }
        if isBalanceProvisionalForSend {
            throw WalletManagementError.balanceSyncInProgress(isSyncing: isSyncing || isAwaitingInitialSync)
        }
        let expectedWalletID = activeWalletID
        let expectedNetwork = serverConfig.network
        await ensureWalletLabelsLoaded()
        guard activeWalletID == expectedWalletID, serverConfig.network == expectedNetwork, hasWallet else {
            throw WalletEngineError.staleSession
        }
        return try await engine.prepareSend(
            recipientAddress: recipientAddress,
            amountSatoshis: amountSatoshis,
            isDrainMax: isDrainMax,
            feeRateSatPerVb: feeRateSatPerVb,
            coinSelection: coinSelection,
            frozenOutpoints: walletLabels.frozenOutpoints,
            walletID: activeWalletID
        )
    }

    /// Resolves broadcast configuration, failing closed over Tor when `allowDirectFallback == false`
    /// and built-in Tor is active for non-loopback public servers.
    ///
    /// Always ignores prior cold-start wait exhaustion and transport cooldowns so explicit user
    /// sends and "Retry over Tor" attempts actively recover and wait up to 25s for live circuits.
    private func resolvedBroadcastConfiguration(
        allowDirectFallback: Bool
    ) async throws -> ServerConfiguration {
        if allowDirectFallback
            || activeLocalCoreCredentials != nil
            || !torManager.isEmbeddedDaemonAvailable
            || serverConfig.isLoopbackServer
        {
            return directConfiguration(from: serverConfig)
        }

        var resolved = try await resolvedServerConfiguration(
            for: serverConfig,
            operation: .broadcast,
            torWaitBudgetSeconds: Self.torBroadcastWaitBudgetSeconds,
            ignoreFallbackCooldown: true
        )

        // If Tor reported `.ready`, run a fast loopback preflight check so a socket revoked
        // during iOS background suspension triggers immediate `DisableNetwork 1 -> 0` recovery
        // rather than failing straight into the BDK race.
        if resolved.torProxy.isEnabled {
            let socksReachable = (try? await TorProxyPreflight.verifyReachable(
                settings: resolved.torProxy,
                transport: .electrum,
                timeoutSeconds: 1.0
            )) != nil
            if !socksReachable {
                guard backgroundEnteredAt == nil else {
                    throw CancellationError()
                }
                await torManager.recoverCircuitsIfNeeded(forceRestart: true)
                try Task.checkCancellation()
                guard backgroundEnteredAt == nil else {
                    throw CancellationError()
                }
                let recoveredState = await torManager.currentState()
                try Task.checkCancellation()
                guard backgroundEnteredAt == nil else {
                    throw CancellationError()
                }
                if recoveredState != torDaemonState {
                    handleTorDaemonStateChange(recoveredState)
                }
                if case .ready(let socksPort, let httpTunnelPort) = recoveredState {
                    resolved = torConfiguration(from: serverConfig, socksPort: socksPort, httpTunnelPort: httpTunnelPort)
                } else {
                    resolved = directConfiguration(from: serverConfig)
                }
            }
        }

        if !resolved.torProxy.isEnabled {
            let liveState = await torManager.currentState()
            if liveState != torDaemonState {
                handleTorDaemonStateChange(liveState)
            }
            if case .ready(let socksPort, let httpTunnelPort) = liveState {
                resolved = torConfiguration(from: serverConfig, socksPort: socksPort, httpTunnelPort: httpTunnelPort)
            } else {
                let detail: String
                switch liveState {
                case .failed(let reason):
                    detail = reason
                case .starting(let progress, let summary):
                    detail = "Tor is still connecting (\(progress)% — \(summary))."
                case .idle, .ready:
                    detail = "Tor circuits are not ready yet."
                }
                throw WalletEngineError.torBroadcastUnavailable(detail: detail)
            }
        }
        return resolved
    }

    /// Signs and broadcasts a prepared payment, returning both the txid and the exact `BroadcastRoute`
    /// that carried the transaction.
    ///
    /// Enforces a store-level `isBroadcasting` lock, re-verifies wallet/session/lock invariants after
    /// awaiting Tor circuit readiness and immediately before loading signing keys from Keychain, and
    /// fails closed over Tor unless `allowDirectFallback` is explicitly `true`.
    func signAndBroadcast(
        preview: PreparedSendPreview,
        allowDirectFallback: Bool = false,
        canProceedBeforeSigning: (@MainActor @Sendable () -> Bool)? = nil
    ) async throws -> (txid: String, route: BroadcastRoute) {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        guard !isBroadcasting else {
            throw WalletEngineError.broadcastInProgress
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet {
            throw WalletManagementError.busy
        }
        guard let expectedWalletID = activeWalletID,
              let expectedAccount = activeWallet?.secretKeychainAccount
        else {
            throw WalletEngineError.staleSession
        }
        // Verify the reviewed preview belongs to the currently active wallet BEFORE touching Keychain.
        guard preview.walletID == expectedWalletID else {
            throw WalletEngineError.staleSession
        }
        let expectedNetwork = serverConfig.network
        await ensureWalletLabelsLoaded()
        guard activeWalletID == expectedWalletID, serverConfig.network == expectedNetwork, hasWallet else {
            throw WalletEngineError.staleSession
        }

        // Supersede and cancel any in-flight pre-broadcast sync before capturing `generation`
        // so a stale pre-broadcast sync can never finish later and clear `sendBlockedUntilRefresh`.
        invalidateSyncSession(clearProvisionalData: false)

        let generation = sessionGeneration
        let identityGeneration = walletIdentityGeneration
        let localCredentials = activeLocalCoreCredentials
        let storeRef = secretStore

        setIfChanged(\.isBroadcasting, to: true)
        var didSucceed = false
        defer {
            setIfChanged(\.isBroadcasting, to: false)
            if !didSucceed,
               hasUnindexedLocalBroadcasts,
               generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration,
               !isSyncing {
                schedulePostBroadcastFollowUpSyncIfNeeded(
                    generation: generation,
                    identityGeneration: identityGeneration
                )
            }
        }

        do {
            let resolvedConfig = try await resolvedBroadcastConfiguration(allowDirectFallback: allowDirectFallback)
            try Task.checkCancellation()
            guard generation == sessionGeneration,
                  identityGeneration == walletIdentityGeneration,
                  activeWalletID == expectedWalletID,
                  hasWallet,
                  !isWipingWallet,
                  canProceedBeforeSigning?() ?? true
            else {
                throw WalletEngineError.staleSession
            }

            let route: BroadcastRoute
            if localCredentials != nil || resolvedConfig.isLoopbackServer {
                route = .localNode
            } else if resolvedConfig.torProxy.isEnabled {
                route = .tor
            } else {
                route = .directTLS
            }

            let loadSigningSecret: @Sendable () async throws -> WalletSecret = { [weak self] in
                guard let strongSelf = self else {
                    throw WalletEngineError.staleSession
                }
                let allowed: Bool = await MainActor.run {
                    generation == strongSelf.sessionGeneration
                        && identityGeneration == strongSelf.walletIdentityGeneration
                        && strongSelf.activeWalletID == expectedWalletID
                        && strongSelf.hasWallet
                        && !strongSelf.isWipingWallet
                        && (canProceedBeforeSigning?() ?? true)
                }
                guard allowed else {
                    throw WalletEngineError.staleSession
                }
                return try await Task.detached(priority: .userInitiated) {
                    guard let secret = try storeRef.loadSecret(account: expectedAccount) else {
                        throw SecretStoreError.notFound
                    }
                    return secret
                }.value
            }

            let broadcastResult: BroadcastExecutionResult
            do {
                let includeUnusedSet = (preferredUnusedReceiveAddress != nil)
                broadcastResult = try await engine.signAndBroadcast(
                    preview: preview,
                    configuration: resolvedConfig,
                    localNodeCredentials: localCredentials,
                    includeUnusedReceiveAddresses: includeUnusedSet,
                    frozenOutpoints: walletLabels.frozenOutpoints,
                    loadSigningSecret: loadSigningSecret
                )
                lastPendingBroadcastRecipient = nil
                if !isWipingWallet {
                    markSavedAddressUsed(address: preview.recipientAddress, network: preview.network)
                }
                if resolvedConfig.torProxy.isEnabled {
                    updateTorRoutingPolicy { $0.recordTorSuccess() }
                }
            } catch let error where resolvedConfig.torProxy.isEnabled && Self.isRecoverableTorFailure(error) {
                recordTorTransportFallback()
                throw WalletEngineError.torBroadcastUnavailable(
                    detail: UserFacingError.message(for: error)
                )
            }

            didSucceed = true
            await handleBroadcastSucceeded(
                snapshot: broadcastResult.snapshot,
                expectedWalletID: expectedWalletID,
                generation: generation,
                identityGeneration: identityGeneration
            )
            return (broadcastResult.txid, route)
        } catch WalletEngineError.broadcastTorFailed(let detail) {
            recordTorTransportFallback()
            if generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration {
                lastPendingBroadcastRecipient = (address: preview.recipientAddress, network: preview.network)
                sendBlockedUntilRefresh = true
            }
            throw WalletEngineError.broadcastTorFailed(detail)
        } catch WalletEngineError.broadcastFailed(let detail) {
            if generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration {
                lastPendingBroadcastRecipient = (address: preview.recipientAddress, network: preview.network)
                sendBlockedUntilRefresh = true
            }
            throw WalletEngineError.broadcastFailed(detail)
        }
    }

    func rebroadcastLastSignedTransaction(
        allowDirectFallback: Bool = false,
        canProceedBeforeSigning: (@MainActor @Sendable () -> Bool)? = nil
    ) async throws -> (txid: String, route: BroadcastRoute) {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        guard !isBroadcasting else {
            throw WalletEngineError.broadcastInProgress
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet {
            throw WalletManagementError.busy
        }
        guard let expectedWalletID = activeWalletID else {
            throw WalletEngineError.staleSession
        }

        // Supersede any in-flight pre-broadcast sync before capturing `generation` so it
        // cannot clear `sendBlockedUntilRefresh` with stale UTXOs.
        invalidateSyncSession(clearProvisionalData: false)

        let generation = sessionGeneration
        let identityGeneration = walletIdentityGeneration
        let localCredentials = activeLocalCoreCredentials

        setIfChanged(\.isBroadcasting, to: true)
        var didSucceed = false
        defer {
            setIfChanged(\.isBroadcasting, to: false)
            if !didSucceed,
               hasUnindexedLocalBroadcasts,
               generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration,
               !isSyncing {
                schedulePostBroadcastFollowUpSyncIfNeeded(
                    generation: generation,
                    identityGeneration: identityGeneration
                )
            }
        }

        do {
            let resolvedConfig = try await resolvedBroadcastConfiguration(allowDirectFallback: allowDirectFallback)
            try Task.checkCancellation()
            guard generation == sessionGeneration,
                  identityGeneration == walletIdentityGeneration,
                  activeWalletID == expectedWalletID,
                  hasWallet,
                  !isWipingWallet,
                  canProceedBeforeSigning?() ?? true
            else {
                throw WalletEngineError.staleSession
            }

            let route: BroadcastRoute
            if localCredentials != nil || resolvedConfig.isLoopbackServer {
                route = .localNode
            } else if resolvedConfig.torProxy.isEnabled {
                route = .tor
            } else {
                route = .directTLS
            }

            let broadcastResult: BroadcastExecutionResult
            do {
                let includeUnusedSet = (preferredUnusedReceiveAddress != nil)
                broadcastResult = try await engine.rebroadcastLastSignedTransaction(
                    configuration: resolvedConfig,
                    localNodeCredentials: localCredentials,
                    includeUnusedReceiveAddresses: includeUnusedSet
                )
                if let pendingRecipient = lastPendingBroadcastRecipient {
                    lastPendingBroadcastRecipient = nil
                    if !isWipingWallet {
                        markSavedAddressUsed(address: pendingRecipient.address, network: pendingRecipient.network)
                    }
                }
                if resolvedConfig.torProxy.isEnabled {
                    updateTorRoutingPolicy { $0.recordTorSuccess() }
                }
            } catch let error where resolvedConfig.torProxy.isEnabled && Self.isRecoverableTorFailure(error) {
                recordTorTransportFallback()
                throw WalletEngineError.torBroadcastUnavailable(
                    detail: UserFacingError.message(for: error)
                )
            }

            didSucceed = true
            await handleBroadcastSucceeded(
                snapshot: broadcastResult.snapshot,
                expectedWalletID: expectedWalletID,
                generation: generation,
                identityGeneration: identityGeneration
            )
            return (broadcastResult.txid, route)
        } catch WalletEngineError.broadcastTorFailed(let detail) {
            recordTorTransportFallback()
            if generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration {
                sendBlockedUntilRefresh = true
            }
            throw WalletEngineError.broadcastTorFailed(detail)
        } catch WalletEngineError.broadcastFailed(let detail) {
            if generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration {
                sendBlockedUntilRefresh = true
            }
            throw WalletEngineError.broadcastFailed(detail)
        }
    }

    // MARK: - RBF (Bump Fee & Attempt to Cancel) & CPFP (Accelerate Incoming)

    /// Inspects an unconfirmed outgoing transaction and returns BIP-125 minimum fees and funding metadata.
    func inspectRBFContext(txid: String) async throws -> RBFTransactionContext {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet {
            throw WalletManagementError.busy
        }
        await ensureWalletLabelsLoaded()
        return try await engine.inspectRBFContext(
            txid: txid,
            frozenOutpoints: walletLabels.frozenOutpoints
        )
    }

    /// Prepares an unsigned BIP-125 RBF Bump Fee replacement PSBT for review before biometric auth.
    func prepareFeeBump(
        originalTxid: String,
        feeRateSatPerVb: UInt64
    ) async throws -> PreparedAccelerationPreview {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet || isBroadcasting {
            throw WalletManagementError.busy
        }
        if sendBlockedUntilRefresh {
            throw WalletEngineError.sendBlockedUntilRefresh
        }
        if isBalanceProvisionalForSend {
            throw WalletManagementError.balanceSyncInProgress(isSyncing: isSyncing || isAwaitingInitialSync)
        }
        let expectedWalletID = activeWalletID
        let expectedNetwork = serverConfig.network
        await ensureWalletLabelsLoaded()
        guard activeWalletID == expectedWalletID, serverConfig.network == expectedNetwork, hasWallet else {
            throw WalletEngineError.staleSession
        }
        return try await engine.prepareFeeBump(
            originalTxid: originalTxid,
            feeRateSatPerVb: feeRateSatPerVb,
            frozenOutpoints: walletLabels.frozenOutpoints,
            walletID: activeWalletID
        )
    }

    /// Prepares an unsigned BIP-125 RBF Attempt to Cancel PSBT spending all original inputs back to
    /// a fresh address owned by this wallet (100% `isMine` outputs).
    func prepareCancelTransaction(
        originalTxid: String,
        feeRateSatPerVb: UInt64
    ) async throws -> PreparedAccelerationPreview {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        guard !isImportedKeyWallet else {
            throw WalletEngineError.singleKeyCannotSelfSweep
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet || isBroadcasting {
            throw WalletManagementError.busy
        }
        if sendBlockedUntilRefresh {
            throw WalletEngineError.sendBlockedUntilRefresh
        }
        if isBalanceProvisionalForSend {
            throw WalletManagementError.balanceSyncInProgress(isSyncing: isSyncing || isAwaitingInitialSync)
        }
        return try await engine.prepareCancelTransaction(
            originalTxid: originalTxid,
            feeRateSatPerVb: feeRateSatPerVb,
            walletID: activeWalletID
        )
    }

    /// Resolves an unconfirmed incoming parent transaction's exact fee and vsize, fetching on demand
    /// over the active Tor/server transport (or local Bitcoin Core node) if missing locally.
    func resolveParentFeeInfo(parentTxid: String) async throws -> ParentTransactionFeeInfo {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        guard !isImportedKeyWallet else {
            throw WalletEngineError.singleKeyCannotSelfSweep
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet {
            throw WalletManagementError.busy
        }

        let localCredentials = activeLocalCoreCredentials
        if let localCredentials {
            return try await engine.resolveParentFeeInfo(
                parentTxid: parentTxid,
                configuration: directConfiguration(from: serverConfig),
                localNodeCredentials: localCredentials
            )
        }

        let baseConfig = serverConfig
        let resolvedConfig = try await resolvedServerConfiguration(
            for: baseConfig,
            operation: .sync,
            torWaitBudgetSeconds: Self.torSyncWaitBudgetSeconds
        )
        do {
            let info = try await engine.resolveParentFeeInfo(
                parentTxid: parentTxid,
                configuration: resolvedConfig,
                localNodeCredentials: nil
            )
            if resolvedConfig.torProxy.isEnabled {
                updateTorRoutingPolicy { $0.recordTorSuccess() }
            }
            return info
        } catch let error where resolvedConfig.torProxy.isEnabled
            && !baseConfig.isOnionServer
            && backgroundEnteredAt == nil
            && Self.isRecoverableTorFailure(error)
        {
            recordTorTransportFallback()
            let directConfig = directConfiguration(from: baseConfig)
            return try await engine.resolveParentFeeInfo(
                parentTxid: parentTxid,
                configuration: directConfig,
                localNodeCredentials: nil
            )
        }
    }

    /// Inspects spendable unconfirmed outputs and confirmed funding availability for a CPFP child tx.
    func inspectCPFPContext(
        parentTxid: String,
        parentFeeInfo: ParentTransactionFeeInfo
    ) async throws -> CPFPTransactionContext {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        guard !isImportedKeyWallet else {
            throw WalletEngineError.singleKeyCannotSelfSweep
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet {
            throw WalletManagementError.busy
        }
        await ensureWalletLabelsLoaded()
        return try await engine.inspectCPFPContext(
            parentTxid: parentTxid,
            parentFeeInfo: parentFeeInfo,
            frozenOutpoints: walletLabels.frozenOutpoints
        )
    }

    /// Prepares an unsigned CPFP child transaction sweeping unconfirmed output(s) of `parentTxid`
    /// back to a fresh wallet address at a package-boosting fee rate.
    func prepareCPFP(
        parentTxid: String,
        parentFeeInfo: ParentTransactionFeeInfo,
        targetPackageFeeRateSatPerVb: UInt64,
        allowConfirmedFunding: Bool = true
    ) async throws -> PreparedAccelerationPreview {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        guard !isImportedKeyWallet else {
            throw WalletEngineError.singleKeyCannotSelfSweep
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet || isBroadcasting {
            throw WalletManagementError.busy
        }
        if sendBlockedUntilRefresh {
            throw WalletEngineError.sendBlockedUntilRefresh
        }
        if isBalanceProvisionalForSend {
            throw WalletManagementError.balanceSyncInProgress(isSyncing: isSyncing || isAwaitingInitialSync)
        }
        let expectedWalletID = activeWalletID
        let expectedNetwork = serverConfig.network
        await ensureWalletLabelsLoaded()
        guard activeWalletID == expectedWalletID, serverConfig.network == expectedNetwork, hasWallet else {
            throw WalletEngineError.staleSession
        }
        return try await engine.prepareCPFP(
            parentTxid: parentTxid,
            parentFeeInfo: parentFeeInfo,
            targetPackageFeeRateSatPerVb: targetPackageFeeRateSatPerVb,
            allowConfirmedFunding: allowConfirmedFunding,
            frozenOutpoints: walletLabels.frozenOutpoints,
            walletID: activeWalletID
        )
    }

    /// Signs and broadcasts an RBF Bump Fee, RBF Attempt to Cancel, or CPFP Accelerate Incoming
    /// transaction over Tor (fail-closed unless `allowDirectFallback == true`).
    func signAndBroadcastAcceleration(
        preview: PreparedAccelerationPreview,
        allowDirectFallback: Bool = false,
        canProceedBeforeSigning: (@MainActor @Sendable () -> Bool)? = nil
    ) async throws -> (txid: String, route: BroadcastRoute) {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        guard !isBroadcasting else {
            throw WalletEngineError.broadcastInProgress
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet {
            throw WalletManagementError.busy
        }
        guard let expectedWalletID = activeWalletID,
              let expectedAccount = activeWallet?.secretKeychainAccount
        else {
            throw WalletEngineError.staleSession
        }
        guard preview.walletID == expectedWalletID else {
            throw WalletEngineError.staleSession
        }
        let expectedNetwork = serverConfig.network
        await ensureWalletLabelsLoaded()
        guard activeWalletID == expectedWalletID, serverConfig.network == expectedNetwork, hasWallet else {
            throw WalletEngineError.staleSession
        }

        invalidateSyncSession(clearProvisionalData: false)

        let generation = sessionGeneration
        let identityGeneration = walletIdentityGeneration
        let localCredentials = activeLocalCoreCredentials
        let storeRef = secretStore

        setIfChanged(\.isBroadcasting, to: true)
        var didSucceed = false
        defer {
            setIfChanged(\.isBroadcasting, to: false)
            if !didSucceed,
               hasUnindexedLocalBroadcasts,
               generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration,
               !isSyncing {
                schedulePostBroadcastFollowUpSyncIfNeeded(
                    generation: generation,
                    identityGeneration: identityGeneration
                )
            }
        }

        do {
            let resolvedConfig = try await resolvedBroadcastConfiguration(allowDirectFallback: allowDirectFallback)
            try Task.checkCancellation()
            guard generation == sessionGeneration,
                  identityGeneration == walletIdentityGeneration,
                  activeWalletID == expectedWalletID,
                  hasWallet,
                  !isWipingWallet,
                  canProceedBeforeSigning?() ?? true
            else {
                throw WalletEngineError.staleSession
            }

            let route: BroadcastRoute
            if localCredentials != nil || resolvedConfig.isLoopbackServer {
                route = .localNode
            } else if resolvedConfig.torProxy.isEnabled {
                route = .tor
            } else {
                route = .directTLS
            }

            let loadSigningSecret: @Sendable () async throws -> WalletSecret = { [weak self] in
                guard let strongSelf = self else {
                    throw WalletEngineError.staleSession
                }
                let allowed: Bool = await MainActor.run {
                    generation == strongSelf.sessionGeneration
                        && identityGeneration == strongSelf.walletIdentityGeneration
                        && strongSelf.activeWalletID == expectedWalletID
                        && strongSelf.hasWallet
                        && !strongSelf.isWipingWallet
                        && (canProceedBeforeSigning?() ?? true)
                }
                guard allowed else {
                    throw WalletEngineError.staleSession
                }
                return try await Task.detached(priority: .userInitiated) {
                    guard let secret = try storeRef.loadSecret(account: expectedAccount) else {
                        throw SecretStoreError.notFound
                    }
                    return secret
                }.value
            }

            let broadcastResult: BroadcastExecutionResult
            do {
                let includeUnusedSet = (preferredUnusedReceiveAddress != nil)
                broadcastResult = try await engine.signAndBroadcastAcceleration(
                    preview: preview,
                    configuration: resolvedConfig,
                    localNodeCredentials: localCredentials,
                    frozenOutpoints: walletLabels.frozenOutpoints,
                    includeUnusedReceiveAddresses: includeUnusedSet,
                    loadSigningSecret: loadSigningSecret
                )
                lastPendingBroadcastRecipient = nil
                if resolvedConfig.torProxy.isEnabled {
                    updateTorRoutingPolicy { $0.recordTorSuccess() }
                }
            } catch let error where resolvedConfig.torProxy.isEnabled && Self.isRecoverableTorFailure(error) {
                recordTorTransportFallback()
                throw WalletEngineError.torBroadcastUnavailable(
                    detail: UserFacingError.message(for: error)
                )
            }

            didSucceed = true
            await handleBroadcastSucceeded(
                snapshot: broadcastResult.snapshot,
                expectedWalletID: expectedWalletID,
                generation: generation,
                identityGeneration: identityGeneration
            )
            return (broadcastResult.txid, route)
        } catch WalletEngineError.broadcastTorFailed(let detail) {
            recordTorTransportFallback()
            if generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration {
                sendBlockedUntilRefresh = true
            }
            throw WalletEngineError.broadcastTorFailed(detail)
        } catch WalletEngineError.broadcastFailed(let detail) {
            if generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration {
                sendBlockedUntilRefresh = true
            }
            throw WalletEngineError.broadcastFailed(detail)
        }
    }

    // MARK: - UTXO Consolidation

    /// `true` when the active wallet supports consolidating multiple UTXOs to a fresh address in the
    /// same wallet (HD signing wallets only; hidden for watch-only and single-key WIF wallets).
    var canConsolidateCoins: Bool {
        canSend && !isWatchOnlyWallet && !isImportedKeyWallet
    }

    /// Constructs an unsigned multi-UTXO consolidation preview sending all selected coins to a fresh
    /// unused external receive address in the active wallet. Fails closed for watch-only wallets,
    /// single-key WIF wallets, active/unreadable Travel Lock, or stale sync states.
    func prepareConsolidation(
        outpoints: [UTXOOutpoint],
        feeRateSatPerVb: UInt64
    ) async throws -> PreparedConsolidationPreview {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        guard !isImportedKeyWallet else {
            throw WalletEngineError.singleKeyCannotConsolidate
        }
        if travelLockLoadFailed {
            throw WalletEngineError.travelLockPolicyUnreadable
        }
        if isTravelLockActive {
            throw WalletEngineError.consolidationBlockedByTravelLock
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet || isBroadcasting {
            throw WalletManagementError.busy
        }
        if sendBlockedUntilRefresh {
            throw WalletEngineError.sendBlockedUntilRefresh
        }
        if isBalanceProvisionalForSend {
            throw WalletManagementError.balanceSyncInProgress(isSyncing: isSyncing || isAwaitingInitialSync)
        }
        let expectedWalletID = activeWalletID
        let expectedNetwork = serverConfig.network
        await ensureWalletLabelsLoaded()
        guard activeWalletID == expectedWalletID, serverConfig.network == expectedNetwork, hasWallet else {
            throw WalletEngineError.staleSession
        }
        return try await engine.prepareConsolidation(
            outpoints: outpoints,
            feeRateSatPerVb: feeRateSatPerVb,
            frozenOutpoints: walletLabels.frozenOutpoints,
            walletID: activeWalletID
        )
    }

    /// Signs and broadcasts a reviewed multi-UTXO consolidation transaction over Tor (fail-closed
    /// unless `allowDirectFallback == true`).
    func signAndBroadcastConsolidation(
        preview: PreparedConsolidationPreview,
        allowDirectFallback: Bool = false,
        canProceedBeforeSigning: (@MainActor @Sendable () -> Bool)? = nil
    ) async throws -> (txid: String, route: BroadcastRoute) {
        guard canSend else {
            throw WalletEngineError.watchOnlyCannotSend
        }
        guard !isImportedKeyWallet else {
            throw WalletEngineError.singleKeyCannotConsolidate
        }
        if travelLockLoadFailed {
            throw WalletEngineError.travelLockPolicyUnreadable
        }
        if isTravelLockActive {
            throw WalletEngineError.consolidationBlockedByTravelLock
        }
        guard !isBroadcasting else {
            throw WalletEngineError.broadcastInProgress
        }
        if isWipingWallet || isActivatingWallet || isSwitchingWallet {
            throw WalletManagementError.busy
        }
        guard let expectedWalletID = activeWalletID,
              let expectedAccount = activeWallet?.secretKeychainAccount
        else {
            throw WalletEngineError.staleSession
        }
        guard preview.walletID == expectedWalletID else {
            throw WalletEngineError.staleSession
        }
        let expectedNetwork = serverConfig.network
        await ensureWalletLabelsLoaded()
        guard activeWalletID == expectedWalletID, serverConfig.network == expectedNetwork, hasWallet else {
            throw WalletEngineError.staleSession
        }

        invalidateSyncSession(clearProvisionalData: false)

        let generation = sessionGeneration
        let identityGeneration = walletIdentityGeneration
        let localCredentials = activeLocalCoreCredentials
        let storeRef = secretStore

        setIfChanged(\.isBroadcasting, to: true)
        var didSucceed = false
        defer {
            setIfChanged(\.isBroadcasting, to: false)
            if !didSucceed,
               hasUnindexedLocalBroadcasts,
               generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration,
               !isSyncing {
                schedulePostBroadcastFollowUpSyncIfNeeded(
                    generation: generation,
                    identityGeneration: identityGeneration
                )
            }
        }

        do {
            let resolvedConfig = try await resolvedBroadcastConfiguration(allowDirectFallback: allowDirectFallback)
            try Task.checkCancellation()
            guard generation == sessionGeneration,
                  identityGeneration == walletIdentityGeneration,
                  activeWalletID == expectedWalletID,
                  hasWallet,
                  !isWipingWallet,
                  canProceedBeforeSigning?() ?? true
            else {
                throw WalletEngineError.staleSession
            }

            let route: BroadcastRoute
            if localCredentials != nil || resolvedConfig.isLoopbackServer {
                route = .localNode
            } else if resolvedConfig.torProxy.isEnabled {
                route = .tor
            } else {
                route = .directTLS
            }

            let loadSigningSecret: @Sendable () async throws -> WalletSecret = { [weak self] in
                guard let strongSelf = self else {
                    throw WalletEngineError.staleSession
                }
                let allowed: Bool = await MainActor.run {
                    generation == strongSelf.sessionGeneration
                        && identityGeneration == strongSelf.walletIdentityGeneration
                        && strongSelf.activeWalletID == expectedWalletID
                        && strongSelf.hasWallet
                        && !strongSelf.isWipingWallet
                        && !strongSelf.isTravelLockActive
                        && !strongSelf.travelLockLoadFailed
                        && (canProceedBeforeSigning?() ?? true)
                }
                guard allowed else {
                    throw WalletEngineError.staleSession
                }
                return try await Task.detached(priority: .userInitiated) {
                    guard let secret = try storeRef.loadSecret(account: expectedAccount) else {
                        throw SecretStoreError.notFound
                    }
                    return secret
                }.value
            }

            let broadcastResult: BroadcastExecutionResult
            do {
                let includeUnusedSet = (preferredUnusedReceiveAddress != nil)
                broadcastResult = try await engine.signAndBroadcastConsolidation(
                    preview: preview,
                    configuration: resolvedConfig,
                    localNodeCredentials: localCredentials,
                    includeUnusedReceiveAddresses: includeUnusedSet,
                    frozenOutpoints: walletLabels.frozenOutpoints,
                    loadSigningSecret: loadSigningSecret
                )
                lastPendingBroadcastRecipient = nil
                if resolvedConfig.torProxy.isEnabled {
                    updateTorRoutingPolicy { $0.recordTorSuccess() }
                }
            } catch let error where resolvedConfig.torProxy.isEnabled && Self.isRecoverableTorFailure(error) {
                recordTorTransportFallback()
                throw WalletEngineError.torBroadcastUnavailable(
                    detail: UserFacingError.message(for: error)
                )
            }

            didSucceed = true
            await handleBroadcastSucceeded(
                snapshot: broadcastResult.snapshot,
                expectedWalletID: expectedWalletID,
                generation: generation,
                identityGeneration: identityGeneration
            )
            return (broadcastResult.txid, route)
        } catch WalletEngineError.broadcastTorFailed(let detail) {
            recordTorTransportFallback()
            if generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration {
                sendBlockedUntilRefresh = true
            }
            throw WalletEngineError.broadcastTorFailed(detail)
        } catch WalletEngineError.broadcastFailed(let detail) {
            if generation == sessionGeneration,
               identityGeneration == walletIdentityGeneration {
                sendBlockedUntilRefresh = true
            }
            throw WalletEngineError.broadcastFailed(detail)
        }
    }

    /// Sync trigger to use when returning from background/sleep so unindexed local broadcasts,
    /// post-send refresh locks, or missing chain tip heights (needed for Travel Lock countdowns)
    /// bypass the automatic 8-second freshness skip.
    var preferredForegroundResumeSyncTrigger: SyncTrigger {
        if hasUnindexedLocalBroadcasts || sendBlockedUntilRefresh || !didCompleteSyncSinceLastBroadcast {
            return .postBroadcast
        }
        if (activeNetworkSyncedTipHeight ?? 0) == 0
            || (isTravelLockActive && !travelLockLoadFailed && travelLockSyncedTipHeight == nil)
        {
            return .launch
        }
        return .automatic
    }

    /// Ensures the Home Screen reflects fresh server-confirmed state when returning from a send.
    ///
    /// - If a post-broadcast sync is already in flight, lets it finish without duplicating network I/O.
    /// - If the initial post-broadcast sync failed, hasn't completed yet, or completed before the server
    ///   indexed the broadcast transaction, triggers an immediate `.postBroadcast` sync.
    func refreshAfterReturningHomeFromSend() async {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard hasWallet,
              !isWipingWallet,
              !isActivatingWallet,
              !isSwitchingWallet,
              !isBroadcasting,
              backgroundEnteredAt == nil
        else {
            return
        }
        guard PostBroadcastReconciliationPolicy.shouldSyncOnHomeReturn(
            isSyncing: isSyncing,
            sendBlockedUntilRefresh: sendBlockedUntilRefresh,
            hasUnindexedLocalBroadcasts: hasUnindexedLocalBroadcasts,
            didCompleteSyncSinceLastBroadcast: didCompleteSyncSinceLastBroadcast
        ) else {
            return
        }
        cancelPostBroadcastFollowUpSync(resetAttempts: false)
        await syncWallet(fullScan: false, trigger: .postBroadcast)
    }

    private func handleBroadcastSucceeded(
        snapshot initialSnapshot: WalletSnapshot?,
        expectedWalletID: UUID,
        generation: UInt64,
        identityGeneration: UInt64
    ) async {
        guard generation == sessionGeneration,
              identityGeneration == walletIdentityGeneration,
              activeWalletID == expectedWalletID,
              hasWallet,
              !isWipingWallet
        else { return }

        setIfChanged(\.errorBanner, to: nil)
        sendBlockedUntilRefresh = true
        hasUnindexedLocalBroadcasts = true
        didCompleteSyncSinceLastBroadcast = false
        cancelPostBroadcastFollowUpSync(resetAttempts: true)

        let resolvedSnapshot: WalletSnapshot?
        if let initialSnapshot {
            resolvedSnapshot = initialSnapshot
        } else {
            resolvedSnapshot = try? await engine.currentSnapshot()
        }

        if let snapshot = resolvedSnapshot,
           generation == sessionGeneration,
           identityGeneration == walletIdentityGeneration,
           activeWalletID == expectedWalletID,
           hasWallet,
           !isWipingWallet,
           snapshot.network == serverConfig.network {
            applySnapshot(snapshot, fallbackLastSyncedAt: lastSyncedAt)
            observePostBroadcastSnapshotForCelebration(
                walletID: expectedWalletID,
                network: snapshot.network,
                transactions: transactions
            )
            if snapshot.addresses == nil {
                refreshAddressesInBackground(forAddressGeneration: addressSessionGeneration)
            }
        }

        if generation == sessionGeneration,
           identityGeneration == walletIdentityGeneration,
           activeWalletID == expectedWalletID,
           hasWallet,
           !isWipingWallet {
            isBroadcasting = false
            Task { [weak self] in
                guard let self else { return }
                guard generation == self.sessionGeneration,
                      identityGeneration == self.walletIdentityGeneration
                else { return }
                await self.syncWallet(fullScan: false, trigger: .postBroadcast)
            }
        }
    }

    private func cancelPostBroadcastFollowUpSync(resetAttempts: Bool) {
        postBroadcastFollowUpTask?.cancel()
        postBroadcastFollowUpTask = nil
        if resetAttempts {
            postBroadcastFollowUpAttempt = 0
        }
    }

    private func schedulePostBroadcastFollowUpSyncIfNeeded(
        generation: UInt64,
        identityGeneration: UInt64
    ) {
        guard backgroundEnteredAt == nil,
              let delaySeconds = PostBroadcastReconciliationPolicy.nextFollowUpDelaySeconds(
                  attemptIndex: postBroadcastFollowUpAttempt,
                  hasUnindexedLocalBroadcasts: hasUnindexedLocalBroadcasts
              )
        else { return }
        postBroadcastFollowUpAttempt += 1
        postBroadcastFollowUpTask?.cancel()
        let sleepNanos = UInt64(max(0, delaySeconds) * 1_000_000_000)
        postBroadcastFollowUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: sleepNanos)
            guard let self, !Task.isCancelled else { return }
            self.postBroadcastFollowUpTask = nil
            guard generation == self.sessionGeneration,
                  identityGeneration == self.walletIdentityGeneration,
                  self.backgroundEnteredAt == nil,
                  self.hasUnindexedLocalBroadcasts,
                  self.hasWallet,
                  !self.isWipingWallet,
                  !self.isActivatingWallet,
                  !self.isSwitchingWallet,
                  !self.isBroadcasting
            else { return }
            await self.syncWallet(fullScan: false, trigger: .postBroadcast)
        }
    }

    // MARK: - Automatic Routing Helpers

    private static func isRecoverableTorFailure(_ error: Error) -> Bool {
        if error is TorTransportError {
            return true
        }
        if case WalletEngineError.esploraFailure = error {
            return true
        }
        return false
    }

    private func updateEsploraURL(_ url: String) async throws {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive("Server configuration is locked while Travel Lock is active.")
        }
        guard !isSwitchingWallet, !isActivatingWallet, !isWipingWallet, !isBroadcasting else {
            throw WalletManagementError.busy
        }
        var updated = serverConfig
        try updated.setEsploraURL(url, for: updated.network)
        serverConfig = updated
        lastFeeFetchAtByNetwork.removeValue(forKey: updated.network)
        // Supersede and cancel any in-flight sync against the previous server so switching takes effect immediately.
        invalidateSyncSession(clearProvisionalData: false)
        setIfChanged(\.errorBanner, to: nil)
        persistServerConfiguration()
        await engine.invalidateNetworkClients()
    }

    // MARK: - Local Bitcoin Node (macOS Auto-Discovery & RPC)

    func scanLocalNodesAndAutoConnect() async {
        await scanLocalNodes()
        await refreshLocalCoreStatusIfConfigured()
    }

    func scanLocalNodes() async {
        guard !isScanningLocalNode else { return }
        setIfChanged(\.isScanningLocalNode, to: true)
        defer { setIfChanged(\.isScanningLocalNode, to: false) }
        let scanned = await LocalNodeDiscovery.scan()
        setIfChanged(\.localNodeScan, to: scanned)
    }

    private func invalidateLocalCoreOperations(clearCredentials: Bool) {
        localNodeGeneration &+= 1
        activeLocalCoreTask?.cancel()
        activeLocalCoreTask = nil
        if clearCredentials {
            cachedLocalCoreCredentials = nil
        }
        setIfChanged(\.localCoreStatus, to: nil)
    }

    /// Queries the configured local Bitcoin Core node over loopback RPC if credentials exist,
    /// discarding results if the user disconnected or switched networks while the check was in flight.
    func refreshLocalCoreStatusIfConfigured() async {
        activeLocalCoreTask?.cancel()
        let generation = localNodeGeneration
        let targetNetwork = serverConfig.network

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let saved: LocalNodeRPCCredentials?
            if let cached = self.cachedLocalCoreCredentials {
                saved = cached
            } else {
                saved = try? await self.loadLocalNodeCredentialsOffMainActor()
            }
            guard !Task.isCancelled,
                  self.localNodeGeneration == generation,
                  self.serverConfig.network == targetNetwork,
                  !self.isWipingWallet
            else {
                return
            }
            guard let creds = saved else {
                self.setIfChanged(\.localCoreStatus, to: nil)
                return
            }
            do {
                let status = try await BitcoinCoreRPCClient.fetchStatus(
                    credentials: creds,
                    expectedNetwork: targetNetwork
                )
                guard !Task.isCancelled,
                      self.localNodeGeneration == generation,
                      self.serverConfig.network == targetNetwork,
                      !self.isWipingWallet
                else {
                    return
                }
                self.cachedLocalCoreCredentials = creds
                self.setIfChanged(\.localCoreStatus, to: status)
            } catch LocalBitcoinCoreError.wrongNetwork {
                guard !Task.isCancelled,
                      self.localNodeGeneration == generation,
                      self.serverConfig.network == targetNetwork,
                      !self.isWipingWallet
                else {
                    return
                }
                // Node is configured for a different chain than the currently selected network;
                // keep credentials saved so switching back reconnects cleanly.
                self.cachedLocalCoreCredentials = creds
                self.setIfChanged(\.localCoreStatus, to: nil)
            } catch {
                guard !Task.isCancelled,
                      self.localNodeGeneration == generation,
                      self.serverConfig.network == targetNetwork,
                      !self.isWipingWallet
                else {
                    return
                }
                self.cachedLocalCoreCredentials = creds
                self.setIfChanged(\.localCoreStatus, to: nil)
            }
        }
        activeLocalCoreTask = task
        await task.value
        if localNodeGeneration == generation {
            activeLocalCoreTask = nil
        }
    }

    /// Validates loopback RPC credentials against a local Bitcoin Core node, persists them to
    /// Keychain if the connection is still current, and refreshes local fee estimates.
    func connectLocalBitcoinCore(
        host: String = "127.0.0.1",
        port: UInt16,
        username: String,
        password: String
    ) async throws {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive("Server configuration is locked while Travel Lock is active.")
        }
        localNodeGeneration &+= 1
        activeLocalCoreTask?.cancel()
        activeLocalCoreTask = nil
        let generation = localNodeGeneration
        let targetNetwork = serverConfig.network

        setIfChanged(\.isConnectingLocalCore, to: true)
        defer {
            if localNodeGeneration == generation {
                setIfChanged(\.isConnectingLocalCore, to: false)
            }
        }

        let creds = LocalNodeRPCCredentials(
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password
        )
        let status = try await BitcoinCoreRPCClient.fetchStatus(
            credentials: creds,
            expectedNetwork: targetNetwork
        )
        guard !Task.isCancelled,
              localNodeGeneration == generation,
              serverConfig.network == targetNetwork,
              !isWipingWallet
        else {
            throw CancellationError()
        }

        try await saveLocalNodeCredentialsOffMainActor(creds)
        guard !Task.isCancelled,
              localNodeGeneration == generation,
              serverConfig.network == targetNetwork,
              !isWipingWallet
        else {
            // A disconnect or network change occurred while Keychain write was in flight; clean up.
            try? await deleteLocalNodeCredentialsOffMainActor()
            throw CancellationError()
        }

        cachedLocalCoreCredentials = creds
        setIfChanged(\.localCoreStatus, to: status)
        await refreshFeeEstimates()
    }

    func connectLocalBitcoinCore(fromConfigFile fileURL: URL) async throws {
        let defaultPort = detectedCorePortForActiveNetwork
            ?? LocalNodeDiscovery.standardCoreRPCPorts.first(where: { $0.0 == serverConfig.network })?.1
            ?? 8332
        let creds = try BitcoinConfParser.parse(fileURL: fileURL, defaultPort: defaultPort)
        try await connectLocalBitcoinCore(
            host: creds.host,
            port: creds.port,
            username: creds.username,
            password: creds.password
        )
    }

    /// Cancels any in-flight local Bitcoin Core checks, clears cached node state, and deletes
    /// stored RPC credentials from Keychain.
    func disconnectLocalBitcoinCore() {
        guard !isTravelLockActive else { return }
        invalidateLocalCoreOperations(clearCredentials: true)
        setIfChanged(\.isConnectingLocalCore, to: false)
        let store = localNodeAuthStore
        Task.detached(priority: .userInitiated) {
            try? store.delete()
        }
    }

    func useDetectedLocalEsplora() async throws {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive("Server configuration is locked while Travel Lock is active.")
        }
        guard let url = detectedEsploraURLForActiveNetwork else { return }
        try await updateEsploraURL(url)
    }

    func resetToAutomaticServer() async {
        guard !isTravelLockActive else { return }
        guard !isSwitchingWallet, !isActivatingWallet, !isWipingWallet, !isBroadcasting else {
            return
        }
        var updated = serverConfig
        updated.setAutomaticServer(for: updated.network)
        serverConfig = updated
        lastFeeFetchAtByNetwork.removeValue(forKey: updated.network)
        invalidateSyncSession(clearProvisionalData: false)
        setIfChanged(\.errorBanner, to: nil)
        persistServerConfiguration()
        await engine.invalidateNetworkClients()
    }

    // MARK: - Saved Addresses

    /// Validates, adds, and persists a new saved recipient address (defaults to the active network).
    @discardableResult
    func addSavedAddress(
        name: String,
        address: String,
        network: AppNetwork? = nil
    ) throws -> SavedAddress {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive("Saved Addresses cannot be modified while Travel Lock is active.")
        }
        let targetNetwork = network ?? serverConfig.network
        let result = try SavedAddressBook.adding(
            name: name,
            address: address,
            network: targetNetwork,
            to: savedAddresses
        )
        savedAddresses = result.entries
        hasMutatedSavedAddressesInMemory = true
        persistSavedAddresses()
        return result.created
    }

    /// Validates, updates, and persists an existing saved address (preserving its original network).
    @discardableResult
    func updateSavedAddress(
        id: UUID,
        name: String,
        address: String
    ) throws -> SavedAddress {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive("Saved Addresses cannot be modified while Travel Lock is active.")
        }
        let result = try SavedAddressBook.updating(
            id: id,
            name: name,
            address: address,
            in: savedAddresses
        )
        savedAddresses = result.entries
        hasMutatedSavedAddressesInMemory = true
        persistSavedAddresses()
        return result.updated
    }

    /// Deletes a saved address by `id` and persists the updated address book.
    func deleteSavedAddress(id: UUID) {
        guard !isTravelLockActive else { return }
        let updated = SavedAddressBook.deleting(id: id, from: savedAddresses)
        guard updated != savedAddresses else { return }
        savedAddresses = updated
        hasMutatedSavedAddressesInMemory = true
        persistSavedAddresses()
    }

    /// Looks up a saved contact matching `address` on `network` (defaults to the active network)
    /// using canonical comparison keys (case-insensitive for Bech32/Bech32m, exact case for Base58).
    func savedAddress(matching address: String, network: AppNetwork? = nil) -> SavedAddress? {
        SavedAddressBook.findMatch(
            address: address,
            in: savedAddresses,
            for: network ?? serverConfig.network
        )
    }

    /// Records `lastUsedAt` when a payment broadcasts to a matching saved address on `network`
    /// (defaults to the active network) and persists the updated order.
    func markSavedAddressUsed(
        address: String,
        network: AppNetwork? = nil,
        at date: Date = Date()
    ) {
        let targetNetwork = network ?? serverConfig.network
        let result = SavedAddressBook.markingUsed(
            address: address,
            network: targetNetwork,
            in: savedAddresses,
            at: date
        )
        guard result.matched != nil else { return }
        savedAddresses = result.entries
        hasMutatedSavedAddressesInMemory = true
        persistSavedAddresses()
    }

    private func applyLoadedLocalCaches(
        quotes: [FiatCurrency: BitcoinPriceQuote],
        histories: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]],
        savedAddresses loadedSavedAddresses: [SavedAddress]
    ) {
        if !quotes.isEmpty {
            var mergedQuotes = btcPriceQuotesByCurrency
            var didChangeQuotes = false
            for (currency, quote) in quotes where mergedQuotes[currency] == nil && quote.currency == currency {
                mergedQuotes[currency] = quote
                didChangeQuotes = true
            }
            if didChangeQuotes {
                btcPriceQuotesByCurrency = mergedQuotes
            }
        }
        if !histories.isEmpty {
            var merged = btcPriceHistoriesByCurrency
            var didChange = false
            for (currency, currencyHistories) in histories {
                var target = merged[currency] ?? [:]
                for (timeframe, history) in currencyHistories
                    where target[timeframe] == nil && history.currency == currency
                {
                    target[timeframe] = history
                    didChange = true
                }
                if !target.isEmpty {
                    merged[currency] = target
                }
            }
            if didChange {
                btcPriceHistoriesByCurrency = merged
            }
        }
        if !hasMutatedSavedAddressesInMemory && !loadedSavedAddresses.isEmpty {
            savedAddresses = loadedSavedAddresses
        }
    }

    // MARK: - Persistence (Non-Secret Settings Only)

    private func loadDescriptorSource(for profile: WalletProfile) async throws -> WalletDescriptorSource {
        if profile.isWatchOnly {
            guard let config = profile.watchOnly else {
                throw WalletEngineError.invalidExtendedPublicKey
            }
            return .watchOnly(config)
        }
        guard let account = profile.secretKeychainAccount,
              let secret = try await loadSecretOffMainActor(account: account)
        else {
            throw SecretStoreError.notFound
        }
        return .secret(
            secret,
            scriptType: profile.scriptType,
            accountIndex: profile.accountIndex
        )
    }

    private func activate(
        source: WalletDescriptorSource,
        fullScan: Bool,
        customName: String? = nil,
        promptAppLockOnReady: Bool = false,
        allowActiveBatch: Bool = false,
        backupVerified: Bool = false
    ) async throws {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive("New wallets cannot be added while Travel Lock is active.")
        }
        if await travelLockPolicyPresenceOffMainActor() != .absent {
            throw WalletManagementError.travelLockActive("New wallets cannot be added while Travel Lock is active.")
        }
        if isWipingWallet || isSwitchingWallet || isBroadcasting || (isActivatingWallet && !allowActiveBatch) {
            throw WalletManagementError.busy
        }
        let ownsActivatingFlag = !isActivatingWallet
        if ownsActivatingFlag {
            isActivatingWallet = true
        }
        defer {
            if ownsActivatingFlag && !isBatchActivatingWallets {
                isActivatingWallet = false
            }
        }

        let targetNetwork = engine.compatibleNetwork(
            for: source,
            preferred: serverConfig.network
        )
        let fingerprint = try engine.walletFingerprint(source: source, preferredNetwork: targetNetwork)

        // Backfill missing fingerprints on legacy profiles so duplicate detection never skips them.
        var didBackfillFingerprint = false
        for index in wallets.indices where wallets[index].fingerprint == nil {
            if let existingSource = try? await loadDescriptorSource(for: wallets[index]) {
                let existingNetwork = engine.compatibleNetwork(
                    for: existingSource,
                    preferred: serverConfig.network
                )
                if let existingFP = try? engine.walletFingerprint(
                    source: existingSource,
                    preferredNetwork: existingNetwork
                ) {
                    wallets[index].fingerprint = existingFP
                    didBackfillFingerprint = true
                }
            }
        }
        if didBackfillFingerprint {
            persistWalletProfiles()
        }

        // Prevent adding an exact duplicate of a wallet already stored on this device.
        if let existing = wallets.first(where: { $0.fingerprint == fingerprint }) {
            throw WalletManagementError.duplicateWallet(existingName: existing.name)
        }

        let newID = UUID()
        let fallbackName = WalletProfile.defaultName(
            existingNames: wallets.map(\.name),
            kind: source.kind
        )
        let resolvedName = WalletProfile.normalizedName(customName ?? "", fallback: fallbackName)

        let previousProfile = hasWallet ? activeWallet : nil
        let previousNetwork = serverConfig.network

        invalidateSyncSession(clearProvisionalData: true)
        resetCelebrationTracking()
        walletIdentityGeneration &+= 1
        lastPendingBroadcastRecipient = nil
        cancelPendingDeferredAddressTasks()

        // Warm the sync connection (preferring a high-throughput server for full scans)
        // in parallel with SQLite wallet creation and (for signing wallets) Keychain storage.
        prewarmSyncConnection(preferHighThroughput: fullScan)

        let snapshot = try await engine.openWallet(
            source: source,
            network: targetNetwork,
            walletID: newID,
            includeAddresses: false
        )

        let profile: WalletProfile
        switch source {
        case .secret(let secret, let scriptType, let accountIndex):
            let newAccount = WalletProfile.keychainAccount(for: newID)
            do {
                try await saveSecretOffMainActor(secret, account: newAccount)
            } catch {
                // Remove the newly created SQLite cache so a failed Keychain write never orphans files on disk.
                try? await engine.deleteLocalDatabases(
                    for: source,
                    walletID: newID,
                    includeActiveDatabase: true
                )
                if let previousProfile {
                    do {
                        let previousSource = try await loadDescriptorSource(for: previousProfile)
                        _ = try await engine.openWallet(
                            source: previousSource,
                            network: previousNetwork,
                            walletID: previousProfile.id,
                            includeAddresses: false
                        )
                    } catch {
                        await engine.closeWallet()
                        loadState = .failed(UserFacingError.message(for: error))
                    }
                } else {
                    await engine.closeWallet()
                }
                throw error
            }
            profile = WalletProfile(
                id: newID,
                name: resolvedName,
                keychainAccount: newAccount,
                isImportedKey: secret.isImportedWIF,
                hasPassphrase: secret.hasPassphrase,
                scriptType: scriptType,
                accountIndex: accountIndex,
                fingerprint: fingerprint,
                isBackupVerified: backupVerified
            )
        case .watchOnly(let config):
            // Watch-only wallets store zero private keys in Keychain.
            profile = WalletProfile(
                id: newID,
                name: resolvedName,
                watchOnly: config,
                fingerprint: fingerprint
            )
        }
        markInstallInitialized()

        wallets.append(profile)
        activeWalletID = profile.id
        persistWalletProfiles()

        if targetNetwork != serverConfig.network {
            invalidateLocalCoreOperations(clearCredentials: false)
            serverConfig.network = targetNetwork
            persistServerConfiguration()
            feeSuggestions = FeeRateSuggestions.fallback(for: targetNetwork)
            lastFeeFetchAtByNetwork.removeValue(forKey: targetNetwork)
        }

        setIfChanged(\.activeWalletKind, to: source.kind)
        setIfChanged(\.activeWatchOnlyConfig, to: source.watchOnlyConfig)
        setIfChanged(\.hasPassphrase, to: source.hasPassphrase)
        setIfChanged(\.isImportedKeyWallet, to: source.isSingleKey)
        setIfChanged(\.sendBlockedUntilRefresh, to: false)
        setIfChanged(\.receiveAddressError, to: nil)
        setIfChanged(\.errorBanner, to: nil)
        loadWalletLabels(for: profile.id, network: targetNetwork)
        addressSessionGeneration &+= 1
        resetDeferredAddressState(clearAddresses: true)
        applySnapshot(snapshot)

        let scanKey = fullScanKey(
            network: snapshot.network,
            firstAddress: snapshot.firstReceiveAddress,
            walletID: profile.id,
            isWatchOnly: profile.isWatchOnly
        )
        lastSuccessfulSyncAtByKey.removeValue(forKey: scanKey)
        if !fullScan {
            markFullScanCompleted(
                network: snapshot.network,
                firstAddress: snapshot.firstReceiveAddress,
                walletID: profile.id,
                isWatchOnly: profile.isWatchOnly
            )
        } else {
            didInitialFullScanForKey.remove(scanKey)
            if completedFullScanKeys.remove(scanKey) != nil {
                persistCompletedFullScanKeys()
            }
        }
        setIfChanged(\.isAwaitingInitialSync, to: lastSyncedAt == nil)
        // Set `shouldPromptAppLock` BEFORE `loadState = .ready` so MainWalletView.onAppear
        // never misses the first-wallet App Lock prompt across an async boundary.
        if promptAppLockOnReady {
            setIfChanged(\.shouldPromptAppLock, to: true)
        }
        setIfChanged(\.loadState, to: .ready)
        scheduleDeferredAddressLoad(forAddressGeneration: addressSessionGeneration)
        let generation = walletIdentityGeneration
        Task {
            guard generation == self.walletIdentityGeneration, self.hasWallet else { return }
            await self.syncWallet(fullScan: fullScan, preferFastActiveSync: !fullScan, trigger: .launch)
        }
    }

    /// Supersedes the current sync session, cancelling any in-flight engine sync and partial coalesce timer.
    private func invalidateSyncSession(clearProvisionalData: Bool) {
        if clearProvisionalData {
            needsFullScanRetry = false
        } else if isFullScanning && hasProvisionalSyncData {
            needsFullScanRetry = true
        }
        sessionGeneration &+= 1
        activeSyncEngineTask?.cancel()
        activeSyncEngineTask = nil
        activeSyncToken = nil
        pendingFollowUpSync = nil
        cancelPostBroadcastFollowUpSync(resetAttempts: clearProvisionalData)
        if clearProvisionalData {
            hasUnindexedLocalBroadcasts = false
            didCompleteSyncSinceLastBroadcast = true
        }
        cancelPriceRefresh()
        resetPartialSyncTracking(clearProvisionalFlag: clearProvisionalData)
        setIfChanged(\.isSyncing, to: false)
        setIfChanged(\.isFullScanning, to: false)
        setIfChanged(\.isAwaitingInitialSync, to: false)
        syncStage = .idle
        syncProgress = nil
    }

    private func beginPartialSyncAttempt() -> UInt64 {
        currentSyncAttemptID &+= 1
        latestAppliedPartialSequence = 0
        hasDeliveredImmediatePartialForCurrentSync = false
        lastPartialApplyTime = nil
        cancelPendingPartialCoalesce()
        return currentSyncAttemptID
    }

    private func resetPartialSyncTracking(clearProvisionalFlag: Bool) {
        currentSyncAttemptID &+= 1
        latestAppliedPartialSequence = 0
        hasDeliveredImmediatePartialForCurrentSync = false
        lastPartialApplyTime = nil
        cancelPendingPartialCoalesce()
        if clearProvisionalFlag && hasProvisionalSyncData {
            hasProvisionalSyncData = false
        }
    }

    private func cancelPendingPartialCoalesce() {
        partialCoalesceTask?.cancel()
        partialCoalesceTask = nil
        pendingCoalescedPartialUpdate = nil
    }

    private func handleSyncStage(_ stage: WalletSyncStage, generation: UInt64) {
        guard generation == sessionGeneration,
              hasWallet,
              !isWipingWallet
        else {
            return
        }
        if syncStage != stage {
            syncStage = stage
        }
    }

    private func handlePartialUpdate(
        _ update: WalletSyncPartialUpdate,
        generation: UInt64,
        attemptID: UInt64
    ) {
        guard generation == sessionGeneration,
              attemptID == currentSyncAttemptID,
              hasWallet,
              !isWipingWallet,
              update.snapshot.network == serverConfig.network,
              update.sequence > latestAppliedPartialSequence
        else {
            return
        }
        if let pending = pendingCoalescedPartialUpdate,
           pending.attemptID == attemptID,
           pending.update.sequence >= update.sequence {
            return
        }

        let now = Date().timeIntervalSinceReferenceDate
        let elapsed = lastPartialApplyTime.map { now - $0 } ?? Self.partialUpdateCoalesceInterval
        let shouldApplyImmediately =
            (!hasDeliveredImmediatePartialForCurrentSync && !update.snapshot.transactions.isEmpty)
            || lastPartialApplyTime == nil
            || elapsed >= Self.partialUpdateCoalesceInterval

        if shouldApplyImmediately {
            cancelPendingPartialCoalesce()
            commitPartialUpdate(update)
            return
        }

        // Coalesce rapid bursts (~120ms) while always keeping the newest cumulative sequence.
        pendingCoalescedPartialUpdate = (attemptID: attemptID, update: update)
        if partialCoalesceTask == nil {
            let remaining = max(0.01, Self.partialUpdateCoalesceInterval - elapsed)
            let delayNanos = UInt64(remaining * 1_000_000_000)
            partialCoalesceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delayNanos)
                guard !Task.isCancelled, let self else { return }
                self.flushPendingPartialUpdate(generation: generation, attemptID: attemptID)
            }
        }
    }

    private func flushPendingPartialUpdate(generation: UInt64, attemptID: UInt64? = nil) {
        if let attemptID, attemptID != currentSyncAttemptID {
            return
        }
        partialCoalesceTask?.cancel()
        partialCoalesceTask = nil
        guard let pending = pendingCoalescedPartialUpdate else { return }
        pendingCoalescedPartialUpdate = nil
        guard generation == sessionGeneration,
              pending.attemptID == currentSyncAttemptID,
              hasWallet,
              !isWipingWallet,
              pending.update.snapshot.network == serverConfig.network
        else {
            return
        }
        commitPartialUpdate(pending.update)
    }

    private func commitPartialUpdate(_ update: WalletSyncPartialUpdate) {
        guard update.sequence > latestAppliedPartialSequence else { return }
        latestAppliedPartialSequence = update.sequence
        lastPartialApplyTime = Date().timeIntervalSinceReferenceDate
        if !update.snapshot.transactions.isEmpty {
            hasDeliveredImmediatePartialForCurrentSync = true
        }
        if syncStage != update.stage { syncStage = update.stage }
        if syncProgress != update.progress { syncProgress = update.progress }
        if !hasProvisionalSyncData { hasProvisionalSyncData = true }
        applyPartialSnapshot(update.snapshot)
    }

    /// Ensures transactions have unique `txid`s (keeping the latest entry on collision) and follow
    /// canonical display order: unconfirmed first, then highest block height, newest timestamp, txid.
    ///
    /// Fast path: `BDKWalletEngine.makeSnapshot` returns unique canonical transactions already
    /// sorted in this exact strict total order, so a zero-allocation adjacency check avoids
    /// allocating a `Set<String>` on `@MainActor` on every snapshot.
    private static func normalizedTransactions(_ items: [WalletTransactionItem]) -> [WalletTransactionItem] {
        guard items.count > 1 else { return items }

        var isStrictlySorted = true
        for index in 1..<items.count {
            if !isOrderedBefore(items[index - 1], items[index]) {
                isStrictlySorted = false
                break
            }
        }
        if isStrictlySorted {
            return items
        }

        var byTxid: [String: WalletTransactionItem] = Dictionary(minimumCapacity: items.count)
        for item in items {
            byTxid[item.txid] = item
        }
        return byTxid.values.sorted(by: isOrderedBefore)
    }

    private struct AddressRelevantTxSignature: Equatable {
        let txid: String
        let isConfirmed: Bool
        let sentSatoshis: UInt64
        let receivedSatoshis: UInt64
        let balanceDelta: Int64
    }

    private static func addressRelevantTransactionSummary(
        _ items: [WalletTransactionItem]
    ) -> [AddressRelevantTxSignature] {
        items.map {
            AddressRelevantTxSignature(
                txid: $0.txid,
                isConfirmed: $0.isConfirmed,
                sentSatoshis: $0.sentSatoshis,
                receivedSatoshis: $0.receivedSatoshis,
                balanceDelta: $0.balanceDelta
            )
        }
    }

    private static func isOrderedBefore(_ lhs: WalletTransactionItem, _ rhs: WalletTransactionItem) -> Bool {
        if lhs.isConfirmed != rhs.isConfirmed {
            return !lhs.isConfirmed
        }
        if lhs.confirmationHeight != rhs.confirmationHeight {
            return (lhs.confirmationHeight ?? UInt32.max) > (rhs.confirmationHeight ?? UInt32.max)
        }
        let lDate = lhs.timestamp ?? .distantFuture
        let rDate = rhs.timestamp ?? .distantFuture
        if lDate != rDate {
            return lDate > rDate
        }
        return lhs.txid < rhs.txid
    }

    private func applyPartialSnapshot(_ snapshot: WalletSnapshot) {
        rawBalance = snapshot.balance
        if utxos != snapshot.utxos { utxos = snapshot.utxos }
        let adjustedBalance = rawBalance.applyingFrozenUTXOs(
            utxos: utxos,
            frozenOutpoints: walletLabels.frozenOutpoints
        )
        if balance != adjustedBalance { balance = adjustedBalance }
        if let snapshotAddresses = snapshot.addresses {
            if let preferred = preferredUnusedReceiveAddress,
               let preserved = snapshotAddresses.first(where: {
                   $0.chain == .receive && $0.address == preferred && $0.isRevealed && !$0.isUsed
               }) {
                if receiveAddress != preserved.address { receiveAddress = preserved.address }
                if receiveAddressIndex != preserved.index { receiveAddressIndex = preserved.index }
            } else {
                preferredUnusedReceiveAddress = nil
                if receiveAddress != snapshot.currentReceiveAddress { receiveAddress = snapshot.currentReceiveAddress }
                if receiveAddressIndex != snapshot.currentReceiveIndex { receiveAddressIndex = snapshot.currentReceiveIndex }
            }
            if addresses != snapshotAddresses { addresses = snapshotAddresses }
            addressesLoadedForAddressGeneration = addressSessionGeneration
            setIfChanged(\.addressLoadState, to: .loaded)
        } else if let preferred = preferredUnusedReceiveAddress {
            if !snapshot.unusedReceiveAddresses.contains(preferred) {
                preferredUnusedReceiveAddress = nil
                if receiveAddress != snapshot.currentReceiveAddress { receiveAddress = snapshot.currentReceiveAddress }
                if receiveAddressIndex != snapshot.currentReceiveIndex { receiveAddressIndex = snapshot.currentReceiveIndex }
            }
        } else {
            if receiveAddress != snapshot.currentReceiveAddress { receiveAddress = snapshot.currentReceiveAddress }
            if receiveAddressIndex != snapshot.currentReceiveIndex { receiveAddressIndex = snapshot.currentReceiveIndex }
        }
        if firstReceiveAddress != snapshot.firstReceiveAddress { firstReceiveAddress = snapshot.firstReceiveAddress }
        let normalizedTxs = Self.normalizedTransactions(snapshot.transactions)
        if transactions != normalizedTxs {
            transactions = normalizedTxs
            transactionsRevision &+= 1
        }
        if chainTipHeight != snapshot.chainTipHeight { chainTipHeight = snapshot.chainTipHeight }
        let nextTipNetwork: AppNetwork? = snapshot.chainTipHeight != nil ? snapshot.network : nil
        if chainTipNetwork != nextTipNetwork { chainTipNetwork = nextTipNetwork }
        lastSnapshotRevealedScriptCount = snapshot.revealedScriptCount
    }

    // MARK: - Transaction, UTXO & Address Notes + UTXO Freezing (BIP-329)

    /// Explicit note saved directly on `txid`, if any.
    func explicitTransactionLabel(forTxid txid: String) -> String? {
        walletLabels.explicitTransactionLabel(forTxid: txid)
    }

    /// Explicit note saved directly on `outpoint`, if any.
    func explicitOutputLabel(for outpoint: UTXOOutpoint) -> String? {
        walletLabels.explicitOutputLabel(for: outpoint)
    }

    /// Explicit note saved directly on `address`, if any.
    func explicitAddressLabel(forAddress address: String) -> String? {
        walletLabels.explicitAddressLabel(forAddress: address)
    }

    /// Non-destructive Sparrow-style effective label for a UTXO (`output` -> `addr` -> parent `tx`).
    func effectiveLabel(for utxo: WalletUTXO) -> EffectiveLabel? {
        walletLabels.effectiveLabel(for: utxo)
    }

    /// Non-destructive Sparrow-style effective label for a transaction
    /// (`tx` -> receive `addr` -> Saved Address contact for outgoing spends).
    func effectiveLabel(for transaction: WalletTransactionItem) -> EffectiveLabel? {
        walletLabels.effectiveLabel(
            for: transaction,
            savedAddressNamesByKey: savedAddressNamesByKey
        )
    }

    /// Saves or clears (`nil` / empty) the local note on a transaction for the active `(walletID, network)`.
    func setTransactionLabel(_ rawLabel: String?, forTxid txid: String) throws {
        try mutateActiveWalletLabels { labels in
            try labels.setTransactionLabel(rawLabel, forTxid: txid)
        }
    }

    /// Saves or clears (`nil` / empty) the local note on a UTXO output for the active `(walletID, network)`.
    func setOutputLabel(_ rawLabel: String?, for outpoint: UTXOOutpoint) throws {
        try mutateActiveWalletLabels { labels in
            try labels.setOutputLabel(rawLabel, for: outpoint)
        }
    }

    /// Saves or clears (`nil` / empty) the local note on an address for the active `(walletID, network)`.
    func setAddressLabel(_ rawLabel: String?, forAddress address: String) throws {
        try mutateActiveWalletLabels { labels in
            try labels.setAddressLabel(rawLabel, forAddress: address)
        }
    }

    /// Freezes or unfreezes a UTXO outpoint, immediately updating `balance` (`frozen` and `spendable`)
    /// and persisting encrypted-at-rest metadata for `(walletID, network)`.
    func setUTXOFrozen(_ frozen: Bool, for outpoint: UTXOOutpoint) throws {
        try mutateActiveWalletLabels { labels in
            try labels.setFrozen(frozen, for: outpoint)
        }
    }

    /// Toggles the frozen state of a UTXO outpoint and returns the new frozen state.
    @discardableResult
    func toggleUTXOFrozen(for outpoint: UTXOOutpoint) throws -> Bool {
        var nowFrozen = false
        try mutateActiveWalletLabels { labels in
            nowFrozen = try labels.toggleFrozen(for: outpoint)
        }
        return nowFrozen
    }

    /// Exports the active `(walletID, network)` notes and frozen UTXOs in BIP-329 `.jsonl` format.
    func exportBIP329LabelsJSONL() -> String {
        BIP329Codec.exportJSONL(walletLabels)
    }

    /// Returns a clean filesystem-safe `.jsonl` filename for exporting the active wallet's BIP-329 labels.
    func exportBIP329SuggestedFilename() -> String {
        let safeWalletName = activeWalletName
            .lowercased()
            .map { ch -> Character in
                (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : "-"
            }
            .reduce(into: "") { acc, ch in
                if ch == "-" && acc.last == "-" { return }
                acc.append(ch)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let slug = safeWalletName.isEmpty ? "wallet" : String(safeWalletName.prefix(32))
        return "breaker-\(slug)-\(serverConfig.network.rawValue)-labels.jsonl"
    }

    /// Imports BIP-329 `.jsonl` data and non-destructively merges valid records for the active
    /// `(walletID, network)` into local metadata.
    func importBIP329Labels(from data: Data) throws -> (decoded: BIP329ImportResult, merged: WalletLabelMergeSummary) {
        let decoded = try BIP329Codec.importJSONL(data, expectedNetwork: serverConfig.network)
        let merged = try mergeDecodedBIP329Labels(decoded)
        return (decoded, merged)
    }

    /// Merges a pre-decoded `BIP329ImportResult` (parsed off `@MainActor`) non-destructively into
    /// the active `(walletID, network)` metadata store.
    func mergeDecodedBIP329Labels(_ decoded: BIP329ImportResult) throws -> WalletLabelMergeSummary {
        var merged = WalletLabelMergeSummary(
            labelsAdded: 0,
            labelsUpdated: 0,
            labelsUnchanged: 0,
            newlyFrozenCount: 0,
            alreadyFrozenCount: 0
        )
        try mutateActiveWalletLabels { labels in
            merged = try labels.merge(from: decoded.labels)
        }
        return merged
    }

    /// Mutates `walletLabels` safely even if an initial disk load for the active `(walletID, network)`
    /// is still in flight: when uncached, queues the mutation to replay onto the disk-loaded labels
    /// before caching or persisting so existing notes and frozen UTXOs are never overwritten.
    private func mutateActiveWalletLabels(_ mutation: @escaping (inout WalletLabels) throws -> Void) throws {
        if let walletID = activeWalletID {
            let activeScopeKey = walletLabelsCacheKey(walletID: walletID, network: serverConfig.network)
            if failedWalletLabelsScopeKey == activeScopeKey {
                throw WalletEngineError.couldNotPrepare(
                    "Your saved notes couldn't be read right now. Unlock your device and reopen this wallet before editing notes."
                )
            }
        }
        var optimistic = walletLabels
        try mutation(&optimistic)
        guard optimistic != walletLabels else { return }

        walletLabels = optimistic
        walletLabelsRevision &+= 1
        recomputeEffectiveBalance()

        guard let walletID = activeWalletID else { return }
        let cacheKey = walletLabelsCacheKey(walletID: walletID, network: serverConfig.network)
        if loadedWalletLabelsScopeKey == cacheKey {
            persistActiveWalletLabels()
        } else {
            // Disk load for this scope is still in flight; replay this mutation onto the
            // disk-loaded labels once `loadWalletLabels` completes before persisting.
            pendingMetadataMutationsByKey[cacheKey, default: []].append { labels in
                try? mutation(&labels)
            }
        }
    }

    private func recomputeEffectiveBalance() {
        let adjusted = rawBalance.applyingFrozenUTXOs(
            utxos: utxos,
            frozenOutpoints: walletLabels.frozenOutpoints
        )
        if balance != adjusted {
            balance = adjusted
        }
    }

    private func recomputeSavedAddressNamesByKey() {
        let network = serverConfig.network
        var map: [String: String] = [:]
        for entry in savedAddresses where entry.network == network {
            let key = SavedAddress.normalizedAddressKey(for: entry.address)
            if map[key] == nil {
                map[key] = entry.name
            }
        }
        savedAddressNamesByKey = map
    }

    private func walletLabelsCacheKey(walletID: UUID, network: AppNetwork) -> String {
        "\(walletID.uuidString)|\(network.rawValue)"
    }

    /// Awaits completion of any in-flight `WalletMetadataStore` disk load for the currently active
    /// `(walletID, network)` so sends, RBF, and CPFP never evaluate an empty `frozenOutpoints` set
    /// before disk metadata finishes loading.
    private func ensureWalletLabelsLoaded() async {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard let walletID = activeWalletID else { return }
        let network = serverConfig.network
        let cacheKey = walletLabelsCacheKey(walletID: walletID, network: network)
        if loadedWalletLabelsScopeKey == cacheKey {
            return
        }
        if let activeTask = activeMetadataLoadTask {
            await activeTask.value
            if activeWalletID == walletID,
               serverConfig.network == network,
               loadedWalletLabelsScopeKey == cacheKey {
                return
            }
        }
        if let activeID = activeWalletID {
            loadWalletLabels(for: activeID, network: serverConfig.network)
            await activeMetadataLoadTask?.value
        }
    }

    private func loadWalletLabels(for walletID: UUID?, network: AppNetwork) {
        recomputeSavedAddressNamesByKey()
        metadataLoadGeneration &+= 1
        let loadGen = metadataLoadGeneration
        activeMetadataLoadTask?.cancel()
        activeMetadataLoadTask = nil
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            walletLabels = WalletLabels()
            loadedWalletLabelsScopeKey = walletID.map { walletLabelsCacheKey(walletID: $0, network: network) }
            walletLabelsRevision &+= 1
            recomputeEffectiveBalance()
            return
        }
        #endif
        guard let walletID else {
            walletLabels = WalletLabels()
            loadedWalletLabelsScopeKey = nil
            failedWalletLabelsScopeKey = nil
            walletLabelsRevision &+= 1
            recomputeEffectiveBalance()
            return
        }
        let cacheKey = walletLabelsCacheKey(walletID: walletID, network: network)
        if let cached = walletLabelsCache[cacheKey] {
            walletLabels = cached
            loadedWalletLabelsScopeKey = cacheKey
            failedWalletLabelsScopeKey = nil
            walletLabelsRevision &+= 1
            recomputeEffectiveBalance()
            return
        }
        // Mark scope unloaded until detached disk read completes so sends fail-safe / await disk load.
        loadedWalletLabelsScopeKey = nil
        failedWalletLabelsScopeKey = nil
        walletLabels = WalletLabels()
        walletLabelsRevision &+= 1
        recomputeEffectiveBalance()
        let previousWrite = metadataPersistenceTask
        activeMetadataLoadTask = Task { [weak self] in
            let loadResult = await Task.detached(priority: .userInitiated) {
                await previousWrite?.value
                return WalletMetadataStore.loadResult(walletID: walletID, network: network)
            }.value
            guard let self,
                  !Task.isCancelled,
                  loadGen == self.metadataLoadGeneration,
                  !self.isWipingWallet,
                  self.wallets.contains(where: { $0.id == walletID })
            else { return }

            let loaded: WalletLabels
            switch loadResult {
            case .loaded(let labels):
                loaded = labels
            case .notFound:
                loaded = WalletLabels()
            case .failed:
                // Fail closed: never overwrite an unreadable/locked metadata file on disk with
                // empty labels or queued optimistic edits.
                self.failedWalletLabelsScopeKey = cacheKey
                self.pendingMetadataMutationsByKey.removeValue(forKey: cacheKey)
                self.loadedWalletLabelsScopeKey = nil
                self.walletLabels = WalletLabels()
                self.walletLabelsRevision &+= 1
                self.recomputeEffectiveBalance()
                return
            }

            var merged = self.walletLabelsCache[cacheKey] ?? loaded
            let queuedMutations = self.pendingMetadataMutationsByKey.removeValue(forKey: cacheKey) ?? []
            for mutation in queuedMutations {
                mutation(&merged)
            }
            self.walletLabelsCache[cacheKey] = merged
            self.failedWalletLabelsScopeKey = nil
            guard self.activeWalletID == walletID,
                  self.serverConfig.network == network
            else {
                if !queuedMutations.isEmpty {
                    let snapshot = merged
                    let prev = self.metadataPersistenceTask
                    let log = self.logger
                    self.metadataPersistenceTask = Task.detached(priority: .utility) {
                        await prev?.value
                        do {
                            try WalletMetadataStore.save(snapshot, walletID: walletID, network: network)
                        } catch {
                            log.error("Failed to persist queued wallet labels metadata")
                        }
                    }
                }
                return
            }
            self.walletLabels = merged
            self.loadedWalletLabelsScopeKey = cacheKey
            self.walletLabelsRevision &+= 1
            self.recomputeEffectiveBalance()
            if !queuedMutations.isEmpty {
                self.persistActiveWalletLabels()
            }
        }
    }

    private func persistActiveWalletLabels() {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard let walletID = activeWalletID else { return }
        let network = serverConfig.network
        let snapshotLabels = walletLabels
        walletLabelsCache[walletLabelsCacheKey(walletID: walletID, network: network)] = snapshotLabels
        let previousTask = metadataPersistenceTask
        let log = logger
        metadataPersistenceTask = Task.detached(priority: .utility) {
            await previousTask?.value
            do {
                try WalletMetadataStore.save(snapshotLabels, walletID: walletID, network: network)
            } catch {
                log.error("Failed to persist wallet labels metadata")
            }
        }
    }

    private func deleteWalletMetadata(for walletID: UUID) {
        let prefix = "\(walletID.uuidString)|"
        walletLabelsCache = walletLabelsCache.filter { !$0.key.hasPrefix(prefix) }
        pendingMetadataMutationsByKey = pendingMetadataMutationsByKey.filter { !$0.key.hasPrefix(prefix) }
        if loadedWalletLabelsScopeKey?.hasPrefix(prefix) == true {
            loadedWalletLabelsScopeKey = nil
        }
        if failedWalletLabelsScopeKey?.hasPrefix(prefix) == true {
            failedWalletLabelsScopeKey = nil
        }
        metadataLoadGeneration &+= 1
        activeMetadataLoadTask?.cancel()
        activeMetadataLoadTask = nil
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        let previousTask = metadataPersistenceTask
        metadataPersistenceTask = Task.detached(priority: .utility) {
            await previousTask?.value
            WalletMetadataStore.deleteAllNetworks(for: walletID)
        }
    }

    private func clearAllWalletMetadataOnWipe() {
        metadataLoadGeneration &+= 1
        activeMetadataLoadTask?.cancel()
        activeMetadataLoadTask = nil
        loadedWalletLabelsScopeKey = nil
        failedWalletLabelsScopeKey = nil
        pendingMetadataMutationsByKey.removeAll()
        walletLabelsCache.removeAll()
        walletLabels = WalletLabels()
        walletLabelsRevision &+= 1
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        let previousTask = metadataPersistenceTask
        metadataPersistenceTask = Task.detached(priority: .utility) {
            await previousTask?.value
            WalletMetadataStore.deleteAll()
        }
    }

    private func applySnapshot(_ snapshot: WalletSnapshot, fallbackLastSyncedAt: Date? = nil) {
        applyPartialSnapshot(snapshot)
        let resolvedSyncedAt = snapshot.lastSyncedAt ?? fallbackLastSyncedAt
        if lastSyncedAt != resolvedSyncedAt { lastSyncedAt = resolvedSyncedAt }
        if resolvedSyncedAt != nil && isAwaitingInitialSync {
            isAwaitingInitialSync = false
        }
    }

    private func saveSecretOffMainActor(_ secret: WalletSecret, account: String) async throws {
        let store = secretStore
        try await Task.detached(priority: .userInitiated) {
            try store.saveSecret(secret, account: account)
        }.value
    }

    private func loadLocalNodeCredentialsOffMainActor() async throws -> LocalNodeRPCCredentials? {
        let store = localNodeAuthStore
        return try await Task.detached(priority: .userInitiated) {
            try store.load()
        }.value
    }

    private func saveLocalNodeCredentialsOffMainActor(_ credentials: LocalNodeRPCCredentials) async throws {
        let store = localNodeAuthStore
        try await Task.detached(priority: .userInitiated) {
            try store.save(credentials)
        }.value
    }

    private func deleteLocalNodeCredentialsOffMainActor() async throws {
        let store = localNodeAuthStore
        try await Task.detached(priority: .userInitiated) {
            try store.delete()
        }.value
    }

    private func loadSecretOffMainActor(account: String) async throws -> WalletSecret? {
        let store = secretStore
        return try await Task.detached(priority: .userInitiated) {
            try store.loadSecret(account: account)
        }.value
    }

    private func deleteSecretOffMainActor(account: String) async throws {
        let store = secretStore
        try await Task.detached(priority: .userInitiated) {
            try store.deleteSecret(account: account)
        }.value
    }

    private func listStoredAccountsOffMainActor() async throws -> [String] {
        let store = secretStore
        return try await Task.detached(priority: .userInitiated) {
            try store.listStoredAccounts()
        }.value
    }

    // MARK: - Travel Lock Management & In-App Panic Wipe

    private func travelLockPolicyPresenceOffMainActor() async -> KeychainItemPresence {
        let store = travelLockStore
        return await Task.detached(priority: .userInitiated) {
            store.policyPresence()
        }.value
    }

    private func appLockKeychainPresenceOffMainActor() async -> KeychainItemPresence {
        await Task.detached(priority: .userInitiated) {
            KeychainGenericPasswordStore(
                service: "com.artsabintsev.breaker.applock",
                account: "app-lock-enabled-v1"
            ).itemPresence()
        }.value
    }

    private func clearTravelLockOffMainActor() async throws {
        let store = travelLockStore
        try await Task.detached(priority: .userInitiated) {
            try store.clearAll()
        }.value
    }

    private func deleteAppLockKeychainFlagsOffMainActor() async {
        await Task.detached(priority: .userInitiated) {
            let currentFlag = KeychainGenericPasswordStore(
                service: "com.artsabintsev.breaker.applock",
                account: "app-lock-enabled-v1"
            )
            let legacyPIN = KeychainGenericPasswordStore(
                service: "com.artsabintsev.breaker.applock",
                account: "pin-hash-v1"
            )
            try? currentFlag.delete()
            try? legacyPIN.delete()
        }.value
    }

    private func loadTravelLockPolicyResultOffMainActor() async -> Result<TravelLockPolicy?, Error> {
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            return .success(nil)
        }
        #endif
        let store = travelLockStore
        return await Task.detached(priority: .userInitiated) {
            do {
                return .success(try store.loadPolicy())
            } catch {
                return .failure(error)
            }
        }.value
    }

    private func applyTravelLockPolicyResult(
        _ result: Result<TravelLockPolicy?, Error>,
        savedAddressesOverride: [SavedAddress]?
    ) {
        switch result {
        case .success(let policy):
            setIfChanged(\.travelLockPolicy, to: policy)
            setIfChanged(\.travelLockLoadFailed, to: false)
            if let policy {
                refreshVerifiedPinnedVaultDisplayEntries(
                    for: policy,
                    savedAddressesOverride: savedAddressesOverride
                )
            } else {
                setIfChanged(\.pinnedVaultDisplayEntries, to: [])
                deletePersistedTravelLockDisplayEntries()
            }
        case .failure:
            setIfChanged(\.travelLockPolicy, to: nil)
            setIfChanged(\.travelLockLoadFailed, to: true)
            setIfChanged(\.pinnedVaultDisplayEntries, to: [])
        }
    }

    /// Re-reads the authoritative `TravelLockPolicy` directly from Keychain (fail closed on errors)
    /// and refreshes verified local display entries for the allowed saved addresses.
    func refreshTravelLockState(savedAddressesOverride: [SavedAddress]? = nil) async {
        let result = await loadTravelLockPolicyResultOffMainActor()
        applyTravelLockPolicyResult(result, savedAddressesOverride: savedAddressesOverride)
    }

    /// Re-reads authoritative Keychain Travel Lock state and ensures the active network's Bitcoin
    /// chain tip height is synced automatically whenever it is missing or Travel Lock is active.
    func refreshTravelLockStateAndChainTipIfNeeded(
        forceSyncIfMissingTip: Bool = true,
        trigger: SyncTrigger = .automatic
    ) async {
        await refreshTravelLockState()
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard hasWallet,
              !isWipingWallet,
              !isActivatingWallet,
              !isSwitchingWallet,
              !isBroadcasting,
              backgroundEnteredAt == nil
        else {
            return
        }
        let missingTip = (activeNetworkSyncedTipHeight ?? 0) == 0
            || (isTravelLockActive && !travelLockLoadFailed && travelLockSyncedTipHeight == nil)
        guard !isSyncing else { return }
        if missingTip && forceSyncIfMissingTip {
            await syncWallet(fullScan: false, preferFastActiveSync: true, trigger: .launch)
        } else if isTravelLockActive && !travelLockLoadFailed {
            await syncWallet(fullScan: false, preferFastActiveSync: true, trigger: trigger)
        }
    }

    /// Evaluates live hardware biometric capability for Travel Lock off `@MainActor`.
    func evaluateTravelLockBiometryCapability() async -> TravelLockBiometryCapability {
        let store = travelLockStore
        return await Task.detached(priority: .userInitiated) {
            store.evaluateBiometryCapability()
        }.value
    }

    /// Validates an address against `network` via `WalletCore.AddressValidator` and `BDKWalletEngine`.
    func validateTravelLockVaultAddress(_ rawAddress: String, for network: AppNetwork? = nil) throws -> String {
        let targetNetwork = network ?? serverConfig.network
        let trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if let parsed = try? BIP21URI.parse(trimmed, expectedNetwork: targetNetwork) {
            candidate = parsed.address
        } else {
            candidate = trimmed
        }
        let normalized = try AddressValidator.validate(candidate, for: targetNetwork)
        _ = try engine.scriptPubKeyBytes(forAddress: normalized, network: targetNetwork)
        return normalized
    }

    /// Returns `true` iff Travel Lock is active (with a readable policy) and `address` resolves
    /// to a `scriptPubKey` whose SHA-256 matches `policy.pinnedVaultScriptHashes`.
    func isAddressPinnedVault(_ address: String, network: AppNetwork? = nil) -> Bool {
        guard !travelLockLoadFailed, let policy = travelLockPolicy else { return false }
        let targetNetwork = network ?? serverConfig.network
        guard targetNetwork == policy.network else { return false }
        guard let scriptBytes = try? engine.scriptPubKeyBytes(forAddress: address, network: targetNetwork) else {
            return false
        }
        return policy.isPinnedVaultScript(scriptBytes)
    }

    /// Payload prepared for inline backup verification prior to enabling Travel Lock.
    struct BackupVerificationChallenge: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let walletID: UUID
        let walletName: String
        let isSingleKey: Bool
        let quiz: BackupQuiz?
        /// Last 4 characters of a single-key WIF (for verifying the user's offline copy without displaying the key).
        let wifLastFour: String?

        var description: String {
            "BackupVerificationChallenge(walletID: \(walletID.uuidString), isSingleKey: \(isSingleKey), hasQuiz: \(quiz != nil), wifLastFour: \(wifLastFour == nil ? "nil" : "<REDACTED>"))"
        }

        var debugDescription: String { description }

        var customMirror: Mirror {
            Mirror(
                self,
                children: [
                    "walletID": walletID.uuidString,
                    "walletName": walletName,
                    "isSingleKey": isSingleKey,
                    "quiz": quiz == nil ? "nil" : "<REDACTED>",
                    "wifLastFour": wifLastFour == nil ? "nil" : "<REDACTED>",
                ]
            )
        }
    }

    /// Loads a transient verification challenge for an unverified signing wallet so the user proves
    /// possession of their offline paper backup before activating Travel Lock. Refuses if Travel Lock is active.
    func loadBackupVerificationChallenge(for walletID: UUID) async throws -> BackupVerificationChallenge {
        if isTravelLockActive {
            throw WalletManagementError.travelLockActive("Backups cannot be accessed while Travel Lock is active.")
        }
        if await travelLockPolicyPresenceOffMainActor() != .absent {
            throw WalletManagementError.travelLockActive("Backups cannot be accessed while Travel Lock is active.")
        }
        guard let profile = wallets.first(where: { $0.id == walletID }),
              !profile.isWatchOnly,
              let account = profile.secretKeychainAccount
        else {
            throw SecretStoreError.notFound
        }
        guard let secret = try await loadSecretOffMainActor(account: account) else {
            throw SecretStoreError.notFound
        }
        switch secret {
        case .mnemonic(let payload):
            let words = payload.mnemonic.split(separator: " ").map(String.init)
            let quiz = BackupQuiz(words: words)
            return BackupVerificationChallenge(
                walletID: profile.id,
                walletName: profile.name,
                isSingleKey: false,
                quiz: quiz,
                wifLastFour: nil
            )
        case .importedWIF(let payload):
            let suffix = String(payload.wif.suffix(4))
            return BackupVerificationChallenge(
                walletID: profile.id,
                walletName: profile.name,
                isSingleKey: true,
                quiz: nil,
                wifLastFour: suffix
            )
        }
    }

    /// Records that the user passed offline backup verification for `walletID`.
    func markWalletBackupVerified(walletID: UUID) {
        guard let idx = wallets.firstIndex(where: { $0.id == walletID }),
              !wallets[idx].isWatchOnly,
              !wallets[idx].isBackupVerified
        else { return }
        wallets[idx].isBackupVerified = true
        persistWalletProfiles()
    }

    /// Activates Travel Lock in the local Data Protection Keychain after verifying all non-watch-only
    /// backups, live synced block height, and 1–3 validated cold-vault destinations.
    func activateTravelLock(
        durationDays: Int,
        vaultDestinations: [(label: String, address: String)],
        allowNonBiometricFallback: Bool = false
    ) async throws {
        guard hasWallet else { throw WalletEngineError.walletNotLoaded }
        guard !isTravelLockActive else { throw TravelLockStoreError.alreadyActive }
        guard !isWipingWallet, !isSwitchingWallet, !isActivatingWallet, !isBroadcasting else {
            throw WalletManagementError.busy
        }
        guard await appLockKeychainPresenceOffMainActor() == .present else {
            throw WalletManagementError.travelLockActive(
                "Turn on App Lock in Settings before enabling Travel Lock."
            )
        }
        guard hasAllSigningBackupsVerified else {
            throw WalletManagementError.travelLockActive(
                "Verify your offline backup for every signing wallet before enabling Travel Lock."
            )
        }
        guard let tipHeight = activeNetworkSyncedTipHeight, tipHeight > 0 else {
            throw TravelLockPolicyError.invalidActivationBlockHeight
        }

        let targetNetwork = serverConfig.network
        var scripts: [[UInt8]] = []
        var displayEntries: [PinnedVaultDisplayEntry] = []
        scripts.reserveCapacity(vaultDestinations.count)
        displayEntries.reserveCapacity(vaultDestinations.count)

        for (index, item) in vaultDestinations.enumerated() {
            let normalizedAddress = try validateTravelLockVaultAddress(item.address, for: targetNetwork)
            let scriptBytes = try engine.scriptPubKeyBytes(forAddress: normalizedAddress, network: targetNetwork)
            scripts.append(scriptBytes)

            let trimmedLabel = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeLabel: String
            if !trimmedLabel.isEmpty,
               !SecretRedactor.containsSecret(trimmedLabel),
               let clean = try? SavedAddress.validateName(trimmedLabel)
            {
                safeLabel = clean
            } else {
                safeLabel = "Allowed Address \(index + 1)"
            }
            displayEntries.append(
                PinnedVaultDisplayEntry(
                    label: safeLabel,
                    address: normalizedAddress,
                    network: targetNetwork
                )
            )
        }

        // Clear any pending pre-Travel-Lock signed transaction so it can never be rebroadcast.
        await engine.clearPendingSignedPayment()
        setIfChanged(\.sendBlockedUntilRefresh, to: false)

        let store = travelLockStore
        let capturedScripts = scripts
        let policy = try await Task.detached(priority: .userInitiated) {
            try store.activate(
                network: targetNetwork,
                durationDays: durationDays,
                activatedAtBlockHeight: tipHeight,
                pinnedVaultScripts: capturedScripts,
                allowNonBiometricFallback: allowNonBiometricFallback
            )
        }.value

        setIfChanged(\.travelLockPolicy, to: policy)
        setIfChanged(\.travelLockLoadFailed, to: false)
        persistTravelLockDisplayEntries(displayEntries)
        refreshVerifiedPinnedVaultDisplayEntries(for: policy, inMemoryCandidates: displayEntries)
    }

    /// Unlocks and clears Travel Lock once `chainTipHeight >= unlockBlockHeight`, using
    /// `.biometryCurrentSet`-protected nonce verification inside `AppLockManager`'s auth phase.
    func unlockTravelLock(appLockManager: AppLockManager) async throws {
        guard let policy = travelLockPolicy else {
            if travelLockLoadFailed {
                throw TravelLockStoreError.corruptedPolicy
            }
            throw TravelLockStoreError.notActive
        }
        try policy.validateNetwork(serverConfig.network)
        guard let tipHeight = travelLockSyncedTipHeight else {
            throw TravelLockPolicyError.chainTipUnavailable
        }
        guard policy.isTimeLockSatisfied(currentTipHeight: tipHeight) else {
            let remaining = policy.remainingBlocks(currentTipHeight: tipHeight) ?? 1
            throw TravelLockPolicyError.timeLockNotExpired(remainingBlocks: remaining)
        }

        // When the active server is custom or loopback, corroborate block height independently
        // against a built-in preset server over Tor (failing closed over Tor when available) so a
        // spoofed local/custom endpoint cannot bypass the Travel Lock block-height time-lock.
        var verifiedTipHeight = tipHeight
        if !serverConfig.isAutomaticServer() || serverConfig.isLoopbackServer || activeLocalCoreCredentials != nil {
            let presetBase = ServerConfiguration(network: policy.network)
            let presetConfig = try await resolvedServerConfiguration(
                for: presetBase,
                operation: .broadcast,
                torWaitBudgetSeconds: Self.torBroadcastWaitBudgetSeconds,
                ignoreFallbackCooldown: true
            )
            if torManager.isEmbeddedDaemonAvailable && !presetConfig.torProxy.isEnabled {
                throw WalletEngineError.torSyncUnavailable(
                    "Connect to built-in Tor to verify the current block height before unlocking Travel Lock."
                )
            }
            let corroboratedHeight = try await engine.fetchCorroboratingPresetTipHeight(
                for: policy.network,
                torProxy: presetConfig.torProxy
            )
            guard policy.isTimeLockSatisfied(currentTipHeight: corroboratedHeight) else {
                let remaining = policy.remainingBlocks(currentTipHeight: corroboratedHeight) ?? 1
                throw TravelLockPolicyError.timeLockNotExpired(remainingBlocks: remaining)
            }
            verifiedTipHeight = min(tipHeight, corroboratedHeight)
        }

        let store = travelLockStore
        let effectiveTipHeight = verifiedTipHeight
        try await appLockManager.performExternalBiometricOperation {
            try store.unlockAndClear(
                currentTipHeight: effectiveTipHeight,
                localizedReason: "Unlock Travel Lock"
            )
        }

        setIfChanged(\.travelLockPolicy, to: nil)
        setIfChanged(\.travelLockLoadFailed, to: false)
        setIfChanged(\.pinnedVaultDisplayEntries, to: [])
        deletePersistedTravelLockDisplayEntries()
    }

    /// Immediately wipes ALL wallets, Keychain seeds, local Bitcoin Core RPC credentials, Travel Lock
    /// policy/nonce, and local app data from this device (`SecItemDelete` + local cleanup).
    ///
    /// Intentionally permitted even while Travel Lock is active (behind `LAContext` auth + explicit
    /// confirmation in the UI) so users retain an immediate border panic-wipe and clean macOS reset.
    func wipeDeviceNow() async throws {
        if isSwitchingWallet || isWipingWallet || isActivatingWallet || isBroadcasting {
            throw WalletManagementError.busy
        }
        isWipingWallet = true
        defer { isWipingWallet = false }

        invalidateSyncSession(clearProvisionalData: true)
        resetCelebrationTracking(clearAll: true)
        walletIdentityGeneration &+= 1
        lastPendingBroadcastRecipient = nil
        cancelPendingDeferredAddressTasks()
        receiveAddressError = nil

        // Delete every stored Keychain wallet secret, failing closed if any secret remains.
        let storedAccounts = try await listStoredAccountsOffMainActor()
        for account in storedAccounts {
            do {
                try await deleteSecretOffMainActor(account: account)
            } catch {
                let secretStillPresent: Bool
                do {
                    secretStillPresent = LocalSecretDeletion.secretStillPresent(
                        loadThrew: false,
                        loadedSecret: try await loadSecretOffMainActor(account: account) != nil
                    )
                } catch {
                    secretStillPresent = LocalSecretDeletion.secretStillPresent(loadThrew: true, loadedSecret: false)
                }
                if secretStillPresent {
                    throw error
                }
            }
        }

        invalidateLocalCoreOperations(clearCredentials: true)
        try? await deleteLocalNodeCredentialsOffMainActor()
        try await clearTravelLockOffMainActor()

        cancelPriceRefresh()
        clearAllLocalStateOnFullWipe()
        savedAddresses = []
        hasMutatedSavedAddressesInMemory = true
        deletePersistedSavedAddresses()
        deletePersistedTravelLockDisplayEntries()
        clearAllWalletMetadataOnWipe()
        QRCodeGenerator.clearCache()

        await engine.invalidateNetworkClients()
        await engine.closeWallet()
        try? await engine.deleteAllLocalDatabases()
        await awaitPendingWipePersistenceTasks()

        setIfChanged(\.travelLockPolicy, to: nil)
        setIfChanged(\.travelLockLoadFailed, to: false)
        setIfChanged(\.pinnedVaultDisplayEntries, to: [])
        wallets = []
        activeWalletID = nil
        persistWalletProfiles()
        activeWalletKind = .seed
        activeWatchOnlyConfig = nil
        hasPassphrase = false
        isImportedKeyWallet = false
        isSyncing = false
        sendBlockedUntilRefresh = false
        rawBalance = .zero
        balance = .zero
        receiveAddress = ""
        receiveAddressIndex = 0
        firstReceiveAddress = ""
        transactions = []
        transactionsRevision &+= 1
        utxos = []
        addressSessionGeneration &+= 1
        resetDeferredAddressState(clearAddresses: true)
        chainTipHeight = nil
        chainTipNetwork = nil
        lastSyncedAt = nil
        feeSuggestions = FeeRateSuggestions.fallback(for: serverConfig.network)
        errorBanner = nil
        pendingConfirmation = nil
        shouldPromptAppLock = false
        markInstallInitialized()
        hasBootstrapped = true
        loadState = .noWallet
    }

    // MARK: - Local Verified Display Cache for Pinned Vaults (Non-Secret, Backup-Excluded)

    private nonisolated static let maxTravelLockDisplayBytes = 65_536

    private nonisolated static func travelLockDisplayFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Breaker", isDirectory: true)
            .appendingPathComponent("travel-lock-display.v1.json")
    }

    private func persistTravelLockDisplayEntries(_ entries: [PinnedVaultDisplayEntry]) {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard let url = Self.travelLockDisplayFileURL() else { return }
        let previousTask = travelLockDisplayPersistenceTask
        let log = logger
        travelLockDisplayPersistenceTask = Task.detached(priority: .utility) {
            await previousTask?.value
            do {
                let data = try JSONEncoder().encode(entries)
                guard data.count <= Self.maxTravelLockDisplayBytes else { return }
                try Self.writeProtectedJSONAtomically(data, to: url, applyCompleteProtection: true)
            } catch {
                log.error("Failed to persist Travel Lock display entries")
            }
        }
    }

    private nonisolated static func loadTravelLockDisplayEntries() -> [PinnedVaultDisplayEntry] {
        guard let url = travelLockDisplayFileURL(),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.intValue,
              fileSize > 0,
              fileSize <= maxTravelLockDisplayBytes,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PinnedVaultDisplayEntry].self, from: data)
        else {
            return []
        }
        return decoded
    }

    private func deletePersistedTravelLockDisplayEntries() {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard let url = Self.travelLockDisplayFileURL() else { return }
        let previousTask = travelLockDisplayPersistenceTask
        travelLockDisplayPersistenceTask = Task.detached(priority: .utility) {
            await previousTask?.value
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Reconciles local display candidates (from `travel-lock-display.v1.json` and `savedAddresses`)
    /// strictly against the Keychain-pinned `policy.pinnedVaultScriptHashes`, dropping any entry
    /// whose derived `scriptPubKey` does not cryptographically match Keychain.
    private func refreshVerifiedPinnedVaultDisplayEntries(
        for policy: TravelLockPolicy,
        inMemoryCandidates: [PinnedVaultDisplayEntry]? = nil,
        savedAddressesOverride: [SavedAddress]? = nil
    ) {
        let diskEntries = inMemoryCandidates ?? Self.loadTravelLockDisplayEntries()
        let addressBook = savedAddressesOverride ?? savedAddresses
        var candidates: [PinnedVaultDisplayEntry] = diskEntries
        for saved in addressBook where saved.network == policy.network {
            candidates.append(
                PinnedVaultDisplayEntry(
                    label: saved.name,
                    address: saved.address,
                    network: saved.network
                )
            )
        }

        var verifiedByHash: [String: PinnedVaultDisplayEntry] = [:]
        for entry in candidates where entry.network == policy.network {
            guard !SecretRedactor.containsSecret(entry.label),
                  !SecretRedactor.containsSecret(entry.address),
                  let scriptBytes = try? engine.scriptPubKeyBytes(forAddress: entry.address, network: policy.network),
                  policy.isPinnedVaultScript(scriptBytes)
            else {
                continue
            }
            let hash = TravelLockPolicy.scriptHashHex(for: scriptBytes)
            if verifiedByHash[hash] == nil {
                verifiedByHash[hash] = entry
            }
        }

        let ordered = policy.pinnedVaultScriptHashes.compactMap { verifiedByHash[$0] }
        setIfChanged(\.pinnedVaultDisplayEntries, to: ordered)
    }

    private func persistServerConfiguration() {
        if let data = try? JSONEncoder().encode(serverConfig) {
            UserDefaults.standard.set(data, forKey: Self.serverConfigKey)
        }
    }

    private static func loadServerConfiguration() -> ServerConfiguration {
        guard let data = UserDefaults.standard.data(forKey: serverConfigKey),
              var decoded = try? JSONDecoder().decode(ServerConfiguration.self, from: data)
        else {
            return ServerConfiguration(network: .mainnet)
        }
        #if os(macOS)
        let allowLocalhost = true
        #else
        let allowLocalhost = false
        #endif
        if decoded.normalizeForAutomaticDefaults(allowLocalhost: allowLocalhost),
           let updatedData = try? JSONEncoder().encode(decoded) {
            UserDefaults.standard.set(updatedData, forKey: serverConfigKey)
        }
        return decoded
    }

    private func persistWalletProfiles() {
        if let data = try? JSONEncoder().encode(wallets) {
            UserDefaults.standard.set(data, forKey: Self.walletProfilesKey)
        }
        if let activeWalletID {
            UserDefaults.standard.set(activeWalletID.uuidString, forKey: Self.activeWalletIDKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.activeWalletIDKey)
        }
    }

    private static func loadWalletProfiles() -> [WalletProfile] {
        guard let data = UserDefaults.standard.data(forKey: walletProfilesKey),
              let decoded = try? JSONDecoder().decode([WalletProfile].self, from: data)
        else {
            return []
        }
        return decoded
    }

    private static func loadActiveWalletID() -> UUID? {
        guard let raw = UserDefaults.standard.string(forKey: activeWalletIDKey) else { return nil }
        return UUID(uuidString: raw)
    }

    private func fullScanKey(
        network: AppNetwork,
        firstAddress: String,
        walletID: UUID? = nil,
        isWatchOnly: Bool = false
    ) -> String {
        guard !firstAddress.isEmpty else { return network.rawValue }
        let fp = WalletFingerprint.recordName(firstAddress: firstAddress)
        if isWatchOnly {
            let idTag = walletID?.uuidString.lowercased() ?? "default"
            return "\(network.rawValue)|wo|\(idTag)|\(fp)"
        }
        return "\(network.rawValue)|\(fp)"
    }

    private func clearScanHistoryForRecoveredCache(scanKey: String) {
        didInitialFullScanForKey.remove(scanKey)
        if completedFullScanKeys.remove(scanKey) != nil {
            persistCompletedFullScanKeys()
        }
        if persistedLastSyncedAt.removeValue(forKey: scanKey) != nil {
            persistLastSyncedAt()
        }
        lastSuccessfulSyncAtByKey.removeValue(forKey: scanKey)
    }

    private func markFullScanCompleted(
        network: AppNetwork,
        firstAddress: String,
        walletID: UUID? = nil,
        isWatchOnly: Bool = false
    ) {
        let key = fullScanKey(
            network: network,
            firstAddress: firstAddress,
            walletID: walletID,
            isWatchOnly: isWatchOnly
        )
        didInitialFullScanForKey.insert(key)
        if completedFullScanKeys.insert(key).inserted {
            persistCompletedFullScanKeys()
        }
    }

    private func persistCompletedFullScanKeys() {
        UserDefaults.standard.set(Array(completedFullScanKeys), forKey: Self.completedFullScansKey)
    }

    private static func loadCompletedFullScanKeys() -> Set<String> {
        let array = UserDefaults.standard.stringArray(forKey: completedFullScansKey) ?? []
        return Set(array)
    }

    private func recordLastSyncedAt(
        _ date: Date,
        network: AppNetwork,
        firstAddress: String,
        walletID: UUID? = nil,
        isWatchOnly: Bool = false
    ) {
        let key = fullScanKey(
            network: network,
            firstAddress: firstAddress,
            walletID: walletID,
            isWatchOnly: isWatchOnly
        )
        persistedLastSyncedAt[key] = date
        persistLastSyncedAt()
    }

    private func persistLastSyncedAt() {
        let raw = persistedLastSyncedAt.mapValues { $0.timeIntervalSince1970 }
        UserDefaults.standard.set(raw, forKey: Self.lastSyncedAtByKey)
    }

    private static func loadPersistedLastSyncedAt() -> [String: Date] {
        guard let raw = UserDefaults.standard.dictionary(forKey: lastSyncedAtByKey) as? [String: TimeInterval] else {
            return [:]
        }
        return raw.mapValues { Date(timeIntervalSince1970: $0) }
    }

    private func recordAutoRouteHint(_ hint: PersistedAutoRouteHint, for network: AppNetwork) {
        guard persistedAutoRouteHints[network] != hint else { return }
        persistedAutoRouteHints[network] = hint
        if let data = try? JSONEncoder().encode(persistedAutoRouteHints) {
            UserDefaults.standard.set(data, forKey: Self.autoRouteHintsKey)
        }
    }

    private static func loadPersistedAutoRouteHints() -> [AppNetwork: PersistedAutoRouteHint] {
        guard let data = UserDefaults.standard.data(forKey: autoRouteHintsKey),
              let decoded = try? JSONDecoder().decode([AppNetwork: PersistedAutoRouteHint].self, from: data)
        else {
            return [:]
        }
        return decoded.filter { $0.value.isFresh() }
    }

    /// Atomically writes `data` to a freshly created `0o600` temp file inside a `0o700`,
    /// backup-excluded directory and renames it into place so no default-umask window exists.
    private nonisolated static func writeProtectedJSONAtomically(
        _ data: Data,
        to destinationURL: URL,
        applyCompleteProtection: Bool
    ) throws {
        let fm = FileManager.default
        let dir = destinationURL.deletingLastPathComponent()
        var dirAttrs: [FileAttributeKey: Any] = [.posixPermissions: NSNumber(value: Int16(0o700))]
        #if os(iOS)
        if applyCompleteProtection {
            dirAttrs[.protectionKey] = FileProtectionType.complete
        }
        #endif
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: dirAttrs)
        }
        try? fm.setAttributes(dirAttrs, ofItemAtPath: dir.path)

        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var excludedDir = dir
        try? excludedDir.setResourceValues(resourceValues)

        let tempURL = dir.appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = tempURL.path.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var writeError: Error?
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    return
                }
                offset += written
                remaining -= written
            }
        }
        if writeError == nil, Darwin.fsync(fd) != 0 {
            writeError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let closeResult = Darwin.close(fd)
        if let writeError {
            _ = Darwin.unlink(tempURL.path)
            throw writeError
        }
        if closeResult != 0 {
            _ = Darwin.unlink(tempURL.path)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        #if os(iOS)
        if applyCompleteProtection {
            try? fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: tempURL.path)
        }
        #endif
        var excludedTemp = tempURL
        try? excludedTemp.setResourceValues(resourceValues)

        if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
            let renameErrno = errno
            _ = Darwin.unlink(tempURL.path)
            throw POSIXError(POSIXErrorCode(rawValue: renameErrno) ?? .EIO)
        }

        var excludedDest = destinationURL
        try? excludedDest.setResourceValues(resourceValues)
    }

    private nonisolated static let maxCachedPriceQuoteFileBytes = 65_536

    private nonisolated static func loadFiatCurrencyPreference() -> FiatCurrency {
        guard let raw = UserDefaults.standard.string(forKey: fiatCurrencyKey),
              let currency = FiatCurrency(rawValue: raw)
        else {
            return .default
        }
        return currency
    }

    private nonisolated static func legacyPriceQuoteCacheURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Breaker", isDirectory: true)
            .appendingPathComponent("btc-price-quote.v1.json")
    }

    private nonisolated static func priceQuotesCacheURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Breaker", isDirectory: true)
            .appendingPathComponent("btc-price-quotes.v2.json")
    }

    private nonisolated static func persistCachedBTCPriceQuotes(_ quotes: [FiatCurrency: BitcoinPriceQuote]) {
        UserDefaults.standard.removeObject(forKey: cachedBTCPriceQuoteKey)
        guard let url = priceQuotesCacheURL() else { return }
        pricePersistenceQueue.async {
            let keyed = Dictionary(
                uniqueKeysWithValues: quotes.compactMap { currency, quote -> (String, BitcoinPriceQuote)? in
                    guard quote.currency == currency else { return nil }
                    return (currency.rawValue, quote)
                }
            )
            guard let data = try? JSONEncoder().encode(keyed),
                  data.count <= maxCachedPriceQuoteFileBytes
            else {
                return
            }
            try? Self.writeProtectedJSONAtomically(data, to: url, applyCompleteProtection: true)
        }
    }

    private nonisolated static func loadCachedBTCPriceQuotes() -> [FiatCurrency: BitcoinPriceQuote] {
        if let url = priceQuotesCacheURL(),
           let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileSize = (attributes[.size] as? NSNumber)?.intValue,
           fileSize > 0,
           fileSize <= maxCachedPriceQuoteFileBytes,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: BitcoinPriceQuote].self, from: data)
        {
            UserDefaults.standard.removeObject(forKey: cachedBTCPriceQuoteKey)
            var valid: [FiatCurrency: BitcoinPriceQuote] = [:]
            for (rawKey, quote) in decoded {
                guard let currency = FiatCurrency(rawValue: rawKey),
                      currency == quote.currency,
                      !quote.isStale(maxAge: BitcoinPriceQuote.maxCachedAgeSeconds)
                else {
                    continue
                }
                valid[currency] = quote
            }
            return valid
        }

        // Transparent migration from single-currency v1 disk cache.
        if let legacyURL = legacyPriceQuoteCacheURL(),
           let attributes = try? FileManager.default.attributesOfItem(atPath: legacyURL.path),
           let fileSize = (attributes[.size] as? NSNumber)?.intValue,
           fileSize > 0,
           fileSize <= maxCachedPriceQuoteFileBytes,
           let data = try? Data(contentsOf: legacyURL),
           let decoded = try? JSONDecoder().decode(BitcoinPriceQuote.self, from: data)
        {
            UserDefaults.standard.removeObject(forKey: cachedBTCPriceQuoteKey)
            guard !decoded.isStale(maxAge: BitcoinPriceQuote.maxCachedAgeSeconds) else {
                return [:]
            }
            let migrated = [decoded.currency: decoded]
            persistCachedBTCPriceQuotes(migrated)
            return migrated
        }

        // Migrate and clear any legacy UserDefaults spot-price entry so price metadata never
        // sits in iCloud-backed UserDefaults.
        if let legacyData = UserDefaults.standard.data(forKey: cachedBTCPriceQuoteKey) {
            UserDefaults.standard.removeObject(forKey: cachedBTCPriceQuoteKey)
            if let decoded = try? JSONDecoder().decode(BitcoinPriceQuote.self, from: legacyData),
               !decoded.isStale(maxAge: BitcoinPriceQuote.maxCachedAgeSeconds)
            {
                let migrated = [decoded.currency: decoded]
                persistCachedBTCPriceQuotes(migrated)
                return migrated
            }
        }
        return [:]
    }

    private static func deleteCachedBTCPriceQuote() {
        UserDefaults.standard.removeObject(forKey: cachedBTCPriceQuoteKey)
        let quoteURL = priceQuotesCacheURL()
        let legacyURL = legacyPriceQuoteCacheURL()
        pricePersistenceQueue.async {
            if let quoteURL {
                try? FileManager.default.removeItem(at: quoteURL)
            }
            if let legacyURL {
                try? FileManager.default.removeItem(at: legacyURL)
            }
        }
    }

    private nonisolated static func flushPricePersistenceQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            pricePersistenceQueue.async {
                continuation.resume()
            }
        }
    }

    /// Awaits all queued disk-erasure tasks (saved addresses, Travel Lock display cache, wallet
    /// metadata, and price caches) so full wipes complete durably on disk before returning to UI.
    private func awaitPendingWipePersistenceTasks() async {
        let savedTask = savedAddressPersistenceTask
        let travelDisplayTask = travelLockDisplayPersistenceTask
        let metadataTask = metadataPersistenceTask
        await savedTask?.value
        await travelDisplayTask?.value
        await metadataTask?.value
        await Self.flushPricePersistenceQueue()
    }

    private static func deleteEmbeddedTorDirectories() {
        let fm = FileManager.default
        if let appSupport = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
            let dataDir = appSupport.appendingPathComponent("BreakerTor/data", isDirectory: true)
            let parentDir = appSupport.appendingPathComponent("BreakerTor", isDirectory: true)
            try? fm.removeItem(at: dataDir)
            try? fm.removeItem(at: parentDir)
        }
        if let caches = try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
            let cacheDir = caches.appendingPathComponent("BreakerTor/cache", isDirectory: true)
            let parentDir = caches.appendingPathComponent("BreakerTor", isDirectory: true)
            try? fm.removeItem(at: cacheDir)
            try? fm.removeItem(at: parentDir)
        }
    }

    private func clearAllLocalStateOnFullWipe() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.cachedBTCPriceQuoteKey)
        defaults.removeObject(forKey: Self.autoRouteHintsKey)
        defaults.removeObject(forKey: Self.serverConfigKey)
        defaults.removeObject(forKey: Self.completedFullScansKey)
        defaults.removeObject(forKey: Self.legacyCompletedFullScansKey)
        defaults.removeObject(forKey: Self.lastSyncedAtByKey)

        btcPriceQuotesByCurrency = [:]
        lastBTCPriceFetchAtByCurrency.removeAll()
        lastPersistedBTCPriceQuoteAtByCurrency.removeAll()
        btcPriceConsecutiveFailures = 0
        btcPriceHistoriesByCurrency = [:]
        priceHistoryError = nil
        persistedAutoRouteHints.removeAll()
        serverConfig = ServerConfiguration(network: .mainnet)
        didInitialFullScanForKey.removeAll()
        completedFullScanKeys.removeAll()
        persistedLastSyncedAt.removeAll()
        lastSuccessfulSyncAtByKey.removeAll()
        lastFeeFetchAtByNetwork.removeAll()
        resetCelebrationTracking(clearAll: true)

        Self.deleteCachedBTCPriceQuote()
        Self.deleteCachedBTCPriceHistories()
        Self.deleteEmbeddedTorDirectories()
    }

    private nonisolated static let maxCachedPriceHistoryFileBytes = 4 * 1_024 * 1_024

    private nonisolated static func legacyPriceHistoryCacheURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Breaker", isDirectory: true)
            .appendingPathComponent("btc-price-history.v1.json")
    }

    private nonisolated static func priceHistoryCacheURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Breaker", isDirectory: true)
            .appendingPathComponent("btc-price-history.v2.json")
    }

    private nonisolated static func persistCachedBTCPriceHistories(
        _ histories: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]]
    ) {
        guard let url = priceHistoryCacheURL() else { return }
        pricePersistenceQueue.async {
            var keyed: [String: [String: BitcoinPriceHistory]] = [:]
            for (currency, byTimeframe) in histories {
                let validForCurrency = Dictionary(
                    uniqueKeysWithValues: byTimeframe.compactMap { tf, history -> (String, BitcoinPriceHistory)? in
                        guard history.currency == currency, history.timeframe == tf else { return nil }
                        return (tf.rawValue, history)
                    }
                )
                if !validForCurrency.isEmpty {
                    keyed[currency.rawValue] = validForCurrency
                }
            }
            guard let data = try? JSONEncoder().encode(keyed),
                  data.count <= maxCachedPriceHistoryFileBytes
            else {
                return
            }
            try? Self.writeProtectedJSONAtomically(data, to: url, applyCompleteProtection: true)
        }
    }

    private nonisolated static func loadCachedBTCPriceHistories() -> [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]] {
        if let url = priceHistoryCacheURL(),
           let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileSize = (attributes[.size] as? NSNumber)?.intValue,
           fileSize > 0,
           fileSize <= maxCachedPriceHistoryFileBytes,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: [String: BitcoinPriceHistory]].self, from: data)
        {
            var result: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]] = [:]
            for (rawCurrency, rawTimeframes) in decoded {
                guard let currency = FiatCurrency(rawValue: rawCurrency) else { continue }
                var perCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory] = [:]
                for (rawTF, history) in rawTimeframes {
                    guard let timeframe = BitcoinPriceTimeframe(rawValue: rawTF),
                          timeframe == history.timeframe,
                          currency == history.currency,
                          !history.isStale(maxAge: timeframe.maxCachedAgeSeconds)
                    else {
                        continue
                    }
                    perCurrency[timeframe] = history
                }
                if !perCurrency.isEmpty {
                    result[currency] = perCurrency
                }
            }
            return result
        }

        // Transparent migration from single-currency v1 disk cache.
        if let legacyURL = legacyPriceHistoryCacheURL(),
           let attributes = try? FileManager.default.attributesOfItem(atPath: legacyURL.path),
           let fileSize = (attributes[.size] as? NSNumber)?.intValue,
           fileSize > 0,
           fileSize <= maxCachedPriceHistoryFileBytes,
           let data = try? Data(contentsOf: legacyURL),
           let decoded = try? JSONDecoder().decode([String: BitcoinPriceHistory].self, from: data)
        {
            var migrated: [BitcoinPriceTimeframe: BitcoinPriceHistory] = [:]
            for (rawKey, history) in decoded {
                guard let timeframe = BitcoinPriceTimeframe(rawValue: rawKey),
                      timeframe == history.timeframe,
                      history.currency == .usd,
                      !history.isStale(maxAge: timeframe.maxCachedAgeSeconds)
                else {
                    continue
                }
                migrated[timeframe] = history
            }
            if !migrated.isEmpty {
                let result: [FiatCurrency: [BitcoinPriceTimeframe: BitcoinPriceHistory]] = [.usd: migrated]
                persistCachedBTCPriceHistories(result)
                return result
            }
        }
        return [:]
    }

    private static func deleteCachedBTCPriceHistories() {
        let historyURL = priceHistoryCacheURL()
        let legacyURL = legacyPriceHistoryCacheURL()
        pricePersistenceQueue.async {
            if let historyURL {
                try? FileManager.default.removeItem(at: historyURL)
            }
            if let legacyURL {
                try? FileManager.default.removeItem(at: legacyURL)
            }
        }
    }

    private nonisolated static let maxSavedAddressesFileBytes = 2 * 1_024 * 1_024

    private nonisolated static func savedAddressesFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Breaker", isDirectory: true)
            .appendingPathComponent("saved-addresses.v1.json")
    }

    private func persistSavedAddresses() {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard let url = Self.savedAddressesFileURL() else { return }
        let entries = savedAddresses
        let previousTask = savedAddressPersistenceTask
        let log = logger
        savedAddressPersistenceTask = Task.detached(priority: .utility) {
            await previousTask?.value
            do {
                let data = try JSONEncoder().encode(entries)
                guard data.count <= Self.maxSavedAddressesFileBytes else {
                    log.error("Saved addresses payload exceeded size limit")
                    return
                }
                try Self.writeProtectedJSONAtomically(data, to: url, applyCompleteProtection: true)
            } catch {
                log.error("Failed to persist saved addresses")
            }
        }
    }

    private nonisolated static func loadSavedAddresses() -> [SavedAddress] {
        guard let url = savedAddressesFileURL(),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.intValue,
              fileSize > 0,
              fileSize <= maxSavedAddressesFileBytes,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([SavedAddress].self, from: data)
        else {
            return []
        }
        var validated: [SavedAddress] = []
        var seenKeys: Set<String> = []
        for entry in decoded {
            guard !SecretRedactor.containsSecret(entry.name),
                  !SecretRedactor.containsSecret(entry.address),
                  let cleanName = try? SavedAddress.validateName(entry.name),
                  let canonicalAddress = try? AddressValidator.validate(entry.address, for: entry.network)
            else {
                continue
            }
            let dedupeKey = "\(entry.network.rawValue)|\(SavedAddress.normalizedAddressKey(for: canonicalAddress))"
            guard seenKeys.insert(dedupeKey).inserted else { continue }
            validated.append(
                SavedAddress(
                    id: entry.id,
                    name: cleanName,
                    address: canonicalAddress,
                    network: entry.network,
                    createdAt: entry.createdAt,
                    updatedAt: entry.updatedAt,
                    lastUsedAt: entry.lastUsedAt
                )
            )
        }
        return SavedAddressBook.sorted(validated)
    }

    private func deletePersistedSavedAddresses() {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        guard let url = Self.savedAddressesFileURL() else { return }
        let previousTask = savedAddressPersistenceTask
        savedAddressPersistenceTask = Task.detached(priority: .utility) {
            await previousTask?.value
            try? FileManager.default.removeItem(at: url)
        }
    }

    #if DEBUG
    /// Populates realistic, deterministic fake Bitcoin wallet data in memory for App Store screenshots.
    /// Never reads or writes Keychain, UserDefaults, or the network.
    private func applyScreenshotDemoState() {
        let vaultID = UUID(uuidString: "11111111-1111-4111-8111-111111111111") ?? UUID()
        let dailyID = UUID(uuidString: "22222222-2222-4222-8222-222222222222") ?? UUID()
        let coldStorageID = UUID(uuidString: "33333333-3333-4333-8333-333333333333") ?? UUID()

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        func demoDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)) ?? Date()
        }

        let syncTime = demoDate(year: 2026, month: 12, day: 28, hour: 9, minute: 41)

        // Official BIP84 mainnet test vector zpub for deterministic watch-only demo wallet.
        let demoWatchOnlyZpub = "zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs"
        let demoWatchOnlyConfig: WatchOnlyWalletConfig = (try? ExtendedPublicKey.validate(demoWatchOnlyZpub, for: .mainnet).watchOnlyConfig())
            ?? WatchOnlyWalletConfig(
                extendedPublicKey: demoWatchOnlyZpub,
                bip32PublicKey: "xpub6CatWdiZiodmUeTDp8LT5or8nmbKNcuyvz7WyksVFkKB4RHwCD3XyuvPEbvqAQY3rAPshWcMLoP2fMFMKHPJ4ZeZXYuUhLv1VmrjPc7PW6V",
                scriptType: .bip84NativeSegwit,
                isTestNetwork: false,
                keyDepth: 3,
                childNumber: 0x8000_0000,
                parentFingerprintHex: "73c5da0a"
            )

        wallets = [
            WalletProfile(
                id: vaultID,
                name: "Vault",
                keychainAccount: "demo-vault",
                isImportedKey: false,
                hasPassphrase: false,
                fingerprint: "demo-vault",
                createdAt: demoDate(year: 2026, month: 11, day: 1, hour: 9, minute: 41)
            ),
            WalletProfile(
                id: dailyID,
                name: "Daily",
                keychainAccount: "demo-daily",
                isImportedKey: false,
                hasPassphrase: false,
                fingerprint: "demo-daily",
                createdAt: demoDate(year: 2026, month: 11, day: 15, hour: 9, minute: 41)
            ),
            WalletProfile(
                id: coldStorageID,
                name: "Cold Storage",
                watchOnly: demoWatchOnlyConfig,
                fingerprint: "demo-cold-storage",
                createdAt: demoDate(year: 2026, month: 12, day: 1, hour: 9, minute: 41)
            ),
        ]
        activeWalletID = vaultID
        activeWalletKind = .seed
        activeWatchOnlyConfig = nil
        hasPassphrase = false
        isImportedKeyWallet = false
        serverConfig = ServerConfiguration(network: .mainnet)

        let spendable = BitcoinAmount(satoshis: 84_250_000) // 0.8425 BTC
        balance = WalletBalanceSummary(
            confirmed: spendable,
            trustedPending: .zero,
            untrustedPending: .zero,
            immature: .zero,
            spendable: spendable,
            total: spendable
        )
        rawBalance = balance

        receiveAddress = "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu"
        receiveAddressIndex = 4
        firstReceiveAddress = "bc1qyjuu4f8z5qdprha95s6ujdynpepyxta6xc57em"

        let demoTipHeight: UInt32 = 924_820
        chainTipHeight = demoTipHeight
        chainTipNetwork = .mainnet

        transactions = [
            WalletTransactionItem(
                txid: "a4b8f19c2e7d06a14f83b2c9e5d10478f2a9c6b3d8e1047a9c2f5b8e1d4a7c03",
                sentSatoshis: 0,
                receivedSatoshis: 50_000_000,
                balanceDelta: 50_000_000,
                feeSatoshis: 423,
                feeRateSatPerVb: 3,
                vsize: 141,
                isConfirmed: true,
                confirmationHeight: 924_810,
                confirmations: WalletTransactionItem.confirmationCount(
                    isConfirmed: true,
                    confirmationHeight: 924_810,
                    chainTipHeight: demoTipHeight
                ),
                timestamp: demoDate(year: 2026, month: 12, day: 28, hour: 6, minute: 41)
            ),
            WalletTransactionItem(
                txid: "b7c3e20d5f1a8492c6e0d3b7a1f58429e0c4d7b2a6f91358c2e5a8d1b4f70932",
                sentSatoshis: 4_250_000,
                receivedSatoshis: 0,
                balanceDelta: -4_250_000,
                feeSatoshis: 564,
                feeRateSatPerVb: 4,
                vsize: 141,
                isConfirmed: true,
                confirmationHeight: 924_692,
                confirmations: WalletTransactionItem.confirmationCount(
                    isConfirmed: true,
                    confirmationHeight: 924_692,
                    chainTipHeight: demoTipHeight
                ),
                timestamp: demoDate(year: 2026, month: 12, day: 27, hour: 7, minute: 41)
            ),
            WalletTransactionItem(
                txid: "c9d5f31e7a2b9503d7f1e4c8b2a69530f1d5e8c3b7a02469d3f6b9e2c5a81043",
                sentSatoshis: 0,
                receivedSatoshis: 25_000_000,
                balanceDelta: 25_000_000,
                feeSatoshis: 282,
                feeRateSatPerVb: 2,
                vsize: 141,
                isConfirmed: true,
                confirmationHeight: 924_244,
                confirmations: WalletTransactionItem.confirmationCount(
                    isConfirmed: true,
                    confirmationHeight: 924_244,
                    chainTipHeight: demoTipHeight
                ),
                timestamp: demoDate(year: 2026, month: 12, day: 24, hour: 9, minute: 41)
            ),
            WalletTransactionItem(
                txid: "d1e7a42f8b3c0614e8a2f5d9c3b70641a2e6f9d4c8b13570e4a7c0f3d6b92154",
                sentSatoshis: 0,
                receivedSatoshis: 15_000_000,
                balanceDelta: 15_000_000,
                feeSatoshis: 282,
                feeRateSatPerVb: 2,
                vsize: 141,
                isConfirmed: true,
                confirmationHeight: 923_521,
                confirmations: WalletTransactionItem.confirmationCount(
                    isConfirmed: true,
                    confirmationHeight: 923_521,
                    chainTipHeight: demoTipHeight
                ),
                timestamp: demoDate(year: 2026, month: 12, day: 19, hour: 9, minute: 41)
            ),
            WalletTransactionItem(
                txid: "e3f9b53a9c4d1725f9b3a6e0d4c81752b3f7a0e5d9c24681f5b8d1a4e7c03265",
                sentSatoshis: 1_500_000,
                receivedSatoshis: 0,
                balanceDelta: -1_500_000,
                feeSatoshis: 282,
                feeRateSatPerVb: 2,
                vsize: 141,
                isConfirmed: true,
                confirmationHeight: 922_518,
                confirmations: WalletTransactionItem.confirmationCount(
                    isConfirmed: true,
                    confirmationHeight: 922_518,
                    chainTipHeight: demoTipHeight
                ),
                timestamp: demoDate(year: 2026, month: 12, day: 12, hour: 9, minute: 41)
            ),
        ]

        utxos = [
            WalletUTXO(
                outpoint: UTXOOutpoint(
                    txid: "a4b8f19c2e7d06a14f83b2c9e5d10478f2a9c6b3d8e1047a9c2f5b8e1d4a7c03",
                    vout: 0
                ),
                amount: BitcoinAmount(satoshis: 50_000_000),
                chain: .receive,
                derivationIndex: 3,
                address: "bc1qclk32u9endn3wplarhvplryf823hvk9d2n8x0m",
                derivationPath: "m/84'/0'/0'/0/3",
                confirmationStatus: .confirmed(confirmations: 11, blockHeight: 924_810),
                confirmations: 11,
                blockHeight: 924_810,
                timestamp: demoDate(year: 2026, month: 12, day: 28, hour: 6, minute: 41)
            ),
            WalletUTXO(
                outpoint: UTXOOutpoint(
                    txid: "c9d5f31e7a2b9503d7f1e4c8b2a69530f1d5e8c3b7a02469d3f6b9e2c5a81043",
                    vout: 0
                ),
                amount: BitcoinAmount(satoshis: 25_000_000),
                chain: .receive,
                derivationIndex: 2,
                address: "bc1qcsrzxhwn05ruw28vqryfnpwfqjtdacszndu3us",
                derivationPath: "m/84'/0'/0'/0/2",
                confirmationStatus: .confirmed(confirmations: 577, blockHeight: 924_244),
                confirmations: 577,
                blockHeight: 924_244,
                timestamp: demoDate(year: 2026, month: 12, day: 24, hour: 9, minute: 41)
            ),
            WalletUTXO(
                outpoint: UTXOOutpoint(
                    txid: "d1e7a42f8b3c0614e8a2f5d9c3b70641a2e6f9d4c8b13570e4a7c0f3d6b92154",
                    vout: 1
                ),
                amount: BitcoinAmount(satoshis: 9_250_000),
                chain: .receive,
                derivationIndex: 1,
                address: "bc1qsj26nxhe7krr4u3m4km3edk6flan4cg88pxpns",
                derivationPath: "m/84'/0'/0'/0/1",
                confirmationStatus: .confirmed(confirmations: 1_300, blockHeight: 923_521),
                confirmations: 1_300,
                blockHeight: 923_521,
                timestamp: demoDate(year: 2026, month: 12, day: 19, hour: 9, minute: 41)
            ),
        ]

        addresses = [
            WalletAddressItem(
                address: "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu",
                chain: .receive,
                index: 4,
                derivationPath: "m/84'/0'/0'/0/4",
                isUsed: false,
                transactionCount: 0,
                balanceSatoshis: 0,
                totalReceivedSatoshis: 0,
                utxoCount: 0,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1qclk32u9endn3wplarhvplryf823hvk9d2n8x0m",
                chain: .receive,
                index: 3,
                derivationPath: "m/84'/0'/0'/0/3",
                isUsed: true,
                transactionCount: 1,
                balanceSatoshis: 50_000_000,
                totalReceivedSatoshis: 50_000_000,
                utxoCount: 1,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1qcsrzxhwn05ruw28vqryfnpwfqjtdacszndu3us",
                chain: .receive,
                index: 2,
                derivationPath: "m/84'/0'/0'/0/2",
                isUsed: true,
                transactionCount: 1,
                balanceSatoshis: 25_000_000,
                totalReceivedSatoshis: 25_000_000,
                utxoCount: 1,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1qsj26nxhe7krr4u3m4km3edk6flan4cg88pxpns",
                chain: .receive,
                index: 1,
                derivationPath: "m/84'/0'/0'/0/1",
                isUsed: true,
                transactionCount: 2,
                balanceSatoshis: 9_250_000,
                totalReceivedSatoshis: 15_000_000,
                utxoCount: 1,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1qyjuu4f8z5qdprha95s6ujdynpepyxta6xc57em",
                chain: .receive,
                index: 0,
                derivationPath: "m/84'/0'/0'/0/0",
                isUsed: true,
                transactionCount: 2,
                balanceSatoshis: 0,
                totalReceivedSatoshis: 5_750_000,
                utxoCount: 0,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1qc58pw48hasjdjn9zt0fvwpgwm88dr8mg0h2sx5",
                chain: .change,
                index: 1,
                derivationPath: "m/84'/0'/0'/1/1",
                isUsed: false,
                transactionCount: 0,
                balanceSatoshis: 0,
                totalReceivedSatoshis: 0,
                utxoCount: 0,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1q97cms6lr3tfxf9qq82k0j254rl32r9w7sj29ty",
                chain: .change,
                index: 0,
                derivationPath: "m/84'/0'/0'/1/0",
                isUsed: true,
                transactionCount: 2,
                balanceSatoshis: 0,
                totalReceivedSatoshis: 4_250_000,
                utxoCount: 0,
                isRevealed: true
            ),
        ]

        addressesLoadedForAddressGeneration = addressSessionGeneration
        addressLoadState = .loaded
        savedAddresses = SavedAddressBook.sorted([
            SavedAddress(
                id: UUID(uuidString: "44444444-4444-4444-8444-444444444441") ?? UUID(),
                name: "Hardware Vault",
                address: "bc1q9vza2e8x573nczrlzms0wvx3gsqjx7vavgkx0l",
                network: .mainnet,
                createdAt: demoDate(year: 2026, month: 11, day: 10, hour: 9, minute: 0),
                updatedAt: demoDate(year: 2026, month: 11, day: 10, hour: 9, minute: 0),
                lastUsedAt: demoDate(year: 2026, month: 12, day: 27, hour: 7, minute: 41)
            ),
            SavedAddress(
                id: UUID(uuidString: "44444444-4444-4444-8444-444444444442") ?? UUID(),
                name: "Alice",
                address: "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0",
                network: .mainnet,
                createdAt: demoDate(year: 2026, month: 11, day: 22, hour: 14, minute: 15),
                updatedAt: demoDate(year: 2026, month: 11, day: 22, hour: 14, minute: 15),
                lastUsedAt: demoDate(year: 2026, month: 12, day: 12, hour: 9, minute: 41)
            ),
            SavedAddress(
                id: UUID(uuidString: "44444444-4444-4444-8444-444444444443") ?? UUID(),
                name: "Cold Storage",
                address: "1BgGZ9tcN4rm9KBzDn7KprQz87SZ26SAMH",
                network: .mainnet,
                createdAt: demoDate(year: 2026, month: 12, day: 4, hour: 11, minute: 30),
                updatedAt: demoDate(year: 2026, month: 12, day: 4, hour: 11, minute: 30),
                lastUsedAt: nil
            ),
        ])
        feeSuggestions = FeeRateSuggestions(
            fastSatPerVb: 12,
            normalSatPerVb: 6,
            economySatPerVb: 2,
            isLiveEstimate: true
        )
        fiatCurrency = .usd
        if let demoQuote = BitcoinPriceQuote(
            pricePerBTC: 104_280,
            currency: .usd,
            fetchedAt: Date(),
            serverTimestamp: syncTime,
            source: "mempool.space"
        ) {
            btcPriceQuotesByCurrency = [.usd: demoQuote]
        }
        selectedPriceTimeframe = .day
        btcPriceHistoriesByCurrency = [
            .usd: Dictionary(
                uniqueKeysWithValues: BitcoinPriceTimeframe.allCases.map { timeframe in
                    (
                        timeframe,
                        BitcoinPriceHistory.demoHistory(
                            for: timeframe,
                            currency: .usd,
                            anchorPrice: 104_280,
                            now: syncTime
                        )
                    )
                }
            )
        ]
        isLoadingPriceHistory = false
        priceHistoryError = nil
        isSyncing = false
        isFullScanning = false
        isAwaitingInitialSync = false
        hasProvisionalSyncData = false
        needsFullScanRetry = false
        syncStage = .idle
        syncProgress = nil
        lastSyncedAt = syncTime
        errorBanner = nil
        shouldPromptAppLock = false
        loadState = .ready
    }
    #endif
}
