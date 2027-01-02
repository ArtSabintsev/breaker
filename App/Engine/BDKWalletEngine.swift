import BitcoinDevKit
import Foundation
import Network
import OSLog
import WalletCore

/// High-level sync stage surfaced to the UI so initial wallet syncs always show crisp forward progress.
enum WalletSyncStage: Equatable, Sendable {
    case idle
    case connecting
    case checkingAddresses
    case scanningHistory
    case deepScanning
}

/// Snapshot of public wallet state returned by `BDKWalletEngine` to the UI layer.
struct WalletSnapshot: Sendable {
    let network: AppNetwork
    let balance: WalletBalanceSummary
    let currentReceiveAddress: String
    let currentReceiveIndex: UInt32
    let firstReceiveAddress: String
    /// Set of currently revealed, unused external (receive) addresses, computed at zero extra cost
    /// alongside `currentReceiveAddress` so `WalletStore` immediately detects when a user-cycled
    /// receive address receives funds even when `addresses == nil`.
    let unusedReceiveAddresses: Set<String>
    let transactions: [WalletTransactionItem]
    let utxos: [WalletUTXO]
    let addresses: [WalletAddressItem]?
    let chainTipHeight: UInt32?
    let lastSyncedAt: Date?
    let revealedScriptCount: Int
    /// `true` when one or more locally broadcast transactions have not yet been observed in the
    /// remote server's mempool/chain and are being preserved locally inside the propagation grace window.
    let hasUnindexedLocalBroadcasts: Bool
    /// `true` when `openWallet` detected a corrupted local SQLite cache and rebuilt a clean database
    /// from the wallet's public descriptors (signaling `WalletStore` to run a fresh full scan).
    let didRecoverCorruptCache: Bool

    init(
        network: AppNetwork,
        balance: WalletBalanceSummary,
        currentReceiveAddress: String,
        currentReceiveIndex: UInt32,
        firstReceiveAddress: String,
        unusedReceiveAddresses: Set<String>,
        transactions: [WalletTransactionItem],
        utxos: [WalletUTXO],
        addresses: [WalletAddressItem]?,
        chainTipHeight: UInt32?,
        lastSyncedAt: Date?,
        revealedScriptCount: Int,
        hasUnindexedLocalBroadcasts: Bool,
        didRecoverCorruptCache: Bool = false
    ) {
        self.network = network
        self.balance = balance
        self.currentReceiveAddress = currentReceiveAddress
        self.currentReceiveIndex = currentReceiveIndex
        self.firstReceiveAddress = firstReceiveAddress
        self.unusedReceiveAddresses = unusedReceiveAddresses
        self.transactions = transactions
        self.utxos = utxos
        self.addresses = addresses
        self.chainTipHeight = chainTipHeight
        self.lastSyncedAt = lastSyncedAt
        self.revealedScriptCount = revealedScriptCount
        self.hasUnindexedLocalBroadcasts = hasUnindexedLocalBroadcasts
        self.didRecoverCorruptCache = didRecoverCorruptCache
    }
}

/// Result returned by `BDKWalletEngine.signAndBroadcast(...)` and `rebroadcastLastSignedTransaction(...)`,
/// pairing the broadcast transaction ID with the immediate post-broadcast local snapshot.
struct BroadcastExecutionResult: Sendable {
    let txid: String
    let snapshot: WalletSnapshot?
}

/// Incremental progressive update emitted by `BDKWalletEngine.sync(...)` while a scan is in flight.
struct WalletSyncPartialUpdate: Sendable {
    /// Strictly monotonic per `sync()` invocation (`1, 2, 3, ...`) so UI ignores out-of-order deliveries.
    let sequence: UInt64
    /// Current sync stage at the time of emission.
    let stage: WalletSyncStage
    /// Cumulative BDK wallet snapshot so far (`addresses == nil`, `lastSyncedAt == nil`,
    /// built with `cacheConfirmedTransactions: false`).
    let snapshot: WalletSnapshot
    /// Lightweight scan progress counters.
    let progress: WalletSyncProgress
}

/// Result of probing a single BIP script standard (`BIP84`, `BIP86`, `BIP49`, or `BIP44`)
/// during automatic recovery-phrase import.
struct SeedScriptProbeResult: Identifiable, Equatable, Sendable {
    var id: String { scriptType.rawValue }
    let scriptType: WatchOnlyScriptType
    let accountIndex: UInt32
    let firstAddress: String
    let balanceSatoshis: UInt64
    let transactionCount: Int

    var hasActivity: Bool {
        transactionCount > 0 || balanceSatoshis > 0
    }

    var balance: BitcoinAmount {
        BitcoinAmount(satoshis: balanceSatoshis)
    }
}

/// Summary of an ephemeral multi-script probe across BIP84, BIP86, BIP49, and BIP44.
struct SeedScriptProbeReport: Equatable, Sendable {
    let network: AppNetwork
    let accountIndex: UInt32
    let results: [SeedScriptProbeResult]
    let didReachNetwork: Bool
    let errorMessage: String?
    /// Script types whose probe failed or was incomplete (non-empty on partial network failure).
    let failedScriptTypes: [WatchOnlyScriptType]

    init(
        network: AppNetwork,
        accountIndex: UInt32,
        results: [SeedScriptProbeResult],
        didReachNetwork: Bool,
        errorMessage: String?,
        failedScriptTypes: [WatchOnlyScriptType] = []
    ) {
        self.network = network
        self.accountIndex = accountIndex
        self.results = results
        self.didReachNetwork = didReachNetwork
        self.errorMessage = errorMessage
        self.failedScriptTypes = failedScriptTypes
    }

    var activeResults: [SeedScriptProbeResult] {
        results.filter(\.hasActivity)
    }

    /// `true` when every script format was probed successfully without errors.
    var isComplete: Bool {
        didReachNetwork && failedScriptTypes.isEmpty
    }
}

/// Watch-only public keys. Never includes a seed, passphrase, or private key.
struct WatchOnlyExport: Sendable, Equatable {
    let network: AppNetwork
    let isImportedKey: Bool
    let isWatchOnly: Bool
    let scriptType: WatchOnlyScriptType
    let derivationPath: String?
    /// BIP32 account public key (`xpub` on mainnet, `tpub` on test networks).
    let xpub: String?
    /// SLIP-132 BIP49 public key (`ypub` on mainnet, `upub` on test networks) for Nested SegWit wallets.
    let ypub: String?
    /// SLIP-132 BIP84 public key (`zpub` on mainnet, `vpub` on test networks) for Native SegWit wallets.
    let zpub: String?
    /// Canonical BIP-389 multipath public output descriptor (`tr(...)`, `wpkh(...)`, `sh(wpkh(...))`, or `pkh(...)`)
    /// with BIP-380 checksum, enabling lossless watch-only interop (especially for Taproot / BIP86).
    let publicDescriptor: String?
    /// Single-key wallets have no account XPUB; watchers can use this address instead.
    let singleAddress: String?

    init(
        network: AppNetwork,
        isImportedKey: Bool,
        isWatchOnly: Bool = false,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        derivationPath: String?,
        xpub: String?,
        ypub: String? = nil,
        zpub: String?,
        publicDescriptor: String? = nil,
        singleAddress: String?
    ) {
        self.network = network
        self.isImportedKey = isImportedKey
        self.isWatchOnly = isWatchOnly
        self.scriptType = scriptType
        self.derivationPath = derivationPath
        self.xpub = xpub
        self.ypub = ypub
        self.zpub = zpub
        self.publicDescriptor = publicDescriptor
        self.singleAddress = singleAddress
    }
}

/// Source material used to derive descriptors and open a wallet in `BDKWalletEngine`.
/// Watch-only wallets carry only public extended keys/descriptors and never touch private key material.
enum WalletDescriptorSource: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case secret(
        WalletSecret,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        accountIndex: UInt32 = 0
    )
    case watchOnly(WatchOnlyWalletConfig)

    var description: String {
        "WalletDescriptorSource(kind: \(kind.rawValue), scriptType: \(scriptType.rawValue), accountIndex: \(accountIndex))"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "kind": kind.rawValue,
                "scriptType": scriptType.rawValue,
                "accountIndex": accountIndex,
                "secret": "<REDACTED>",
            ]
        )
    }

    var kind: WalletKind {
        switch self {
        case .secret(.mnemonic, _, _): return .seed
        case .secret(.importedWIF, _, _): return .singleKey
        case .watchOnly: return .watchOnly
        }
    }

    var isWatchOnly: Bool { kind == .watchOnly }
    var isSingleKey: Bool { kind == .singleKey }

    var hasPassphrase: Bool {
        if case .secret(let secret, _, _) = self { return secret.hasPassphrase }
        return false
    }

    var scriptType: WatchOnlyScriptType {
        switch self {
        case .secret(.mnemonic, let scriptType, _):
            return scriptType
        case .secret(.importedWIF, _, _):
            return .bip84NativeSegwit
        case .watchOnly(let config):
            return config.scriptType
        }
    }

    var accountIndex: UInt32 {
        switch self {
        case .secret(.mnemonic, _, let accountIndex):
            return accountIndex
        case .secret(.importedWIF, _, _), .watchOnly:
            return 0
        }
    }

    var watchOnlyConfig: WatchOnlyWalletConfig? {
        if case .watchOnly(let config) = self { return config }
        return nil
    }

    var secret: WalletSecret? {
        if case .secret(let secret, _, _) = self { return secret }
        return nil
    }
}

/// Lightweight read-only context for preparing an RBF Bump Fee or Attempt to Cancel sheet.
struct RBFTransactionContext: Equatable, Sendable {
    let txid: String
    let originalFeeSatoshis: UInt64
    let originalVsize: UInt64
    let originalFeeRateSatPerVb: UInt64
    let originalInputCount: Int
    let originalExternalTotalSatoshis: UInt64
    let hasChangeOutput: Bool
    let hasSpareSpendableUTXO: Bool
    let estimatedBumpVsize: UInt64
    let estimatedCancelVsize: UInt64
    let minimumBumpFeeRateSatPerVb: UInt64
    let minimumBumpTotalFeeSatoshis: UInt64
    let minimumCancelFeeRateSatPerVb: UInt64
    let minimumCancelTotalFeeSatoshis: UInt64
    let canAttemptCancel: Bool
    let primaryRecipientAddress: String?
}

/// Lightweight read-only context for preparing a CPFP Accelerate Incoming sheet.
struct CPFPTransactionContext: Equatable, Sendable {
    let parentTxid: String
    let parentFeeInfo: ParentTransactionFeeInfo
    let unconfirmedOutputCount: Int
    let unconfirmedTotalSatoshis: UInt64
    let confirmedAvailableSatoshis: UInt64
    let confirmedUTXOCount: Int
    let estimatedChildVsize: UInt64
    let minimumTargetPackageFeeRateSatPerVb: UInt64
}

/// Domain errors surfaced by `BDKWalletEngine` across wallet loading, syncing, PSBT signing,
/// RBF/CPFP acceleration, and Travel Lock enforcement.
enum WalletEngineError: Error, LocalizedError {
    case walletNotLoaded
    case invalidMnemonic
    case invalidPrivateKey
    case invalidExtendedPublicKey
    case importedKeyNetworkMismatch(target: AppNetwork)
    case watchOnlyNetworkMismatch(target: AppNetwork)
    case watchOnlyCannotSend
    case invalidAddressForNetwork(AppNetwork)
    case networkMismatchDuringSigning(expected: AppNetwork, active: AppNetwork)
    case signingIncomplete
    case transactionChangedBeforeSigning
    case selectedInputsChangedBeforeSigning
    case amountBelowDust(minimumSats: UInt64)
    case insufficientFunds(neededSats: UInt64?, availableSats: UInt64?)
    case insufficientConfirmedFunds(neededSats: UInt64, confirmedSats: UInt64, unconfirmedSats: UInt64)
    case insufficientSelectedFunds(neededSats: UInt64?, selectedSats: UInt64?)
    case noSelectedCoins
    case duplicateSelectedCoin
    case selectedCoinUnavailable
    case selectedCoinFrozen
    case selectedCoinImmature(remainingConfirmations: UInt32)
    case noSpendableCoins
    case feeTooLow(detail: String)
    case broadcastInProgress
    case staleSession
    case esploraFailure(String)
    case wrongServerNetwork(expected: AppNetwork, serverIsMainnet: Bool)
    case couldNotPrepare(String)
    case broadcastFailed(String)
    case broadcastTorFailed(String)
    case torBroadcastUnavailable(detail: String)
    case torSyncUnavailable(String)
    case noPendingSignedPayment
    case sendBlockedUntilRefresh
    case cannotSendToOwnAddress
    case transactionNotFound
    case transactionAlreadyConfirmed
    case rbfNotPossibleNoFunds
    case rbfFeeRateTooLow(minimumSatPerVb: UInt64)
    case rbfFeeIncreaseTooSmall(minimumFeeSats: UInt64)
    case singleKeyCannotSelfSweep
    case singleKeyCannotConsolidate
    case consolidationNeedsAtLeastTwoCoins
    case consolidationBlockedByTravelLock
    case cpfpBlockedByTravelLock
    case cpfpParentFeeUnavailable(detail: String)
    case cpfpNoUnconfirmedOutputs
    case cpfpTargetRateTooLow(minimumSatPerVb: UInt64)
    case cpfpInsufficientFunds(availableSats: UInt64, requiredFeeSats: UInt64, minimumOutputSats: UInt64)
    case cpfpMempoolLimitExceeded(detail: String)
    case travelLockPolicyUnreadable
    case travelLockNetworkMismatch(lockedNetwork: AppNetwork, attemptedNetwork: AppNetwork)
    case travelLockRecipientNotAllowed
    case travelLockFeeExceedsCap(String)

    var errorDescription: String? {
        switch self {
        case .walletNotLoaded:
            return "Your wallet isn't open yet. Wait a moment and try again."
        case .invalidMnemonic:
            return "These recovery words couldn't be read. Check the spelling and order of each word."
        case .invalidPrivateKey:
            return "This private key couldn't be read. Check that you copied the whole compressed key for the active network."
        case .invalidExtendedPublicKey:
            return "This public key or descriptor couldn't be read. Check that you copied the whole extended public key or public descriptor."
        case .importedKeyNetworkMismatch(let target):
            return target.isTestNetwork
                ? "This wallet was imported from a Mainnet private key and can't be switched to \(target.displayName)."
                : "This wallet was imported from a test-network private key and can't be switched to Mainnet."
        case .watchOnlyNetworkMismatch(let target):
            return target.isTestNetwork
                ? "This watch-only wallet uses a Mainnet public key and can't be switched to \(target.displayName)."
                : "This watch-only wallet uses a test-network public key and can't be switched to Mainnet."
        case .watchOnlyCannotSend:
            return "Watch-only wallets have no private keys and can't sign or send transactions."
        case .invalidAddressForNetwork(let network):
            return "This address can't be used on \(network.displayName)."
        case .networkMismatchDuringSigning:
            return "The network changed while you were reviewing this payment. Nothing was sent. Start the payment again."
        case .signingIncomplete:
            return "Couldn't sign this payment. Nothing was sent."
        case .transactionChangedBeforeSigning:
            return "The payment changed before signing. Nothing was sent. Review it again."
        case .selectedInputsChangedBeforeSigning:
            return "One or more coins in this payment changed before signing. Nothing was sent. Review the payment again."
        case .amountBelowDust(let minimumSats):
            return "That amount is too small to send. The minimum is \(BitcoinAmount(satoshis: minimumSats).formattedSats)."
        case .insufficientFunds(let needed, let available):
            if let needed, let available {
                return "Not enough funds to cover the amount plus the network fee. You need \(BitcoinAmount(satoshis: needed).formattedSats), with \(BitcoinAmount(satoshis: available).formattedSats) available."
            }
            return "Not enough funds to cover the amount plus the network fee."
        case .insufficientConfirmedFunds(let needed, let confirmed, let unconfirmed):
            if confirmed == 0 {
                return "You don't have any confirmed coins yet (\(BitcoinAmount(satoshis: unconfirmed).formattedSats) pending). Wait for 1 confirmation or choose pending coins manually."
            }
            return "Confirmed coins (\(BitcoinAmount(satoshis: confirmed).formattedSats)) can't cover the amount plus network fee (\(BitcoinAmount(satoshis: needed).formattedSats)). You also have \(BitcoinAmount(satoshis: unconfirmed).formattedSats) pending. Use Max for confirmed coins or choose coins manually."
        case .insufficientSelectedFunds(let needed, let selected):
            if let needed, let selected {
                return "Selected coins (\(BitcoinAmount(satoshis: selected).formattedSats)) can't cover the amount plus the network fee (\(BitcoinAmount(satoshis: needed).formattedSats)). Select more coins, lower the amount, or use Max."
            }
            return "Selected coins can't cover the amount plus the network fee."
        case .noSelectedCoins:
            return "Select at least one coin to spend, or switch back to Automatic selection."
        case .duplicateSelectedCoin:
            return "The same coin was selected more than once. Review your coin selection and try again."
        case .selectedCoinUnavailable:
            return "One of your selected coins is no longer available. Review your coin selection and try again."
        case .selectedCoinFrozen:
            return "One or more coins in this payment are frozen in Coin Control. Unfreeze them first if you want to spend them."
        case .selectedCoinImmature(let remaining):
            let suffix = remaining == 1 ? "1 more confirmation" : "\(remaining) more confirmations"
            return "Newly mined coinbase coins require 100 confirmations before spending (\(suffix) remaining)."
        case .noSpendableCoins:
            return "You don't have any spendable coins yet."
        case .feeTooLow:
            return "The network fee is too low to be accepted. Choose a higher fee and try again."
        case .broadcastInProgress:
            return "A payment broadcast is already in progress. Wait for it to finish before sending again."
        case .staleSession:
            return "Your wallet changed while this payment was being sent. Refresh first and check whether the earlier payment went through before sending again."
        case .esploraFailure(let detail):
            return Self.withDetails(
                "Couldn't reach the Bitcoin network. Check your internet connection and try again.",
                detail
            )
        case .wrongServerNetwork:
            return "Received an unexpected Bitcoin network response. Please try again."
        case .couldNotPrepare(let detail):
            return Self.withDetails(
                "This payment couldn't be prepared. If you set a custom fee, try a lower one.",
                detail
            )
        case .broadcastFailed(let detail):
            return Self.withDetails(
                "Signed, but the server didn't confirm broadcast. Wait a minute and refresh to check, or retry from this screen before closing it.",
                detail
            )
        case .broadcastTorFailed(let detail):
            return Self.withDetails(
                "Signed, but built-in Tor couldn't broadcast this transaction. Nothing was sent over clearnet. Retry over Tor, or broadcast directly over encrypted TLS.",
                detail
            )
        case .torBroadcastUnavailable(let detail):
            return Self.withDetails(
                "Built-in Tor couldn't broadcast this transaction. Nothing was sent over clearnet. Retry once Tor connects, or broadcast directly over encrypted TLS.",
                detail
            )
        case .torSyncUnavailable(let detail):
            return Self.withDetails(
                "Built-in Tor couldn't sync right now. Nothing was sent over clearnet. Retry once Tor connects.",
                detail
            )
        case .noPendingSignedPayment:
            return "This signed payment is no longer available. Refresh your wallet to see if it went through."
        case .sendBlockedUntilRefresh:
            return "Refresh your wallet before sending again to see if the last payment went through."
        case .cannotSendToOwnAddress:
            return "Single-key wallets use the same address for receiving and change. Send to a different address."
        case .transactionNotFound:
            return "This transaction is no longer in your wallet. Refresh to see the latest status."
        case .transactionAlreadyConfirmed:
            return "This transaction has already confirmed in a block and can no longer be replaced or accelerated."
        case .rbfNotPossibleNoFunds:
            return "This transaction sent all available funds with no change output and no spare coins are available to fund a fee bump. Wait for confirmation or receive more funds first."
        case .rbfFeeRateTooLow(let minimumSatPerVb):
            return "Choose a fee rate of at least \(minimumSatPerVb) sat/vB to meet Bitcoin RBF rules."
        case .rbfFeeIncreaseTooSmall(let minimumFeeSats):
            return "The replacement fee must be at least \(BitcoinAmount(satoshis: minimumFeeSats).formattedSats) to meet Bitcoin RBF rules."
        case .singleKeyCannotSelfSweep:
            return "Attempt to Cancel and CPFP acceleration aren't available on single-key (WIF) wallets because they reuse a single address. You can still bump fees when change or spare coins are available."
        case .singleKeyCannotConsolidate:
            return "Consolidating to a new address isn't available on single-key (WIF) wallets because they only have one address."
        case .consolidationNeedsAtLeastTwoCoins:
            return "Select at least 2 spendable coins to consolidate."
        case .consolidationBlockedByTravelLock:
            return "Consolidating coins is unavailable while Travel Lock is active."
        case .cpfpBlockedByTravelLock:
            return "Accelerating incoming transactions (CPFP) is unavailable while Travel Lock is active."
        case .cpfpParentFeeUnavailable(let detail):
            return Self.withDetails(
                "Couldn't verify the incoming transaction's original network fee from the server. Retry once connected.",
                detail
            )
        case .cpfpNoUnconfirmedOutputs:
            return "This incoming transaction has no spendable unconfirmed outputs left to accelerate."
        case .cpfpTargetRateTooLow(let minimumSatPerVb):
            return "Choose a target fee rate above the incoming transaction's current rate (at least \(minimumSatPerVb) sat/vB)."
        case .cpfpInsufficientFunds(let availableSats, let requiredFeeSats, let minimumOutputSats):
            let needed = requiredFeeSats.addingReportingOverflow(minimumOutputSats).partialValue
            return "Available funds (\(BitcoinAmount(satoshis: availableSats).formattedSats)) aren't enough to cover the \(BitcoinAmount(satoshis: requiredFeeSats).formattedSats) acceleration fee plus dust (\(BitcoinAmount(satoshis: needed).formattedSats) total)."
        case .cpfpMempoolLimitExceeded(let detail):
            return Self.withDetails(
                "This transaction chain exceeds Bitcoin's mempool package limits and cannot be accelerated with CPFP.",
                detail
            )
        case .travelLockPolicyUnreadable:
            return "Travel Lock could not be verified. Signing is paused until your device is unlocked."
        case .travelLockNetworkMismatch(let lockedNetwork, let attemptedNetwork):
            return "Travel Lock is locked to \(lockedNetwork.displayName) and cannot sign on \(attemptedNetwork.displayName)."
        case .travelLockRecipientNotAllowed:
            return "Travel Lock is active. Outgoing payments are limited to your allowed addresses."
        case .travelLockFeeExceedsCap(let message):
            return SecretRedactor.redact(message)
        }
    }

    private static func withDetails(_ message: String, _ detail: String) -> String {
        let safe = SecretRedactor.redact(detail).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty else { return message }
        let short = safe.count > 160 ? String(safe.prefix(160)) + "…" : safe
        return "\(message)\n\nDetails: \(short)"
    }
}

/// Thread-safe actor owning the Bitcoin Dev Kit (`Packages/BitcoinDevKitSlim`, `bdk-ffi` v3.2.0) `Wallet` and SQLite `Persister`.
///
/// Security & design invariants:
/// - **BIP84 Native SegWit:** Uses `m/84'/0'/0'` on Mainnet and `m/84'/1'/0'` on Testnet4/Signet
///   (watch-only wallets also support BIP49 Nested SegWit and BIP44 Legacy descriptors).
/// - **Zero resident private keys:** `self.wallet` is ALWAYS opened with public descriptors only
///   (`Descriptor.asPublic()`). Private keys (`xprv` / WIF) are never kept in Rust heap memory
///   during balance viewing, syncing, Tor operation, `prepareSend`, or App Lock.
/// - **Ephemeral local signing:** `signAndBroadcast` loads the wallet secret via an async closure
///   ONLY after network reachability, actor-generation checks, and all PSBT output/fee invariants
///   pass, signs inside a transient in-memory BDK `Wallet` with `SignOptions(trustWitnessUtxo: false)`
///   (mitigating CVE-2020-14199), verifies the descriptor checksum matches `self.wallet`, and drops
///   the transient signer before network broadcast.
/// - **Never logs secrets:** Never logs mnemonics, passphrases, WIFs, or secret descriptors.
/// - **Off-main-actor I/O:** Runs all blocking Rust FFI / Electrum / Esplora network calls off `@MainActor`.
actor BDKWalletEngine {
    /// Thrown when Tor HTTP CONNECT proxying (`URLSessionConfiguration.proxyConfigurations`)
    /// is unavailable on the current OS version (iOS < 17 / macOS < 14), so `WalletStore`
    /// can avoid triggering a global Tor SOCKS5 cooldown.
    struct TorHTTPProxyUnavailableOnOSError: Error, Sendable {}

    /// Fixed-size pool of serial GCD lanes bounding concurrent blocking Rust FFI calls
    /// so cancelled stalled network operations can never exhaust libdispatch worker threads.
    private final class BlockingNetworkIOPool: @unchecked Sendable {
        private let lock = NSLock()
        private let lanes: [DispatchQueue]
        private var availableLanes: [Int]
        private var asyncWaiters: [(id: UUID, continuation: CheckedContinuation<Int, Error>)] = []
        private var pendingWork: [@Sendable () -> Void] = []

        init(laneCount: Int) {
            let count = max(1, laneCount)
            self.lanes = (0..<count).map { index in
                DispatchQueue(
                    label: "com.artsabintsev.breaker.netio.lane\(index)",
                    qos: .userInitiated
                )
            }
            self.availableLanes = Array(0..<count)
        }

        func run<T: Sendable>(
            _ operation: @escaping @Sendable () throws -> T
        ) async throws -> T {
            try Task.checkCancellation()
            let laneIndex = try await acquireLane()
            let gate = OneShotThrowingResume<T>()
            let queue = lanes[laneIndex]
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard gate.install(continuation) else {
                        self.releaseLane(laneIndex)
                        return
                    }
                    queue.async { [self] in
                        defer { self.releaseLane(laneIndex) }
                        do {
                            gate.resolve(.success(try operation()))
                        } catch {
                            gate.resolve(.failure(error))
                        }
                    }
                }
            } onCancel: {
                gate.resolve(.failure(CancellationError()))
            }
        }

        func enqueue(_ work: @escaping @Sendable () -> Void) {
            lock.lock()
            if !availableLanes.isEmpty {
                let laneIndex = availableLanes.removeFirst()
                lock.unlock()
                dispatch(work, on: laneIndex)
            } else {
                pendingWork.append(work)
                lock.unlock()
            }
        }

        private func dispatch(_ work: @escaping @Sendable () -> Void, on laneIndex: Int) {
            lanes[laneIndex].async { [self] in
                defer { self.releaseLane(laneIndex) }
                work()
            }
        }

        private func acquireLane() async throws -> Int {
            try Task.checkCancellation()
            let waiterID = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    lock.lock()
                    if !availableLanes.isEmpty {
                        let laneIndex = availableLanes.removeFirst()
                        lock.unlock()
                        continuation.resume(returning: laneIndex)
                        return
                    }
                    if Task.isCancelled {
                        lock.unlock()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    asyncWaiters.append((id: waiterID, continuation: continuation))
                    lock.unlock()
                }
            } onCancel: {
                lock.lock()
                if let idx = asyncWaiters.firstIndex(where: { $0.id == waiterID }) {
                    let waiter = asyncWaiters.remove(at: idx)
                    lock.unlock()
                    waiter.continuation.resume(throwing: CancellationError())
                } else {
                    lock.unlock()
                }
            }
        }

        private func releaseLane(_ laneIndex: Int) {
            lock.lock()
            if !asyncWaiters.isEmpty {
                let waiter = asyncWaiters.removeFirst()
                lock.unlock()
                waiter.continuation.resume(returning: laneIndex)
                return
            }
            if !pendingWork.isEmpty {
                let nextWork = pendingWork.removeFirst()
                lock.unlock()
                dispatch(nextWork, on: laneIndex)
                return
            }
            availableLanes.append(laneIndex)
            lock.unlock()
        }
    }

    private struct CheckedOutClientHandle: Equatable {
        let cacheKey: String
        let token: UUID
    }

    private final class PooledMempoolSession: @unchecked Sendable {
        let session: URLSession
        let delegate: FeeNoRedirectDelegate
        var activeLeases: Int = 0
        var pendingInvalidation: Bool = false

        init(session: URLSession, delegate: FeeNoRedirectDelegate) {
            self.session = session
            self.delegate = delegate
        }
    }

    private let logger = Logger(subsystem: "com.artsabintsev.breaker", category: "WalletEngine")
    private let travelLockStore: KeychainTravelLockStore
    private let networkIOPool = BlockingNetworkIOPool(laneCount: 8)
    private let raceTimerQueue = DispatchQueue(
        label: "com.artsabintsev.breaker.racetimer",
        qos: .userInitiated
    )

    private var wallet: Wallet?
    private var persister: Persister?
    private var activeDatabasePath: String?
    private var activeNetwork: AppNetwork = .mainnet
    private var lastSyncedAt: Date?
    private var walletGeneration: UInt64 = 0
    private var walletMutationVersion: UInt64 = 0
    private var isSingleKeyWallet = false
    private var isWatchOnlyWallet = false
    private var isBroadcasting = false
    private var activeScriptType: WatchOnlyScriptType = .bip84NativeSegwit
    private var activeAccountIndex: UInt32 = 0
    private var activeWatchOnlyConfig: WatchOnlyWalletConfig?
    private var lastSignedTransaction: Transaction?
    private var lastSignedTxid: String?
    private var lastSignedNetwork: AppNetwork?
    private var lastSignedWasConsolidation = false
    private var lastSignedWasCPFP = false
    private var lastSignedFeeSatoshis: UInt64?
    private struct RecentlyBroadcastTransaction {
        let txid: String
        let transaction: Transaction
        let spentOutpoints: Set<UTXOOutpoint>
        let broadcastUptime: TimeInterval
        var lastAppliedSeen: UInt64
        let walletGeneration: UInt64
        let network: AppNetwork
    }
    private var recentlyBroadcastTxs: [String: RecentlyBroadcastTransaction] = [:]
    private enum ChainClient: Sendable {
        case electrum(ElectrumClient)
        case esplora(EsploraClient)
    }

    /// Servers whose genesis block matched the expected network during this session,
    /// keyed by network + URL + proxy route.
    private var verifiedServerKeys: Set<String> = []
    /// Reused backend clients (Electrum or Esplora) keyed by network + URL + proxy route so
    /// direct low-RTT, direct high-throughput, and Tor-proxied sockets coexist without evicting each other.
    private var cachedChainClients: [String: ChainClient] = [:]
    private var inUseClientTokens: [String: UUID] = [:]
    private var clientLastUsedAt: [String: Date] = [:]
    private var serverCapabilityByURL: [String: ElectrumServerCapability] = [:]
    private var electrumPopulatedState: [String: (generation: UInt64, mutationVersion: UInt64)] = [:]
    private var mempoolSessions: [String: PooledMempoolSession] = [:]
    private var krakenBackoffUntilBySessionKey: [String: Date] = [:]
    private static let krakenBackoffDurationSeconds: TimeInterval = 60
    private static let maxSpotPriceBytes = 65_536
    private var networkClientGeneration: UInt64 = 0
    private var torClientGeneration: UInt64 = 0
    private static let maxCachedChainClients = 10
    private struct ProbeHit: AutoRouteProbeHit {
        let preset: AppNetwork.EsploraPreset
        let client: ChainClient
        let cacheKey: String
        let capability: ElectrumServerCapability
        let latencyMs: Int
        let populatedWalletGeneration: UInt64?
        let populatedWalletMutationVersion: UInt64?

        var url: String { preset.url }
        var transport: ServerTransport { preset.transport }
    }

    /// Cached automatic fastest-server decisions keyed by network + Tor route, with a 10-minute TTL.
    private var cachedAutoRoutes: [String: (rankedURLs: [String], resolvedAt: Date)] = [:]
    private var cachedAutoHighThroughputRoutes: [String: (rankedURLs: [String], resolvedAt: Date)] = [:]
    private var persistedRouteHintsByNetwork: [AppNetwork: PersistedAutoRouteHint] = [:]
    private var inflightSharedRaces: [String: AutoRouteRace<ProbeHit>] = [:]
    private static let autoRouteCacheTTLSeconds: TimeInterval = 600
    /// Confirmed transactions are cached for a given (txid, blockHeight, blockHash) between
    /// incremental syncs; cleared on full scans so newly discovered deeper parent outputs always
    /// recompute accurate wallet-relative `sent`, `balanceDelta`, and `fee` values.
    private struct ConfirmedTxCacheKey: Hashable {
        let txid: String
        let height: UInt32
        let blockHash: String
    }
    private var confirmedTxCache: [ConfirmedTxCacheKey: WalletTransactionItem] = [:]
    /// True once progressive full-scan waves mutate the in-memory `wallet` without yet completing
    /// and persisting a full scan. Prevents `currentSnapshot()` and receive-address helpers from
    /// poisoning `confirmedTxCache` or accidentally persisting an incomplete scan changeset.
    private var hasUnreconciledProgressiveState = false
    /// True once a chunked progressive incremental sync mutates the in-memory `wallet` without yet
    /// completing and persisting atomically.
    private var hasUnpersistedProgressiveChunks = false
    /// Derived BIP84 addresses are immutable for a given wallet & keychain index; caching them
    /// avoids repeated `secp256k1` low-memory EC point multiplications on every snapshot.
    private var addressCache: [KeychainKind: [UInt32: String]] = [:]
    private var lastFullRevealedSyncAt: Date?

    init(
        initialRouteHints: [AppNetwork: PersistedAutoRouteHint] = [:],
        travelLockStore: KeychainTravelLockStore = KeychainTravelLockStore()
    ) {
        self.travelLockStore = travelLockStore
        for (network, hint) in initialRouteHints where hint.isFresh() {
            self.persistedRouteHintsByNetwork[network] = hint
        }
    }

    deinit {
        for pooled in mempoolSessions.values {
            pooled.session.invalidateAndCancel()
        }
    }

    /// Validates `address` for `network` using both `WalletCore.AddressValidator` and BDK,
    /// returning its canonical `scriptPubKey` byte representation.
    nonisolated func scriptPubKeyBytes(forAddress address: String, network: AppNetwork) throws -> [UInt8] {
        let normalized = try AddressValidator.validate(address, for: network)
        let targetNetwork = bdkNetwork(for: network)
        let bdkAddress: Address
        do {
            bdkAddress = try Address(address: normalized, network: targetNetwork)
        } catch {
            throw WalletEngineError.invalidAddressForNetwork(network)
        }
        guard bdkAddress.isValidForNetwork(network: targetNetwork) else {
            throw WalletEngineError.invalidAddressForNetwork(network)
        }
        return Array(bdkAddress.scriptPubkey().toBytes())
    }

    /// Reads the authoritative `TravelLockPolicy` directly from Keychain, failing closed on any
    /// Keychain read or integrity error so signing can never proceed if Travel Lock state is unreadable.
    private func loadAuthoritativeTravelLockPolicy() throws -> TravelLockPolicy? {
        do {
            return try travelLockStore.loadPolicy()
        } catch {
            logger.error("Travel Lock policy read failed; failing closed for signing safety")
            throw WalletEngineError.travelLockPolicyUnreadable
        }
    }

    private func mapTravelLockPolicyError(_ error: TravelLockPolicyError) -> WalletEngineError {
        switch error {
        case .networkMismatch(let locked, let attempted):
            return .travelLockNetworkMismatch(lockedNetwork: locked, attemptedNetwork: attempted)
        case .recipientNotPinnedVault:
            return .travelLockRecipientNotAllowed
        case .feeRateExceedsCap, .feePercentExceedsCap, .invalidTransactionVsize, .invalidOutputAmount:
            return .travelLockFeeExceedsCap(
                error.errorDescription ?? "Transaction fee exceeds the active Travel Lock cap."
            )
        default:
            return .travelLockPolicyUnreadable
        }
    }

    /// Enforces Travel Lock network, pinned cold-vault allowlist (across all non-wallet-owned outputs),
    /// and overflow-safe fee-rate/percentage caps against a Keychain-loaded `TravelLockPolicy`.
    private func enforceTravelLockOutputsAndFee(
        policy: TravelLockPolicy,
        network: AppNetwork,
        outputs: [SendOutputVerifier.Output],
        isOwnedByWallet: ([UInt8]) -> Bool,
        feeSatoshis: UInt64,
        vsize: UInt64,
        referenceOutputSatoshis: UInt64
    ) throws {
        do {
            try policy.validateNetwork(network)
            let externalOutputs = outputs.filter { !isOwnedByWallet($0.script) }
            try policy.validateAllExternalOutputsArePinnedVaults(externalOutputs)
            try policy.validateFee(
                feeSatoshis: feeSatoshis,
                vsize: vsize,
                recipientOutputSatoshis: referenceOutputSatoshis
            )
        } catch let policyError as TravelLockPolicyError {
            throw mapTravelLockPolicyError(policyError)
        }
    }

    /// Full scan gap limit used for full-wallet scans (101 catches a funded address right after 100 consecutive skips).
    private static let fullScanStopGap: UInt64 = UInt64(WalletAddressBook.fullScanStopGap)

    // MARK: - Mnemonic Generation & Address Preview

    /// Generates a new cryptographically random BIP39 mnemonic (12 or 24 words) via BDK.
    /// Entropy is sourced from the OS CSPRNG (`getrandom` / `SecRandomCopyBytes` via `rand_core`).
    nonisolated func generateMnemonic(wordCount: Int) -> String {
        let count: WordCount = (wordCount == 24) ? .words24 : .words12
        let mnemonic = Mnemonic(wordCount: count)
        return mnemonic.description
    }

    /// Derives the first receive address (index 0) in memory without persisting anything,
    /// allowing users to confirm their seed, WIF, or watch-only public key before committing.
    nonisolated func previewFirstReceiveAddress(
        source: WalletDescriptorSource,
        network: AppNetwork
    ) throws -> String {
        let (external, _) = try buildDescriptors(source: source, network: network)
        let address = try external.deriveAddress(index: 0, network: bdkNetwork(for: network))
        return address.description
    }

    nonisolated func previewFirstReceiveAddress(
        secret: WalletSecret,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        accountIndex: UInt32 = 0,
        network: AppNetwork
    ) throws -> String {
        try previewFirstReceiveAddress(
            source: .secret(secret, scriptType: scriptType, accountIndex: accountIndex),
            network: network
        )
    }

    nonisolated func previewFirstReceiveAddress(
        watchOnly: WatchOnlyWalletConfig,
        network: AppNetwork
    ) throws -> String {
        try previewFirstReceiveAddress(source: .watchOnly(watchOnly), network: network)
    }

    /// Derives a stable, non-secret wallet fingerprint used to detect duplicate wallet imports.
    /// Watch-only wallets use a distinct `"watchonly-"` namespace so they never collide with
    /// signing wallets that share the same first address, while duplicate watch-only imports
    /// of the same key + script type are still caught.
    ///
    /// For BIP39 seeds, deriving the Mainnet first receive address for `(scriptType, accountIndex)`
    /// naturally yields distinct fingerprints across `bc1q…` (BIP84), `bc1p…` (BIP86), `3…` (BIP49),
    /// `1…` (BIP44), and distinct account indices even for the exact same recovery phrase.
    nonisolated func walletFingerprint(
        source: WalletDescriptorSource,
        preferredNetwork: AppNetwork
    ) throws -> String {
        switch source {
        case .secret(let secret, let scriptType, let accountIndex):
            return try walletFingerprint(
                secret: secret,
                scriptType: scriptType,
                accountIndex: accountIndex,
                preferredNetwork: preferredNetwork
            )
        case .watchOnly(let config):
            let network = config.compatibleNetwork(preferred: preferredNetwork)
            let firstAddress = try previewFirstReceiveAddress(watchOnly: config, network: network)
            return "watchonly-\(WalletFingerprint.recordName(firstAddress: firstAddress))"
        }
    }

    nonisolated func walletFingerprint(
        secret: WalletSecret,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        accountIndex: UInt32 = 0,
        preferredNetwork: AppNetwork
    ) throws -> String {
        let network: AppNetwork
        switch secret {
        case .mnemonic:
            network = .mainnet
        case .importedWIF:
            network = compatibleNetwork(for: .secret(secret), preferred: preferredNetwork)
        }
        let firstAddress = try previewFirstReceiveAddress(
            secret: secret,
            scriptType: scriptType,
            accountIndex: accountIndex,
            network: network
        )
        return WalletFingerprint.recordName(firstAddress: firstAddress)
    }

    /// Picks a network compatible with `source`, keeping `preferred` whenever valid.
    nonisolated func compatibleNetwork(
        for source: WalletDescriptorSource,
        preferred: AppNetwork
    ) -> AppNetwork {
        switch source {
        case .secret(let secret, _, _):
            return compatibleNetwork(for: secret, preferred: preferred)
        case .watchOnly(let config):
            return config.compatibleNetwork(preferred: preferred)
        }
    }

    nonisolated func compatibleNetwork(
        for secret: WalletSecret,
        preferred: AppNetwork
    ) -> AppNetwork {
        switch secret {
        case .mnemonic:
            return preferred
        case .importedWIF(let payload):
            if (try? WIFKey.validate(payload.wif, for: preferred)) != nil {
                return preferred
            }
            if (try? WIFKey.validate(payload.wif, for: .mainnet)) != nil {
                return .mainnet
            }
            return .testnet4
        }
    }

    /// Account extended public keys and canonical public output descriptor (or single address for
    /// an imported WIF). Never returns secrets.
    nonisolated func exportWatchOnlyKeys(
        source: WalletDescriptorSource,
        network: AppNetwork
    ) throws -> WatchOnlyExport {
        switch source {
        case .secret(let secret, let scriptType, let accountIndex):
            return try exportWatchOnlyKeys(
                secret: secret,
                scriptType: scriptType,
                accountIndex: accountIndex,
                network: network
            )
        case .watchOnly(let config):
            guard config.isCompatible(with: network) else {
                throw WalletEngineError.watchOnlyNetworkMismatch(target: network)
            }
            let xpub = try ExtendedPublicKey.bip32PublicKey(from: config.extendedPublicKey)
            let ypub: String? = config.scriptType == .bip49NestedSegwit
                ? (try? ExtendedPublicKey.slip132NestedSegwit(fromBIP32PublicKey: xpub))
                : nil
            let zpub: String? = config.scriptType == .bip84NativeSegwit
                ? (try? ExtendedPublicKey.slip132NativeSegwit(fromBIP32PublicKey: xpub))
                : nil
            return WatchOnlyExport(
                network: network,
                isImportedKey: false,
                isWatchOnly: true,
                scriptType: config.scriptType,
                derivationPath: config.derivationPathLabel(for: network),
                xpub: xpub,
                ypub: ypub,
                zpub: zpub,
                publicDescriptor: config.publicMultipathDescriptor,
                singleAddress: nil
            )
        }
    }

    nonisolated func exportWatchOnlyKeys(
        secret: WalletSecret,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        accountIndex: UInt32 = 0,
        network: AppNetwork
    ) throws -> WatchOnlyExport {
        switch secret {
        case .mnemonic(let payload):
            let mnemonic: Mnemonic
            do {
                mnemonic = try Mnemonic.fromString(mnemonic: payload.mnemonic)
            } catch {
                throw WalletEngineError.invalidMnemonic
            }
            let rootKey = DescriptorSecretKey(
                networkKind: bdkNetworkKind(for: network),
                mnemonic: mnemonic,
                password: payload.passphrase
            )
            let derivationPathString = scriptType.accountDerivationPath(for: network, account: accountIndex)
            let path = try DerivationPath(path: derivationPathString)
            let account = try rootKey.derive(path: path)
            let accountPublic = account.asPublic().description
            let token = Self.extendedPublicKeyToken(from: accountPublic)
            let xpub = try ExtendedPublicKey.bip32PublicKey(from: token)
            let ypub: String? = scriptType == .bip49NestedSegwit
                ? (try? ExtendedPublicKey.slip132NestedSegwit(fromBIP32PublicKey: xpub))
                : nil
            let zpub: String? = scriptType == .bip84NativeSegwit
                ? (try? ExtendedPublicKey.slip132NativeSegwit(fromBIP32PublicKey: xpub))
                : nil
            let keyOrigin = Self.keyOriginPrefix(from: accountPublic)
            let multipathBody = scriptType.multipathDescriptorBody(
                bip32PublicKey: xpub,
                keyOrigin: keyOrigin
            )
            let publicDescriptor = OutputDescriptorValidator.appendChecksum(to: multipathBody) ?? multipathBody
            return WatchOnlyExport(
                network: network,
                isImportedKey: false,
                isWatchOnly: false,
                scriptType: scriptType,
                derivationPath: derivationPathString,
                xpub: xpub,
                ypub: ypub,
                zpub: zpub,
                publicDescriptor: publicDescriptor,
                singleAddress: nil
            )
        case .importedWIF:
            let address = try previewFirstReceiveAddress(secret: secret, network: network)
            return WatchOnlyExport(
                network: network,
                isImportedKey: true,
                isWatchOnly: false,
                scriptType: .bip84NativeSegwit,
                derivationPath: nil,
                xpub: nil,
                ypub: nil,
                zpub: nil,
                publicDescriptor: nil,
                singleAddress: address
            )
        }
    }

    /// Extracts the leading BIP-380 `[fingerprint/path]` origin prefix from a BDK public-key string,
    /// returning `nil` if no origin bracket is present.
    private nonisolated static func keyOriginPrefix(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["),
              let closeBracket = trimmed.firstIndex(of: "]")
        else {
            return nil
        }
        return String(trimmed[...closeBracket])
    }

    /// Extracts the extended public key token from a BDK public-key string (e.g. `[73c5da0a/84'/0'/0']xpub.../*`).
    /// Strips any leading `[...]` key origin and trailing `/...` derivation path deterministically
    /// rather than scanning for substrings, so a mainnet `xpub` containing `"tpub"` inside its
    /// Base58 body is never misparsed.
    private nonisolated static func extendedPublicKeyToken(from raw: String) -> String {
        var slice = raw.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        if let closeBracket = slice.firstIndex(of: "]") {
            slice = slice[slice.index(after: closeBracket)...]
        }
        if let slash = slice.firstIndex(of: "/") {
            slice = slice[..<slash]
        }
        if let closeParen = slice.firstIndex(of: ")") {
            slice = slice[..<closeParen]
        }
        let token = slice.prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return token.isEmpty ? raw : String(token)
    }

    // MARK: - Wallet Lifecycle

    /// Opens a wallet backed by a secret seed or WIF, deriving public-only descriptors for
    /// long-lived BDK state so private key material is never retained in Rust heap memory.
    func openWallet(
        secret: WalletSecret,
        network: AppNetwork,
        initialLastSyncedAt: Date? = nil,
        includeAddresses: Bool = true
    ) throws -> WalletSnapshot {
        try openWallet(
            source: .secret(secret),
            network: network,
            walletID: nil,
            initialLastSyncedAt: initialLastSyncedAt,
            includeAddresses: includeAddresses
        )
    }

    /// Opens or restores a wallet for `source` on `network` using a backup-excluded local SQLite
    /// cache and returns an initial `WalletSnapshot` without hitting the network.
    func openWallet(
        source: WalletDescriptorSource,
        network: AppNetwork,
        walletID: UUID? = nil,
        initialLastSyncedAt: Date? = nil,
        includeAddresses: Bool = true
    ) throws -> WalletSnapshot {
        // Derive public descriptors immediately so `self.wallet` NEVER holds private key
        // material (`xprv` or WIF) in Rust heap memory. `Descriptor.asPublic()` preserves
        // the exact `descriptorId()` and public descriptor format stored by `bdk_wallet` in SQLite.
        let (external, internalDesc): (Descriptor, Descriptor) = try {
            let (rawExternal, rawInternal) = try buildDescriptors(source: source, network: network)
            return (rawExternal.asPublic(), rawInternal.asPublic())
        }()
        let dbPath = try databasePath(
            for: network,
            descriptorChecksum: external.descriptorId().description,
            walletID: walletID,
            isWatchOnly: source.isWatchOnly
        )
        let targetNetwork = bdkNetwork(for: network)
        let singleKey = source.isSingleKey

        func createFreshWallet(persister: Persister) throws -> Wallet {
            let created: Wallet
            if singleKey {
                created = try Wallet.createSingle(
                    descriptor: external,
                    network: targetNetwork,
                    persister: persister
                )
            } else {
                created = try Wallet(
                    descriptor: external,
                    changeDescriptor: internalDesc,
                    network: targetNetwork,
                    persister: persister,
                    lookahead: UInt32(Self.fullScanStopGap)
                )
            }
            _ = try created.persist(persister: persister)
            return created
        }

        let sqlitePersister: Persister
        let openedWallet: Wallet
        var didRecoverCorruptCache = false

        do {
            let candidatePersister = try Persister.newSqlite(path: dbPath)
            do {
                if singleKey {
                    openedWallet = try Wallet.loadSingle(
                        descriptor: external,
                        persister: candidatePersister
                    )
                } else {
                    openedWallet = try Wallet.load(
                        descriptor: external,
                        changeDescriptor: internalDesc,
                        persister: candidatePersister,
                        lookahead: UInt32(Self.fullScanStopGap)
                    )
                }
                sqlitePersister = candidatePersister
                logger.info("Loaded existing wallet for \(network.rawValue, privacy: .public)")
            } catch let loadError as LoadWithPersistError {
                // SQLite creates the file on open, so file existence cannot tell a new
                // wallet from a damaged one. Only BDK's CouldNotLoad means "create".
                if case .CouldNotLoad = loadError {
                    openedWallet = try createFreshWallet(persister: candidatePersister)
                    sqlitePersister = candidatePersister
                    logger.info("Created new wallet database for \(network.rawValue, privacy: .public)")
                } else if Self.isRecoverableSQLiteCorruption(loadError) {
                    logger.warning("Local SQLite wallet cache corrupted on load for \(network.rawValue, privacy: .public); rebuilding clean cache")
                    if activeDatabasePath == dbPath {
                        closeWallet()
                    }
                    Self.removeSQLiteSidecarsAndFile(at: dbPath)
                    let recoveredPersister = try Persister.newSqlite(path: dbPath)
                    openedWallet = try createFreshWallet(persister: recoveredPersister)
                    sqlitePersister = recoveredPersister
                    didRecoverCorruptCache = true
                } else {
                    throw loadError
                }
            }
        } catch where Self.isRecoverableSQLiteCorruption(error) {
            logger.warning("Local SQLite wallet cache corrupted on open for \(network.rawValue, privacy: .public); rebuilding clean cache")
            if activeDatabasePath == dbPath {
                closeWallet()
            }
            Self.removeSQLiteSidecarsAndFile(at: dbPath)
            let recoveredPersister = try Persister.newSqlite(path: dbPath)
            openedWallet = try createFreshWallet(persister: recoveredPersister)
            sqlitePersister = recoveredPersister
            didRecoverCorruptCache = true
        }

        // Always reveal receive index 0 on wallet open (persisting if newly revealed) so
        // normal incremental sync monitors it immediately and Address List only ever lists revealed addresses.
        if openedWallet.nextDerivationIndex(keychain: .external) == 0 {
            _ = openedWallet.revealAddressesTo(keychain: .external, index: 0)
            let didPersist = try openedWallet.persist(persister: sqlitePersister)
            if didPersist {
                applyFileProtection(atSQLitePath: dbPath)
            }
        }

        self.wallet = openedWallet
        self.persister = sqlitePersister
        self.activeDatabasePath = dbPath
        self.activeNetwork = network
        self.lastSyncedAt = didRecoverCorruptCache ? nil : initialLastSyncedAt
        self.isSingleKeyWallet = singleKey
        self.isWatchOnlyWallet = source.isWatchOnly
        self.activeScriptType = source.scriptType
        self.activeAccountIndex = source.accountIndex
        self.activeWatchOnlyConfig = source.watchOnlyConfig
        self.lastSignedTransaction = nil
        self.lastSignedTxid = nil
        self.lastSignedNetwork = nil
        self.lastSignedWasConsolidation = false
        self.lastSignedWasCPFP = false
        self.lastSignedFeeSatoshis = nil
        self.recentlyBroadcastTxs.removeAll(keepingCapacity: false)
        self.confirmedTxCache.removeAll(keepingCapacity: false)
        self.hasUnreconciledProgressiveState = false
        self.hasUnpersistedProgressiveChunks = false
        self.addressCache.removeAll(keepingCapacity: false)
        self.lastFullRevealedSyncAt = nil
        self.walletGeneration &+= 1
        self.walletMutationVersion &+= 1
        applyFileProtection(atSQLitePath: dbPath)

        return try makeSnapshot(
            includeAddresses: includeAddresses,
            didRecoverCorruptCache: didRecoverCorruptCache
        )
    }

    /// Derives and summarizes revealed receive/change addresses on demand, populating `addressCache`
    /// so subsequent snapshots avoid repeated secp256k1 derivations.
    func loadAddresses() throws -> [WalletAddressItem] {
        guard let wallet else { throw WalletEngineError.walletNotLoaded }
        let canonicalTxs = wallet.transactions()
        return makeAddressItems(wallet: wallet, canonicalTxs: canonicalTxs)
    }

    func closeWallet() {
        wallet = nil
        persister = nil
        activeDatabasePath = nil
        lastSyncedAt = nil
        isSingleKeyWallet = false
        isWatchOnlyWallet = false
        activeScriptType = .bip84NativeSegwit
        activeAccountIndex = 0
        activeWatchOnlyConfig = nil
        lastSignedTransaction = nil
        lastSignedTxid = nil
        lastSignedNetwork = nil
        lastSignedWasConsolidation = false
        lastSignedWasCPFP = false
        lastSignedFeeSatoshis = nil
        recentlyBroadcastTxs.removeAll(keepingCapacity: false)
        confirmedTxCache.removeAll(keepingCapacity: false)
        hasUnreconciledProgressiveState = false
        hasUnpersistedProgressiveChunks = false
        addressCache.removeAll(keepingCapacity: false)
        lastFullRevealedSyncAt = nil
        walletGeneration &+= 1
        walletMutationVersion &+= 1
    }

    /// Deletes local BDK SQLite wallet cache files for a specific wallet across all networks,
    /// leaving other wallets' databases intact. When `includeActiveDatabase` is true, also
    /// removes `activeDatabasePath` even if `source` could not be loaded (preventing orphaned caches).
    func deleteLocalDatabases(
        for source: WalletDescriptorSource?,
        walletID: UUID? = nil,
        includeActiveDatabase: Bool = false
    ) throws {
        var pathsToRemove = Set<String>()
        if includeActiveDatabase, let activeDatabasePath {
            pathsToRemove.insert(activeDatabasePath)
        }
        if let source {
            for network in AppNetwork.allCases {
                guard let (external, _) = try? buildDescriptors(source: source, network: network) else {
                    continue
                }
                if let path = try? databasePath(
                    for: network,
                    descriptorChecksum: external.descriptorId().description,
                    walletID: walletID,
                    isWatchOnly: source.isWatchOnly
                ) {
                    pathsToRemove.insert(path)
                }
            }
        }
        // Also match any watch-only SQLite files scoped to `walletID`.
        if let walletID, let dir = try? walletStorageDirectory(),
           let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            let idMarker = "-wo-\(Self.watchOnlyDatabaseTag(for: walletID))-"
            for entry in entries where entry.contains(idMarker) && entry.hasSuffix(".sqlite") {
                pathsToRemove.insert(dir.appendingPathComponent(entry).path)
            }
        }
        if let activeDatabasePath, pathsToRemove.contains(activeDatabasePath) {
            closeWallet()
        }
        for path in pathsToRemove {
            for candidate in [path, "\(path)-wal", "\(path)-shm", "\(path)-journal"] {
                if FileManager.default.fileExists(atPath: candidate) {
                    try? FileManager.default.removeItem(atPath: candidate)
                }
            }
        }
    }

    /// Deletes all local BDK SQLite wallet cache files from Application Support.
    func deleteAllLocalDatabases() throws {
        closeWallet()
        let dir = try walletStorageDirectory()
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Receive Addresses

    func revealFreshReceiveAddress() throws -> (address: String, index: UInt32) {
        guard let wallet, let persister else { throw WalletEngineError.walletNotLoaded }
        let info = wallet.revealNextAddress(keychain: .external)
        if !hasUnreconciledProgressiveState && !hasUnpersistedProgressiveChunks {
            _ = try wallet.persist(persister: persister)
            if let activeDatabasePath { applyFileProtection(atSQLitePath: activeDatabasePath) }
        }
        return (info.address.description, info.index)
    }

    /// Drops cached backend connections (e.g. after the user changes servers).
    func invalidateNetworkClients() {
        networkClientGeneration &+= 1
        torClientGeneration &+= 1
        cachedChainClients.removeAll()
        inUseClientTokens.removeAll()
        clientLastUsedAt.removeAll()
        electrumPopulatedState.removeAll()
        cachedAutoRoutes.removeAll()
        cachedAutoHighThroughputRoutes.removeAll()
        verifiedServerKeys.removeAll()
        for pooled in mempoolSessions.values {
            retireMempoolSession(pooled)
        }
        mempoolSessions.removeAll()
        krakenBackoffUntilBySessionKey.removeAll()
        let activeRaces = inflightSharedRaces.values
        inflightSharedRaces.removeAll()
        for race in activeRaces {
            race.forceTimeout()
        }
    }

    /// Drops only Tor-proxied backend connections (and optionally route caches) while preserving
    /// warm direct-TLS sync sockets. Pass `clearRouteCache: false` on `:auto` port rotation so
    /// already-ranked remote server choices stay warm without triggering another multi-circuit race.
    func invalidateTorClients(clearRouteCache: Bool = true) {
        torClientGeneration &+= 1
        cachedChainClients = cachedChainClients.filter { $0.key.hasSuffix("|direct") }
        inUseClientTokens = inUseClientTokens.filter { $0.key.hasSuffix("|direct") }
        clientLastUsedAt = clientLastUsedAt.filter { $0.key.hasSuffix("|direct") }
        electrumPopulatedState = electrumPopulatedState.filter { $0.key.hasSuffix("|direct") }
        if clearRouteCache {
            cachedAutoRoutes = cachedAutoRoutes.filter { $0.key.contains("|tor:false|") }
            cachedAutoHighThroughputRoutes = cachedAutoHighThroughputRoutes.filter { $0.key.contains("|tor:false|") }
        }
        verifiedServerKeys = verifiedServerKeys.filter { $0.hasSuffix("|direct") }
        for (key, pooled) in mempoolSessions where key != "direct" {
            retireMempoolSession(pooled)
            mempoolSessions.removeValue(forKey: key)
        }
        krakenBackoffUntilBySessionKey = krakenBackoffUntilBySessionKey.filter { $0.key == "direct" }
        let torRaceKeys = inflightSharedRaces.keys.filter { !$0.contains("|tor:false|") }
        for key in torRaceKeys {
            if let race = inflightSharedRaces.removeValue(forKey: key) {
                race.forceTimeout()
            }
        }
    }

    private func expectedProbeGeneration(isDirect: Bool) -> UInt64 {
        isDirect ? networkClientGeneration : torClientGeneration
    }

    /// Seeds persisted fastest-server route hints loaded from UserDefaults on startup.
    func seedRouteHints(_ hints: [AppNetwork: PersistedAutoRouteHint]) {
        for (network, hint) in hints where hint.isFresh() {
            persistedRouteHintsByNetwork[network] = hint
        }
    }

    /// Returns the latest auto-route hint for `network` so `WalletStore` can persist it across launches.
    func currentRouteHint(for network: AppNetwork) -> PersistedAutoRouteHint? {
        persistedRouteHintsByNetwork[network]
    }

    /// Proactively evicts cached Electrum TCP sockets that have been idle or across a background
    /// suspension so returning to the app never stalls waiting on a half-open TCP read timeout.
    func handleForegroundResume(backgroundDuration: TimeInterval?) {
        let now = Date()
        let keysToEvict = cachedChainClients.compactMap { key, client -> String? in
            guard case .electrum = client else { return nil }
            let lastUsed = clientLastUsedAt[key]
            return SyncOptimizationPolicy.shouldEvictIdleElectrumSocket(
                lastUsedAt: lastUsed,
                backgroundDuration: backgroundDuration,
                now: now
            ) ? key : nil
        }
        for key in keysToEvict {
            evictCachedClient(forKey: key)
        }
    }

    /// Pre-warms a direct TLS Electrum connection in parallel with Keychain/SQLite opening
    /// or while the user is confirming a new/restored wallet address.
    func prewarmConnection(
        configuration: ServerConfiguration,
        preferHighThroughput: Bool
    ) async {
        // Never prewarm over Tor or for .onion endpoints; keep Tor strictly on-demand / fail-closed.
        guard !configuration.torProxy.isEnabled else { return }
        if configuration.isAutomaticServer() {
            _ = try? await resolveCandidateServerURLs(
                for: configuration,
                preferHighThroughput: preferHighThroughput
            )
        } else {
            _ = try? await makeChainClient(
                configuration: configuration,
                verifyNetworkImmediately: true,
                checkoutForExclusiveUse: false
            )
        }
    }

    private func isClientInUse(_ cacheKey: String) -> Bool {
        inUseClientTokens[cacheKey] != nil
    }

    private func checkOutClient(forKey cacheKey: String) -> CheckedOutClientHandle {
        let token = UUID()
        inUseClientTokens[cacheKey] = token
        return CheckedOutClientHandle(cacheKey: cacheKey, token: token)
    }

    private func releaseCheckedOutClient(_ handle: CheckedOutClientHandle?) {
        guard let handle else { return }
        if inUseClientTokens[handle.cacheKey] == handle.token {
            inUseClientTokens.removeValue(forKey: handle.cacheKey)
        }
    }

    private func evictCheckedOutClient(_ handle: CheckedOutClientHandle) {
        guard inUseClientTokens[handle.cacheKey] == handle.token else { return }
        evictCachedClient(forKey: handle.cacheKey)
    }

    private func evictCachedClient(forKey key: String) {
        cachedChainClients.removeValue(forKey: key)
        inUseClientTokens.removeValue(forKey: key)
        clientLastUsedAt.removeValue(forKey: key)
        electrumPopulatedState.removeValue(forKey: key)
    }

    private func storeCachedClient(_ client: ChainClient, forKey key: String) {
        if cachedChainClients.count >= Self.maxCachedChainClients, cachedChainClients[key] == nil {
            // Prefer keeping warm direct, Tor, and in-use clients by evicting the oldest idle entry.
            let victim = cachedChainClients.keys
                .filter { $0 != key && !isClientInUse($0) }
                .min { (clientLastUsedAt[$0] ?? .distantPast) < (clientLastUsedAt[$1] ?? .distantPast) }
            if let victim {
                evictCachedClient(forKey: victim)
            }
        }
        // Clear any prior client's cache-population metadata before storing a replacement client
        // so `electrumPopulatedState[key]` can never describe a different socket.
        electrumPopulatedState.removeValue(forKey: key)
        cachedChainClients[key] = client
        clientLastUsedAt[key] = Date()
    }

    // MARK: - Chain Sync & Fee Estimates

    private struct BalanceFingerprint: Equatable {
        let confirmed: UInt64
        let trustedPending: UInt64
        let untrustedPending: UInt64
        let immature: UInt64

        init(wallet: Wallet) {
            let b = wallet.balance()
            self.confirmed = b.confirmed.toSat()
            self.trustedPending = b.trustedPending.toSat()
            self.untrustedPending = b.untrustedPending.toSat()
            self.immature = b.immature.toSat()
        }
    }

    private struct ProgressiveEmissionState {
        var sequence: UInt64 = 0
        var lastEmittedStage: WalletSyncStage = .connecting
        var lastEmittedBalance: BalanceFingerprint
        var lastEmittedTxCount: Int

        init(wallet: Wallet) {
            self.lastEmittedBalance = BalanceFingerprint(wallet: wallet)
            self.lastEmittedTxCount = wallet.transactions().count
        }
    }

    func sync(
        configuration: ServerConfiguration,
        fullScan: Bool,
        stopGap: UInt64 = BDKWalletEngine.fullScanStopGap,
        preferFastActiveSync: Bool = false,
        trigger: SyncTrigger = .userInitiated,
        includeUnusedReceiveAddresses: Bool = false,
        onStageChange: (@Sendable (WalletSyncStage) async -> Void)? = nil,
        onPartialUpdate: (@Sendable (WalletSyncPartialUpdate) async -> Void)? = nil
    ) async throws -> WalletSnapshot {
        guard let initialWallet = wallet, persister != nil else {
            throw WalletEngineError.walletNotLoaded
        }
        guard configuration.network == activeNetwork else {
            throw WalletEngineError.staleSession
        }
        try Task.checkCancellation()

        let generation = walletGeneration
        let initialMutationVersion = walletMutationVersion
        var emissionState = ProgressiveEmissionState(wallet: initialWallet)
        await onStageChange?(.connecting)

        let syncNow = Date()
        let initialNextExternal = initialWallet.nextDerivationIndex(keychain: .external)
        let initialNextInternal = initialWallet.nextDerivationIndex(keychain: .internal)
        let totalRevealedScripts = Int(clamping: UInt64(initialNextExternal) + UInt64(initialNextInternal))
        let precomputedActiveIndices: (external: [UInt32], internal: [UInt32])?
        let activeScriptCount: Int?
        if !fullScan,
           preferFastActiveSync,
           !isSingleKeyWallet,
           SyncOptimizationPolicy.shouldUseFastActiveSync(
               trigger: trigger,
               totalRevealedScripts: totalRevealedScripts,
               capability: .rateLimited,
               lastFullRevealedSyncAt: lastFullRevealedSyncAt,
               now: syncNow
           )
        {
            let activeIndices = activeSyncIndices(for: initialWallet)
            precomputedActiveIndices = activeIndices
            activeScriptCount = max(1, activeIndices.external.count + activeIndices.internal.count)
        } else {
            precomputedActiveIndices = nil
            activeScriptCount = nil
        }
        let preferHighThroughput = SyncOptimizationPolicy.shouldPreferHighThroughputServer(
            fullScan: fullScan,
            revealedScriptCount: totalRevealedScripts,
            activeScriptCount: activeScriptCount,
            preferFastActiveSync: preferFastActiveSync && !isSingleKeyWallet,
            trigger: trigger,
            lastFullRevealedSyncAt: lastFullRevealedSyncAt,
            now: syncNow
        )

        let allCandidates = try await resolveCandidateServerURLs(
            for: configuration,
            preferHighThroughput: preferHighThroughput
        )
        try Task.checkCancellation()
        // Over Tor, limit sequential failover to at most 2 presets so a broken circuit fails fast.
        let candidateURLs = configuration.torProxy.isEnabled ? Array(allCandidates.prefix(2)) : allCandidates

        let shouldUseProgressiveFullScan = fullScan
            && !isSingleKeyWallet
            && onPartialUpdate != nil

        // Preserve progressive scan cursor/stop-gap state across candidate server failover so a
        // mid-scan server drop resumes from the next unscanned wave instead of starting over.
        var fullScanPlanner = ProgressiveFullScanPlanner(
            stopGap: stopGap,
            minExternalCoverage: initialNextExternal,
            minInternalCoverage: initialNextInternal
        )
        var scannerWallet: Wallet?
        var fullScanObservedTxids = Set<String>()
        var incrementalChunks: [ProgressiveIncrementalSyncPlanner.Chunk]?
        var incrementalNextChunkIndex = 0
        var incrementalScannedScripts = 0
        var lastError: Error?

        for (index, candidateURL) in candidateURLs.enumerated() {
            try Task.checkCancellation()
            let attemptConfig = configurationWithURL(candidateURL, base: configuration)
            do {
                if shouldUseProgressiveFullScan {
                    confirmedTxCache.removeAll(keepingCapacity: true)
                    if scannerWallet == nil {
                        scannerWallet = try makeScannerWallet(from: initialWallet, network: configuration.network)
                    }
                    let fullScanStartUnixSeconds = UInt64(max(0, Date().timeIntervalSince1970))
                    try await performProgressiveFullScan(
                        configuration: attemptConfig,
                        generation: generation,
                        initialWallet: initialWallet,
                        scannerWallet: &scannerWallet,
                        planner: &fullScanPlanner,
                        observedServerTxids: &fullScanObservedTxids,
                        emissionState: &emissionState,
                        onStageChange: onStageChange,
                        onPartialUpdate: onPartialUpdate
                    )

                    try Task.checkCancellation()
                    let (activeWallet, activePersister) = try requireActiveSession(
                        generation: generation,
                        network: configuration.network,
                        initialWallet: initialWallet
                    )

                    confirmedTxCache.removeAll(keepingCapacity: true)
                    hasUnreconciledProgressiveState = false
                    hasUnpersistedProgressiveChunks = false
                    reconcileRecentlyBroadcastTransactions(
                        on: activeWallet,
                        syncStartUnixSeconds: fullScanStartUnixSeconds,
                        evictionCheckedBySync: false,
                        serverObservedTxids: fullScanObservedTxids
                    )
                    ensureUnusedReceiveAddressRevealed(on: activeWallet)
                    let didPersist = try activeWallet.persist(persister: activePersister)
                    if didPersist, let activeDatabasePath {
                        applyFileProtection(atSQLitePath: activeDatabasePath)
                    }
                    let now = Date()
                    lastSyncedAt = now
                    lastFullRevealedSyncAt = now
                    populateCachedElectrumCaches(for: attemptConfig, wallet: activeWallet)
                    return try makeSnapshot(
                        includeAddresses: false,
                        includeUnusedReceiveAddresses: includeUnusedReceiveAddresses
                    )
                }

                if !fullScan && !isSingleKeyWallet && onPartialUpdate != nil {
                    let didRunProgressive = try await performProgressiveIncrementalSyncIfNeeded(
                        configuration: attemptConfig,
                        preferFastActiveSync: preferFastActiveSync,
                        trigger: trigger,
                        generation: generation,
                        initialWallet: initialWallet,
                        precomputedActiveIndices: precomputedActiveIndices,
                        precomputedMutationVersion: initialMutationVersion,
                        plannedChunks: &incrementalChunks,
                        nextChunkIndex: &incrementalNextChunkIndex,
                        scannedScripts: &incrementalScannedScripts,
                        emissionState: &emissionState,
                        onStageChange: onStageChange,
                        onPartialUpdate: onPartialUpdate
                    )
                    if didRunProgressive {
                        try Task.checkCancellation()
                        let (activeWallet, activePersister) = try requireActiveSession(
                            generation: generation,
                            network: configuration.network,
                            initialWallet: initialWallet
                        )
                        if hasUnreconciledProgressiveState {
                            confirmedTxCache.removeAll(keepingCapacity: true)
                        }
                        hasUnpersistedProgressiveChunks = false
                        ensureUnusedReceiveAddressRevealed(on: activeWallet)
                        let didPersist = try activeWallet.persist(persister: activePersister)
                        if didPersist, let activeDatabasePath {
                            applyFileProtection(atSQLitePath: activeDatabasePath)
                        }
                        let now = Date()
                        lastSyncedAt = now
                        lastFullRevealedSyncAt = now
                        populateCachedElectrumCaches(for: attemptConfig, wallet: activeWallet)
                        return try makeSnapshot(
                            includeAddresses: false,
                            cacheConfirmedTransactions: !hasUnreconciledProgressiveState,
                            includeUnusedReceiveAddresses: includeUnusedReceiveAddresses
                        )
                    }
                }

                let stage: WalletSyncStage = fullScan ? .scanningHistory : .checkingAddresses
                if emissionState.lastEmittedStage != stage {
                    emissionState.lastEmittedStage = stage
                    await onStageChange?(stage)
                }

                let (update, didSweepAllRevealed, syncStartUnixSeconds) = try await performSyncAttempt(
                    configuration: attemptConfig,
                    fullScan: fullScan,
                    stopGap: stopGap,
                    preferFastActiveSync: preferFastActiveSync,
                    trigger: trigger,
                    generation: generation,
                    initialWallet: initialWallet,
                    precomputedActiveIndices: precomputedActiveIndices,
                    precomputedMutationVersion: initialMutationVersion
                )

                try Task.checkCancellation()
                // Verify wallet was not wiped or switched while network I/O was in flight.
                let (activeWallet, activePersister) = try requireActiveSession(
                    generation: generation,
                    network: configuration.network,
                    initialWallet: initialWallet
                )

                try activeWallet.applyUpdate(update: update)
                walletMutationVersion &+= 1
                reconcileRecentlyBroadcastTransactions(
                    on: activeWallet,
                    syncStartUnixSeconds: syncStartUnixSeconds,
                    evictionCheckedBySync: !fullScan
                )
                if fullScan || hasUnreconciledProgressiveState {
                    confirmedTxCache.removeAll(keepingCapacity: true)
                }
                if fullScan {
                    hasUnreconciledProgressiveState = false
                }
                hasUnpersistedProgressiveChunks = false
                ensureUnusedReceiveAddressRevealed(on: activeWallet)
                let didPersist = try activeWallet.persist(persister: activePersister)
                if didPersist, let activeDatabasePath {
                    applyFileProtection(atSQLitePath: activeDatabasePath)
                }
                let now = Date()
                lastSyncedAt = now
                if fullScan || didSweepAllRevealed {
                    lastFullRevealedSyncAt = now
                }
                // Keep the warm Electrum client's tx/anchor caches synced with newly discovered txs.
                populateCachedElectrumCaches(for: attemptConfig, wallet: activeWallet)
                return try makeSnapshot(
                    includeAddresses: false,
                    cacheConfirmedTransactions: !hasUnreconciledProgressiveState,
                    includeUnusedReceiveAddresses: includeUnusedReceiveAddresses
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let engineError as WalletEngineError {
                switch engineError {
                case .staleSession, .walletNotLoaded, .wrongServerNetwork:
                    throw engineError
                default:
                    lastError = engineError
                }
            } catch let torError as TorTransportError {
                throw torError
            } catch let validationError as ServerConfiguration.ValidationError {
                throw validationError
            } catch {
                lastError = error
            }

            if index == 0 && configuration.isAutomaticServer() {
                let contextKey = autoRouteContextKey(for: configuration)
                cachedAutoRoutes.removeValue(forKey: contextKey)
                cachedAutoHighThroughputRoutes.removeValue(forKey: contextKey)
            }
            if index + 1 < candidateURLs.count {
                logger.notice("Primary server failed on \(configuration.network.rawValue, privacy: .public); trying fallback preset")
            }
        }

        if let engineError = lastError as? WalletEngineError {
            throw engineError
        }
        let safeError = SecretRedactor.redact((lastError?.localizedDescription) ?? "Unknown network error")
        logger.error("Sync failed on \(configuration.network.rawValue, privacy: .public): \(safeError, privacy: .private)")
        throw WalletEngineError.esploraFailure(safeError)
    }

    private func requireActiveSession(
        generation: UInt64,
        network: AppNetwork,
        initialWallet: Wallet
    ) throws -> (wallet: Wallet, persister: Persister) {
        guard generation == walletGeneration,
              network == activeNetwork,
              let activeWallet = wallet,
              let activePersister = persister,
              activeWallet === initialWallet
        else {
            throw WalletEngineError.staleSession
        }
        return (activeWallet, activePersister)
    }

    /// Creates an ephemeral in-memory watch-only scanner wallet from `activeWallet`'s public descriptors
    /// and current checkpoints so speculative full-scan windows never reveal unused scripts on `activeWallet`.
    private func makeScannerWallet(from activeWallet: Wallet, network: AppNetwork) throws -> Wallet {
        let kind = bdkNetworkKind(for: network)
        let targetNetwork = bdkNetwork(for: network)
        let extPub = try Descriptor(
            descriptor: activeWallet.publicDescriptor(keychain: .external),
            networkKind: kind
        )
        let intPub = try Descriptor(
            descriptor: activeWallet.publicDescriptor(keychain: .internal),
            networkKind: kind
        )
        let checkpoints = activeWallet.checkpoints()
        if checkpoints.isEmpty {
            return try Wallet(
                descriptor: extPub,
                changeDescriptor: intPub,
                network: targetNetwork,
                persister: try Persister.newInMemory(),
                lookahead: 0
            )
        }
        let localChain = LocalChainChangeSet(
            changes: checkpoints.map { ChainChange(height: $0.height, hash: $0.hash) }
        )
        let changeSet = ChangeSet.fromAggregate(
            descriptor: extPub,
            changeDescriptor: intPub,
            network: targetNetwork,
            localChain: localChain,
            txGraph: TxGraphChangeSet(
                txs: [],
                txouts: [:],
                anchors: [],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [:])
        )
        let inMemoryPersister = Persister.custom(
            persistence: EphemeralInMemoryPersistence(initialChangeSet: changeSet)
        )
        return try Wallet.load(
            descriptor: extPub,
            changeDescriptor: intPub,
            persister: inMemoryPersister,
            lookahead: 0
        )
    }

    /// Runs a windowed progressive HD full scan across Electrum or Esplora (direct or Tor),
    /// streaming cumulative partial snapshots as waves discover transactions without revealing
    /// unused scripts on `activeWallet` and without persisting mid-scan.
    private func performProgressiveFullScan(
        configuration: ServerConfiguration,
        generation: UInt64,
        initialWallet: Wallet,
        scannerWallet: inout Wallet?,
        planner: inout ProgressiveFullScanPlanner,
        observedServerTxids: inout Set<String>,
        emissionState: inout ProgressiveEmissionState,
        onStageChange: (@Sendable (WalletSyncStage) async -> Void)?,
        onPartialUpdate: (@Sendable (WalletSyncPartialUpdate) async -> Void)?
    ) async throws {
        var useRetryBatchCap = false

        while !planner.isComplete {
            try Task.checkCancellation()
            let (activeWallet, _) = try requireActiveSession(
                generation: generation,
                network: configuration.network,
                initialWallet: initialWallet
            )

            let (client, cacheKey, wasCached, initialCheckedOutHandle) = try await makeChainClient(
                configuration: configuration,
                verifyNetworkImmediately: true,
                forceFresh: false
            )
            var currentCheckedOutHandle = initialCheckedOutHandle
            defer {
                releaseCheckedOutClient(currentCheckedOutHandle)
            }
            try Task.checkCancellation()
            _ = try requireActiveSession(
                generation: generation,
                network: configuration.network,
                initialWallet: initialWallet
            )

            let transport: ServerTransport
            switch client {
            case .electrum: transport = .electrum
            case .esplora: transport = .esplora
            }
            let capability = serverCapability(for: configuration)

            guard let wave = planner.nextWave(
                transport: transport,
                capability: capability,
                torEnabled: configuration.torProxy.isEnabled,
                isRetryAttempt: useRetryBatchCap
            ) else {
                break
            }

            let targetStage: WalletSyncStage = wave.isDeepScan ? .deepScanning : .scanningHistory
            if emissionState.lastEmittedStage != targetStage {
                emissionState.lastEmittedStage = targetStage
                await onStageChange?(targetStage)
            }

            guard let activeScanner = scannerWallet else {
                throw WalletEngineError.staleSession
            }

            // Reveal speculative window ONLY on the ephemeral in-memory scanner wallet.
            if let lastExt = wave.externalIndices.last {
                _ = activeScanner.revealAddressesTo(keychain: .external, index: lastExt)
            }
            if let lastInt = wave.internalIndices.last {
                _ = activeScanner.revealAddressesTo(keychain: .internal, index: lastInt)
            }

            // On direct high-throughput Electrum servers (Fulcrum/electrs/Frigate), launch the
            // mathematically guaranteed Wave-1 gap tail (`10..<stopGap`) in parallel on a dedicated
            // socket to the exact same verified server while Wave 0 (`0..<10`) runs on the warm primary
            // socket. Zero extra privacy exposure (same server) and zero over-scanning.
            let speculativeTailWave = useRetryBatchCap
                ? nil
                : planner.speculativeInitialTailWave(
                    transport: transport,
                    capability: capability,
                    torEnabled: configuration.torProxy.isEnabled
                )
            let prefetchTask: Task<Update?, Never>?
            if let tailWave = speculativeTailWave,
               let validatedURL = try? ServerConfiguration.validateEsploraURL(
                   configuration.activeEsploraURL,
                   torEnabled: false
               )
            {
                if let lastTailExt = tailWave.externalIndices.last {
                    _ = activeScanner.revealAddressesTo(keychain: .external, index: lastTailExt)
                }
                if let lastTailInt = tailWave.internalIndices.last {
                    _ = activeScanner.revealAddressesTo(keychain: .internal, index: lastTailInt)
                }
                if let tailRequest = try? activeScanner.startSyncWithSpkIndices(
                    externalIndices: tailWave.externalIndices,
                    internalIndices: tailWave.internalIndices
                ).build() {
                    let cacheData = Self.electrumCacheData(from: activeWallet)
                    let tailBatchSize = SyncOptimizationPolicy.electrumSyncBatchSize(
                        capability: capability,
                        isRetryAttempt: false
                    )
                    let pool = networkIOPool
                    prefetchTask = Task.detached(priority: .userInitiated) {
                        guard !Task.isCancelled else { return nil }
                        return try? await pool.run { () throws -> Update in
                            let parallelClient = try ElectrumClient(
                                url: validatedURL,
                                socks5: nil,
                                timeout: 10,
                                retry: 0,
                                validateDomain: true
                            )
                            if !cacheData.txs.isEmpty {
                                parallelClient.populateTxCache(txs: cacheData.txs)
                            }
                            if !cacheData.anchors.isEmpty {
                                parallelClient.populateAnchorCache(anchors: cacheData.anchors)
                            }
                            return try parallelClient.sync(
                                request: tailRequest,
                                batchSize: tailBatchSize,
                                fetchPrevTxouts: false
                            )
                        }
                    }
                } else {
                    prefetchTask = nil
                }
            } else {
                prefetchTask = nil
            }
            defer {
                prefetchTask?.cancel()
            }

            let (chunkUpdate, usedClient, usedCacheKey, _) = try await executeWindowSyncWithRetry(
                configuration: configuration,
                initialClient: client,
                initialCacheKey: cacheKey,
                initialWasCached: wasCached,
                checkedOutHandle: &currentCheckedOutHandle,
                capability: capability,
                isFullScan: true,
                generation: generation,
                initialWallet: initialWallet,
                requestWallet: activeScanner,
                externalIndices: wave.externalIndices,
                internalIndices: wave.internalIndices,
                isRetryCapActive: &useRetryBatchCap
            )

            try Task.checkCancellation()
            _ = try requireActiveSession(
                generation: generation,
                network: configuration.network,
                initialWallet: initialWallet
            )

            try await applyCompletedFullScanWave(
                wave: wave,
                chunkUpdate: chunkUpdate,
                stage: targetStage,
                usedClient: usedClient,
                usedCacheKey: usedCacheKey,
                configuration: configuration,
                activeWallet: activeWallet,
                scannerWallet: &scannerWallet,
                planner: &planner,
                observedServerTxids: &observedServerTxids,
                emissionState: &emissionState,
                onPartialUpdate: onPartialUpdate
            )

            // Consume the already-in-flight speculative tail (`10..<stopGap`) immediately after Wave 0
            // unless Wave 0 tripped the conservative retry batch cap. If it failed, was cancelled, or a
            // concurrent block reorg invalidated its base checkpoint, discard cleanly and let the main
            // loop scan `10..<stopGap` sequentially on the warm primary socket.
            if let prefetchTask,
               let tailWave = speculativeTailWave,
               !useRetryBatchCap,
               !planner.isComplete,
               tailWave.externalIndices.first == planner.externalCursor,
               tailWave.internalIndices.first == planner.internalCursor
            {
                let tailStage: WalletSyncStage = planner.isInDeepScanPhase ? .deepScanning : .scanningHistory
                if emissionState.lastEmittedStage != tailStage {
                    emissionState.lastEmittedStage = tailStage
                    await onStageChange?(tailStage)
                }
                let prefetchedTail = await SyncOptimizationPolicy.awaitWithImmediateCancellation(prefetchTask)
                try Task.checkCancellation()
                if let tailUpdate = prefetchedTail {
                    let (freshActiveWallet, _) = try requireActiveSession(
                        generation: generation,
                        network: configuration.network,
                        initialWallet: initialWallet
                    )
                    do {
                        try await applyCompletedFullScanWave(
                            wave: tailWave,
                            chunkUpdate: tailUpdate,
                            stage: tailStage,
                            usedClient: usedClient,
                            usedCacheKey: usedCacheKey,
                            configuration: configuration,
                            activeWallet: freshActiveWallet,
                            scannerWallet: &scannerWallet,
                            planner: &planner,
                            observedServerTxids: &observedServerTxids,
                            emissionState: &emissionState,
                            onPartialUpdate: onPartialUpdate
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Rebuild scannerWallet from activeWallet checkpoints and continue sequentially.
                        scannerWallet = try makeScannerWallet(from: freshActiveWallet, network: configuration.network)
                    }
                }
            } else {
                prefetchTask?.cancel()
            }
        }
    }

    private func applyCompletedFullScanWave(
        wave: ProgressiveFullScanPlanner.Wave,
        chunkUpdate: Update,
        stage: WalletSyncStage,
        usedClient: ChainClient,
        usedCacheKey: String,
        configuration: ServerConfiguration,
        activeWallet: Wallet,
        scannerWallet: inout Wallet?,
        planner: inout ProgressiveFullScanPlanner,
        observedServerTxids: inout Set<String>,
        emissionState: inout ProgressiveEmissionState,
        onPartialUpdate: (@Sendable (WalletSyncPartialUpdate) async -> Void)?
    ) async throws {
        guard let activeScanner = scannerWallet else {
            throw WalletEngineError.staleSession
        }

        // Apply update to scannerWallet first so we discover exact highest used indices in this wave
        // (even past activeWallet's default lookahead=25) and keep scannerWallet's checkpoints in sync.
        let scannerEvents: [WalletEvent]
        do {
            scannerEvents = try activeScanner.applyUpdateEvents(update: chunkUpdate)
        } catch {
            // Rebuild scanner wallet from activeWallet checkpoints if a reorg disconnected checkpoints.
            scannerWallet = try makeScannerWallet(from: activeWallet, network: configuration.network)
            throw error
        }

        for event in scannerEvents {
            switch event {
            case .txConfirmed(let txid, _, _, _),
                 .txUnconfirmed(let txid, _, _):
                observedServerTxids.insert(txid.description.lowercased())
            default:
                break
            }
        }

        let (scannerMaxExt, scannerMaxInt) = highestUsedIndicesInWave(
            wave: wave,
            scannerWallet: activeScanner,
            scannerEvents: scannerEvents,
            activeWallet: nil
        )

        // Reveal ONLY actually-used indices on activeWallet (never unused speculative indices!).
        // (For indices within `fullScanStopGap`, activeWallet's lookahead also indexes multi-output
        // cross-wave transactions automatically.)
        if let scannerMaxExt {
            _ = activeWallet.revealAddressesTo(keychain: .external, index: scannerMaxExt)
        }
        if let scannerMaxInt {
            _ = activeWallet.revealAddressesTo(keychain: .internal, index: scannerMaxInt)
        }

        let activeEvents = try activeWallet.applyUpdateEvents(update: chunkUpdate)
        walletMutationVersion &+= 1
        hasUnreconciledProgressiveState = true
        if !recentlyBroadcastTxs.isEmpty && !planner.isComplete {
            reconcileRecentlyBroadcastTransactions(
                on: activeWallet,
                syncStartUnixSeconds: UInt64(max(0, Date().timeIntervalSince1970)),
                evictionCheckedBySync: false,
                serverObservedTxids: observedServerTxids
            )
        }

        let (highestUsedExt, highestUsedInt) = highestUsedIndicesInWave(
            wave: wave,
            scannerWallet: activeScanner,
            scannerEvents: scannerEvents,
            activeWallet: activeWallet
        )

        planner.recordCompletedWave(
            wave,
            highestUsedExternalIndex: highestUsedExt,
            highestUsedInternalIndex: highestUsedInt
        )

        if case .electrum(let electrum) = usedClient {
            populateElectrumCachesIncrementally(
                electrum,
                cacheKey: usedCacheKey,
                wallet: activeWallet,
                events: activeEvents
            )
        }

        // Skip partial snapshot rebuild on the terminal wave: `sync()` immediately builds
        // and returns the authoritative final reconciled `WalletSnapshot`.
        if !planner.isComplete {
            try await emitPartialUpdateIfChanged(
                activeWallet: activeWallet,
                activeEvents: activeEvents,
                stage: stage,
                scannedScripts: planner.scannedScripts,
                totalScripts: nil,
                emissionState: &emissionState,
                onPartialUpdate: onPartialUpdate
            )
        }
    }

    /// Runs a chunked progressive incremental sync over large revealed script sets (> 20 scripts,
    /// active/recent indices first) when fast active sync is not pruning and no unconfirmed txs
    /// require monolithic mempool-eviction tracking. Returns `true` if handled progressively.
    private func performProgressiveIncrementalSyncIfNeeded(
        configuration: ServerConfiguration,
        preferFastActiveSync: Bool,
        trigger: SyncTrigger,
        generation: UInt64,
        initialWallet: Wallet,
        precomputedActiveIndices: (external: [UInt32], internal: [UInt32])?,
        precomputedMutationVersion: UInt64,
        plannedChunks: inout [ProgressiveIncrementalSyncPlanner.Chunk]?,
        nextChunkIndex: inout Int,
        scannedScripts: inout Int,
        emissionState: inout ProgressiveEmissionState,
        onStageChange: (@Sendable (WalletSyncStage) async -> Void)?,
        onPartialUpdate: (@Sendable (WalletSyncPartialUpdate) async -> Void)?
    ) async throws -> Bool {
        try Task.checkCancellation()
        let (client, cacheKey, wasCached, initialCheckedOutHandle) = try await makeChainClient(
            configuration: configuration,
            verifyNetworkImmediately: true,
            forceFresh: false
        )
        var activeCheckedOutHandle = initialCheckedOutHandle
        defer {
            releaseCheckedOutClient(activeCheckedOutHandle)
        }
        try Task.checkCancellation()
        let (activeWallet, _) = try requireActiveSession(
            generation: generation,
            network: configuration.network,
            initialWallet: initialWallet
        )

        let transport: ServerTransport
        switch client {
        case .electrum: transport = .electrum
        case .esplora: transport = .esplora
        }
        let capability = serverCapability(for: configuration)
        let nextExt = activeWallet.nextDerivationIndex(keychain: .external)
        let nextInt = activeWallet.nextDerivationIndex(keychain: .internal)
        let totalRevealed = Int(clamping: UInt64(nextExt) + UInt64(nextInt))

        let chunks: [ProgressiveIncrementalSyncPlanner.Chunk]
        if let existing = plannedChunks {
            chunks = existing
        } else {
            let useFastActive = preferFastActiveSync && SyncOptimizationPolicy.shouldUseFastActiveSync(
                trigger: trigger,
                totalRevealedScripts: totalRevealed,
                capability: capability,
                lastFullRevealedSyncAt: lastFullRevealedSyncAt
            )
            guard !useFastActive else {
                return false
            }

            let hasUnconfirmed = !recentlyBroadcastTxs.isEmpty
                || activeWallet.transactions().contains { canonical in
                    if case .unconfirmed = canonical.chainPosition { return true }
                    return false
                }
            let priority = (precomputedMutationVersion == walletMutationVersion ? precomputedActiveIndices : nil)
                ?? activeSyncIndices(for: activeWallet)

            guard let computed = ProgressiveIncrementalSyncPlanner.planChunks(
                nextExternalIndex: nextExt,
                nextInternalIndex: nextInt,
                priorityExternalIndices: priority.external,
                priorityInternalIndices: priority.internal,
                transport: transport,
                capability: capability,
                torEnabled: configuration.torProxy.isEnabled,
                hasUnconfirmedTransactions: hasUnconfirmed
            ) else {
                return false
            }
            plannedChunks = computed
            chunks = computed
        }

        if emissionState.lastEmittedStage != .checkingAddresses {
            emissionState.lastEmittedStage = .checkingAddresses
            await onStageChange?(.checkingAddresses)
        }

        var useRetryBatchCap = false
        var activeClient = client
        var activeCacheKey = cacheKey
        var activeWasCached = wasCached

        while nextChunkIndex < chunks.count {
            try Task.checkCancellation()
            _ = try requireActiveSession(
                generation: generation,
                network: configuration.network,
                initialWallet: initialWallet
            )

            let chunk = chunks[nextChunkIndex]
            let (chunkUpdate, usedClient, usedCacheKey, chunkStartUnixSeconds) = try await executeWindowSyncWithRetry(
                configuration: configuration,
                initialClient: activeClient,
                initialCacheKey: activeCacheKey,
                initialWasCached: activeWasCached,
                checkedOutHandle: &activeCheckedOutHandle,
                capability: capability,
                isFullScan: false,
                generation: generation,
                initialWallet: initialWallet,
                requestWallet: activeWallet,
                externalIndices: chunk.externalIndices,
                internalIndices: chunk.internalIndices,
                isRetryCapActive: &useRetryBatchCap
            )
            activeClient = usedClient
            activeCacheKey = usedCacheKey
            activeWasCached = true

            try Task.checkCancellation()
            _ = try requireActiveSession(
                generation: generation,
                network: configuration.network,
                initialWallet: initialWallet
            )

            let activeEvents = try activeWallet.applyUpdateEvents(update: chunkUpdate)
            walletMutationVersion &+= 1
            hasUnpersistedProgressiveChunks = true
            let restoredTxids = reconcileRecentlyBroadcastTransactions(
                on: activeWallet,
                syncStartUnixSeconds: chunkStartUnixSeconds,
                evictionCheckedBySync: true
            )
            nextChunkIndex += 1
            scannedScripts += chunk.scriptCount

            if case .electrum(let electrum) = usedClient {
                populateElectrumCachesIncrementally(
                    electrum,
                    cacheKey: usedCacheKey,
                    wallet: activeWallet,
                    events: activeEvents
                )
            }

            // Skip partial snapshot rebuild on the terminal chunk: `sync()` immediately builds
            // and returns the authoritative final `WalletSnapshot`.
            if nextChunkIndex < chunks.count {
                let eventsForEmission: [WalletEvent]
                if restoredTxids.isEmpty {
                    eventsForEmission = activeEvents
                } else {
                    eventsForEmission = activeEvents.filter { event in
                        if case .txDropped(let txid, _) = event,
                           restoredTxids.contains(txid.description.lowercased()) {
                            return false
                        }
                        return true
                    }
                }
                try await emitPartialUpdateIfChanged(
                    activeWallet: activeWallet,
                    activeEvents: eventsForEmission,
                    stage: .checkingAddresses,
                    scannedScripts: scannedScripts,
                    totalScripts: totalRevealed,
                    emissionState: &emissionState,
                    onPartialUpdate: onPartialUpdate
                )
            }
        }

        return true
    }

    /// Executes one windowed `startSyncWithSpkIndices` RPC with automatic once-retry on stale sockets
    /// or oversized Electrum batches.
    private func executeWindowSyncWithRetry(
        configuration: ServerConfiguration,
        initialClient: ChainClient,
        initialCacheKey: String,
        initialWasCached: Bool,
        checkedOutHandle: inout CheckedOutClientHandle?,
        capability: ElectrumServerCapability,
        isFullScan: Bool,
        generation: UInt64,
        initialWallet: Wallet,
        requestWallet: Wallet,
        externalIndices: [UInt32],
        internalIndices: [UInt32],
        isRetryCapActive: inout Bool
    ) async throws -> (update: Update, client: ChainClient, cacheKey: String, syncStartUnixSeconds: UInt64) {
        var client = initialClient
        var cacheKey = initialCacheKey
        var wasCached = initialWasCached
        var succeeded = false
        defer {
            if !succeeded {
                releaseCheckedOutClient(checkedOutHandle)
                checkedOutHandle = nil
            }
        }

        for attempt in 0..<2 {
            try Task.checkCancellation()
            if attempt > 0 {
                let fresh = try await makeChainClient(
                    configuration: configuration,
                    verifyNetworkImmediately: true,
                    forceFresh: true
                )
                client = fresh.client
                cacheKey = fresh.cacheKey
                wasCached = fresh.wasCached
                checkedOutHandle = fresh.checkedOutHandle
            }

            let (activeWallet, _) = try requireActiveSession(
                generation: generation,
                network: configuration.network,
                initialWallet: initialWallet
            )

            var usedElectrumBatchSize: UInt64 = 0
            do {
                let syncStartUnixSeconds = UInt64(max(0, Date().timeIntervalSince1970))
                let request = try requestWallet.startSyncWithSpkIndices(
                    externalIndices: externalIndices,
                    internalIndices: internalIndices
                ).build()

                switch client {
                case .electrum(let electrum):
                    if checkedOutHandle != nil {
                        ensureElectrumCachesPopulated(electrum, cacheKey: cacheKey, wallet: activeWallet)
                    }
                    let batchSize = SyncOptimizationPolicy.electrumSyncBatchSize(
                        capability: capability,
                        isRetryAttempt: attempt > 0 || isRetryCapActive
                    )
                    usedElectrumBatchSize = batchSize
                    let update = try await runBlockingNetworkIO {
                        try electrum.sync(
                            request: request,
                            batchSize: batchSize,
                            fetchPrevTxouts: false
                        )
                    }
                    if checkedOutHandle != nil {
                        clientLastUsedAt[cacheKey] = Date()
                    }
                    succeeded = true
                    return (update, client, cacheKey, syncStartUnixSeconds)

                case .esplora(let esplora):
                    let parallelRequests = SyncOptimizationPolicy.esploraParallelRequests(
                        fullScan: isFullScan,
                        stopGap: Self.fullScanStopGap,
                        torEnabled: configuration.torProxy.isEnabled
                    )
                    let update = try await runBlockingNetworkIO {
                        try esplora.sync(request: request, parallelRequests: parallelRequests)
                    }
                    clientLastUsedAt[cacheKey] = Date()
                    succeeded = true
                    return (update, client, cacheKey, syncStartUnixSeconds)
                }
            } catch is CancellationError {
                // The cancelled FFI call may still be running on a bounded I/O lane; evict this socket
                // so subsequent syncs never reuse it concurrently.
                if let handleToEvict = checkedOutHandle {
                    evictCheckedOutClient(handleToEvict)
                    checkedOutHandle = nil
                } else if case .esplora = client {
                    evictCachedClient(forKey: cacheKey)
                }
                throw CancellationError()
            } catch {
                if let handleToEvict = checkedOutHandle {
                    evictCheckedOutClient(handleToEvict)
                    checkedOutHandle = nil
                } else if case .esplora = client {
                    evictCachedClient(forKey: cacheKey)
                }
                if attempt == 0 && (wasCached || usedElectrumBatchSize > SyncOptimizationPolicy.fallbackSafeBatchSize) {
                    if SyncOptimizationPolicy.shouldLatchRetryBatchCap(
                        wasCachedSocket: wasCached,
                        capability: capability,
                        usedElectrumBatchSize: usedElectrumBatchSize
                    ) {
                        isRetryCapActive = true
                    }
                    logger.notice("Retrying progressive wave with fresh connection after client error")
                    continue
                }
                throw error
            }
        }
        throw WalletEngineError.esploraFailure("Connection failed.")
    }

    /// Computes the highest actually-used external and internal derivation indices within `wave`
    /// from the scanner wallet's indexed outputs, wave events, and (optionally) `activeWallet`'s
    /// indexed outputs (catching cross-wave multi-output transactions already in `tx_graph`).
    private func highestUsedIndicesInWave(
        wave: ProgressiveFullScanPlanner.Wave,
        scannerWallet: Wallet,
        scannerEvents: [WalletEvent],
        activeWallet: Wallet?
    ) -> (external: UInt32?, internal: UInt32?) {
        let extRange: ClosedRange<UInt32>? = {
            guard let first = wave.externalIndices.first, let last = wave.externalIndices.last else { return nil }
            return first...last
        }()
        let intRange: ClosedRange<UInt32>? = {
            guard let first = wave.internalIndices.first, let last = wave.internalIndices.last else { return nil }
            return first...last
        }()

        var maxExt: UInt32?
        var maxInt: UInt32?

        func recordOutputs(from walletToInspect: Wallet) {
            for output in walletToInspect.listOutput() {
                switch output.keychain {
                case .external:
                    if let extRange, extRange.contains(output.derivationIndex) {
                        maxExt = max(maxExt ?? output.derivationIndex, output.derivationIndex)
                    }
                case .internal:
                    if let intRange, intRange.contains(output.derivationIndex) {
                        maxInt = max(maxInt ?? output.derivationIndex, output.derivationIndex)
                    }
                }
            }
        }

        recordOutputs(from: scannerWallet)
        if let activeWallet {
            recordOutputs(from: activeWallet)
        }

        // Also inspect outputs of wave events (covers conflicted/unconfirmed outputs not in listOutput).
        for event in scannerEvents {
            let tx: Transaction?
            switch event {
            case .txConfirmed(_, let t, _, _),
                 .txUnconfirmed(_, let t, _),
                 .txReplaced(_, let t, _):
                tx = t
            default:
                tx = nil
            }
            guard let tx else { continue }
            for txout in tx.output() {
                guard let deriv = scannerWallet.derivationOfSpk(spk: txout.scriptPubkey) else { continue }
                switch deriv.keychain {
                case .external:
                    if let extRange, extRange.contains(deriv.index) {
                        maxExt = max(maxExt ?? deriv.index, deriv.index)
                    }
                case .internal:
                    if let intRange, intRange.contains(deriv.index) {
                        maxInt = max(maxInt ?? deriv.index, deriv.index)
                    }
                }
            }
        }

        return (maxExt, maxInt)
    }

    /// Rebuilds and emits a cumulative `WalletSyncPartialUpdate` ONLY when the wave actually
    /// added/updated transactions, confirmations, or balance — avoiding O(N²) rebuilds on empty waves.
    private func emitPartialUpdateIfChanged(
        activeWallet: Wallet,
        activeEvents: [WalletEvent],
        stage: WalletSyncStage,
        scannedScripts: Int,
        totalScripts: Int?,
        emissionState: inout ProgressiveEmissionState,
        onPartialUpdate: (@Sendable (WalletSyncPartialUpdate) async -> Void)?
    ) async throws {
        guard let onPartialUpdate else { return }

        var changedTxids = Set<String>()
        var hasTxChangeEvent = false
        var tipChanged = false

        for event in activeEvents {
            switch event {
            case .txConfirmed(let txid, _, _, _),
                 .txUnconfirmed(let txid, _, _),
                 .txReplaced(let txid, _, _):
                hasTxChangeEvent = true
                changedTxids.insert(txid.description)
            case .txDropped:
                hasTxChangeEvent = true
            case .chainTipChanged:
                tipChanged = true
            case .txRejected:
                break
            }
        }

        let currentBalance = BalanceFingerprint(wallet: activeWallet)
        let balanceChanged = currentBalance != emissionState.lastEmittedBalance
        guard hasTxChangeEvent || balanceChanged || tipChanged else {
            return
        }

        // Fetch canonical transactions once and reuse the array inside `makeSnapshot` to avoid
        // double-marshalling all N transactions across UniFFI on every progressive wave.
        let canonicalTxs = activeWallet.transactions()
        let currentTxCount = canonicalTxs.count
        let txCountChanged = currentTxCount != emissionState.lastEmittedTxCount
        let confirmationsChanged = tipChanged && currentTxCount > 0

        guard hasTxChangeEvent || balanceChanged || txCountChanged || confirmationsChanged else {
            return
        }

        try Task.checkCancellation()

        let previousTxCount = emissionState.lastEmittedTxCount
        emissionState.sequence &+= 1
        emissionState.lastEmittedBalance = currentBalance
        emissionState.lastEmittedTxCount = currentTxCount

        // Never populate `confirmedTxCache` or derive full addresses on partial emissions:
        // deeper waves may discover parent outputs that update `sent`, `balanceDelta`, and `fee`.
        let partialSnapshot = try makeSnapshot(
            includeAddresses: false,
            cacheConfirmedTransactions: false,
            isPartial: true,
            includeUnusedReceiveAddresses: false,
            preloadedCanonicalTxs: canonicalTxs
        )
        let newInWave = max(changedTxids.count, max(0, partialSnapshot.transactions.count - previousTxCount))
        let progress = WalletSyncProgress(
            scannedScripts: scannedScripts,
            totalScripts: totalScripts,
            discoveredTransactions: partialSnapshot.transactions.count,
            newTransactionsInWave: newInWave
        )
        let partialUpdate = WalletSyncPartialUpdate(
            sequence: emissionState.sequence,
            stage: stage,
            snapshot: partialSnapshot,
            progress: progress
        )
        await onPartialUpdate(partialUpdate)
    }

    private func populateElectrumCachesIncrementally(
        _ electrum: ElectrumClient,
        cacheKey: String,
        wallet activeWallet: Wallet,
        events: [WalletEvent]
    ) {
        var newTxs: [Transaction] = []
        var newAnchors: [TxAnchor] = []
        var seenTxids = Set<String>()
        var seenAnchorTxids = Set<String>()

        for event in events {
            switch event {
            case .txConfirmed(let txid, let tx, let blockTime, _):
                let txidStr = txid.description
                if seenTxids.insert(txidStr).inserted {
                    newTxs.append(tx)
                }
                if seenAnchorTxids.insert(txidStr).inserted,
                   let canonical = try? activeWallet.getTx(txid: txid),
                   case .confirmed(_, let transitively) = canonical.chainPosition,
                   transitively == nil
                {
                    newAnchors.append(TxAnchor(txid: txid, anchor: blockTime))
                }
            case .txUnconfirmed(let txid, let tx, _),
                 .txReplaced(let txid, let tx, _):
                let txidStr = txid.description
                if seenTxids.insert(txidStr).inserted {
                    newTxs.append(tx)
                }
            default:
                break
            }
        }

        if !newTxs.isEmpty {
            electrum.populateTxCache(txs: newTxs)
        }
        if !newAnchors.isEmpty {
            electrum.populateAnchorCache(anchors: newAnchors)
        }
        electrumPopulatedState[cacheKey] = (walletGeneration, walletMutationVersion)
    }

    /// Extracts all transactions and direct (non-transitive) confirmation anchors from `wallet`
    /// so `bdk_electrum` skips re-downloading already-known transactions and Merkle proofs.
    private nonisolated static func electrumCacheData(from wallet: Wallet?) -> (txs: [Transaction], anchors: [TxAnchor]) {
        guard let wallet else { return ([], []) }
        let canonicalTxs = wallet.transactions()
        var txs: [Transaction] = []
        var anchors: [TxAnchor] = []
        txs.reserveCapacity(canonicalTxs.count)
        anchors.reserveCapacity(canonicalTxs.count)

        for canonical in canonicalTxs {
            txs.append(canonical.transaction)
            if case .confirmed(let blockTime, let transitively) = canonical.chainPosition,
               transitively == nil
            {
                anchors.append(
                    TxAnchor(
                        txid: canonical.transaction.computeTxid(),
                        anchor: blockTime
                    )
                )
            }
        }
        return (txs, anchors)
    }

    private func ensureElectrumCachesPopulated(
        _ electrum: ElectrumClient,
        cacheKey: String,
        wallet activeWallet: Wallet
    ) {
        if let state = electrumPopulatedState[cacheKey],
           state.generation == walletGeneration,
           state.mutationVersion == walletMutationVersion
        {
            return
        }
        let data = Self.electrumCacheData(from: activeWallet)
        if !data.txs.isEmpty {
            electrum.populateTxCache(txs: data.txs)
        }
        if !data.anchors.isEmpty {
            electrum.populateAnchorCache(anchors: data.anchors)
        }
        electrumPopulatedState[cacheKey] = (walletGeneration, walletMutationVersion)
    }

    private func populateCachedElectrumCaches(for configuration: ServerConfiguration, wallet activeWallet: Wallet) {
        guard let validatedURL = try? ServerConfiguration.validateEsploraURL(
            configuration.activeEsploraURL,
            torEnabled: configuration.torProxy.isEnabled
        ) else {
            return
        }
        let transport = ServerConfiguration.transport(for: validatedURL)
        guard transport == .electrum else { return }
        let proxy = configuration.torProxy.proxyEndpointString(for: transport)
        let cacheKey = "\(configuration.network.rawValue)|\(validatedURL)|\(proxy ?? "direct")"
        if case .electrum(let electrum) = cachedChainClients[cacheKey] {
            ensureElectrumCachesPopulated(electrum, cacheKey: cacheKey, wallet: activeWallet)
        }
    }

    private func performSyncAttempt(
        configuration: ServerConfiguration,
        fullScan: Bool,
        stopGap: UInt64,
        preferFastActiveSync: Bool,
        trigger: SyncTrigger,
        generation: UInt64,
        initialWallet: Wallet,
        precomputedActiveIndices: (external: [UInt32], internal: [UInt32])? = nil,
        precomputedMutationVersion: UInt64? = nil
    ) async throws -> (update: Update, didSweepAllRevealed: Bool, syncStartUnixSeconds: UInt64) {
        // Retry once with a fresh connection if a cached Electrum TCP socket went stale
        // or a custom server rejected a larger batch size.
        for attempt in 0..<2 {
            let (client, cacheKey, wasCached, initialCheckedOutHandle) = try await makeChainClient(
                configuration: configuration,
                verifyNetworkImmediately: true,
                forceFresh: attempt > 0
            )
            var checkedOutHandle = initialCheckedOutHandle
            defer {
                releaseCheckedOutClient(checkedOutHandle)
            }

            guard generation == walletGeneration,
                  configuration.network == activeNetwork,
                  let activeWallet = wallet,
                  persister != nil,
                  activeWallet === initialWallet
            else {
                throw WalletEngineError.staleSession
            }

            let capability = serverCapability(for: configuration)
            let totalRevealed = Int(
                clamping: UInt64(activeWallet.nextDerivationIndex(keychain: .external))
                    + UInt64(activeWallet.nextDerivationIndex(keychain: .internal))
            )
            let useFastActive = !fullScan && (
                preferFastActiveSync
                    ? SyncOptimizationPolicy.shouldUseFastActiveSync(
                        trigger: trigger,
                        totalRevealedScripts: totalRevealed,
                        capability: capability,
                        lastFullRevealedSyncAt: lastFullRevealedSyncAt
                    )
                    : false
            )

            var usedElectrumBatchSize: UInt64 = 0
            do {
                switch client {
                case .electrum(let electrum):
                    if checkedOutHandle != nil {
                        ensureElectrumCachesPopulated(electrum, cacheKey: cacheKey, wallet: activeWallet)
                    }
                    if fullScan {
                        let batchSize = SyncOptimizationPolicy.electrumBatchSize(
                            fullScan: true,
                            stopGap: stopGap,
                            revealedScriptCount: totalRevealed,
                            capability: capability,
                            isRetryAttempt: attempt > 0
                        )
                        usedElectrumBatchSize = batchSize
                        let syncStartUnixSeconds = UInt64(max(0, Date().timeIntervalSince1970))
                        let request = try activeWallet.startFullScan().build()
                        let update = try await runBlockingNetworkIO {
                            // `fetchPrevTxouts: false` avoids serial unbatched RPCs for external
                            // sender inputs on incoming txs; balance, UTXOs, signing, and outgoing
                            // tx fees (which spend our own outputs) remain 100% intact.
                            try electrum.fullScan(
                                request: request,
                                stopGap: stopGap,
                                batchSize: batchSize,
                                fetchPrevTxouts: false
                            )
                        }
                        if checkedOutHandle != nil {
                            clientLastUsedAt[cacheKey] = Date()
                        }
                        return (update, true, syncStartUnixSeconds)
                    } else {
                        let reusableActiveIndices = (precomputedMutationVersion == walletMutationVersion)
                            ? precomputedActiveIndices
                            : nil
                        let syncStartUnixSeconds = UInt64(max(0, Date().timeIntervalSince1970))
                        let (request, _, sweptAll) = try buildIncrementalSyncRequest(
                            for: activeWallet,
                            preferFastActiveSync: useFastActive,
                            precomputedActiveIndices: reusableActiveIndices
                        )
                        let batchSize = SyncOptimizationPolicy.electrumSyncBatchSize(
                            capability: capability,
                            isRetryAttempt: attempt > 0
                        )
                        usedElectrumBatchSize = batchSize
                        let update = try await runBlockingNetworkIO {
                            try electrum.sync(
                                request: request,
                                batchSize: batchSize,
                                fetchPrevTxouts: false
                            )
                        }
                        if checkedOutHandle != nil {
                            clientLastUsedAt[cacheKey] = Date()
                        }
                        return (update, sweptAll, syncStartUnixSeconds)
                    }

                case .esplora(let esplora):
                    let parallelRequests = SyncOptimizationPolicy.esploraParallelRequests(
                        fullScan: fullScan,
                        stopGap: stopGap,
                        torEnabled: configuration.torProxy.isEnabled
                    )
                    if fullScan {
                        let syncStartUnixSeconds = UInt64(max(0, Date().timeIntervalSince1970))
                        let request = try activeWallet.startFullScan().build()
                        let update = try await runBlockingNetworkIO {
                            try esplora.fullScan(
                                request: request,
                                stopGap: stopGap,
                                parallelRequests: parallelRequests
                            )
                        }
                        clientLastUsedAt[cacheKey] = Date()
                        return (update, true, syncStartUnixSeconds)
                    } else {
                        let reusableActiveIndices = (precomputedMutationVersion == walletMutationVersion)
                            ? precomputedActiveIndices
                            : nil
                        let syncStartUnixSeconds = UInt64(max(0, Date().timeIntervalSince1970))
                        let (request, _, sweptAll) = try buildIncrementalSyncRequest(
                            for: activeWallet,
                            preferFastActiveSync: useFastActive,
                            precomputedActiveIndices: reusableActiveIndices
                        )
                        let update = try await runBlockingNetworkIO {
                            try esplora.sync(request: request, parallelRequests: parallelRequests)
                        }
                        clientLastUsedAt[cacheKey] = Date()
                        return (update, sweptAll, syncStartUnixSeconds)
                    }
                }
            } catch is CancellationError {
                // Evict the cached client so a subsequent sync never shares a socket with an
                // in-flight cancelled FFI call on a bounded I/O lane.
                if let handleToEvict = checkedOutHandle {
                    evictCheckedOutClient(handleToEvict)
                    checkedOutHandle = nil
                } else if case .esplora = client {
                    evictCachedClient(forKey: cacheKey)
                }
                throw CancellationError()
            } catch {
                // Evict cached client on failure so stale Electrum sockets are never reused.
                if let handleToEvict = checkedOutHandle {
                    evictCheckedOutClient(handleToEvict)
                    checkedOutHandle = nil
                } else if case .esplora = client {
                    evictCachedClient(forKey: cacheKey)
                }
                // Retry once with a fresh socket if the previous socket was cached (possibly stale)
                // or if an Electrum request used a larger batch size than the conservative retry cap.
                if attempt == 0 && (wasCached || usedElectrumBatchSize > SyncOptimizationPolicy.fallbackSafeBatchSize) {
                    logger.notice("Retrying sync with fresh connection after client error")
                    continue
                }
                throw error
            }
        }
        throw WalletEngineError.esploraFailure("Connection failed.")
    }

    /// Computes the active external and internal derivation indices for fast incremental syncs:
    /// unused addresses, UTXO addresses, unconfirmed/confirming transaction outputs and spent
    /// wallet inputs (for drain-max/RBF tracking), index 0, and recent indices.
    private func activeSyncIndices(for activeWallet: Wallet) -> (external: [UInt32], internal: [UInt32]) {
        let nextExternal = activeWallet.nextDerivationIndex(keychain: .external)
        let nextInternal = activeWallet.nextDerivationIndex(keychain: .internal)

        var externalIndices = Set<UInt32>()
        var internalIndices = Set<UInt32>()

        for info in activeWallet.listUnusedAddresses(keychain: .external) {
            externalIndices.insert(info.index)
        }
        for info in activeWallet.listUnusedAddresses(keychain: .internal) {
            internalIndices.insert(info.index)
        }

        struct ActiveOutpointKey: Hashable {
            let txid: String
            let vout: UInt32
        }
        var outpointToDerivation: [ActiveOutpointKey: (keychain: KeychainKind, index: UInt32)] = [:]
        for output in activeWallet.listOutput() {
            let opKey = ActiveOutpointKey(
                txid: output.outpoint.txid.description,
                vout: output.outpoint.vout
            )
            outpointToDerivation[opKey] = (output.keychain, output.derivationIndex)
            if !output.isSpent {
                switch output.keychain {
                case .external:
                    externalIndices.insert(output.derivationIndex)
                case .internal:
                    internalIndices.insert(output.derivationIndex)
                }
            }
        }

        let currentTipHeight: UInt32? = {
            let height = activeWallet.latestCheckpoint().height
            return height > 0 ? height : nil
        }()

        // Also include any addresses involved in unconfirmed or still-confirming (< 6 blocks)
        // transactions — BOTH wallet-owned outputs AND spent wallet-owned inputs (critical for
        // drain-max / no-change spends and RBF replacements) — so confirmations and reorgs
        // always update promptly even on older derivation indices.
        for canonical in activeWallet.transactions() {
            let needsConfirmationTracking: Bool
            switch canonical.chainPosition {
            case .unconfirmed:
                needsConfirmationTracking = true
            case .confirmed(let blockTime, _):
                let confirmations = WalletTransactionItem.confirmationCount(
                    isConfirmed: true,
                    confirmationHeight: blockTime.blockId.height,
                    chainTipHeight: currentTipHeight
                )
                needsConfirmationTracking = confirmations < WalletTransactionItem.finalityConfirmations
            }
            guard needsConfirmationTracking else { continue }
            for txout in canonical.transaction.output() {
                if let deriv = activeWallet.derivationOfSpk(spk: txout.scriptPubkey) {
                    switch deriv.keychain {
                    case .external:
                        externalIndices.insert(deriv.index)
                    case .internal:
                        internalIndices.insert(deriv.index)
                    }
                }
            }
            for txin in canonical.transaction.input() {
                let opKey = ActiveOutpointKey(
                    txid: txin.previousOutput.txid.description,
                    vout: txin.previousOutput.vout
                )
                if let deriv = outpointToDerivation[opKey] {
                    switch deriv.keychain {
                    case .external:
                        externalIndices.insert(deriv.index)
                    case .internal:
                        internalIndices.insert(deriv.index)
                    }
                }
            }
        }

        // Also ensure scripts touched by recently broadcast local transactions are always queried
        // during fast active syncs so mempool indexing and confirmations reconcile promptly.
        for entry in recentlyBroadcastTxs.values
            where entry.walletGeneration == walletGeneration && entry.network == activeNetwork
        {
            for txout in entry.transaction.output() {
                if let deriv = activeWallet.derivationOfSpk(spk: txout.scriptPubkey) {
                    switch deriv.keychain {
                    case .external:
                        externalIndices.insert(deriv.index)
                    case .internal:
                        internalIndices.insert(deriv.index)
                    }
                }
            }
            for txin in entry.transaction.input() {
                let opKey = ActiveOutpointKey(
                    txid: txin.previousOutput.txid.description,
                    vout: txin.previousOutput.vout
                )
                if let deriv = outpointToDerivation[opKey] {
                    switch deriv.keychain {
                    case .external:
                        externalIndices.insert(deriv.index)
                    case .internal:
                        internalIndices.insert(deriv.index)
                    }
                }
            }
        }

        if nextExternal > 0 {
            externalIndices.insert(0)
            let start = nextExternal > 5 ? nextExternal - 5 : 0
            for idx in start..<nextExternal {
                externalIndices.insert(idx)
            }
        }
        if nextInternal > 0 {
            let start = nextInternal > 3 ? nextInternal - 3 : 0
            for idx in start..<nextInternal {
                internalIndices.insert(idx)
            }
        }

        let sortedExternal = externalIndices.filter { $0 < nextExternal }.sorted()
        let sortedInternal = internalIndices.filter { $0 < nextInternal }.sorted()
        return (sortedExternal, sortedInternal)
    }

    /// Builds an incremental BDK sync request.
    /// When `preferFastActiveSync` is true on a wallet with many historical spent addresses,
    /// syncs only the active index set (unused addresses, UTXO addresses, unconfirmed/confirming
    /// addresses, index 0, and recent indices) to avoid querying dozens of unchanged spent addresses.
    private func buildIncrementalSyncRequest(
        for activeWallet: Wallet,
        preferFastActiveSync: Bool,
        precomputedActiveIndices: (external: [UInt32], internal: [UInt32])? = nil
    ) throws -> (request: SyncRequest, scriptCount: Int, sweptAllRevealed: Bool) {
        let nextExternal = activeWallet.nextDerivationIndex(keychain: .external)
        let nextInternal = activeWallet.nextDerivationIndex(keychain: .internal)
        let totalRevealed = Int(clamping: UInt64(nextExternal) + UInt64(nextInternal))

        guard preferFastActiveSync, !isSingleKeyWallet, totalRevealed > 12 else {
            return (try activeWallet.startSyncWithRevealedSpks().build(), max(1, totalRevealed), true)
        }

        let (sortedExternal, sortedInternal) = precomputedActiveIndices ?? activeSyncIndices(for: activeWallet)
        guard !sortedExternal.isEmpty || !sortedInternal.isEmpty else {
            return (try activeWallet.startSyncWithRevealedSpks().build(), max(1, totalRevealed), true)
        }

        let activeCount = sortedExternal.count + sortedInternal.count
        let sweptAll = activeCount >= totalRevealed
        do {
            let request = try activeWallet.startSyncWithSpkIndices(
                externalIndices: sortedExternal,
                internalIndices: sortedInternal
            ).build()
            return (request, max(1, activeCount), sweptAll)
        } catch {
            return (try activeWallet.startSyncWithRevealedSpks().build(), max(1, totalRevealed), true)
        }
    }

    /// Fetches recommended fee rates for `configuration` from a local Bitcoin Core node (if
    /// configured), public `mempool.space` (over Tor when enabled), or the active Electrum/Esplora peer.
    func fetchFeeSuggestions(
        configuration: ServerConfiguration,
        localNodeCredentials: LocalNodeRPCCredentials? = nil
    ) async throws -> FeeRateSuggestions {
        // When a local Bitcoin Core node is configured, NEVER leak clearnet fee requests to
        // `mempool.space` or third-party public servers on transient local RPC failure.
        if let localNodeCredentials {
            do {
                _ = try await BitcoinCoreRPCClient.fetchStatus(
                    credentials: localNodeCredentials,
                    expectedNetwork: configuration.network
                )
                return try await BitcoinCoreRPCClient.fetchFeeSuggestions(credentials: localNodeCredentials)
            } catch {
                logger.notice("Local Bitcoin Core fee estimate failed; falling back to offline defaults")
                return FeeRateSuggestions.fallback(for: configuration.network)
            }
        }

        // Query public `mempool.space /api/v1/fees/precise` for built-in public presets (both
        // direct TLS and over Tor's HTTP CONNECT tunnel, sharing the HTTP/2 connection with
        // BTC/USD price quotes). Never query for loopback, `.onion`, or custom servers.
        let canQueryPublicMempoolFees = !configuration.isLoopbackServer
            && !configuration.isOnionServer
            && configuration.activeEsploraPreset() != nil
            && (!configuration.torProxy.isEnabled || configuration.torProxy.httpTunnelPort != nil)
        if canQueryPublicMempoolFees {
            if let precise = await fetchMempoolPreciseFees(
                for: configuration.network,
                torProxy: configuration.torProxy
            ) {
                return precise
            }
        }
        try Task.checkCancellation()

        var resolvedCacheKey: String?
        var checkedOutHandle: CheckedOutClientHandle?
        defer {
            releaseCheckedOutClient(checkedOutHandle)
        }
        do {
            let resolved = try await resolveWorkingChainClient(for: configuration)
            resolvedCacheKey = resolved.cacheKey
            checkedOutHandle = resolved.checkedOutHandle
            switch resolved.client {
            case .electrum(let electrum):
                let rates = try await runBlockingNetworkIO { () throws -> (Double, Double, Double) in
                    let fast = try electrum.estimateFee(number: 1)
                    let normal = try electrum.estimateFee(number: 6)
                    let eco = try electrum.estimateFee(number: 24)
                    return (fast, normal, eco)
                }
                if checkedOutHandle != nil {
                    clientLastUsedAt[resolved.cacheKey] = Date()
                }
                if let suggestions = FeeRateSuggestions.fromElectrumBtcPerKvB(
                    fast: rates.0,
                    normal: rates.1,
                    economy: rates.2
                ) {
                    return suggestions
                }
            case .esplora(let esplora):
                let estimates = try await runBlockingNetworkIO {
                    try esplora.getFeeEstimates()
                }
                clientLastUsedAt[resolved.cacheKey] = Date()
                if let suggestions = FeeRateSuggestions.fromEsploraEstimates(estimates) {
                    return suggestions
                }
            }
        } catch is CancellationError {
            if let handleToEvict = checkedOutHandle {
                evictCheckedOutClient(handleToEvict)
                checkedOutHandle = nil
            } else if let resolvedCacheKey, case .esplora = cachedChainClients[resolvedCacheKey] {
                evictCachedClient(forKey: resolvedCacheKey)
            }
            throw CancellationError()
        } catch let torError as TorTransportError {
            if let handleToEvict = checkedOutHandle {
                evictCheckedOutClient(handleToEvict)
                checkedOutHandle = nil
            } else if let resolvedCacheKey, case .esplora = cachedChainClients[resolvedCacheKey] {
                evictCachedClient(forKey: resolvedCacheKey)
            }
            throw torError
        } catch let engineError as WalletEngineError {
            throw engineError
        } catch {
            if let handleToEvict = checkedOutHandle {
                evictCheckedOutClient(handleToEvict)
                checkedOutHandle = nil
            } else if let resolvedCacheKey, case .esplora = cachedChainClients[resolvedCacheKey] {
                evictCachedClient(forKey: resolvedCacheKey)
            }
            let safeError = SecretRedactor.redact(error.localizedDescription)
            if configuration.torProxy.isEnabled {
                // Surface transport/socket failures over Tor so WalletStore falls back cleanly
                // to direct encrypted TLS instead of falsely calling recordTorSuccess().
                throw WalletEngineError.esploraFailure(safeError)
            }
            logger.notice("Server fee estimate fetch failed; falling back to defaults")
        }

        return FeeRateSuggestions.fallback(for: configuration.network)
    }

    /// Redirect-disabled, byte-capped chunked `URLSessionDataDelegate` shared by pooled
    /// mempool/Kraken sessions so large JSON responses never incur byte-by-byte async iteration.
    private final class FeeNoRedirectDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private struct PendingTask {
            let maxBytes: Int
            var data: Data
            var statusCode: Int
            var rejectedResponse: Bool
            var exceededLimit: Bool
            var continuation: CheckedContinuation<Result<(statusCode: Int, data: Data?), Error>, Never>?
        }

        private let lock = NSLock()
        private var tasks: [Int: PendingTask] = [:]
        private var preCancelledTaskIDs: Set<Int> = []

        func register(
            taskIdentifier: Int,
            maxBytes: Int,
            continuation: CheckedContinuation<Result<(statusCode: Int, data: Data?), Error>, Never>
        ) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if preCancelledTaskIDs.remove(taskIdentifier) != nil {
                return false
            }
            tasks[taskIdentifier] = PendingTask(
                maxBytes: maxBytes,
                data: Data(),
                statusCode: 0,
                rejectedResponse: false,
                exceededLimit: false,
                continuation: continuation
            )
            return true
        }

        func cancel(taskIdentifier: Int, task: URLSessionDataTask) {
            let continuation: CheckedContinuation<Result<(statusCode: Int, data: Data?), Error>, Never>?
            let isAlreadyCompleted = (task.state == .completed)
            lock.lock()
            if let removed = tasks.removeValue(forKey: taskIdentifier) {
                continuation = removed.continuation
            } else {
                if !isAlreadyCompleted {
                    preCancelledTaskIDs.insert(taskIdentifier)
                }
                continuation = nil
            }
            lock.unlock()

            task.cancel()
            continuation?.resume(returning: .failure(CancellationError()))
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
            let taskID = dataTask.taskIdentifier
            guard let http = response as? HTTPURLResponse else {
                lock.lock()
                tasks[taskID]?.rejectedResponse = true
                lock.unlock()
                completionHandler(.cancel)
                return
            }

            let disposition: URLSession.ResponseDisposition
            lock.lock()
            if var entry = tasks[taskID] {
                entry.statusCode = http.statusCode
                if !(200...299).contains(http.statusCode) {
                    entry.rejectedResponse = true
                    tasks[taskID] = entry
                    disposition = .cancel
                } else if http.expectedContentLength > Int64(entry.maxBytes) {
                    entry.exceededLimit = true
                    tasks[taskID] = entry
                    disposition = .cancel
                } else {
                    if http.expectedContentLength > 0 {
                        entry.data.reserveCapacity(min(entry.maxBytes, Int(http.expectedContentLength)))
                        tasks[taskID] = entry
                    }
                    disposition = .allow
                }
            } else {
                disposition = .cancel
            }
            lock.unlock()
            completionHandler(disposition)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive data: Data
        ) {
            let taskID = dataTask.taskIdentifier
            var shouldCancel = false
            lock.lock()
            if var entry = tasks[taskID] {
                if data.count > entry.maxBytes || entry.data.count > entry.maxBytes - data.count {
                    entry.exceededLimit = true
                    tasks[taskID] = entry
                    shouldCancel = true
                } else {
                    entry.data.append(data)
                    tasks[taskID] = entry
                }
            }
            lock.unlock()
            if shouldCancel {
                dataTask.cancel()
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            let taskID = task.taskIdentifier
            lock.lock()
            let entry = tasks.removeValue(forKey: taskID)
            preCancelledTaskIDs.remove(taskID)
            lock.unlock()

            guard let entry, let continuation = entry.continuation else { return }
            if entry.rejectedResponse || entry.exceededLimit {
                continuation.resume(returning: .success((statusCode: entry.statusCode, data: nil)))
                return
            }
            if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    continuation.resume(returning: .failure(CancellationError()))
                } else {
                    continuation.resume(returning: .failure(error))
                }
                return
            }
            continuation.resume(returning: .success((statusCode: entry.statusCode, data: entry.data)))
        }
    }

    /// Checks out a ref-counted lease to a shared ephemeral, no-cookie, no-cache, redirect-disabled
    /// `URLSession` keyed by proxy endpoint. Every checkout MUST be paired with `releaseMempoolSession(_:)`
    /// in a `defer` block so `invalidateAndCancel()` is never invoked while a caller is about to create
    /// a `URLSessionTask` off the actor (preventing CFNetwork's invalidated-session `NSGenericException`).
    private func acquireMempoolSession(torProxy: TorProxySettings) throws -> PooledMempoolSession {
        let sessionKey: String
        let proxyConfig: ProxyConfiguration?
        if torProxy.isEnabled {
            guard #available(iOS 17.0, macOS 14.0, *) else {
                throw TorHTTPProxyUnavailableOnOSError()
            }
            guard let httpPort = torProxy.httpTunnelPort,
                  let nwPort = NWEndpoint.Port(rawValue: httpPort)
            else {
                throw TorTransportError.proxyUnreachable(
                    host: torProxy.host,
                    port: torProxy.port,
                    isEmbedded: !torProxy.useCustomProxy
                )
            }
            sessionKey = "tor|\(torProxy.host):\(httpPort)"
            let endpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(torProxy.host),
                port: nwPort
            )
            var httpProxyConfig = ProxyConfiguration(httpCONNECTProxy: endpoint)
            httpProxyConfig.allowFailover = false
            proxyConfig = httpProxyConfig
        } else {
            sessionKey = "direct"
            proxyConfig = nil
        }

        if let existing = mempoolSessions[sessionKey], !existing.pendingInvalidation {
            existing.activeLeases += 1
            return existing
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = torProxy.isEnabled ? 15 : 8
        config.timeoutIntervalForResource = torProxy.isEnabled ? 20 : 10
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let proxyConfig {
            config.proxyConfigurations = [proxyConfig]
        }

        let delegate = FeeNoRedirectDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let pooled = PooledMempoolSession(session: session, delegate: delegate)
        pooled.activeLeases = 1
        mempoolSessions[sessionKey] = pooled
        return pooled
    }

    private func releaseMempoolSession(_ pooled: PooledMempoolSession) {
        pooled.activeLeases = max(0, pooled.activeLeases - 1)
        if pooled.pendingInvalidation && pooled.activeLeases == 0 {
            pooled.session.invalidateAndCancel()
        }
    }

    private func retireMempoolSession(_ pooled: PooledMempoolSession) {
        pooled.pendingInvalidation = true
        if pooled.activeLeases == 0 {
            pooled.session.invalidateAndCancel()
        } else {
            // Cancel already-created tasks safely without invalidating the session until all
            // active callers have returned to the actor and released their leases.
            let session = pooled.session
            session.getAllTasks { tasks in
                for task in tasks {
                    task.cancel()
                }
            }
        }
    }

    private func fetchMempoolPreciseFees(
        for network: AppNetwork,
        torProxy: TorProxySettings = TorProxySettings()
    ) async -> FeeRateSuggestions? {
        guard let url = URL(string: network.mempoolPreciseFeesURL) else { return nil }
        guard let pooled = try? acquireMempoolSession(torProxy: torProxy) else { return nil }
        defer { releaseMempoolSession(pooled) }

        do {
            guard let data = try await fetchBoundedJSON(
                from: url,
                pooled: pooled,
                maxBytes: 65_536,
                timeoutSeconds: torProxy.isEnabled ? 15 : 6
            ) else {
                return nil
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let fastest = (json["fastestFee"] as? NSNumber)?.doubleValue
            else {
                return nil
            }
            let halfHour = (json["halfHourFee"] as? NSNumber)?.doubleValue ?? fastest
            let hour = (json["hourFee"] as? NSNumber)?.doubleValue ?? halfHour
            let economy = (json["economyFee"] as? NSNumber)?.doubleValue ?? hour
            return FeeRateSuggestions.fromMempoolRecommended(
                fastest: fastest,
                halfHour: halfHour,
                hour: hour,
                economy: economy
            )
        } catch {
            return nil
        }
    }

    /// Fetches the public BTC/fiat spot price for `currency` (Mainnet only).
    ///
    /// Primary source is Kraken's unauthenticated public ticker endpoint (`api.kraken.com/0/public/Ticker?pair=<krakenPair>`),
    /// which updates trade-by-trade and matches the OHLC chart source. If Kraken is unreachable,
    /// rate-limited (`429`), or challenges a Tor exit node (`403`), automatically falls back over the
    /// **same** `torProxy` routing policy to `mempool.space/api/v1/prices` (nginx without Cloudflare)
    /// without ever leaking clearnet requests when Tor is enabled. Never sends wallet addresses,
    /// balances, cookies, or identifiers.
    func fetchBTCPriceQuote(
        currency: FiatCurrency = .usd,
        torProxy: TorProxySettings = TorProxySettings()
    ) async throws -> BitcoinPriceQuote? {
        let sessionKey = torProxy.isEnabled
            ? "tor|\(torProxy.host):\(torProxy.httpTunnelPort ?? 0)"
            : "direct"
        let now = Date()
        var lastTransportError: Error?

        let isKrakenBackedOff: Bool = {
            guard let backoffUntil = krakenBackoffUntilBySessionKey[sessionKey] else {
                return false
            }
            if backoffUntil > now {
                return true
            }
            krakenBackoffUntilBySessionKey.removeValue(forKey: sessionKey)
            return false
        }()

        // 1. Primary: Kraken public spot ticker (real-time last trade price, ~350 bytes)
        if !isKrakenBackedOff, let krakenURL = URL(string: BitcoinPriceQuote.krakenTickerURL(for: currency)) {
            let krakenPooled = try acquireMempoolSession(torProxy: torProxy)
            defer { releaseMempoolSession(krakenPooled) }
            do {
                let response = try await fetchBoundedJSONWithStatus(
                    from: krakenURL,
                    pooled: krakenPooled,
                    maxBytes: Self.maxSpotPriceBytes,
                    timeoutSeconds: torProxy.isEnabled ? 10 : 5
                )
                if response.statusCode == 403 || response.statusCode == 429 {
                    krakenBackoffUntilBySessionKey[sessionKey] = Date().addingTimeInterval(
                        Self.krakenBackoffDurationSeconds
                    )
                } else if let data = response.data,
                          let quote = BitcoinPriceQuote.parseKrakenTickerJSON(
                              data,
                              currency: currency,
                              fetchedAt: Date()
                          )
                {
                    krakenBackoffUntilBySessionKey.removeValue(forKey: sessionKey)
                    return quote
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                lastTransportError = error
            }
        }

        try Task.checkCancellation()

        // 2. Fallback: mempool.space spot prices endpoint (fresh lease over same Tor/TLS policy)
        if let mempoolURL = URL(string: BitcoinPriceQuote.mempoolPricesURL) {
            let mempoolPooled = try acquireMempoolSession(torProxy: torProxy)
            defer { releaseMempoolSession(mempoolPooled) }
            do {
                if let data = try await fetchBoundedJSON(
                    from: mempoolURL,
                    pooled: mempoolPooled,
                    maxBytes: Self.maxSpotPriceBytes,
                    timeoutSeconds: torProxy.isEnabled ? 12 : 6
                ),
                   let quote = BitcoinPriceQuote.parseMempoolPricesJSON(
                       data,
                       currency: currency,
                       fetchedAt: Date()
                   )
                {
                    return quote
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                lastTransportError = error
            }
        }

        if let transportError = lastTransportError {
            if torProxy.isEnabled {
                throw TorTransportError.bootstrapFailed(SecretRedactor.redact(transportError.localizedDescription))
            }
            throw WalletEngineError.esploraFailure(SecretRedactor.redact(transportError.localizedDescription))
        }
        return nil
    }

    struct BTCPriceHistoryFetchResult: Sendable {
        let primary: BitcoinPriceHistory
        let siblingHistories: [BitcoinPriceTimeframe: BitcoinPriceHistory]
    }

    private static let maxKrakenPriceHistoryBytes = 262_144
    private static let maxMempoolPriceHistoryBytes = 4_194_304

    /// Fetches public historical BTC/fiat prices for `timeframe` and `currency` (Mainnet only).
    ///
    /// Primary source is Kraken's public unauthenticated OHLC endpoint (small 8–57 KiB responses,
    /// capped at 256 KiB). If Kraken is unreachable, rate-limited, or challenges a Tor exit node,
    /// automatically falls back over the **same** `torProxy` routing policy to `mempool.space/api/v1/historical-price`
    /// (nginx without Cloudflare, capped at 4 MiB) without ever leaking clearnet requests when Tor
    /// is enabled. Never sends wallet addresses, balances, cookies, or identifiers.
    func fetchBTCPriceHistory(
        for timeframe: BitcoinPriceTimeframe,
        currency: FiatCurrency = .usd,
        torProxy: TorProxySettings = TorProxySettings()
    ) async throws -> BTCPriceHistoryFetchResult? {
        let sessionKey = torProxy.isEnabled
            ? "tor|\(torProxy.host):\(torProxy.httpTunnelPort ?? 0)"
            : "direct"
        let now = Date()
        var lastTransportError: Error?

        let isKrakenBackedOff: Bool = {
            guard let backoffUntil = krakenBackoffUntilBySessionKey[sessionKey] else {
                return false
            }
            if backoffUntil > now {
                return true
            }
            krakenBackoffUntilBySessionKey.removeValue(forKey: sessionKey)
            return false
        }()

        // 1. Primary: Kraken public OHLC (5m/1h/4h/1d/1w intervals)
        if !isKrakenBackedOff, let krakenURL = URL(string: timeframe.krakenOHLCURL(for: currency, now: now)) {
            let krakenPooled = try acquireMempoolSession(torProxy: torProxy)
            defer { releaseMempoolSession(krakenPooled) }
            do {
                let response = try await fetchBoundedJSONWithStatus(
                    from: krakenURL,
                    pooled: krakenPooled,
                    maxBytes: Self.maxKrakenPriceHistoryBytes,
                    timeoutSeconds: torProxy.isEnabled ? 15 : 8
                )
                if response.statusCode == 403 || response.statusCode == 429 {
                    krakenBackoffUntilBySessionKey[sessionKey] = Date().addingTimeInterval(
                        Self.krakenBackoffDurationSeconds
                    )
                } else if let data = response.data,
                          let history = BitcoinPriceHistory.parseKrakenOHLCJSON(
                              data,
                              timeframe: timeframe,
                              currency: currency,
                              now: now,
                              fetchedAt: Date()
                          )
                {
                    krakenBackoffUntilBySessionKey.removeValue(forKey: sessionKey)
                    return BTCPriceHistoryFetchResult(primary: history, siblingHistories: [:])
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                lastTransportError = error
            }
        }

        try Task.checkCancellation()

        // 2. Fallback: mempool.space historical price endpoint (fresh lease over same Tor/TLS policy)
        if let mempoolURL = URL(string: BitcoinPriceTimeframe.mempoolHistoricalPricesURL(for: currency)) {
            let mempoolPooled = try acquireMempoolSession(torProxy: torProxy)
            defer { releaseMempoolSession(mempoolPooled) }
            do {
                if let data = try await fetchBoundedJSON(
                    from: mempoolURL,
                    pooled: mempoolPooled,
                    maxBytes: Self.maxMempoolPriceHistoryBytes,
                    timeoutSeconds: torProxy.isEnabled ? 18 : 10
                ) {
                    let fetchedAt = Date()
                    let allHistories = BitcoinPriceHistory.parseAllMempoolHistoricalPricesJSON(
                        data,
                        currency: currency,
                        now: now,
                        fetchedAt: fetchedAt
                    )
                    if let primary = allHistories[timeframe] {
                        return BTCPriceHistoryFetchResult(
                            primary: primary,
                            siblingHistories: allHistories
                        )
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                lastTransportError = error
            }
        }

        if let transportError = lastTransportError {
            if torProxy.isEnabled {
                throw TorTransportError.bootstrapFailed(SecretRedactor.redact(transportError.localizedDescription))
            }
            throw WalletEngineError.esploraFailure(SecretRedactor.redact(transportError.localizedDescription))
        }
        return nil
    }

    private func fetchBoundedJSON(
        from url: URL,
        pooled: PooledMempoolSession,
        maxBytes: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> Data? {
        let response = try await fetchBoundedJSONWithStatus(
            from: url,
            pooled: pooled,
            maxBytes: maxBytes,
            timeoutSeconds: timeoutSeconds
        )
        return response.data
    }

    private func fetchBoundedJSONWithStatus(
        from url: URL,
        pooled: PooledMempoolSession,
        maxBytes: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> (statusCode: Int, data: Data?) {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let dataTask = pooled.session.dataTask(with: request)
        let taskID = dataTask.taskIdentifier
        let delegate = pooled.delegate

        let result: Result<(statusCode: Int, data: Data?), Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if delegate.register(taskIdentifier: taskID, maxBytes: maxBytes, continuation: continuation) {
                    dataTask.resume()
                } else {
                    continuation.resume(returning: .failure(CancellationError()))
                }
            }
        } onCancel: {
            delegate.cancel(taskIdentifier: taskID, task: dataTask)
        }
        return try result.get()
    }

    // MARK: - Build, Sign Locally, and Broadcast

    /// Builds and verifies an unsigned PSBT for `recipientAddress`, enforcing address validation,
    /// coin-selection rules, dust checks, and pre-signing input/output invariants without touching secrets.
    func prepareSend(
        recipientAddress: String,
        amountSatoshis: UInt64?,
        isDrainMax: Bool,
        feeRateSatPerVb: UInt64,
        coinSelection: CoinSelectionMode = .automatic(policy: .confirmedOnly),
        frozenOutpoints: Set<UTXOOutpoint> = [],
        walletID: UUID? = nil
    ) throws -> PreparedSendPreview {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard let wallet else { throw WalletEngineError.walletNotLoaded }
        clearPendingSignedPayment()

        // First enforce WalletCore network prefix + checksum validation
        let normalizedAddress = try AddressValidator.validate(recipientAddress, for: activeNetwork)

        // Second enforce BDK's own address + network check
        let targetNetwork = bdkNetwork(for: activeNetwork)
        let bdkAddress: Address
        do {
            bdkAddress = try Address(address: normalizedAddress, network: targetNetwork)
        } catch {
            throw WalletEngineError.invalidAddressForNetwork(activeNetwork)
        }
        guard bdkAddress.isValidForNetwork(network: targetNetwork) else {
            throw WalletEngineError.invalidAddressForNetwork(activeNetwork)
        }

        let requestedRate = max(1, feeRateSatPerVb)
        let feeRate: FeeRate
        do {
            feeRate = try FeeRate.fromSatPerVb(satVb: requestedRate)
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }
        let recipientScript = bdkAddress.scriptPubkey()
        let recipientScriptBytes = Array(recipientScript.toBytes())

        // Enforce Keychain-authoritative Travel Lock policy before building a PSBT (fail closed if unreadable).
        let activeTravelLock = try loadAuthoritativeTravelLockPolicy()
        if let activeTravelLock {
            do {
                try activeTravelLock.validateNetwork(activeNetwork)
                try activeTravelLock.validateRecipientScript(recipientScriptBytes)
                try activeTravelLock.validateFeeRate(satPerVB: requestedRate)
            } catch let policyError as TravelLockPolicyError {
                throw mapTravelLockPolicyError(policyError)
            }
        }

        // Single-key wallets reuse the same scriptPubKey for receiving and change, so sending
        // to the wallet's own address would either burn fees needlessly or confuse change checks.
        if isSingleKeyWallet, wallet.isMine(script: recipientScript) {
            throw WalletEngineError.cannotSendToOwnAddress
        }

        if !isDrainMax {
            let sats = amountSatoshis ?? 0
            guard sats >= BitcoinAmount.minimumRelayableSatoshis else {
                throw WalletEngineError.amountBelowDust(minimumSats: BitcoinAmount.minimumRelayableSatoshis)
            }
        }

        let liveContext = makeLiveUTXOContext(wallet: wallet, frozenOutpoints: frozenOutpoints)

        // BDK `TxBuilder` enables BIP-125 RBF signaling (`nSequence = 0xFFFFFFFD`) by default.
        let psbt: Psbt
        do {
            switch coinSelection {
            case .manual(let requestedOutpoints):
                _ = try mapInputVerification {
                    try SendInputVerifier.validateManualSelection(
                        requestedOutpoints: requestedOutpoints,
                        liveUTXOsByOutpoint: liveContext.statesByOutpoint,
                        frozenOutpoints: frozenOutpoints
                    )
                }
                let bdkOutpoints = try requestedOutpoints.map { outpoint -> OutPoint in
                    guard let resolved = liveContext.bdkOutpointsByKey[outpoint] else {
                        throw WalletEngineError.selectedCoinUnavailable
                    }
                    return resolved
                }
                if isDrainMax {
                    // Drain ONLY the manually selected coins via `addUtxos + manuallySelectedOnly + drainTo`.
                    // NEVER chain `drainWallet()` here (it conflicts with manual selection).
                    psbt = try TxBuilder()
                        .addUtxos(outpoints: bdkOutpoints)
                        .manuallySelectedOnly()
                        .drainTo(script: recipientScript)
                        .feeRate(feeRate: feeRate)
                        .finish(wallet: wallet)
                } else {
                    let sats = amountSatoshis ?? 0
                    psbt = try TxBuilder()
                        .addUtxos(outpoints: bdkOutpoints)
                        .manuallySelectedOnly()
                        .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: sats))
                        .feeRate(feeRate: feeRate)
                        .finish(wallet: wallet)
                }

            case .automatic(let policy):
                func buildAutomatic(unspendable: [OutPoint], excludeUnconfirmed: Bool) throws -> Psbt {
                    var builder = TxBuilder()
                    if isDrainMax {
                        builder = builder
                            .drainWallet()
                            .drainTo(script: recipientScript)
                    } else {
                        let sats = amountSatoshis ?? 0
                        builder = builder.addRecipient(
                            script: recipientScript,
                            amount: Amount.fromSat(satoshi: sats)
                        )
                    }
                    builder = builder.feeRate(feeRate: feeRate)
                    if excludeUnconfirmed {
                        builder = builder.excludeUnconfirmed()
                    }
                    if !unspendable.isEmpty {
                        builder = builder.unspendable(unspendable: unspendable)
                    }
                    // Explicitly mark every live frozen UTXO unspendable via `addUnspendable(unspendable:)`
                    // so automatic coin selection and Send Max can never include a frozen coin.
                    for frozenOutpoint in liveContext.frozenBDKOutpoints {
                        builder = builder.addUnspendable(unspendable: frozenOutpoint)
                    }
                    return try builder.finish(wallet: wallet)
                }

                switch policy {
                case .confirmedOnly:
                    do {
                        psbt = try buildAutomatic(
                            unspendable: liveContext.immatureOutpoints,
                            excludeUnconfirmed: true
                        )
                    } catch let createError as CreateTxError {
                        throw mapConfirmedOnlyCreateTxError(
                            createError,
                            requestedAmountSats: amountSatoshis,
                            isDrainMax: isDrainMax,
                            confirmedSats: liveContext.confirmedSats,
                            unconfirmedSats: liveContext.unconfirmedSats
                        )
                    }

                case .confirmedFirstAllowUnconfirmed:
                    if isDrainMax {
                        psbt = try buildAutomatic(
                            unspendable: liveContext.immatureOutpoints,
                            excludeUnconfirmed: false
                        )
                    } else {
                        // 3-tier confirmed-first cascade:
                        // (1) confirmed only -> (2) confirmed + trustedPending -> (3) all non-immature.
                        do {
                            psbt = try buildAutomatic(
                                unspendable: liveContext.immatureOutpoints,
                                excludeUnconfirmed: true
                            )
                        } catch let tier1Error as CreateTxError where isInsufficientFundsOrEmpty(tier1Error) {
                            do {
                                psbt = try buildAutomatic(
                                    unspendable: liveContext.immatureOutpoints + liveContext.untrustedPendingOutpoints,
                                    excludeUnconfirmed: false
                                )
                            } catch let tier2Error as CreateTxError where isInsufficientFundsOrEmpty(tier2Error) {
                                psbt = try buildAutomatic(
                                    unspendable: liveContext.immatureOutpoints,
                                    excludeUnconfirmed: false
                                )
                            }
                        }
                    }
                }
            }
        } catch let engineError as WalletEngineError {
            throw engineError
        } catch let createError as CreateTxError {
            throw mapCreateTxError(createError, isManualSelection: coinSelection.isManual)
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let feeSats: UInt64
        do {
            feeSats = try psbt.fee()
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        // Compute the exact recipient amount and effective signed fee rate from the PSBT outputs.
        // Read-only inspection uses `extractTxUncheckedFeeRate()` so high user-chosen fees are
        // never hard-rejected (high fees surface an explicit confirmation dialog on review instead).
        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        // Add per-script satisfaction weight units + SegWit marker/flag matching BDK's
        // `max_weight_to_satisfy` across BIP84 (P2WPKH: 108+2), BIP86 (P2TR: 66+2),
        // BIP49 (P2SH-P2WPKH: 200+2), and BIP44 (P2PKH: 428+0).
        let inputCount = UInt64(unsignedTx.input().count)
        guard let estimatedSignedWeight = activeScriptType.estimatedSignedTransactionWeightUnits(
            unsignedTxWeight: unsignedTx.weight(),
            inputCount: inputCount
        ) else {
            throw WalletEngineError.couldNotPrepare("Transaction size exceeded safe bounds.")
        }
        let (vsizeNumerator, vsizeOverflow) = estimatedSignedWeight.addingReportingOverflow(3)
        let estimatedSignedVsize = max(1, vsizeOverflow ? (estimatedSignedWeight / 4) + 1 : vsizeNumerator / 4)
        let effectiveFeeRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: feeSats,
            vsize: estimatedSignedVsize
        )

        let recipientBytes = Array(recipientScript.toBytes())
        let rawOutputs = unsignedTx.output()
        let outputs = rawOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        guard let recipientOutputSats = SendOutputVerifier.reviewedRecipientAmount(
            outputs: outputs,
            recipientScript: recipientBytes,
            expectedAmount: isDrainMax ? nil : amountSatoshis,
            isDrain: isDrainMax
        ) else {
            throw WalletEngineError.couldNotPrepare("The prepared payment did not match the amount you entered.")
        }

        guard recipientOutputSats >= BitcoinAmount.minimumRelayableSatoshis else {
            throw WalletEngineError.amountBelowDust(minimumSats: BitcoinAmount.minimumRelayableSatoshis)
        }

        var ownedScriptsByBytes: [[UInt8]: Bool] = [:]
        for txout in rawOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if ownedScriptsByBytes[bytes] == nil {
                ownedScriptsByBytes[bytes] = wallet.isMine(script: txout.scriptPubkey)
            }
        }
        guard let verifiedOutputs = SendOutputVerifier.verifyAllOutputs(
            outputs: outputs,
            recipientScript: recipientBytes,
            expectedRecipientAmount: recipientOutputSats,
            isDrain: isDrainMax,
            isOwnedByWallet: { ownedScriptsByBytes[$0] ?? false }
        ) else {
            throw WalletEngineError.couldNotPrepare("The prepared payment contained an unexpected output.")
        }

        if let activeTravelLock {
            try enforceTravelLockOutputsAndFee(
                policy: activeTravelLock,
                network: activeNetwork,
                outputs: outputs,
                isOwnedByWallet: { ownedScriptsByBytes[$0] ?? false },
                feeSatoshis: feeSats,
                vsize: estimatedSignedVsize,
                referenceOutputSatoshis: verifiedOutputs.recipientSatoshis
            )
        }

        let (totalOutputSats, outSumOverflow) = verifiedOutputs.recipientSatoshis.addingReportingOverflow(
            verifiedOutputs.changeSatoshis
        )
        guard !outSumOverflow else {
            throw WalletEngineError.couldNotPrepare("Transaction outputs exceeded safe bounds.")
        }

        let psbtInputOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        let verifiedInputsResult = try mapInputVerification {
            try SendInputVerifier.verifyPreparedInputs(
                psbtInputOutpoints: psbtInputOutpoints,
                liveUTXOsByOutpoint: liveContext.statesByOutpoint,
                coinSelection: coinSelection,
                totalOutputSatoshis: totalOutputSats,
                feeSatoshis: feeSats,
                frozenOutpoints: frozenOutpoints
            )
        }

        let changeAmount: BitcoinAmount? = verifiedOutputs.changeSatoshis > 0
            ? BitcoinAmount(satoshis: verifiedOutputs.changeSatoshis)
            : nil
        let surplusToFeeSats: UInt64
        if !isDrainMax && changeAmount == nil {
            // Compute exact weight-unit target fee (`ceil(estimatedSignedWeight * requestedRate / 4)`)
            // matching BDK's weight-based fee calculation so high fee rates don't hide burned change.
            let (weightTimesRate, wtOverflow) = estimatedSignedWeight.multipliedReportingOverflow(by: requestedRate)
            if !wtOverflow {
                let (num, addOverflow) = weightTimesRate.addingReportingOverflow(3)
                let targetFee = addOverflow ? (weightTimesRate / 4) + 1 : num / 4
                surplusToFeeSats = feeSats > targetFee ? (feeSats - targetFee) : 0
            } else {
                surplusToFeeSats = 0
            }
        } else {
            surplusToFeeSats = 0
        }

        return PreparedSendPreview(
            walletID: walletID,
            network: activeNetwork,
            recipientAddress: normalizedAddress,
            amount: BitcoinAmount(satoshis: recipientOutputSats),
            fee: BitcoinAmount(satoshis: feeSats),
            feeRateSatPerVb: effectiveFeeRate,
            requestedFeeRateSatPerVb: requestedRate,
            estimatedVsize: estimatedSignedVsize,
            isDrainMax: isDrainMax,
            selectedInputs: verifiedInputsResult.inputs,
            isManualCoinSelection: coinSelection.isManual,
            changeAmount: changeAmount,
            surplusToFee: BitcoinAmount(satoshis: surplusToFeeSats),
            psbtBase64: psbt.serialize()
        )
    }

    /// Signs the reviewed PSBT ephemerally on-device and broadcasts only the finalized signed transaction.
    ///
    /// `loadSigningSecret` is invoked ONLY after network reachability, actor-generation checks, and
    /// all pre-signing PSBT output/fee invariants pass. The transient signing `Wallet` is constructed
    /// in memory (`Persister.newInMemory()`), verified against `self.wallet`'s public descriptor
    /// checksum, used once to sign with `SignOptions(trustWitnessUtxo: false)`, and dropped before
    /// the network broadcast executes.
    func signAndBroadcast(
        preview: PreparedSendPreview,
        configuration: ServerConfiguration,
        localNodeCredentials: LocalNodeRPCCredentials? = nil,
        includeUnusedReceiveAddresses: Bool = false,
        frozenOutpoints: Set<UTXOOutpoint> = [],
        loadSigningSecret: @escaping @Sendable () async throws -> WalletSecret
    ) async throws -> BroadcastExecutionResult {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard !isBroadcasting else { throw WalletEngineError.broadcastInProgress }
        isBroadcasting = true
        defer { isBroadcasting = false }

        guard wallet != nil else { throw WalletEngineError.walletNotLoaded }
        guard preview.network == activeNetwork, configuration.network == activeNetwork else {
            throw WalletEngineError.networkMismatchDuringSigning(
                expected: preview.network,
                active: activeNetwork
            )
        }

        // Fail fast BEFORE network I/O or loading signing secrets if Travel Lock rejects this payment
        // or if the Travel Lock policy in Keychain is unreadable.
        if let earlyTravelLock = try loadAuthoritativeTravelLockPolicy() {
            let earlyRecipientBytes = try scriptPubKeyBytes(forAddress: preview.recipientAddress, network: activeNetwork)
            do {
                try earlyTravelLock.validateNetwork(activeNetwork)
                try earlyTravelLock.validateRecipientScript(earlyRecipientBytes)
                try earlyTravelLock.validateFee(
                    feeSatoshis: preview.fee.satoshis,
                    vsize: max(1, preview.estimatedVsize),
                    recipientOutputSatoshis: preview.amount.satoshis
                )
            } catch let policyError as TravelLockPolicyError {
                throw mapTravelLockPolicyError(policyError)
            }
        }

        // Verify local node OR backend reachability BEFORE loading any secret or signing.
        let generation = walletGeneration
        var activeBroadcastConfig = configuration
        var chainClient: ChainClient?
        var chainClientKey: String?
        // Always use a dedicated fresh socket for broadcast so it can never stall behind
        // an in-flight or recently cancelled sync holding an ElectrumClient mutex.
        if let localNodeCredentials {
            _ = try await BitcoinCoreRPCClient.fetchStatus(
                credentials: localNodeCredentials,
                expectedNetwork: configuration.network
            )
        } else {
            let resolved = try await resolveWorkingChainClient(
                for: configuration,
                forceFresh: true,
                cacheFreshClient: false
            )
            chainClient = resolved.client
            chainClientKey = nil
            activeBroadcastConfig = resolved.configuration
        }

        // Re-check actor state after suspension before inspecting PSBT / loading secrets.
        guard generation == walletGeneration,
              let activeWallet = self.wallet,
              preview.network == activeNetwork,
              configuration.network == activeNetwork
        else {
            throw WalletEngineError.networkMismatchDuringSigning(
                expected: preview.network,
                active: activeNetwork
            )
        }

        let psbt: Psbt
        let feeSats: UInt64
        let expectedAddress: Address
        do {
            psbt = try Psbt(psbtBase64: preview.psbtBase64)
            feeSats = try psbt.fee()
            expectedAddress = try Address(address: preview.recipientAddress, network: bdkNetwork(for: activeNetwork))
        } catch {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        // Re-verify ALL transaction invariants against what the user confirmed before local signing:
        // 1. Exact fee matches preview
        guard feeSats == preview.fee.satoshis else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        // 2. Recipient output script & amount match preview, and every other output belongs to this wallet (change only)
        let targetNetwork = bdkNetwork(for: activeNetwork)
        guard expectedAddress.isValidForNetwork(network: targetNetwork) else {
            throw WalletEngineError.invalidAddressForNetwork(activeNetwork)
        }
        let expectedRecipientBytes = Array(expectedAddress.scriptPubkey().toBytes())
        // Read-only inspection of the unsigned transaction (see note in `prepareSend`).
        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        let rawUnsignedOutputs = unsignedTx.output()
        let outputs = rawUnsignedOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        var preSignOwnedScripts: [[UInt8]: Bool] = [:]
        for txout in rawUnsignedOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if preSignOwnedScripts[bytes] == nil {
                preSignOwnedScripts[bytes] = activeWallet.isMine(script: txout.scriptPubkey)
            }
        }
        guard let preSignVerifiedOutputs = SendOutputVerifier.verifyAllOutputs(
            outputs: outputs,
            recipientScript: expectedRecipientBytes,
            expectedRecipientAmount: preview.amount.satoshis,
            isDrain: preview.isDrainMax,
            isOwnedByWallet: { preSignOwnedScripts[$0] ?? false }
        ) else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }
        let expectedChangeSats = preview.changeAmount?.satoshis ?? 0
        guard preSignVerifiedOutputs.changeSatoshis == expectedChangeSats else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }
        let (totalOutputSats, outSumOverflow) = preSignVerifiedOutputs.recipientSatoshis.addingReportingOverflow(
            preSignVerifiedOutputs.changeSatoshis
        )
        guard !outSumOverflow else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        // 3. Re-verify Travel Lock policy directly from Keychain BEFORE loading signing secrets
        // (fail closed if unreadable; enforces pinned cold-vault allowlist and fee caps on unsigned PSBT).
        if let preSignTravelLock = try loadAuthoritativeTravelLockPolicy() {
            let (_, preSignEstimatedVsize) = try estimatedSignedWeightAndVsize(for: unsignedTx)
            do {
                try preSignTravelLock.validateRecipientScript(expectedRecipientBytes)
            } catch let policyError as TravelLockPolicyError {
                throw mapTravelLockPolicyError(policyError)
            }
            try enforceTravelLockOutputsAndFee(
                policy: preSignTravelLock,
                network: activeNetwork,
                outputs: outputs,
                isOwnedByWallet: { preSignOwnedScripts[$0] ?? false },
                feeSatoshis: feeSats,
                vsize: preSignEstimatedVsize,
                referenceOutputSatoshis: preSignVerifiedOutputs.recipientSatoshis
            )
        }

        // 4. Re-verify every PSBT input against live unspent UTXOs (ownership, value, non-immature,
        // non-frozen, `non_witness_utxo` availability, and per-input trust-rank non-downgrade) BEFORE loading secrets.
        let preSignLiveContext = makeLiveUTXOContext(wallet: activeWallet, frozenOutpoints: frozenOutpoints)
        let psbtInputOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        do {
            try SendInputVerifier.verifyBeforeSigning(
                psbtInputOutpoints: psbtInputOutpoints,
                reviewedInputs: preview.selectedInputs,
                liveUTXOsByOutpoint: preSignLiveContext.statesByOutpoint,
                totalOutputSatoshis: totalOutputSats,
                feeSatoshis: feeSats,
                frozenOutpoints: frozenOutpoints
            )
        } catch let verificationError as SendInputVerifier.VerificationError {
            throw mapPreSignInputVerificationError(verificationError)
        }

        // Load signing secret ephemerally from Keychain ONLY after all pre-signing checks pass.
        // Capture `walletMutationVersion` across the suspension so any concurrent sync/reorg
        // mutating the wallet while awaiting Keychain aborts before signing.
        let preSignMutationVersion = walletMutationVersion
        try Task.checkCancellation()
        let signingSecret = try await loadSigningSecret()
        try Task.checkCancellation()

        // Re-check actor state after awaiting secret load in case wallet/network changed mid-suspension.
        guard generation == walletGeneration,
              let currentWallet = self.wallet,
              currentWallet === activeWallet,
              preview.network == activeNetwork,
              configuration.network == activeNetwork
        else {
            throw WalletEngineError.networkMismatchDuringSigning(
                expected: preview.network,
                active: activeNetwork
            )
        }
        guard walletMutationVersion == preSignMutationVersion else {
            throw WalletEngineError.selectedInputsChangedBeforeSigning
        }

        // Ephemeral local signing inside a tightly-scoped closure so the transient signing `Wallet`
        // and secret descriptors are released immediately before network broadcast.
        let finalized: Bool = try {
            let (secretExternal, secretInternal) = try buildDescriptors(
                source: .secret(
                    signingSecret,
                    scriptType: activeScriptType,
                    accountIndex: activeAccountIndex
                ),
                network: activeNetwork
            )
            let ephemeralPersister = try Persister.newInMemory()
            let transientSigner: Wallet
            if isSingleKeyWallet {
                guard case .importedWIF = signingSecret else {
                    throw WalletEngineError.signingIncomplete
                }
                transientSigner = try Wallet.createSingle(
                    descriptor: secretExternal,
                    network: targetNetwork,
                    persister: ephemeralPersister,
                    lookahead: 1
                )
            } else {
                guard case .mnemonic = signingSecret else {
                    throw WalletEngineError.signingIncomplete
                }
                transientSigner = try Wallet(
                    descriptor: secretExternal,
                    changeDescriptor: secretInternal,
                    network: targetNetwork,
                    persister: ephemeralPersister,
                    lookahead: 1
                )
            }

            // Confirm the ephemerally loaded secret matches the active public-descriptor wallet.
            guard transientSigner.descriptorChecksum(keychain: .external) == currentWallet.descriptorChecksum(keychain: .external) else {
                throw WalletEngineError.staleSession
            }
            if !isSingleKeyWallet {
                guard transientSigner.descriptorChecksum(keychain: .internal) == currentWallet.descriptorChecksum(keychain: .internal) else {
                    throw WalletEngineError.staleSession
                }
            }

            // Enforce `trustWitnessUtxo: false` for all SegWit v0 (BIP84/BIP49) and Legacy (BIP44)
            // spends to mitigate the SegWit v0 fee-inflation bug (CVE-2020-14199) by requiring full
            // `non_witness_utxo` validation. For Taproot (BIP86 / P2TR), BIP-341 commits all input
            // amounts and scriptPubKeys directly into the Schnorr sighash (making CVE-2020-14199
            // impossible), BDK follows BIP-371 by populating `witness_utxo` only on Taproot inputs,
            // and `SendInputVerifier.verifyBeforeSigning` already verified the full funding tx and
            // exact input amount locally before reaching signing.
            let signOptions = SignOptions(
                trustWitnessUtxo: activeScriptType == .bip86Taproot,
                assumeHeight: nil,
                allowAllSighashes: false,
                tryFinalize: true,
                signWithTapInternalKey: true,
                allowGrinding: true
            )
            do {
                return try transientSigner.sign(psbt: psbt, signOptions: signOptions)
            } catch {
                throw WalletEngineError.signingIncomplete
            }
        }()
        guard finalized else {
            throw WalletEngineError.signingIncomplete
        }

        // Extract the finalized signed transaction without imposing an arbitrary fee ceiling;
        // exact reviewed fee, recipient output, and change ownership are verified before and after signing.
        let signedTransaction = psbt.extractTxUncheckedFeeRate()

        // Post-signing verification on the extracted transaction before any network broadcast.
        // Uses the exact same unified output verifier as pre-signing (enforcing `isMine` on extra
        // matching-script outputs too) and verifies signed inputs still match `preview.selectedInputs`.
        let rawSignedOutputs = signedTransaction.output()
        let signedOutputs = rawSignedOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        var postSignOwnedScripts: [[UInt8]: Bool] = [:]
        for txout in rawSignedOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if postSignOwnedScripts[bytes] == nil {
                postSignOwnedScripts[bytes] = currentWallet.isMine(script: txout.scriptPubkey)
            }
        }
        guard let postSignVerifiedOutputs = SendOutputVerifier.verifyAllOutputs(
            outputs: signedOutputs,
            recipientScript: expectedRecipientBytes,
            expectedRecipientAmount: preview.amount.satoshis,
            isDrain: preview.isDrainMax,
            isOwnedByWallet: { postSignOwnedScripts[$0] ?? false }
        ), postSignVerifiedOutputs.changeSatoshis == expectedChangeSats else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        // Re-verify Travel Lock directly from Keychain on the finalized signed transaction before broadcast.
        if let postSignTravelLock = try loadAuthoritativeTravelLockPolicy() {
            let signedVsize = max(1, signedTransaction.vsize())
            do {
                try postSignTravelLock.validateRecipientScript(expectedRecipientBytes)
            } catch let policyError as TravelLockPolicyError {
                throw mapTravelLockPolicyError(policyError)
            }
            try enforceTravelLockOutputsAndFee(
                policy: postSignTravelLock,
                network: activeNetwork,
                outputs: signedOutputs,
                isOwnedByWallet: { postSignOwnedScripts[$0] ?? false },
                feeSatoshis: feeSats,
                vsize: signedVsize,
                referenceOutputSatoshis: postSignVerifiedOutputs.recipientSatoshis
            )
        }
        let signedInputOutpoints = signedTransaction.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        do {
            try SendInputVerifier.verifyAfterSigning(
                signedInputOutpoints: signedInputOutpoints,
                reviewedInputs: preview.selectedInputs,
                frozenOutpoints: frozenOutpoints
            )
        } catch let verificationError as SendInputVerifier.VerificationError {
            throw mapPreSignInputVerificationError(verificationError)
        } catch {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        let txid = signedTransaction.computeTxid().description
        lastSignedTransaction = signedTransaction
        lastSignedTxid = txid
        lastSignedNetwork = configuration.network
        lastSignedWasConsolidation = false
        lastSignedWasCPFP = false
        lastSignedFeeSatoshis = preview.fee.satoshis

        // Execute the irreversible network broadcast + local persistence inside an unstructured
        // `Task` so parent view teardown / cancellation cannot abort persistence of an already-
        // transmitted transaction.
        let broadcastConfig = activeBroadcastConfig
        let initialClient = chainClient
        let initialClientKey = chainClientKey
        let postBroadcastSnapshot: WalletSnapshot? = try await Task { [self] in
            do {
                if let localNodeCredentials {
                    let rawHex = signedTransaction.serialize().map { String(format: "%02x", $0) }.joined()
                    _ = try await BitcoinCoreRPCClient.broadcastTransaction(
                        rawHex: rawHex,
                        credentials: localNodeCredentials
                    )
                    logger.info("Broadcast transaction via local Bitcoin Core on \(configuration.network.rawValue, privacy: .public)")
                } else if let initialClient {
                    try await broadcastSignedTransaction(
                        signedTransaction,
                        initialClient: initialClient,
                        initialKey: initialClientKey,
                        configuration: broadcastConfig,
                        originalConfiguration: configuration
                    )
                } else {
                    throw WalletEngineError.broadcastFailed("No broadcast transport available.")
                }
            } catch WalletEngineError.broadcastTorFailed(let detail) {
                throw WalletEngineError.broadcastTorFailed(detail)
            } catch WalletEngineError.broadcastFailed(let detail) {
                if localNodeCredentials == nil && broadcastConfig.torProxy.isEnabled {
                    throw WalletEngineError.broadcastTorFailed(detail)
                }
                throw WalletEngineError.broadcastFailed(detail)
            } catch {
                let safeError = SecretRedactor.redact(error.localizedDescription)
                if localNodeCredentials == nil && broadcastConfig.torProxy.isEnabled {
                    throw WalletEngineError.broadcastTorFailed(safeError)
                }
                throw WalletEngineError.broadcastFailed(safeError)
            }

            // The payment is already on the network. A later wallet switch must not
            // report this as "try again", which could make the user send twice.
            if generation == walletGeneration, configuration.network == activeNetwork {
                persistBroadcastTransaction(signedTransaction, wallet: currentWallet, persister: persister)
                lastSignedTransaction = nil
                lastSignedTxid = nil
                lastSignedNetwork = nil
                lastSignedWasConsolidation = false
                let provisional = hasUnreconciledProgressiveState || hasUnpersistedProgressiveChunks
                return try? makeSnapshot(
                    includeAddresses: false,
                    cacheConfirmedTransactions: !provisional,
                    isPartial: provisional,
                    includeUnusedReceiveAddresses: includeUnusedReceiveAddresses
                )
            }
            return nil
        }.value
        return BroadcastExecutionResult(txid: txid, snapshot: postBroadcastSnapshot)
    }

    /// Re-attempts network broadcast of the most recently signed transaction without re-signing
    /// or re-reading secrets from Keychain (used when an earlier broadcast timed out).
    func rebroadcastLastSignedTransaction(
        configuration: ServerConfiguration,
        localNodeCredentials: LocalNodeRPCCredentials? = nil,
        includeUnusedReceiveAddresses: Bool = false
    ) async throws -> BroadcastExecutionResult {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard !isBroadcasting else { throw WalletEngineError.broadcastInProgress }
        isBroadcasting = true
        defer { isBroadcasting = false }

        guard let signedTransaction = lastSignedTransaction, let txid = lastSignedTxid else {
            throw WalletEngineError.noPendingSignedPayment
        }
        guard configuration.network == activeNetwork, lastSignedNetwork == activeNetwork else {
            throw WalletEngineError.staleSession
        }

        // Re-verify Travel Lock directly from Keychain before rebroadcasting a cached signed tx.
        if let travelLockPolicy = try loadAuthoritativeTravelLockPolicy() {
            if lastSignedWasConsolidation {
                throw WalletEngineError.consolidationBlockedByTravelLock
            }
            if lastSignedWasCPFP {
                throw WalletEngineError.cpfpBlockedByTravelLock
            }
            guard let activeWallet = self.wallet else {
                throw WalletEngineError.walletNotLoaded
            }
            do {
                try travelLockPolicy.validateNetwork(activeNetwork)
                let rawOutputs = signedTransaction.output()
                let externalOutputs: [SendOutputVerifier.Output] = rawOutputs.compactMap { txout in
                    guard !activeWallet.isMine(script: txout.scriptPubkey) else { return nil }
                    return SendOutputVerifier.Output(
                        script: Array(txout.scriptPubkey.toBytes()),
                        valueSatoshis: txout.value.toSat()
                    )
                }
                try travelLockPolicy.validateAllExternalOutputsArePinnedVaults(externalOutputs)
                let resolvedFeeSats: UInt64
                if let cachedFee = lastSignedFeeSatoshis {
                    resolvedFeeSats = cachedFee
                } else {
                    resolvedFeeSats = try activeWallet.calculateFee(tx: signedTransaction).toSat()
                }
                let referenceOutputSats: UInt64 = {
                    let sourceOutputs: [UInt64] = externalOutputs.isEmpty
                        ? rawOutputs.map { $0.value.toSat() }
                        : externalOutputs.map(\.valueSatoshis)
                    var total: UInt64 = 0
                    for value in sourceOutputs {
                        let (next, overflow) = total.addingReportingOverflow(value)
                        total = overflow ? UInt64.max : next
                    }
                    return total
                }()
                try travelLockPolicy.validateFee(
                    feeSatoshis: resolvedFeeSats,
                    vsize: max(1, signedTransaction.vsize()),
                    recipientOutputSatoshis: referenceOutputSats
                )
            } catch let policyError as TravelLockPolicyError {
                throw mapTravelLockPolicyError(policyError)
            } catch let engineError as WalletEngineError {
                throw engineError
            } catch {
                throw WalletEngineError.travelLockPolicyUnreadable
            }
        }
        let generation = walletGeneration
        var activeBroadcastConfig = configuration
        var chainClient: ChainClient?
        var chainClientKey: String?
        if let localNodeCredentials {
            _ = try await BitcoinCoreRPCClient.fetchStatus(
                credentials: localNodeCredentials,
                expectedNetwork: configuration.network
            )
        } else {
            let resolved = try await resolveWorkingChainClient(
                for: configuration,
                forceFresh: true,
                cacheFreshClient: false
            )
            chainClient = resolved.client
            chainClientKey = nil
            activeBroadcastConfig = resolved.configuration
        }
        try Task.checkCancellation()
        guard generation == walletGeneration,
              configuration.network == activeNetwork,
              lastSignedNetwork == activeNetwork
        else {
            throw WalletEngineError.staleSession
        }

        let broadcastConfig = activeBroadcastConfig
        let initialClient = chainClient
        let initialClientKey = chainClientKey
        let postBroadcastSnapshot: WalletSnapshot? = try await Task { [self] in
            do {
                if let localNodeCredentials {
                    let rawHex = signedTransaction.serialize().map { String(format: "%02x", $0) }.joined()
                    _ = try await BitcoinCoreRPCClient.broadcastTransaction(
                        rawHex: rawHex,
                        credentials: localNodeCredentials
                    )
                } else if let initialClient {
                    try await broadcastSignedTransaction(
                        signedTransaction,
                        initialClient: initialClient,
                        initialKey: initialClientKey,
                        configuration: broadcastConfig,
                        originalConfiguration: configuration
                    )
                } else {
                    throw WalletEngineError.broadcastFailed("No broadcast transport available.")
                }
                if generation == walletGeneration, configuration.network == activeNetwork {
                    persistBroadcastTransaction(signedTransaction, wallet: wallet, persister: persister)
                    lastSignedTransaction = nil
                    lastSignedTxid = nil
                    lastSignedNetwork = nil
                    lastSignedWasConsolidation = false
                    lastSignedWasCPFP = false
                    lastSignedFeeSatoshis = nil
                    let provisional = hasUnreconciledProgressiveState || hasUnpersistedProgressiveChunks
                    return try? makeSnapshot(
                        includeAddresses: false,
                        cacheConfirmedTransactions: !provisional,
                        isPartial: provisional,
                        includeUnusedReceiveAddresses: includeUnusedReceiveAddresses
                    )
                }
                return nil
            } catch WalletEngineError.broadcastTorFailed(let detail) {
                throw WalletEngineError.broadcastTorFailed(detail)
            } catch WalletEngineError.broadcastFailed(let detail) {
                if localNodeCredentials == nil && broadcastConfig.torProxy.isEnabled {
                    throw WalletEngineError.broadcastTorFailed(detail)
                }
                throw WalletEngineError.broadcastFailed(detail)
            } catch {
                let safeError = SecretRedactor.redact(error.localizedDescription)
                if localNodeCredentials == nil && broadcastConfig.torProxy.isEnabled {
                    throw WalletEngineError.broadcastTorFailed(safeError)
                }
                throw WalletEngineError.broadcastFailed(safeError)
            }
        }.value
        return BroadcastExecutionResult(txid: txid, snapshot: postBroadcastSnapshot)
    }

    // MARK: - UTXO Consolidation

    /// Prepares an unsigned multi-UTXO self-consolidation PSBT combining at least 2 explicitly
    /// selected spendable UTXOs into a single output at a fresh unused external receive address
    /// in the active wallet.
    ///
    /// Enforces:
    /// - HD signing wallet only (rejects watch-only and single-key WIF wallets).
    /// - Travel Lock must be inactive (fails closed if active or unreadable in Keychain).
    /// - At least 2 distinct, non-frozen, spendable UTXOs (`SendInputVerifier.validateManualSelection`).
    /// - Single destination output strictly owned by this wallet (`SendOutputVerifier.verifySelfOnlyOutputs`)
    ///   at a fresh address distinct from every spent input address.
    /// - Exact input set and satoshi accounting (`SendInputVerifier.verifyPreparedInputs`).
    func prepareConsolidation(
        outpoints: [UTXOOutpoint],
        feeRateSatPerVb: UInt64,
        frozenOutpoints: Set<UTXOOutpoint> = [],
        walletID: UUID? = nil
    ) throws -> PreparedConsolidationPreview {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard !isSingleKeyWallet else { throw WalletEngineError.singleKeyCannotConsolidate }
        guard let wallet else { throw WalletEngineError.walletNotLoaded }

        clearPendingSignedPayment()

        // Enforce Keychain-authoritative Travel Lock block before building a PSBT (fail closed if unreadable).
        if try loadAuthoritativeTravelLockPolicy() != nil {
            throw WalletEngineError.consolidationBlockedByTravelLock
        }

        guard outpoints.count >= ConsolidationPlanner.minimumInputCount else {
            throw WalletEngineError.consolidationNeedsAtLeastTwoCoins
        }

        let requestedRate = max(1, feeRateSatPerVb)
        let feeRate: FeeRate
        do {
            feeRate = try FeeRate.fromSatPerVb(satVb: requestedRate)
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let liveContext = makeLiveUTXOContext(wallet: wallet, frozenOutpoints: frozenOutpoints)
        let validatedUTXOs = try mapInputVerification {
            try SendInputVerifier.validateManualSelection(
                requestedOutpoints: outpoints,
                liveUTXOsByOutpoint: liveContext.statesByOutpoint,
                frozenOutpoints: frozenOutpoints
            )
        }
        guard validatedUTXOs.count >= ConsolidationPlanner.minimumInputCount else {
            throw WalletEngineError.consolidationNeedsAtLeastTwoCoins
        }

        let bdkOutpoints = try outpoints.map { outpoint -> OutPoint in
            guard let resolved = liveContext.bdkOutpointsByKey[outpoint] else {
                throw WalletEngineError.selectedCoinUnavailable
            }
            return resolved
        }

        let freshOwnInfo = try nextFreshOwnReceiveAddress(wallet: wallet, persister: persister)
        let freshOwnScript = freshOwnInfo.address.scriptPubkey()
        let freshOwnScriptBytes = Array(freshOwnScript.toBytes())
        let freshOwnAddressString = freshOwnInfo.address.description
        guard wallet.isMine(script: freshOwnScript) else {
            throw WalletEngineError.couldNotPrepare("Could not verify ownership of destination address.")
        }
        let selectedInputAddresses = Set(validatedUTXOs.map(\.address))
        guard !selectedInputAddresses.contains(freshOwnAddressString) else {
            throw WalletEngineError.couldNotPrepare("Could not derive a fresh destination address distinct from selected coins.")
        }

        let psbt: Psbt
        do {
            psbt = try TxBuilder()
                .addUtxos(outpoints: bdkOutpoints)
                .manuallySelectedOnly()
                .drainTo(script: freshOwnScript)
                .feeRate(feeRate: feeRate)
                .finish(wallet: wallet)
        } catch let createError as CreateTxError {
            throw mapCreateTxError(createError, isManualSelection: true)
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let feeSats: UInt64
        do {
            feeSats = try psbt.fee()
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        let (_, estimatedSignedVsize) = try estimatedSignedWeightAndVsize(for: unsignedTx)
        let effectiveFeeRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: feeSats,
            vsize: estimatedSignedVsize
        )

        let rawOutputs = unsignedTx.output()
        guard rawOutputs.count == 1 else {
            throw WalletEngineError.couldNotPrepare("Consolidation must produce a single output.")
        }

        let consolidationOutputs = rawOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        guard consolidationOutputs[0].script == freshOwnScriptBytes else {
            throw WalletEngineError.couldNotPrepare("Consolidation destination script did not match the derived address.")
        }

        let totalOutputSats = consolidationOutputs[0].valueSatoshis
        let minimumOutputSats = max(
            BitcoinAmount.minimumRelayableSatoshis,
            activeScriptType.dustThresholdSatoshis
        )
        guard totalOutputSats >= minimumOutputSats else {
            throw WalletEngineError.amountBelowDust(minimumSats: minimumOutputSats)
        }

        var ownedScriptsByBytes: [[UInt8]: Bool] = [:]
        for txout in rawOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if ownedScriptsByBytes[bytes] == nil {
                ownedScriptsByBytes[bytes] = wallet.isMine(script: txout.scriptPubkey)
            }
        }
        guard SendOutputVerifier.verifySelfOnlyOutputs(
            outputs: consolidationOutputs,
            expectedTotalOutputSatoshis: totalOutputSats,
            isOwnedByWallet: { ownedScriptsByBytes[$0] ?? false }
        ) == totalOutputSats else {
            throw WalletEngineError.couldNotPrepare(
                "Consolidation transaction contained an output not owned by this wallet."
            )
        }

        let psbtInputOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        let verifiedInputsResult = try mapInputVerification {
            try SendInputVerifier.verifyPreparedInputs(
                psbtInputOutpoints: psbtInputOutpoints,
                liveUTXOsByOutpoint: liveContext.statesByOutpoint,
                coinSelection: .manual(outpoints: outpoints),
                totalOutputSatoshis: totalOutputSats,
                feeSatoshis: feeSats,
                frozenOutpoints: frozenOutpoints
            )
        }

        return PreparedConsolidationPreview(
            walletID: walletID,
            network: activeNetwork,
            destinationAddress: freshOwnAddressString,
            destinationDerivationIndex: freshOwnInfo.index,
            amount: BitcoinAmount(satoshis: totalOutputSats),
            fee: BitcoinAmount(satoshis: feeSats),
            feeRateSatPerVb: effectiveFeeRate,
            requestedFeeRateSatPerVb: requestedRate,
            estimatedVsize: estimatedSignedVsize,
            selectedInputs: verifiedInputsResult.inputs,
            psbtBase64: psbt.serialize()
        )
    }

    /// Signs and broadcasts a reviewed `PreparedConsolidationPreview` over Tor (fail-closed unless
    /// `allowDirectFallback == true`). Re-verifies Travel Lock block, single self-owned destination
    /// output (`SendOutputVerifier.verifySelfOnlyOutputs`), and exact input set + trust-rank
    /// invariants (`SendInputVerifier`) both before and after signing.
    func signAndBroadcastConsolidation(
        preview: PreparedConsolidationPreview,
        configuration: ServerConfiguration,
        localNodeCredentials: LocalNodeRPCCredentials? = nil,
        includeUnusedReceiveAddresses: Bool = false,
        frozenOutpoints: Set<UTXOOutpoint> = [],
        loadSigningSecret: @escaping @Sendable () async throws -> WalletSecret
    ) async throws -> BroadcastExecutionResult {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard !isSingleKeyWallet else { throw WalletEngineError.singleKeyCannotConsolidate }
        guard !isBroadcasting else { throw WalletEngineError.broadcastInProgress }
        isBroadcasting = true
        defer { isBroadcasting = false }

        guard wallet != nil else { throw WalletEngineError.walletNotLoaded }
        guard preview.network == activeNetwork, configuration.network == activeNetwork else {
            throw WalletEngineError.networkMismatchDuringSigning(
                expected: preview.network,
                active: activeNetwork
            )
        }
        guard preview.selectedInputs.count >= ConsolidationPlanner.minimumInputCount else {
            throw WalletEngineError.consolidationNeedsAtLeastTwoCoins
        }

        // Fail fast BEFORE network I/O or loading signing secrets if Travel Lock is active or unreadable.
        if try loadAuthoritativeTravelLockPolicy() != nil {
            throw WalletEngineError.consolidationBlockedByTravelLock
        }

        let generation = walletGeneration
        var activeBroadcastConfig = configuration
        var chainClient: ChainClient?
        var chainClientKey: String?

        if let localNodeCredentials {
            _ = try await BitcoinCoreRPCClient.fetchStatus(
                credentials: localNodeCredentials,
                expectedNetwork: configuration.network
            )
        } else {
            let resolved = try await resolveWorkingChainClient(
                for: configuration,
                forceFresh: true,
                cacheFreshClient: false
            )
            chainClient = resolved.client
            chainClientKey = nil
            activeBroadcastConfig = resolved.configuration
        }

        guard generation == walletGeneration,
              let activeWallet = self.wallet,
              preview.network == activeNetwork,
              configuration.network == activeNetwork
        else {
            throw WalletEngineError.networkMismatchDuringSigning(
                expected: preview.network,
                active: activeNetwork
            )
        }

        // Re-verify Travel Lock after network reachability check and before inspecting/signing.
        if try loadAuthoritativeTravelLockPolicy() != nil {
            throw WalletEngineError.consolidationBlockedByTravelLock
        }

        let targetNetwork = bdkNetwork(for: activeNetwork)
        let psbt: Psbt
        let feeSats: UInt64
        let expectedDestinationAddress: Address
        do {
            psbt = try Psbt(psbtBase64: preview.psbtBase64)
            feeSats = try psbt.fee()
            expectedDestinationAddress = try Address(address: preview.destinationAddress, network: targetNetwork)
        } catch {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        guard feeSats == preview.fee.satoshis else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }
        guard expectedDestinationAddress.isValidForNetwork(network: targetNetwork) else {
            throw WalletEngineError.invalidAddressForNetwork(activeNetwork)
        }

        let expectedDestinationScript = expectedDestinationAddress.scriptPubkey()
        let expectedDestinationBytes = Array(expectedDestinationScript.toBytes())
        guard activeWallet.isMine(script: expectedDestinationScript) else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        let rawUnsignedOutputs = unsignedTx.output()
        guard rawUnsignedOutputs.count == 1 else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        let unsignedOutputs = rawUnsignedOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        guard unsignedOutputs[0].script == expectedDestinationBytes else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        var preSignOwnedScripts: [[UInt8]: Bool] = [:]
        for txout in rawUnsignedOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if preSignOwnedScripts[bytes] == nil {
                preSignOwnedScripts[bytes] = activeWallet.isMine(script: txout.scriptPubkey)
            }
        }
        guard SendOutputVerifier.verifySelfOnlyOutputs(
            outputs: unsignedOutputs,
            expectedTotalOutputSatoshis: preview.amount.satoshis,
            isOwnedByWallet: { preSignOwnedScripts[$0] ?? false }
        ) == preview.amount.satoshis else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        let preSignLiveContext = makeLiveUTXOContext(wallet: activeWallet, frozenOutpoints: frozenOutpoints)
        let psbtInputOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        do {
            try SendInputVerifier.verifyBeforeSigning(
                psbtInputOutpoints: psbtInputOutpoints,
                reviewedInputs: preview.selectedInputs,
                liveUTXOsByOutpoint: preSignLiveContext.statesByOutpoint,
                totalOutputSatoshis: preview.amount.satoshis,
                feeSatoshis: feeSats,
                frozenOutpoints: frozenOutpoints
            )
        } catch let verificationError as SendInputVerifier.VerificationError {
            throw mapPreSignInputVerificationError(verificationError)
        }

        let preSignMutationVersion = walletMutationVersion
        try Task.checkCancellation()
        let signingSecret = try await loadSigningSecret()
        try Task.checkCancellation()

        guard generation == walletGeneration,
              let currentWallet = self.wallet,
              currentWallet === activeWallet,
              preview.network == activeNetwork,
              configuration.network == activeNetwork
        else {
            throw WalletEngineError.networkMismatchDuringSigning(
                expected: preview.network,
                active: activeNetwork
            )
        }
        guard walletMutationVersion == preSignMutationVersion else {
            throw WalletEngineError.selectedInputsChangedBeforeSigning
        }

        let finalized: Bool = try {
            let (secretExternal, secretInternal) = try buildDescriptors(
                source: .secret(
                    signingSecret,
                    scriptType: activeScriptType,
                    accountIndex: activeAccountIndex
                ),
                network: activeNetwork
            )
            guard case .mnemonic = signingSecret else {
                throw WalletEngineError.signingIncomplete
            }
            let ephemeralPersister = try Persister.newInMemory()
            let transientSigner = try Wallet(
                descriptor: secretExternal,
                changeDescriptor: secretInternal,
                network: targetNetwork,
                persister: ephemeralPersister,
                lookahead: 1
            )

            guard transientSigner.descriptorChecksum(keychain: .external) == currentWallet.descriptorChecksum(keychain: .external),
                  transientSigner.descriptorChecksum(keychain: .internal) == currentWallet.descriptorChecksum(keychain: .internal)
            else {
                throw WalletEngineError.staleSession
            }

            let signOptions = SignOptions(
                trustWitnessUtxo: activeScriptType == .bip86Taproot,
                assumeHeight: nil,
                allowAllSighashes: false,
                tryFinalize: true,
                signWithTapInternalKey: true,
                allowGrinding: true
            )
            do {
                return try transientSigner.sign(psbt: psbt, signOptions: signOptions)
            } catch {
                throw WalletEngineError.signingIncomplete
            }
        }()
        guard finalized else {
            throw WalletEngineError.signingIncomplete
        }

        let signedTransaction = psbt.extractTxUncheckedFeeRate()

        // Post-signing verification before any network broadcast.
        let rawSignedOutputs = signedTransaction.output()
        guard rawSignedOutputs.count == 1 else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }
        let signedOutputs = rawSignedOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        guard signedOutputs[0].script == expectedDestinationBytes else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }
        var postSignOwnedScripts: [[UInt8]: Bool] = [:]
        for txout in rawSignedOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if postSignOwnedScripts[bytes] == nil {
                postSignOwnedScripts[bytes] = currentWallet.isMine(script: txout.scriptPubkey)
            }
        }
        guard SendOutputVerifier.verifySelfOnlyOutputs(
            outputs: signedOutputs,
            expectedTotalOutputSatoshis: preview.amount.satoshis,
            isOwnedByWallet: { postSignOwnedScripts[$0] ?? false }
        ) == preview.amount.satoshis else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        // Re-verify Travel Lock directly from Keychain on the finalized signed tx before broadcast.
        if try loadAuthoritativeTravelLockPolicy() != nil {
            throw WalletEngineError.consolidationBlockedByTravelLock
        }

        let signedInputOutpoints = signedTransaction.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        do {
            try SendInputVerifier.verifyAfterSigning(
                signedInputOutpoints: signedInputOutpoints,
                reviewedInputs: preview.selectedInputs,
                frozenOutpoints: frozenOutpoints
            )
        } catch let verificationError as SendInputVerifier.VerificationError {
            throw mapPreSignInputVerificationError(verificationError)
        } catch {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        let txid = signedTransaction.computeTxid().description
        lastSignedTransaction = signedTransaction
        lastSignedTxid = txid
        lastSignedNetwork = configuration.network
        lastSignedWasConsolidation = true
        lastSignedWasCPFP = false
        lastSignedFeeSatoshis = preview.fee.satoshis

        let broadcastConfig = activeBroadcastConfig
        let initialClient = chainClient
        let initialClientKey = chainClientKey
        let postBroadcastSnapshot: WalletSnapshot? = try await Task { [self] in
            do {
                if let localNodeCredentials {
                    let rawHex = signedTransaction.serialize().map { String(format: "%02x", $0) }.joined()
                    _ = try await BitcoinCoreRPCClient.broadcastTransaction(
                        rawHex: rawHex,
                        credentials: localNodeCredentials
                    )
                    logger.info("Broadcast consolidation tx via local Bitcoin Core on \(configuration.network.rawValue, privacy: .public)")
                } else if let initialClient {
                    try await broadcastSignedTransaction(
                        signedTransaction,
                        initialClient: initialClient,
                        initialKey: initialClientKey,
                        configuration: broadcastConfig,
                        originalConfiguration: configuration
                    )
                } else {
                    throw WalletEngineError.broadcastFailed("No broadcast transport available.")
                }
            } catch WalletEngineError.broadcastTorFailed(let detail) {
                throw WalletEngineError.broadcastTorFailed(detail)
            } catch WalletEngineError.broadcastFailed(let detail) {
                if localNodeCredentials == nil && broadcastConfig.torProxy.isEnabled {
                    throw WalletEngineError.broadcastTorFailed(detail)
                }
                throw WalletEngineError.broadcastFailed(detail)
            } catch {
                let safeError = SecretRedactor.redact(error.localizedDescription)
                if localNodeCredentials == nil && broadcastConfig.torProxy.isEnabled {
                    throw WalletEngineError.broadcastTorFailed(safeError)
                }
                throw WalletEngineError.broadcastFailed(safeError)
            }

            if generation == walletGeneration, configuration.network == activeNetwork {
                persistBroadcastTransaction(signedTransaction, wallet: currentWallet, persister: persister)
                lastSignedTransaction = nil
                lastSignedTxid = nil
                lastSignedNetwork = nil
                lastSignedWasConsolidation = false
                let provisional = hasUnreconciledProgressiveState || hasUnpersistedProgressiveChunks
                return try? makeSnapshot(
                    includeAddresses: false,
                    cacheConfirmedTransactions: !provisional,
                    isPartial: provisional,
                    includeUnusedReceiveAddresses: includeUnusedReceiveAddresses
                )
            }
            return nil
        }.value
        return BroadcastExecutionResult(txid: txid, snapshot: postBroadcastSnapshot)
    }

    // MARK: - RBF (Bump Fee & Attempt to Cancel) and CPFP (Accelerate Incoming)

    /// Unconditionally clears any cached `lastSignedTransaction` whenever a new send, RBF, or
    /// CPFP preview is prepared so retrying a failed broadcast can never rebroadcast an earlier tx.
    func clearPendingSignedPayment() {
        lastSignedTransaction = nil
        lastSignedTxid = nil
        lastSignedNetwork = nil
        lastSignedWasConsolidation = false
        lastSignedWasCPFP = false
        lastSignedFeeSatoshis = nil
    }

    /// Clears any cached `lastSignedTransaction` matching `txid` so `rebroadcastLastSignedTransaction`
    /// can never accidentally re-broadcast a superseded lower-fee transaction.
    private func clearPendingSignedPaymentIfMatching(txid: String) {
        let normalized = txid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lastSignedTxid?.lowercased() == normalized {
            clearPendingSignedPayment()
        }
    }

    /// Computes overflow-safe estimated signed weight and vsize for an unsigned transaction
    /// using the active wallet's script type (`BIP84`, `BIP86`, `BIP49`, or `BIP44`).
    private func estimatedSignedWeightAndVsize(for unsignedTx: Transaction) throws -> (weightWU: UInt64, vsize: UInt64) {
        let inputCount = UInt64(unsignedTx.input().count)
        guard let estimatedSignedWeight = activeScriptType.estimatedSignedTransactionWeightUnits(
            unsignedTxWeight: unsignedTx.weight(),
            inputCount: inputCount
        ) else {
            throw WalletEngineError.couldNotPrepare("Transaction size exceeded safe bounds.")
        }
        let (vsizeNumerator, vsizeOverflow) = estimatedSignedWeight.addingReportingOverflow(3)
        let estimatedSignedVsize = max(1, vsizeOverflow ? (estimatedSignedWeight / 4) + 1 : vsizeNumerator / 4)
        return (weightWU: estimatedSignedWeight, vsize: estimatedSignedVsize)
    }

    /// Resolves the input UTXO states (`LiveUTXOState`) for every input of an unconfirmed outgoing
    /// transaction `originalTx` by looking up `wallet.listOutput()` (which includes spent outputs)
    /// and checking full previous transaction availability (`non_witness_utxo` for CVE-2020-14199).
    private func resolveOriginalTxInputStates(
        originalTx: Transaction,
        wallet: Wallet
    ) throws -> (
        statesByOutpoint: [UTXOOutpoint: SendInputVerifier.LiveUTXOState],
        bdkOutpoints: [OutPoint]
    ) {
        let checkpointHeight = wallet.latestCheckpoint().height
        let chainTipHeight: UInt32? = checkpointHeight > 0 ? checkpointHeight : nil
        let canonicalTxs = wallet.transactions()
        var canonicalByTxid: [String: CanonicalTx] = Dictionary(minimumCapacity: canonicalTxs.count)
        for canonical in canonicalTxs {
            canonicalByTxid[canonical.transaction.computeTxid().description.lowercased()] = canonical
        }

        let allOutputs = wallet.listOutput()
        var outputByKey: [UTXOOutpoint: LocalOutput] = Dictionary(minimumCapacity: allOutputs.count)
        for output in allOutputs {
            let key = UTXOOutpoint(txid: output.outpoint.txid.description, vout: output.outpoint.vout)
            outputByKey[key] = output
        }

        let accountPath = activeScriptType.accountDerivationPath(for: activeNetwork, account: activeAccountIndex)
        let watchOnlyConfig = activeWatchOnlyConfig
        var states: [UTXOOutpoint: SendInputVerifier.LiveUTXOState] = [:]
        var bdkOutpoints: [OutPoint] = []
        bdkOutpoints.reserveCapacity(originalTx.input().count)

        for txin in originalTx.input() {
            let prevOutpoint = txin.previousOutput
            let key = UTXOOutpoint(txid: prevOutpoint.txid.description, vout: prevOutpoint.vout)
            guard let localOutput = outputByKey[key] else {
                throw WalletEngineError.couldNotPrepare(
                    "One or more original transaction inputs could not be resolved locally. Refresh your wallet and try again."
                )
            }
            let prevCanonical = canonicalByTxid[key.txid]
            let hasPrevTx = (prevCanonical != nil) || (wallet.txDetails(txid: prevOutpoint.txid) != nil)
            let isCoinbase = prevCanonical?.transaction.isCoinbase() ?? false

            let status: UTXOConfirmationStatus
            let confirmations: UInt32
            let blockHeight: UInt32?
            let timestamp: Date?

            switch localOutput.chainPosition {
            case .confirmed(let blockTime, _):
                let height = blockTime.blockId.height
                let confCount = WalletTransactionItem.confirmationCount(
                    isConfirmed: true,
                    confirmationHeight: height,
                    chainTipHeight: chainTipHeight
                )
                confirmations = confCount
                blockHeight = height
                timestamp = Date(timeIntervalSince1970: TimeInterval(blockTime.confirmationTime))
                if isCoinbase && confCount < WalletUTXO.coinbaseMaturityConfirmations {
                    status = .immature(
                        confirmations: confCount,
                        requiredConfirmations: WalletUTXO.coinbaseMaturityConfirmations
                    )
                } else {
                    status = .confirmed(confirmations: confCount, blockHeight: height)
                }
            case .unconfirmed(let seenAt):
                confirmations = 0
                blockHeight = nil
                timestamp = seenAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
                if isCoinbase {
                    status = .immature(
                        confirmations: 0,
                        requiredConfirmations: WalletUTXO.coinbaseMaturityConfirmations
                    )
                } else {
                    // Preserve conservative classification for unconfirmed parent inputs.
                    let isOwnChange = !isSingleKeyWallet && localOutput.keychain == .internal
                    status = isOwnChange ? .trustedPending : .untrustedPending
                }
            }

            let chain: WalletAddressChain
            let derivIndex: UInt32
            let keychainForAddress: KeychainKind
            let derivationPath: String?
            if isSingleKeyWallet {
                chain = .receive
                derivIndex = 0
                keychainForAddress = .external
                derivationPath = nil
            } else {
                chain = (localOutput.keychain == .external) ? .receive : .change
                derivIndex = localOutput.derivationIndex
                keychainForAddress = localOutput.keychain
                if let watchOnlyConfig {
                    derivationPath = watchOnlyConfig.addressDerivationPath(
                        for: activeNetwork,
                        chain: chain,
                        index: derivIndex
                    )
                } else {
                    derivationPath = WalletAddressItem.bip84DerivationPath(
                        accountPath: accountPath,
                        chain: chain,
                        index: derivIndex
                    )
                }
            }

            let address = cachedAddress(wallet: wallet, keychain: keychainForAddress, index: derivIndex)
            let walletUTXO = WalletUTXO(
                outpoint: key,
                amount: BitcoinAmount(satoshis: localOutput.txout.value.toSat()),
                chain: chain,
                derivationIndex: derivIndex,
                address: address,
                derivationPath: derivationPath,
                confirmationStatus: status,
                confirmations: confirmations,
                blockHeight: blockHeight,
                timestamp: timestamp,
                isCoinbase: isCoinbase
            )
            states[key] = SendInputVerifier.LiveUTXOState(
                utxo: walletUTXO,
                hasPreviousTransaction: hasPrevTx
            )
            bdkOutpoints.append(prevOutpoint)
        }

        return (statesByOutpoint: states, bdkOutpoints: bdkOutpoints)
    }

    /// Returns a fresh, revealed unused external receive address on `wallet`, persisting only if
    /// BDK actually staged a new derivation index.
    private func nextFreshOwnReceiveAddress(wallet: Wallet, persister: Persister?) throws -> AddressInfo {
        let info = wallet.nextUnusedAddress(keychain: .external)
        let addrString = info.address.description
        addressCache[.external, default: [:]][info.index] = addrString
        if let persister,
           !hasUnreconciledProgressiveState,
           !hasUnpersistedProgressiveChunks,
           wallet.staged() != nil
        {
            let didPersist = try wallet.persist(persister: persister)
            if didPersist, let activeDatabasePath {
                applyFileProtection(atSQLitePath: activeDatabasePath)
            }
        }
        return info
    }

    /// Builds an ephemeral in-memory public-descriptor `Wallet` seeded with the parent prevout
    /// transactions of `originalTx` (WITHOUT `originalTx` itself) and optionally `additionalLiveOutpoints`
    /// (unfrozen spare UTXOs whose parent transactions exist locally) so `TxBuilder` can construct a
    /// genuine BDK replacement PSBT with full `non_witness_utxo` and `bip32_derivation` metadata,
    /// without mutating `self.wallet`.
    private func buildCancelBuilderWallet(
        from activeWallet: Wallet,
        originalTx: Transaction,
        additionalLiveOutpoints: [UTXOOutpoint] = []
    ) throws -> Wallet {
        let kind = bdkNetworkKind(for: activeNetwork)
        let targetNet = bdkNetwork(for: activeNetwork)
        let pubExt = try Descriptor(
            descriptor: activeWallet.publicDescriptor(keychain: .external),
            networkKind: kind
        )
        let pubInt = try Descriptor(
            descriptor: activeWallet.publicDescriptor(keychain: .internal),
            networkKind: kind
        )

        let genesisHash = try BlockHash.fromString(hex: activeNetwork.genesisBlockHash)
        var chainByHeight: [UInt32: BlockHash] = [0: genesisHash]
        let latest = activeWallet.latestCheckpoint()
        if latest.height > 0 {
            chainByHeight[latest.height] = latest.hash
        }

        var parentTxs: [Transaction] = []
        var seenPrevTxids: Set<String> = []
        var anchors: [Anchor] = []
        var lastSeen: [Txid: UInt64] = [:]
        let fallbackSeen = UInt64(max(0, Date().timeIntervalSince1970))

        func appendParentTx(_ prevTxid: Txid, required: Bool) throws {
            let key = prevTxid.description.lowercased()
            guard seenPrevTxids.insert(key).inserted else { return }
            guard let canonical = try activeWallet.getTx(txid: prevTxid) else {
                if required {
                    throw WalletEngineError.couldNotPrepare(
                        "Full transaction data for one of the original inputs isn't available locally. Refresh your wallet and try again."
                    )
                }
                return
            }
            parentTxs.append(canonical.transaction)
            switch canonical.chainPosition {
            case .confirmed(let blockTime, _):
                let blockId = blockTime.blockId
                chainByHeight[blockId.height] = blockId.hash
                anchors.append(Anchor(confirmationBlockTime: blockTime, txid: prevTxid))
            case .unconfirmed(let seenAt):
                lastSeen[prevTxid] = seenAt ?? fallbackSeen
            }
        }

        for txin in originalTx.input() {
            try appendParentTx(txin.previousOutput.txid, required: true)
        }
        for outpoint in additionalLiveOutpoints {
            if let prevTxid = try? Txid.fromString(hex: outpoint.txid) {
                try appendParentTx(prevTxid, required: false)
            }
        }

        let orderedChainChanges = chainByHeight
            .sorted { $0.key < $1.key }
            .map { ChainChange(height: $0.key, hash: $0.value) }

        var lastRevealed: [DescriptorId: UInt32] = [:]
        if let extMax = activeWallet.derivationIndex(keychain: .external) {
            lastRevealed[pubExt.descriptorId()] = extMax
        }
        if let intMax = activeWallet.derivationIndex(keychain: .internal) {
            lastRevealed[pubInt.descriptorId()] = intMax
        }

        let changeSet = ChangeSet.fromAggregate(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            network: targetNet,
            localChain: LocalChainChangeSet(changes: orderedChainChanges),
            txGraph: TxGraphChangeSet(
                txs: parentTxs,
                txouts: [:],
                anchors: anchors,
                lastSeen: lastSeen,
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: lastRevealed)
        )
        let persistence = EphemeralInMemoryPersistence(initialChangeSet: changeSet)
        return try Wallet.load(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            persister: Persister.custom(persistence: persistence)
        )
    }

    /// Inspects an unconfirmed outgoing transaction and computes BIP-125 RBF minimums and funding context
    /// without mutating BDK state or deriving new addresses.
    func inspectRBFContext(
        txid: String,
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) throws -> RBFTransactionContext {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard let wallet else { throw WalletEngineError.walletNotLoaded }

        let bdkTxid: Txid
        do {
            bdkTxid = try Txid.fromString(hex: txid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        } catch {
            throw WalletEngineError.transactionNotFound
        }

        guard let canonical = try wallet.getTx(txid: bdkTxid) else {
            throw WalletEngineError.transactionNotFound
        }
        if case .confirmed = canonical.chainPosition {
            throw WalletEngineError.transactionAlreadyConfirmed
        }
        guard let details = wallet.txDetails(txid: bdkTxid), let origFee = details.fee else {
            throw WalletEngineError.couldNotPrepare("Original transaction fee could not be determined locally.")
        }

        let originalTx = canonical.transaction
        let origFeeSats = origFee.toSat()
        let origVsize = max(1, originalTx.vsize())
        let targetNet = bdkNetwork(for: activeNetwork)

        var hasChange = false
        var externalTotal: UInt64 = 0
        var primaryRecipient: String?
        for txout in originalTx.output() {
            if wallet.isMine(script: txout.scriptPubkey) {
                hasChange = true
            } else {
                let (next, overflow) = externalTotal.addingReportingOverflow(txout.value.toSat())
                externalTotal = overflow ? UInt64.max : next
                if primaryRecipient == nil {
                    primaryRecipient = try? Address.fromScript(script: txout.scriptPubkey, network: targetNet).description
                }
            }
        }

        let liveContext = makeLiveUTXOContext(wallet: wallet)
        let hasSpareSpendable = liveContext.utxos.contains {
            $0.isSpendable && !frozenOutpoints.contains($0.outpoint)
        }
        let inputCount = max(1, originalTx.input().count)
        let scriptInputVBytes: UInt64 = {
            let wu = activeScriptType.signedInputWeightUnits
            let (num, overflow) = wu.addingReportingOverflow(3)
            return overflow ? (wu / 4) + 1 : num / 4
        }()
        let estimatedBumpVsize: UInt64 = {
            guard !hasChange && hasSpareSpendable else { return origVsize }
            let (sum, overflow) = origVsize.addingReportingOverflow(scriptInputVBytes)
            return overflow ? UInt64.max : sum
        }()
        let estimatedCancelVsize = P2WPKHTransactionWeight.estimatedVBytes(
            inputCount: inputCount,
            hasChangeOutput: false,
            recipientOutputVBytes: activeScriptType.changeOutputVBytes,
            scriptType: activeScriptType
        )

        let bumpReqs: RBFFeePolicy.Requirements
        let cancelReqs: RBFFeePolicy.Requirements
        do {
            bumpReqs = try RBFFeePolicy.requirements(
                originalFeeSatoshis: origFeeSats,
                originalVsize: origVsize,
                estimatedReplacementVsize: estimatedBumpVsize
            )
            cancelReqs = try RBFFeePolicy.requirements(
                originalFeeSatoshis: origFeeSats,
                originalVsize: origVsize,
                estimatedReplacementVsize: estimatedCancelVsize
            )
        } catch {
            throw WalletEngineError.couldNotPrepare("Could not compute BIP-125 replacement fee requirements.")
        }

        return RBFTransactionContext(
            txid: bdkTxid.description.lowercased(),
            originalFeeSatoshis: origFeeSats,
            originalVsize: origVsize,
            originalFeeRateSatPerVb: bumpReqs.originalFeeRateSatPerVb,
            originalInputCount: inputCount,
            originalExternalTotalSatoshis: externalTotal,
            hasChangeOutput: hasChange,
            hasSpareSpendableUTXO: hasSpareSpendable,
            estimatedBumpVsize: estimatedBumpVsize,
            estimatedCancelVsize: estimatedCancelVsize,
            minimumBumpFeeRateSatPerVb: bumpReqs.minimumFeeRateSatPerVb,
            minimumBumpTotalFeeSatoshis: bumpReqs.minimumTotalFeeSatoshis,
            minimumCancelFeeRateSatPerVb: cancelReqs.minimumFeeRateSatPerVb,
            minimumCancelTotalFeeSatoshis: cancelReqs.minimumTotalFeeSatoshis,
            canAttemptCancel: !isSingleKeyWallet && !isWatchOnlyWallet,
            primaryRecipientAddress: primaryRecipient
        )
    }

    /// Builds and verifies an unsigned BIP-125 RBF fee-bump replacement PSBT using `BumpFeeTxBuilder`.
    /// Never silently shrinks external recipient outputs; surfaces `rbfNotPossibleNoFunds` when a
    /// Send-Max transaction has no change output and no spare UTXOs.
    func prepareFeeBump(
        originalTxid: String,
        feeRateSatPerVb: UInt64,
        frozenOutpoints: Set<UTXOOutpoint> = [],
        walletID: UUID? = nil
    ) throws -> PreparedAccelerationPreview {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard let wallet else { throw WalletEngineError.walletNotLoaded }
        clearPendingSignedPayment()
        let normalizedTxid = originalTxid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let bdkTxid: Txid
        do {
            bdkTxid = try Txid.fromString(hex: normalizedTxid)
        } catch {
            throw WalletEngineError.transactionNotFound
        }

        guard let canonical = try wallet.getTx(txid: bdkTxid) else {
            throw WalletEngineError.transactionNotFound
        }
        if case .confirmed = canonical.chainPosition {
            throw WalletEngineError.transactionAlreadyConfirmed
        }
        guard let details = wallet.txDetails(txid: bdkTxid), let origFee = details.fee else {
            throw WalletEngineError.couldNotPrepare("Original transaction fee could not be determined locally.")
        }

        let originalTx = canonical.transaction
        let origFeeSats = origFee.toSat()
        let origVsize = max(1, originalTx.vsize())
        let requestedRate = max(1, feeRateSatPerVb)
        let targetNet = bdkNetwork(for: activeNetwork)

        let activeTravelLock = try loadAuthoritativeTravelLockPolicy()
        if let activeTravelLock {
            do {
                try activeTravelLock.validateNetwork(activeNetwork)
                try activeTravelLock.validateFeeRate(satPerVB: requestedRate)
            } catch let policyError as TravelLockPolicyError {
                throw mapTravelLockPolicyError(policyError)
            }
        }

        let initialReqs: RBFFeePolicy.Requirements
        do {
            initialReqs = try RBFFeePolicy.requirements(
                originalFeeSatoshis: origFeeSats,
                originalVsize: origVsize
            )
        } catch {
            throw WalletEngineError.couldNotPrepare("Could not compute BIP-125 fee requirements.")
        }
        guard requestedRate >= initialReqs.minimumFeeRateSatPerVb else {
            throw WalletEngineError.rbfFeeRateTooLow(minimumSatPerVb: initialReqs.minimumFeeRateSatPerVb)
        }

        var originalExternalOutputs: [SendOutputVerifier.Output] = []
        var originalHadChange = false
        var primaryRecipient: String?
        for txout in originalTx.output() {
            if wallet.isMine(script: txout.scriptPubkey) {
                originalHadChange = true
            } else {
                originalExternalOutputs.append(
                    SendOutputVerifier.Output(
                        script: Array(txout.scriptPubkey.toBytes()),
                        valueSatoshis: txout.value.toSat()
                    )
                )
                if primaryRecipient == nil {
                    primaryRecipient = try? Address.fromScript(script: txout.scriptPubkey, network: targetNet).description
                }
            }
        }

        let feeRate: FeeRate
        do {
            feeRate = try FeeRate.fromSatPerVb(satVb: requestedRate)
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let liveContext = makeLiveUTXOContext(wallet: wallet)
        let originalInputContext = try resolveOriginalTxInputStates(originalTx: originalTx, wallet: wallet)

        var psbt: Psbt
        do {
            var builder = BumpFeeTxBuilder(txid: bdkTxid, feeRate: feeRate)
                .setExactSequence(nsequence: RBFFeePolicy.rbfSequenceNumber)
            let tipHeight = wallet.latestCheckpoint().height
            if tipHeight > 0 {
                builder = builder.currentHeight(height: tipHeight)
            }
            psbt = try builder.finish(wallet: wallet)
        } catch let createError as CreateTxError {
            if isInsufficientFundsOrEmpty(createError) && !originalHadChange {
                throw WalletEngineError.rbfNotPossibleNoFunds
            }
            throw mapCreateTxError(createError, isManualSelection: false)
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        // `BumpFeeTxBuilder` does not expose `.unspendable(...)` in `bdk-ffi`. If it pulled a
        // frozen spare UTXO for additional fee funding, rebuild via an ephemeral replacement wallet
        // seeded ONLY with the original inputs + unfrozen live UTXOs so available unfrozen coins
        // can fund the bump without touching frozen coins.
        let initialInputOutpoints = psbt.extractTxUncheckedFeeRate().input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        let pickedFrozenSpare = !frozenOutpoints.isEmpty && initialInputOutpoints.contains {
            originalInputContext.statesByOutpoint[$0] == nil && frozenOutpoints.contains($0)
        }
        if pickedFrozenSpare {
            let unfrozenLiveOutpoints = liveContext.utxos
                .filter {
                    $0.isSpendable
                        && !frozenOutpoints.contains($0.outpoint)
                        && (liveContext.statesByOutpoint[$0.outpoint]?.hasPreviousTransaction ?? false)
                }
                .map(\.outpoint)
            guard !unfrozenLiveOutpoints.isEmpty || originalHadChange else {
                throw WalletEngineError.selectedCoinFrozen
            }
            let replacementWallet = try buildCancelBuilderWallet(
                from: wallet,
                originalTx: originalTx,
                additionalLiveOutpoints: unfrozenLiveOutpoints
            )
            let changeScript: Script
            if let existingChangeOut = originalTx.output().first(where: { wallet.isMine(script: $0.scriptPubkey) }) {
                changeScript = existingChangeOut.scriptPubkey
            } else {
                changeScript = try nextFreshOwnReceiveAddress(wallet: wallet, persister: persister).address.scriptPubkey()
            }
            var fallbackBuilder = TxBuilder()
                .addUtxos(outpoints: originalInputContext.bdkOutpoints)
                .drainTo(script: changeScript)
                .feeRate(feeRate: feeRate)
                .setExactSequence(nsequence: RBFFeePolicy.rbfSequenceNumber)
            let tipHeight = wallet.latestCheckpoint().height
            if tipHeight > 0 {
                fallbackBuilder = fallbackBuilder.currentHeight(height: tipHeight)
            }
            for extOut in originalExternalOutputs {
                fallbackBuilder = fallbackBuilder.addRecipient(
                    script: Script(rawOutputScript: Data(extOut.script)),
                    amount: Amount.fromSat(satoshi: extOut.valueSatoshis)
                )
            }
            do {
                psbt = try fallbackBuilder.finish(wallet: replacementWallet)
            } catch let createError as CreateTxError {
                if isInsufficientFundsOrEmpty(createError) {
                    throw WalletEngineError.rbfNotPossibleNoFunds
                }
                throw mapCreateTxError(createError, isManualSelection: false)
            } catch {
                throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
            }
        }

        let feeSats: UInt64
        do {
            feeSats = try psbt.fee()
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        let (estimatedSignedWeight, estimatedSignedVsize) = try estimatedSignedWeightAndVsize(for: unsignedTx)
        let effectiveFeeRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: feeSats,
            vsize: estimatedSignedVsize
        )

        do {
            try RBFFeePolicy.validateReplacement(
                originalFeeSatoshis: origFeeSats,
                originalVsize: origVsize,
                newFeeSatoshis: feeSats,
                newVsize: estimatedSignedVsize
            )
        } catch RBFFeePolicy.ValidationError.feeRateNotIncreased(_, let minRate) {
            throw WalletEngineError.rbfFeeRateTooLow(minimumSatPerVb: minRate)
        } catch RBFFeePolicy.ValidationError.absoluteFeeIncreaseTooSmall(_, let minFee) {
            throw WalletEngineError.rbfFeeIncreaseTooSmall(minimumFeeSats: minFee)
        } catch {
            throw WalletEngineError.couldNotPrepare("Replacement fee did not satisfy BIP-125 rules.")
        }

        let rawOutputs = unsignedTx.output()
        let replacementOutputs = rawOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        var ownedScriptsByBytes: [[UInt8]: Bool] = [:]
        for txout in rawOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if ownedScriptsByBytes[bytes] == nil {
                ownedScriptsByBytes[bytes] = wallet.isMine(script: txout.scriptPubkey)
            }
        }

        guard let verifiedOutputs = SendOutputVerifier.verifyReplacementOutputsPreserved(
            originalExternalOutputs: originalExternalOutputs,
            replacementOutputs: replacementOutputs,
            isOwnedByWallet: { ownedScriptsByBytes[$0] ?? false }
        ) else {
            throw WalletEngineError.couldNotPrepare(
                "The replacement transaction altered a recipient output or contained an unexpected output."
            )
        }

        if let activeTravelLock {
            let referenceSats = verifiedOutputs.externalTotalSatoshis > 0
                ? verifiedOutputs.externalTotalSatoshis
                : verifiedOutputs.changeTotalSatoshis
            try enforceTravelLockOutputsAndFee(
                policy: activeTravelLock,
                network: activeNetwork,
                outputs: replacementOutputs,
                isOwnedByWallet: { ownedScriptsByBytes[$0] ?? false },
                feeSatoshis: feeSats,
                vsize: estimatedSignedVsize,
                referenceOutputSatoshis: referenceSats
            )
        }

        let (totalOutputSats, outOverflow) = verifiedOutputs.externalTotalSatoshis.addingReportingOverflow(
            verifiedOutputs.changeTotalSatoshis
        )
        guard !outOverflow else {
            throw WalletEngineError.couldNotPrepare("Transaction outputs exceeded safe bounds.")
        }

        let psbtInputOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        // Reject if `BumpFeeTxBuilder` pulled a frozen UTXO as additional fee-funding input.
        for outpoint in psbtInputOutpoints
        where originalInputContext.statesByOutpoint[outpoint] == nil && frozenOutpoints.contains(outpoint)
        {
            throw WalletEngineError.selectedCoinFrozen
        }
        let verifiedInputs = try mapInputVerification {
            try SendInputVerifier.verifyReplacementInputs(
                psbtInputOutpoints: psbtInputOutpoints,
                originalTxid: normalizedTxid,
                originalTxIsUnconfirmed: true,
                originalTxInputsByOutpoint: originalInputContext.statesByOutpoint,
                liveUTXOsByOutpoint: liveContext.statesByOutpoint,
                requireAllOriginalInputs: true,
                totalOutputSatoshis: totalOutputSats,
                feeSatoshis: feeSats,
                frozenOutpoints: frozenOutpoints
            )
        }

        let changeAmount: BitcoinAmount? = verifiedOutputs.changeTotalSatoshis > 0
            ? BitcoinAmount(satoshis: verifiedOutputs.changeTotalSatoshis)
            : nil
        let feeDeltaSats = feeSats > origFeeSats ? (feeSats - origFeeSats) : 0
        let displayAmountSats = verifiedOutputs.externalTotalSatoshis > 0
            ? verifiedOutputs.externalTotalSatoshis
            : verifiedOutputs.changeTotalSatoshis
        let destinationLabel: String
        if let primaryRecipient {
            destinationLabel = primaryRecipient
        } else if let firstOutput = rawOutputs.first,
                  let addr = try? Address.fromScript(script: firstOutput.scriptPubkey, network: targetNet).description {
            destinationLabel = addr
        } else {
            destinationLabel = "Own Wallet"
        }

        let surplusToFeeSats: UInt64
        if changeAmount == nil {
            let (weightTimesRate, wtOverflow) = estimatedSignedWeight.multipliedReportingOverflow(by: requestedRate)
            if !wtOverflow {
                let (num, addOverflow) = weightTimesRate.addingReportingOverflow(3)
                let targetFee = addOverflow ? (weightTimesRate / 4) + 1 : num / 4
                surplusToFeeSats = feeSats > targetFee ? (feeSats - targetFee) : 0
            } else {
                surplusToFeeSats = 0
            }
        } else {
            surplusToFeeSats = 0
        }

        return PreparedAccelerationPreview(
            walletID: walletID,
            network: activeNetwork,
            kind: .rbfBumpFee(
                originalTxid: normalizedTxid,
                originalFeeSatoshis: origFeeSats,
                originalVsize: origVsize,
                originalFeeRateSatPerVb: initialReqs.originalFeeRateSatPerVb,
                fundedFromChange: originalHadChange && verifiedInputs.addedFundingCount == 0,
                addedFundingInputCount: verifiedInputs.addedFundingCount,
                preservedExternalOutputs: originalExternalOutputs
            ),
            destinationAddress: destinationLabel,
            amount: BitcoinAmount(satoshis: displayAmountSats),
            fee: BitcoinAmount(satoshis: feeSats),
            feeDeltaSatoshis: feeDeltaSats,
            feeRateSatPerVb: effectiveFeeRate,
            requestedFeeRateSatPerVb: requestedRate,
            estimatedVsize: estimatedSignedVsize,
            selectedInputs: verifiedInputs.inputs,
            changeAmount: changeAmount,
            surplusToFee: BitcoinAmount(satoshis: surplusToFeeSats),
            psbtBase64: psbt.serialize()
        )
    }

    /// Builds and verifies an unsigned BIP-125 RBF Attempt to Cancel PSBT that spends all original
    /// transaction inputs back to a fresh address owned by this wallet (100% `isMine` outputs).
    func prepareCancelTransaction(
        originalTxid: String,
        feeRateSatPerVb: UInt64,
        walletID: UUID? = nil
    ) throws -> PreparedAccelerationPreview {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard !isSingleKeyWallet else { throw WalletEngineError.singleKeyCannotSelfSweep }
        guard let wallet else { throw WalletEngineError.walletNotLoaded }

        clearPendingSignedPayment()
        let normalizedTxid = originalTxid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let bdkTxid: Txid
        do {
            bdkTxid = try Txid.fromString(hex: normalizedTxid)
        } catch {
            throw WalletEngineError.transactionNotFound
        }

        guard let canonical = try wallet.getTx(txid: bdkTxid) else {
            throw WalletEngineError.transactionNotFound
        }
        if case .confirmed = canonical.chainPosition {
            throw WalletEngineError.transactionAlreadyConfirmed
        }
        guard let details = wallet.txDetails(txid: bdkTxid), let origFee = details.fee else {
            throw WalletEngineError.couldNotPrepare("Original transaction fee could not be determined locally.")
        }

        let originalTx = canonical.transaction
        let origFeeSats = origFee.toSat()
        let origVsize = max(1, originalTx.vsize())
        let requestedRate = max(1, feeRateSatPerVb)

        let activeTravelLock = try loadAuthoritativeTravelLockPolicy()
        if let activeTravelLock {
            do {
                try activeTravelLock.validateNetwork(activeNetwork)
                try activeTravelLock.validateFeeRate(satPerVB: requestedRate)
            } catch let policyError as TravelLockPolicyError {
                throw mapTravelLockPolicyError(policyError)
            }
        }

        let originalInputContext = try resolveOriginalTxInputStates(originalTx: originalTx, wallet: wallet)
        let estimatedCancelVsize = P2WPKHTransactionWeight.estimatedVBytes(
            inputCount: max(1, originalInputContext.bdkOutpoints.count),
            hasChangeOutput: false,
            recipientOutputVBytes: activeScriptType.changeOutputVBytes,
            scriptType: activeScriptType
        )

        let reqs: RBFFeePolicy.Requirements
        do {
            reqs = try RBFFeePolicy.requirements(
                originalFeeSatoshis: origFeeSats,
                originalVsize: origVsize,
                estimatedReplacementVsize: estimatedCancelVsize
            )
        } catch {
            throw WalletEngineError.couldNotPrepare("Could not compute BIP-125 cancellation fee requirements.")
        }
        guard requestedRate >= reqs.minimumFeeRateSatPerVb else {
            throw WalletEngineError.rbfFeeRateTooLow(minimumSatPerVb: reqs.minimumFeeRateSatPerVb)
        }

        let freshOwnInfo = try nextFreshOwnReceiveAddress(wallet: wallet, persister: persister)
        let freshOwnScript = freshOwnInfo.address.scriptPubkey()
        let freshOwnAddressString = freshOwnInfo.address.description
        guard wallet.isMine(script: freshOwnScript) else {
            throw WalletEngineError.couldNotPrepare("Could not verify ownership of destination address.")
        }

        let cancelBuilderWallet = try buildCancelBuilderWallet(from: wallet, originalTx: originalTx)

        let feeRate: FeeRate
        do {
            feeRate = try FeeRate.fromSatPerVb(satVb: requestedRate)
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let psbt: Psbt
        do {
            psbt = try TxBuilder()
                .addUtxos(outpoints: originalInputContext.bdkOutpoints)
                .manuallySelectedOnly()
                .drainTo(script: freshOwnScript)
                .feeRate(feeRate: feeRate)
                .setExactSequence(nsequence: RBFFeePolicy.rbfSequenceNumber)
                .finish(wallet: cancelBuilderWallet)
        } catch let createError as CreateTxError {
            throw mapCreateTxError(createError, isManualSelection: true)
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let feeSats: UInt64
        do {
            feeSats = try psbt.fee()
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        let (_, estimatedSignedVsize) = try estimatedSignedWeightAndVsize(for: unsignedTx)
        let effectiveFeeRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: feeSats,
            vsize: estimatedSignedVsize
        )

        do {
            try RBFFeePolicy.validateReplacement(
                originalFeeSatoshis: origFeeSats,
                originalVsize: origVsize,
                newFeeSatoshis: feeSats,
                newVsize: estimatedSignedVsize
            )
        } catch RBFFeePolicy.ValidationError.feeRateNotIncreased(_, let minRate) {
            throw WalletEngineError.rbfFeeRateTooLow(minimumSatPerVb: minRate)
        } catch RBFFeePolicy.ValidationError.absoluteFeeIncreaseTooSmall(_, let minFee) {
            throw WalletEngineError.rbfFeeIncreaseTooSmall(minimumFeeSats: minFee)
        } catch {
            throw WalletEngineError.couldNotPrepare("Cancellation fee did not satisfy BIP-125 rules.")
        }

        let rawOutputs = unsignedTx.output()
        let cancelOutputs = rawOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        var totalOutputSats: UInt64 = 0
        var ownedScriptsByBytes: [[UInt8]: Bool] = [:]
        for txout in rawOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if ownedScriptsByBytes[bytes] == nil {
                ownedScriptsByBytes[bytes] = wallet.isMine(script: txout.scriptPubkey)
            }
            let (next, overflow) = totalOutputSats.addingReportingOverflow(txout.value.toSat())
            guard !overflow else {
                throw WalletEngineError.couldNotPrepare("Transaction outputs exceeded safe bounds.")
            }
            totalOutputSats = next
        }

        guard totalOutputSats >= BitcoinAmount.minimumRelayableSatoshis else {
            throw WalletEngineError.amountBelowDust(minimumSats: BitcoinAmount.minimumRelayableSatoshis)
        }
        guard SendOutputVerifier.verifySelfOnlyOutputs(
            outputs: cancelOutputs,
            expectedTotalOutputSatoshis: totalOutputSats,
            isOwnedByWallet: { ownedScriptsByBytes[$0] ?? false }
        ) == totalOutputSats else {
            throw WalletEngineError.couldNotPrepare(
                "Cancellation transaction contained an output not owned by this wallet."
            )
        }

        if let activeTravelLock {
            try enforceTravelLockOutputsAndFee(
                policy: activeTravelLock,
                network: activeNetwork,
                outputs: cancelOutputs,
                isOwnedByWallet: { ownedScriptsByBytes[$0] ?? false },
                feeSatoshis: feeSats,
                vsize: estimatedSignedVsize,
                referenceOutputSatoshis: totalOutputSats
            )
        }

        let liveContext = makeLiveUTXOContext(wallet: wallet)
        let psbtInputOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        let verifiedInputs = try mapInputVerification {
            try SendInputVerifier.verifyReplacementInputs(
                psbtInputOutpoints: psbtInputOutpoints,
                originalTxid: normalizedTxid,
                originalTxIsUnconfirmed: true,
                originalTxInputsByOutpoint: originalInputContext.statesByOutpoint,
                liveUTXOsByOutpoint: liveContext.statesByOutpoint,
                requireAllOriginalInputs: true,
                totalOutputSatoshis: totalOutputSats,
                feeSatoshis: feeSats,
                frozenOutpoints: []
            )
        }

        var originalExternalTotal: UInt64 = 0
        for txout in originalTx.output() where !wallet.isMine(script: txout.scriptPubkey) {
            let (next, overflow) = originalExternalTotal.addingReportingOverflow(txout.value.toSat())
            originalExternalTotal = overflow ? UInt64.max : next
        }

        let feeDeltaSats = feeSats > origFeeSats ? (feeSats - origFeeSats) : 0

        return PreparedAccelerationPreview(
            walletID: walletID,
            network: activeNetwork,
            kind: .rbfCancel(
                originalTxid: normalizedTxid,
                originalFeeSatoshis: origFeeSats,
                originalVsize: origVsize,
                originalFeeRateSatPerVb: reqs.originalFeeRateSatPerVb,
                originalSentSatoshis: originalExternalTotal > 0 ? originalExternalTotal : details.sent.toSat()
            ),
            destinationAddress: freshOwnAddressString,
            amount: BitcoinAmount(satoshis: totalOutputSats),
            fee: BitcoinAmount(satoshis: feeSats),
            feeDeltaSatoshis: feeDeltaSats,
            feeRateSatPerVb: effectiveFeeRate,
            requestedFeeRateSatPerVb: requestedRate,
            estimatedVsize: estimatedSignedVsize,
            selectedInputs: verifiedInputs.inputs,
            changeAmount: nil,
            surplusToFee: .zero,
            psbtBase64: psbt.serialize()
        )
    }

    /// Resolves an unconfirmed incoming parent transaction's exact miner fee and vsize.
    ///
    /// Because `BDKWalletEngine` syncs Electrum with `fetchPrevTxouts: false` for speed, incoming
    /// transactions frequently have `feeSatoshis == nil` locally. This method fetches the missing
    /// parent fee on demand via local Bitcoin Core RPC, Esplora `/tx/<txid>`, or Electrum
    /// `blockchain.transaction.get` over the active Tor/server transport, and caches resolved prevouts
    /// into BDK's tx graph. Never guesses `0` when resolution fails.
    func resolveParentFeeInfo(
        parentTxid: String,
        configuration: ServerConfiguration,
        localNodeCredentials: LocalNodeRPCCredentials? = nil
    ) async throws -> ParentTransactionFeeInfo {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard let activeWallet = wallet else { throw WalletEngineError.walletNotLoaded }
        guard configuration.network == activeNetwork else {
            throw WalletEngineError.staleSession
        }

        let normalizedTxid = parentTxid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bdkTxid: Txid
        do {
            bdkTxid = try Txid.fromString(hex: normalizedTxid)
        } catch {
            throw WalletEngineError.transactionNotFound
        }

        guard let canonical = try activeWallet.getTx(txid: bdkTxid) else {
            throw WalletEngineError.transactionNotFound
        }
        if case .confirmed = canonical.chainPosition {
            throw WalletEngineError.transactionAlreadyConfirmed
        }

        let parentTx = canonical.transaction
        let parentVsize = max(1, parentTx.vsize())
        if let details = activeWallet.txDetails(txid: bdkTxid), let localFee = details.fee {
            return ParentTransactionFeeInfo(
                txid: normalizedTxid,
                feeSatoshis: localFee.toSat(),
                vsize: parentVsize
            )
        }

        let generation = walletGeneration

        // 1. Local Bitcoin Core RPC path (`getmempoolentry`).
        if let localNodeCredentials {
            do {
                let entry = try await BitcoinCoreRPCClient.fetchMempoolEntryFee(
                    txid: normalizedTxid,
                    credentials: localNodeCredentials
                )
                return ParentTransactionFeeInfo(
                    txid: normalizedTxid,
                    feeSatoshis: entry.feeSatoshis,
                    vsize: max(1, entry.vsize)
                )
            } catch {
                throw WalletEngineError.cpfpParentFeeUnavailable(
                    detail: SecretRedactor.redact(error.localizedDescription)
                )
            }
        }

        // 2. Public/custom Electrum or Esplora path over active Tor/server transport.
        let resolvedClient = try await resolveWorkingChainClient(
            for: configuration,
            forceFresh: false,
            cacheFreshClient: true
        )
        var checkedOutHandle: CheckedOutClientHandle? = resolvedClient.checkedOutHandle
        defer {
            releaseCheckedOutClient(checkedOutHandle)
        }

        switch resolvedClient.client {
        case .esplora(let esplora):
            let txInfo: Tx?
            do {
                txInfo = try await runBlockingNetworkIO {
                    try esplora.getTxInfo(txid: bdkTxid)
                }
            } catch is CancellationError {
                if let handle = checkedOutHandle {
                    evictCheckedOutClient(handle)
                    checkedOutHandle = nil
                }
                throw CancellationError()
            } catch {
                throw WalletEngineError.cpfpParentFeeUnavailable(
                    detail: SecretRedactor.redact(error.localizedDescription)
                )
            }
            guard let txInfo else {
                throw WalletEngineError.cpfpParentFeeUnavailable(detail: "Transaction not found on server.")
            }
            if txInfo.status.confirmed {
                throw WalletEngineError.transactionAlreadyConfirmed
            }
            let resolvedVsize: UInt64
            if txInfo.weight > 0 {
                let (paddedWeight, overflow) = txInfo.weight.addingReportingOverflow(3)
                resolvedVsize = overflow ? max(1, txInfo.weight / 4) : max(1, paddedWeight / 4)
            } else {
                resolvedVsize = parentVsize
            }
            return ParentTransactionFeeInfo(
                txid: normalizedTxid,
                feeSatoshis: txInfo.fee,
                vsize: resolvedVsize
            )

        case .electrum(let electrum):
            let parentInputs = parentTx.input()
            guard !parentInputs.isEmpty, !parentTx.isCoinbase() else {
                throw WalletEngineError.cpfpParentFeeUnavailable(detail: "Parent transaction has no spendable inputs.")
            }

            var totalOutputSats: UInt64 = 0
            for txout in parentTx.output() {
                let (next, overflow) = totalOutputSats.addingReportingOverflow(txout.value.toSat())
                guard !overflow else {
                    throw WalletEngineError.cpfpParentFeeUnavailable(detail: "Parent transaction outputs overflowed.")
                }
                totalOutputSats = next
            }

            let uniquePrevTxids: [Txid] = {
                var seen: Set<String> = []
                var list: [Txid] = []
                for txin in parentInputs {
                    let key = txin.previousOutput.txid.description.lowercased()
                    if seen.insert(key).inserted {
                        list.append(txin.previousOutput.txid)
                    }
                }
                return list
            }()
            // Guard against pathological multi-hundred-input coinjoins stalling Tor circuits.
            guard uniquePrevTxids.count <= 50 else {
                throw WalletEngineError.cpfpParentFeeUnavailable(
                    detail: "Parent transaction has too many inputs (\(uniquePrevTxids.count)) to resolve over Electrum."
                )
            }

            let fetchedPrevTxs: [String: Transaction]
            do {
                fetchedPrevTxs = try await runBlockingNetworkIO {
                    var map: [String: Transaction] = Dictionary(minimumCapacity: uniquePrevTxids.count)
                    for prevTxid in uniquePrevTxids {
                        let rawData = try electrum.transactionGetRaw(txid: prevTxid)
                        let parsed = try Transaction(transactionBytes: rawData)
                        map[prevTxid.description.lowercased()] = parsed
                    }
                    return map
                }
            } catch is CancellationError {
                if let handle = checkedOutHandle {
                    evictCheckedOutClient(handle)
                    checkedOutHandle = nil
                }
                throw CancellationError()
            } catch {
                throw WalletEngineError.cpfpParentFeeUnavailable(
                    detail: SecretRedactor.redact(error.localizedDescription)
                )
            }

            var totalInputSats: UInt64 = 0
            var resolvedPrevouts: [(OutPoint, TxOut)] = []
            resolvedPrevouts.reserveCapacity(parentInputs.count)

            for txin in parentInputs {
                let prevKey = txin.previousOutput.txid.description.lowercased()
                let voutIndex = Int(txin.previousOutput.vout)
                guard let prevTx = fetchedPrevTxs[prevKey] else {
                    throw WalletEngineError.cpfpParentFeeUnavailable(detail: "Missing previous transaction.")
                }
                let prevOutputs = prevTx.output()
                guard voutIndex >= 0, voutIndex < prevOutputs.count else {
                    throw WalletEngineError.cpfpParentFeeUnavailable(detail: "Previous output index out of range.")
                }
                let prevOut = prevOutputs[voutIndex]
                let (next, overflow) = totalInputSats.addingReportingOverflow(prevOut.value.toSat())
                guard !overflow else {
                    throw WalletEngineError.cpfpParentFeeUnavailable(detail: "Parent input total overflowed.")
                }
                totalInputSats = next
                resolvedPrevouts.append((txin.previousOutput, prevOut))
            }

            guard totalInputSats >= totalOutputSats else {
                throw WalletEngineError.cpfpParentFeeUnavailable(detail: "Parent input sum was below output sum.")
            }
            let parentFeeSats = totalInputSats - totalOutputSats

            // Cache resolved external prevouts into BDK's tx graph so future views know the exact fee locally.
            if generation == walletGeneration,
               let currentWallet = self.wallet,
               currentWallet === activeWallet,
               configuration.network == activeNetwork
            {
                for (op, txout) in resolvedPrevouts {
                    currentWallet.insertTxout(outpoint: op, txout: txout)
                }
                if let persister,
                   !hasUnreconciledProgressiveState,
                   !hasUnpersistedProgressiveChunks,
                   currentWallet.staged() != nil
                {
                    let didPersist = try? currentWallet.persist(persister: persister)
                    if didPersist == true, let activeDatabasePath {
                        applyFileProtection(atSQLitePath: activeDatabasePath)
                    }
                }
            }

            return ParentTransactionFeeInfo(
                txid: normalizedTxid,
                feeSatoshis: parentFeeSats,
                vsize: parentVsize
            )
        }
    }

    /// Inspects an unconfirmed incoming transaction's spendable outputs and available confirmed
    /// funding UTXOs for the CPFP Accelerate Incoming sheet.
    func inspectCPFPContext(
        parentTxid: String,
        parentFeeInfo: ParentTransactionFeeInfo,
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) throws -> CPFPTransactionContext {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard !isSingleKeyWallet else { throw WalletEngineError.singleKeyCannotSelfSweep }
        guard let wallet else { throw WalletEngineError.walletNotLoaded }
        if try loadAuthoritativeTravelLockPolicy() != nil {
            throw WalletEngineError.cpfpBlockedByTravelLock
        }

        let normalizedTxid = parentTxid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bdkTxid: Txid
        do {
            bdkTxid = try Txid.fromString(hex: normalizedTxid)
        } catch {
            throw WalletEngineError.transactionNotFound
        }
        guard let canonical = try wallet.getTx(txid: bdkTxid) else {
            throw WalletEngineError.transactionNotFound
        }
        if case .confirmed = canonical.chainPosition {
            throw WalletEngineError.transactionAlreadyConfirmed
        }

        let liveContext = makeLiveUTXOContext(wallet: wallet)
        let parentOutputs = liveContext.utxos.filter { $0.outpoint.txid == normalizedTxid }
        guard !parentOutputs.isEmpty else {
            throw WalletEngineError.cpfpNoUnconfirmedOutputs
        }
        if parentOutputs.contains(where: { frozenOutpoints.contains($0.outpoint) }) {
            throw WalletEngineError.selectedCoinFrozen
        }
        do {
            try CPFPFeeCalculator.validateMaturity(utxos: parentOutputs)
        } catch CPFPFeeCalculator.CalculationError.immatureOutput(let remaining) {
            throw WalletEngineError.selectedCoinImmature(remainingConfirmations: remaining)
        }

        var unconfirmedTotal: UInt64 = 0
        for utxo in parentOutputs {
            let (next, overflow) = unconfirmedTotal.addingReportingOverflow(utxo.amount.satoshis)
            unconfirmedTotal = overflow ? UInt64.max : next
        }

        let confirmedFunding = liveContext.utxos.filter { utxo in
            utxo.isConfirmed
                && !frozenOutpoints.contains(utxo.outpoint)
                && (liveContext.statesByOutpoint[utxo.outpoint]?.hasPreviousTransaction ?? false)
        }
        var confirmedTotal: UInt64 = 0
        for utxo in confirmedFunding {
            let (next, overflow) = confirmedTotal.addingReportingOverflow(utxo.amount.satoshis)
            confirmedTotal = overflow ? UInt64.max : next
        }

        let childVsize = CPFPFeeCalculator.estimatedChildVsize(
            inputCount: parentOutputs.count,
            scriptType: activeScriptType
        )
        let minTargetRate = CPFPFeeCalculator.minimumTargetPackageFeeRate(
            parentFeeSatoshis: parentFeeInfo.feeSatoshis,
            parentVsize: parentFeeInfo.vsize
        )

        return CPFPTransactionContext(
            parentTxid: normalizedTxid,
            parentFeeInfo: parentFeeInfo,
            unconfirmedOutputCount: parentOutputs.count,
            unconfirmedTotalSatoshis: unconfirmedTotal,
            confirmedAvailableSatoshis: confirmedTotal,
            confirmedUTXOCount: confirmedFunding.count,
            estimatedChildVsize: childVsize,
            minimumTargetPackageFeeRateSatPerVb: minTargetRate
        )
    }

    /// Builds and verifies an unsigned CPFP child transaction spending the unconfirmed output(s) of
    /// `parentTxid` (optionally supplemented by confirmed wallet UTXOs when `allowConfirmedFunding == true`)
    /// back to a fresh wallet receive address (100% `isMine` outputs).
    func prepareCPFP(
        parentTxid: String,
        parentFeeInfo: ParentTransactionFeeInfo,
        targetPackageFeeRateSatPerVb: UInt64,
        allowConfirmedFunding: Bool = true,
        frozenOutpoints: Set<UTXOOutpoint> = [],
        walletID: UUID? = nil
    ) throws -> PreparedAccelerationPreview {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard !isSingleKeyWallet else { throw WalletEngineError.singleKeyCannotSelfSweep }
        guard let wallet else { throw WalletEngineError.walletNotLoaded }

        // Block CPFP while Travel Lock is active (matching Coin Consolidation block) so an attacker
        // holding only the device passcode cannot link UTXOs or grief fees via incoming dust.
        if try loadAuthoritativeTravelLockPolicy() != nil {
            throw WalletEngineError.cpfpBlockedByTravelLock
        }

        let normalizedTxid = parentTxid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bdkTxid: Txid
        do {
            bdkTxid = try Txid.fromString(hex: normalizedTxid)
        } catch {
            throw WalletEngineError.transactionNotFound
        }
        guard let canonical = try wallet.getTx(txid: bdkTxid) else {
            throw WalletEngineError.transactionNotFound
        }
        if case .confirmed = canonical.chainPosition {
            throw WalletEngineError.transactionAlreadyConfirmed
        }

        let liveContext = makeLiveUTXOContext(wallet: wallet)
        let parentOutputs = liveContext.utxos.filter { $0.outpoint.txid == normalizedTxid }
        guard !parentOutputs.isEmpty else {
            throw WalletEngineError.cpfpNoUnconfirmedOutputs
        }
        do {
            try CPFPFeeCalculator.validateMaturity(utxos: parentOutputs)
        } catch CPFPFeeCalculator.CalculationError.immatureOutput(let remaining) {
            throw WalletEngineError.selectedCoinImmature(remainingConfirmations: remaining)
        }

        var selectedUTXOs = parentOutputs
        var addedConfirmedCount = 0
        var totalInputSats: UInt64 = 0
        for utxo in selectedUTXOs {
            guard liveContext.statesByOutpoint[utxo.outpoint]?.hasPreviousTransaction == true else {
                throw WalletEngineError.couldNotPrepare(
                    "Full transaction data for the incoming coin isn't available yet. Refresh your wallet and try again."
                )
            }
            let (next, overflow) = totalInputSats.addingReportingOverflow(utxo.amount.satoshis)
            guard !overflow else {
                throw WalletEngineError.couldNotPrepare("Selected input values exceeded safe bounds.")
            }
            totalInputSats = next
        }

        let minimumChildOutputSats = max(
            BitcoinAmount.minimumRelayableSatoshis,
            activeScriptType.dustThresholdSatoshis
        )
        func tryComputeQuote(inputCount: Int, totalSats: UInt64) throws -> CPFPFeeCalculator.PackageQuote {
            try CPFPFeeCalculator.calculate(
                parentFeeSatoshis: parentFeeInfo.feeSatoshis,
                parentVsize: parentFeeInfo.vsize,
                childVsize: CPFPFeeCalculator.estimatedChildVsize(
                    inputCount: inputCount,
                    scriptType: activeScriptType
                ),
                totalInputSatoshis: totalSats,
                targetPackageFeeRateSatPerVb: targetPackageFeeRateSatPerVb,
                minimumOutputSatoshis: minimumChildOutputSats
            )
        }

        let quote: CPFPFeeCalculator.PackageQuote
        do {
            quote = try tryComputeQuote(inputCount: selectedUTXOs.count, totalSats: totalInputSats)
        } catch CPFPFeeCalculator.CalculationError.insufficientInputForFeeAndDust(let avail, let reqFee, let minOut) {
            guard allowConfirmedFunding else {
                throw WalletEngineError.cpfpInsufficientFunds(
                    availableSats: avail,
                    requiredFeeSats: reqFee,
                    minimumOutputSats: minOut
                )
            }
            let confirmedCandidates = WalletUTXOSortOrder.sorted(
                liveContext.utxos.filter { utxo in
                    utxo.isConfirmed
                        && !frozenOutpoints.contains(utxo.outpoint)
                        && utxo.outpoint.txid != normalizedTxid
                        && (liveContext.statesByOutpoint[utxo.outpoint]?.hasPreviousTransaction ?? false)
                },
                by: .largestFirst
            )
            var resolvedQuote: CPFPFeeCalculator.PackageQuote?
            var lastError: CPFPFeeCalculator.CalculationError = .insufficientInputForFeeAndDust(
                availableSatoshis: avail,
                requiredFeeSatoshis: reqFee,
                minimumOutputSatoshis: minOut
            )
            for candidate in confirmedCandidates {
                selectedUTXOs.append(candidate)
                addedConfirmedCount += 1
                let (nextTotal, overflow) = totalInputSats.addingReportingOverflow(candidate.amount.satoshis)
                guard !overflow else {
                    throw WalletEngineError.couldNotPrepare("Selected input values exceeded safe bounds.")
                }
                totalInputSats = nextTotal
                do {
                    resolvedQuote = try tryComputeQuote(inputCount: selectedUTXOs.count, totalSats: totalInputSats)
                    break
                } catch let calcError as CPFPFeeCalculator.CalculationError {
                    lastError = calcError
                    if case .insufficientInputForFeeAndDust = calcError {
                        continue
                    }
                    break
                }
            }
            if let resolvedQuote {
                quote = resolvedQuote
            } else {
                throw mapCPFPCalculationError(lastError)
            }
        } catch let calcError as CPFPFeeCalculator.CalculationError {
            throw mapCPFPCalculationError(calcError)
        }

        let selectedOutpoints = selectedUTXOs.map(\.outpoint)
        clearPendingSignedPayment()
        _ = try mapInputVerification {
            try SendInputVerifier.validateManualSelection(
                requestedOutpoints: selectedOutpoints,
                liveUTXOsByOutpoint: liveContext.statesByOutpoint,
                frozenOutpoints: frozenOutpoints
            )
        }
        let bdkOutpoints = try selectedOutpoints.map { key -> OutPoint in
            guard let op = liveContext.bdkOutpointsByKey[key] else {
                throw WalletEngineError.selectedCoinUnavailable
            }
            return op
        }

        let freshOwnInfo = try nextFreshOwnReceiveAddress(wallet: wallet, persister: persister)
        let freshOwnScript = freshOwnInfo.address.scriptPubkey()
        let freshOwnAddressString = freshOwnInfo.address.description
        guard wallet.isMine(script: freshOwnScript) else {
            throw WalletEngineError.couldNotPrepare("Could not verify ownership of destination address.")
        }

        let psbt: Psbt
        do {
            psbt = try TxBuilder()
                .addUtxos(outpoints: bdkOutpoints)
                .manuallySelectedOnly()
                .drainTo(script: freshOwnScript)
                .feeAbsolute(feeAmount: Amount.fromSat(satoshi: quote.childFeeSatoshis))
                .setExactSequence(nsequence: RBFFeePolicy.rbfSequenceNumber)
                .finish(wallet: wallet)
        } catch let createError as CreateTxError {
            throw mapCreateTxError(createError, isManualSelection: true)
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let feeSats: UInt64
        do {
            feeSats = try psbt.fee()
        } catch {
            throw WalletEngineError.couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }

        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        let (_, estimatedSignedVsize) = try estimatedSignedWeightAndVsize(for: unsignedTx)
        let childEffectiveRate = FeeRateSuggestions.effectiveSatPerVb(
            feeSatoshis: feeSats,
            vsize: estimatedSignedVsize
        )

        let rawOutputs = unsignedTx.output()
        let childOutputs = rawOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        var totalOutputSats: UInt64 = 0
        var ownedScriptsByBytes: [[UInt8]: Bool] = [:]
        for txout in rawOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if ownedScriptsByBytes[bytes] == nil {
                ownedScriptsByBytes[bytes] = wallet.isMine(script: txout.scriptPubkey)
            }
            let (next, overflow) = totalOutputSats.addingReportingOverflow(txout.value.toSat())
            guard !overflow else {
                throw WalletEngineError.couldNotPrepare("Transaction outputs exceeded safe bounds.")
            }
            totalOutputSats = next
        }

        guard totalOutputSats >= BitcoinAmount.minimumRelayableSatoshis else {
            throw WalletEngineError.amountBelowDust(minimumSats: BitcoinAmount.minimumRelayableSatoshis)
        }
        guard SendOutputVerifier.verifySelfOnlyOutputs(
            outputs: childOutputs,
            expectedTotalOutputSatoshis: totalOutputSats,
            isOwnedByWallet: { ownedScriptsByBytes[$0] ?? false }
        ) == totalOutputSats else {
            throw WalletEngineError.couldNotPrepare(
                "CPFP child transaction contained an output not owned by this wallet."
            )
        }

        let psbtInputOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        let verifiedInputs = try mapInputVerification {
            try SendInputVerifier.verifyPreparedInputs(
                psbtInputOutpoints: psbtInputOutpoints,
                liveUTXOsByOutpoint: liveContext.statesByOutpoint,
                coinSelection: .manual(outpoints: selectedOutpoints),
                totalOutputSatoshis: totalOutputSats,
                feeSatoshis: feeSats,
                frozenOutpoints: frozenOutpoints
            )
        }

        let (combinedFee, feeSumOverflow) = parentFeeInfo.feeSatoshis.addingReportingOverflow(feeSats)
        let (combinedVsize, vsizeSumOverflow) = parentFeeInfo.vsize.addingReportingOverflow(estimatedSignedVsize)
        let finalEffectivePackageRate: UInt64 = (!feeSumOverflow && !vsizeSumOverflow)
            ? FeeRateSuggestions.effectiveSatPerVb(feeSatoshis: combinedFee, vsize: combinedVsize)
            : quote.effectivePackageFeeRateSatPerVb

        return PreparedAccelerationPreview(
            walletID: walletID,
            network: activeNetwork,
            kind: .cpfpAccelerate(
                parentTxid: normalizedTxid,
                parentFeeSatoshis: parentFeeInfo.feeSatoshis,
                parentVsize: parentFeeInfo.vsize,
                parentFeeRateSatPerVb: parentFeeInfo.feeRateSatPerVb,
                targetPackageFeeRateSatPerVb: targetPackageFeeRateSatPerVb,
                effectivePackageFeeRateSatPerVb: finalEffectivePackageRate,
                addedConfirmedFundingCount: addedConfirmedCount
            ),
            destinationAddress: freshOwnAddressString,
            amount: BitcoinAmount(satoshis: totalOutputSats),
            fee: BitcoinAmount(satoshis: feeSats),
            feeDeltaSatoshis: feeSats,
            feeRateSatPerVb: childEffectiveRate,
            requestedFeeRateSatPerVb: targetPackageFeeRateSatPerVb,
            estimatedVsize: estimatedSignedVsize,
            selectedInputs: verifiedInputs.inputs,
            changeAmount: nil,
            surplusToFee: .zero,
            psbtBase64: psbt.serialize()
        )
    }

    /// Signs and broadcasts an RBF Bump Fee, RBF Attempt to Cancel, or CPFP Accelerate Incoming PSBT.
    ///
    /// Enforces all Breaker security invariants:
    /// - Re-checks that the target original/parent transaction is still unconfirmed before loading
    ///   signing keys (aborting cleanly with `transactionAlreadyConfirmed` if mined during review).
    /// - Runs pre- and post-signing `SendOutputVerifier` + `SendInputVerifier` checks tailored to
    ///   each acceleration mode (preserving exact external outputs for Bump Fee, enforcing 100%
    ///   `isMine` outputs for Cancel and CPFP).
    /// - Uses a transient in-memory signer with `SignOptions(trustWitnessUtxo: activeScriptType == .bip86Taproot)`
    ///   (`false` for SegWit v0 / Legacy per CVE-2020-14199; `true` for BIP-341/BIP-371 Taproot key-path spends)
    ///   and clears any superseded `lastSignedTransaction` before broadcasting over Tor (fail-closed).
    func signAndBroadcastAcceleration(
        preview: PreparedAccelerationPreview,
        configuration: ServerConfiguration,
        localNodeCredentials: LocalNodeRPCCredentials? = nil,
        frozenOutpoints: Set<UTXOOutpoint> = [],
        includeUnusedReceiveAddresses: Bool = false,
        loadSigningSecret: @escaping @Sendable () async throws -> WalletSecret
    ) async throws -> BroadcastExecutionResult {
        guard !isWatchOnlyWallet else { throw WalletEngineError.watchOnlyCannotSend }
        guard !isBroadcasting else { throw WalletEngineError.broadcastInProgress }
        isBroadcasting = true
        defer { isBroadcasting = false }

        guard let initialWallet = wallet else { throw WalletEngineError.walletNotLoaded }
        guard preview.network == activeNetwork, configuration.network == activeNetwork else {
            throw WalletEngineError.networkMismatchDuringSigning(
                expected: preview.network,
                active: activeNetwork
            )
        }

        // Fail fast BEFORE network I/O or loading signing secrets if Travel Lock rejects this acceleration.
        if let earlyTravelLock = try loadAuthoritativeTravelLockPolicy() {
            if case .cpfpAccelerate = preview.kind {
                throw WalletEngineError.cpfpBlockedByTravelLock
            }
            do {
                try earlyTravelLock.validateNetwork(activeNetwork)
                if case .rbfBumpFee(_, _, _, _, _, _, let preservedExternalOutputs) = preview.kind {
                    try earlyTravelLock.validateAllExternalOutputsArePinnedVaults(preservedExternalOutputs)
                }
                try earlyTravelLock.validateFee(
                    feeSatoshis: preview.fee.satoshis,
                    vsize: max(1, preview.estimatedVsize),
                    recipientOutputSatoshis: preview.amount.satoshis
                )
            } catch let policyError as TravelLockPolicyError {
                throw mapTravelLockPolicyError(policyError)
            }
        }

        // Fail fast locally before opening a Tor/network broadcast connection if the target
        // transaction already confirmed while the user was reviewing.
        if let earlyTxid = try? Txid.fromString(hex: preview.kind.targetTxid),
           let earlyCanonical = try? initialWallet.getTx(txid: earlyTxid),
           case .confirmed = earlyCanonical.chainPosition
        {
            throw WalletEngineError.transactionAlreadyConfirmed
        }

        if preview.kind.isRBFReplacement {
            clearPendingSignedPayment()
        }

        let generation = walletGeneration
        var activeBroadcastConfig = configuration
        var chainClient: ChainClient?
        var chainClientKey: String?

        if let localNodeCredentials {
            _ = try await BitcoinCoreRPCClient.fetchStatus(
                credentials: localNodeCredentials,
                expectedNetwork: configuration.network
            )
        } else {
            let resolved = try await resolveWorkingChainClient(
                for: configuration,
                forceFresh: true,
                cacheFreshClient: false
            )
            chainClient = resolved.client
            chainClientKey = nil
            activeBroadcastConfig = resolved.configuration
        }

        guard generation == walletGeneration,
              let activeWallet = self.wallet,
              preview.network == activeNetwork,
              configuration.network == activeNetwork
        else {
            throw WalletEngineError.networkMismatchDuringSigning(
                expected: preview.network,
                active: activeNetwork
            )
        }

        let targetNetwork = bdkNetwork(for: activeNetwork)
        let psbt: Psbt
        let feeSats: UInt64
        do {
            psbt = try Psbt(psbtBase64: preview.psbtBase64)
            feeSats = try psbt.fee()
        } catch {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        guard feeSats == preview.fee.satoshis else {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        // Re-check immediately before signing that the target transaction is STILL unconfirmed.
        let targetBdkTxid: Txid
        do {
            targetBdkTxid = try Txid.fromString(hex: preview.kind.targetTxid)
        } catch {
            throw WalletEngineError.transactionNotFound
        }
        guard let targetCanonical = try activeWallet.getTx(txid: targetBdkTxid) else {
            throw WalletEngineError.transactionNotFound
        }
        let targetIsUnconfirmed: Bool
        if case .confirmed = targetCanonical.chainPosition {
            targetIsUnconfirmed = false
        } else {
            targetIsUnconfirmed = true
        }
        guard targetIsUnconfirmed else {
            throw WalletEngineError.transactionAlreadyConfirmed
        }

        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        let rawUnsignedOutputs = unsignedTx.output()
        let unsignedOutputs = rawUnsignedOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        var preSignOwnedScripts: [[UInt8]: Bool] = [:]
        for txout in rawUnsignedOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if preSignOwnedScripts[bytes] == nil {
                preSignOwnedScripts[bytes] = activeWallet.isMine(script: txout.scriptPubkey)
            }
        }

        let totalOutputSats: UInt64
        let travelLockReferenceOutputSats: UInt64
        switch preview.kind {
        case .rbfBumpFee(_, _, _, _, _, _, let preservedExternalOutputs):
            guard let verified = SendOutputVerifier.verifyReplacementOutputsPreserved(
                originalExternalOutputs: preservedExternalOutputs,
                replacementOutputs: unsignedOutputs,
                isOwnedByWallet: { preSignOwnedScripts[$0] ?? false }
            ) else {
                throw WalletEngineError.transactionChangedBeforeSigning
            }
            let expectedChangeSats = preview.changeAmount?.satoshis ?? 0
            guard verified.changeTotalSatoshis == expectedChangeSats else {
                throw WalletEngineError.transactionChangedBeforeSigning
            }
            let (sum, overflow) = verified.externalTotalSatoshis.addingReportingOverflow(verified.changeTotalSatoshis)
            guard !overflow else { throw WalletEngineError.transactionChangedBeforeSigning }
            totalOutputSats = sum
            travelLockReferenceOutputSats = verified.externalTotalSatoshis > 0
                ? verified.externalTotalSatoshis
                : verified.changeTotalSatoshis

        case .rbfCancel, .cpfpAccelerate:
            guard let verifiedSelfTotal = SendOutputVerifier.verifySelfOnlyOutputs(
                outputs: unsignedOutputs,
                expectedTotalOutputSatoshis: preview.amount.satoshis,
                isOwnedByWallet: { preSignOwnedScripts[$0] ?? false }
            ) else {
                throw WalletEngineError.transactionChangedBeforeSigning
            }
            totalOutputSats = verifiedSelfTotal
            travelLockReferenceOutputSats = verifiedSelfTotal
        }

        // Re-verify Travel Lock policy directly from Keychain BEFORE loading signing secrets.
        if let preSignTravelLock = try loadAuthoritativeTravelLockPolicy() {
            let (_, preSignEstimatedVsize) = try estimatedSignedWeightAndVsize(for: unsignedTx)
            try enforceTravelLockOutputsAndFee(
                policy: preSignTravelLock,
                network: activeNetwork,
                outputs: unsignedOutputs,
                isOwnedByWallet: { preSignOwnedScripts[$0] ?? false },
                feeSatoshis: feeSats,
                vsize: preSignEstimatedVsize,
                referenceOutputSatoshis: travelLockReferenceOutputSats
            )
        }

        let preSignLiveContext = makeLiveUTXOContext(wallet: activeWallet)
        let psbtInputOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }

        var rbfOriginalInputOutpoints: Set<UTXOOutpoint> = []
        switch preview.kind {
        case .rbfBumpFee(let origTxid, _, _, _, _, _, _),
             .rbfCancel(let origTxid, _, _, _, _):
            let originalInputContext = try resolveOriginalTxInputStates(
                originalTx: targetCanonical.transaction,
                wallet: activeWallet
            )
            rbfOriginalInputOutpoints = Set(originalInputContext.statesByOutpoint.keys)
            do {
                try SendInputVerifier.verifyReplacementBeforeSigning(
                    psbtInputOutpoints: psbtInputOutpoints,
                    reviewedInputs: preview.selectedInputs,
                    originalTxid: origTxid,
                    originalTxIsUnconfirmed: targetIsUnconfirmed,
                    originalTxInputsByOutpoint: originalInputContext.statesByOutpoint,
                    liveUTXOsByOutpoint: preSignLiveContext.statesByOutpoint,
                    requireAllOriginalInputs: true,
                    totalOutputSatoshis: totalOutputSats,
                    feeSatoshis: feeSats,
                    frozenOutpoints: frozenOutpoints
                )
            } catch let verificationError as SendInputVerifier.VerificationError {
                throw mapPreSignInputVerificationError(verificationError)
            }

        case .cpfpAccelerate:
            do {
                try SendInputVerifier.verifyBeforeSigning(
                    psbtInputOutpoints: psbtInputOutpoints,
                    reviewedInputs: preview.selectedInputs,
                    liveUTXOsByOutpoint: preSignLiveContext.statesByOutpoint,
                    totalOutputSatoshis: totalOutputSats,
                    feeSatoshis: feeSats,
                    frozenOutpoints: frozenOutpoints
                )
            } catch let verificationError as SendInputVerifier.VerificationError {
                throw mapPreSignInputVerificationError(verificationError)
            }
        }

        // Load signing secret ephemerally ONLY after every pre-signing invariant passed.
        let preSignMutationVersion = walletMutationVersion
        try Task.checkCancellation()
        let signingSecret = try await loadSigningSecret()
        try Task.checkCancellation()

        guard generation == walletGeneration,
              let currentWallet = self.wallet,
              currentWallet === activeWallet,
              preview.network == activeNetwork,
              configuration.network == activeNetwork
        else {
            throw WalletEngineError.networkMismatchDuringSigning(
                expected: preview.network,
                active: activeNetwork
            )
        }
        guard walletMutationVersion == preSignMutationVersion else {
            throw WalletEngineError.selectedInputsChangedBeforeSigning
        }

        let finalized: Bool = try {
            let (secretExternal, secretInternal) = try buildDescriptors(
                source: .secret(
                    signingSecret,
                    scriptType: activeScriptType,
                    accountIndex: activeAccountIndex
                ),
                network: activeNetwork
            )
            let ephemeralPersister = try Persister.newInMemory()
            let transientSigner: Wallet
            if isSingleKeyWallet {
                guard case .importedWIF = signingSecret else {
                    throw WalletEngineError.signingIncomplete
                }
                transientSigner = try Wallet.createSingle(
                    descriptor: secretExternal,
                    network: targetNetwork,
                    persister: ephemeralPersister,
                    lookahead: 1
                )
            } else {
                guard case .mnemonic = signingSecret else {
                    throw WalletEngineError.signingIncomplete
                }
                transientSigner = try Wallet(
                    descriptor: secretExternal,
                    changeDescriptor: secretInternal,
                    network: targetNetwork,
                    persister: ephemeralPersister,
                    lookahead: 1
                )
            }

            guard transientSigner.descriptorChecksum(keychain: .external) == currentWallet.descriptorChecksum(keychain: .external) else {
                throw WalletEngineError.staleSession
            }
            if !isSingleKeyWallet {
                guard transientSigner.descriptorChecksum(keychain: .internal) == currentWallet.descriptorChecksum(keychain: .internal) else {
                    throw WalletEngineError.staleSession
                }
            }

            let signOptions = SignOptions(
                trustWitnessUtxo: activeScriptType == .bip86Taproot,
                assumeHeight: nil,
                allowAllSighashes: false,
                tryFinalize: true,
                signWithTapInternalKey: true,
                allowGrinding: true
            )
            do {
                return try transientSigner.sign(psbt: psbt, signOptions: signOptions)
            } catch {
                throw WalletEngineError.signingIncomplete
            }
        }()
        guard finalized else {
            throw WalletEngineError.signingIncomplete
        }

        let signedTransaction = psbt.extractTxUncheckedFeeRate()

        // Post-signing verification on the extracted transaction before any network broadcast.
        let rawSignedOutputs = signedTransaction.output()
        let signedOutputs = rawSignedOutputs.map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        var postSignOwnedScripts: [[UInt8]: Bool] = [:]
        for txout in rawSignedOutputs {
            let bytes = Array(txout.scriptPubkey.toBytes())
            if postSignOwnedScripts[bytes] == nil {
                postSignOwnedScripts[bytes] = currentWallet.isMine(script: txout.scriptPubkey)
            }
        }
        let postSignTravelLockReferenceSats: UInt64
        switch preview.kind {
        case .rbfBumpFee(_, _, _, _, _, _, let preservedExternalOutputs):
            let expectedChangeSats = preview.changeAmount?.satoshis ?? 0
            guard let postVerified = SendOutputVerifier.verifyReplacementOutputsPreserved(
                originalExternalOutputs: preservedExternalOutputs,
                replacementOutputs: signedOutputs,
                isOwnedByWallet: { postSignOwnedScripts[$0] ?? false }
            ), postVerified.changeTotalSatoshis == expectedChangeSats else {
                throw WalletEngineError.transactionChangedBeforeSigning
            }
            postSignTravelLockReferenceSats = postVerified.externalTotalSatoshis > 0
                ? postVerified.externalTotalSatoshis
                : postVerified.changeTotalSatoshis
        case .rbfCancel, .cpfpAccelerate:
            guard SendOutputVerifier.verifySelfOnlyOutputs(
                outputs: signedOutputs,
                expectedTotalOutputSatoshis: preview.amount.satoshis,
                isOwnedByWallet: { postSignOwnedScripts[$0] ?? false }
            ) == preview.amount.satoshis else {
                throw WalletEngineError.transactionChangedBeforeSigning
            }
            postSignTravelLockReferenceSats = preview.amount.satoshis
        }

        // Re-verify Travel Lock directly from Keychain on the finalized signed acceleration tx before broadcast.
        if let postSignTravelLock = try loadAuthoritativeTravelLockPolicy() {
            if case .cpfpAccelerate = preview.kind {
                throw WalletEngineError.cpfpBlockedByTravelLock
            }
            let signedVsize = max(1, signedTransaction.vsize())
            try enforceTravelLockOutputsAndFee(
                policy: postSignTravelLock,
                network: activeNetwork,
                outputs: signedOutputs,
                isOwnedByWallet: { postSignOwnedScripts[$0] ?? false },
                feeSatoshis: feeSats,
                vsize: signedVsize,
                referenceOutputSatoshis: postSignTravelLockReferenceSats
            )
        }

        let signedInputOutpoints = signedTransaction.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        let postSignFrozenCheck: Set<UTXOOutpoint> = preview.kind.isRBFReplacement
            ? frozenOutpoints.subtracting(rbfOriginalInputOutpoints)
            : frozenOutpoints
        do {
            try SendInputVerifier.verifyAfterSigning(
                signedInputOutpoints: signedInputOutpoints,
                reviewedInputs: preview.selectedInputs,
                frozenOutpoints: postSignFrozenCheck
            )
        } catch {
            throw WalletEngineError.transactionChangedBeforeSigning
        }

        let txid = signedTransaction.computeTxid().description
        lastSignedTransaction = signedTransaction
        lastSignedTxid = txid
        lastSignedNetwork = configuration.network
        lastSignedWasConsolidation = false
        if case .cpfpAccelerate = preview.kind {
            lastSignedWasCPFP = true
        } else {
            lastSignedWasCPFP = false
        }
        lastSignedFeeSatoshis = preview.fee.satoshis

        let broadcastConfig = activeBroadcastConfig
        let initialClient = chainClient
        let initialClientKey = chainClientKey
        let postBroadcastSnapshot: WalletSnapshot? = try await Task { [self] in
            do {
                if let localNodeCredentials {
                    let rawHex = signedTransaction.serialize().map { String(format: "%02x", $0) }.joined()
                    _ = try await BitcoinCoreRPCClient.broadcastTransaction(
                        rawHex: rawHex,
                        credentials: localNodeCredentials
                    )
                    logger.info("Broadcast acceleration tx via local Bitcoin Core on \(configuration.network.rawValue, privacy: .public)")
                } else if let initialClient {
                    try await broadcastSignedTransaction(
                        signedTransaction,
                        initialClient: initialClient,
                        initialKey: initialClientKey,
                        configuration: broadcastConfig,
                        originalConfiguration: configuration
                    )
                } else {
                    throw WalletEngineError.broadcastFailed("No broadcast transport available.")
                }
            } catch WalletEngineError.broadcastTorFailed(let detail) {
                throw WalletEngineError.broadcastTorFailed(detail)
            } catch WalletEngineError.broadcastFailed(let detail) {
                if localNodeCredentials == nil && broadcastConfig.torProxy.isEnabled {
                    throw WalletEngineError.broadcastTorFailed(detail)
                }
                throw WalletEngineError.broadcastFailed(detail)
            } catch {
                let safeError = SecretRedactor.redact(error.localizedDescription)
                if localNodeCredentials == nil && broadcastConfig.torProxy.isEnabled {
                    throw WalletEngineError.broadcastTorFailed(safeError)
                }
                throw WalletEngineError.broadcastFailed(safeError)
            }

            if generation == walletGeneration, configuration.network == activeNetwork {
                persistBroadcastTransaction(signedTransaction, wallet: currentWallet, persister: persister)
                lastSignedTransaction = nil
                lastSignedTxid = nil
                lastSignedNetwork = nil
                lastSignedWasConsolidation = false
                let provisional = hasUnreconciledProgressiveState || hasUnpersistedProgressiveChunks
                return try? makeSnapshot(
                    includeAddresses: false,
                    cacheConfirmedTransactions: !provisional,
                    isPartial: provisional,
                    includeUnusedReceiveAddresses: includeUnusedReceiveAddresses
                )
            }
            return nil
        }.value
        return BroadcastExecutionResult(txid: txid, snapshot: postBroadcastSnapshot)
    }

    private func mapCPFPCalculationError(_ error: CPFPFeeCalculator.CalculationError) -> WalletEngineError {
        switch error {
        case .invalidParentTransaction, .invalidChildTransaction:
            return .couldNotPrepare("Could not compute CPFP transaction size.")
        case .immatureOutput(let remaining):
            return .selectedCoinImmature(remainingConfirmations: remaining)
        case .mempoolPackageCountLimitExceeded(let count, let limit):
            return .cpfpMempoolLimitExceeded(detail: "Package count \(count) exceeds limit \(limit).")
        case .mempoolPackageSizeLimitExceeded(let vsize, let limitVsize):
            return .cpfpMempoolLimitExceeded(detail: "Package size \(vsize) vB exceeds limit \(limitVsize) vB.")
        case .targetRateNotAboveParent(let parentRate, _):
            let next = parentRate.addingReportingOverflow(1)
            return .cpfpTargetRateTooLow(minimumSatPerVb: next.overflow ? UInt64.max : next.partialValue)
        case .insufficientInputForFeeAndDust(let avail, let reqFee, let minOut):
            return .cpfpInsufficientFunds(
                availableSats: avail,
                requiredFeeSats: reqFee,
                minimumOutputSats: minOut
            )
        case .arithmeticOverflow:
            return .couldNotPrepare("Fee calculation exceeded safe bounds.")
        }
    }

    func currentSnapshot() throws -> WalletSnapshot {
        let provisional = hasUnreconciledProgressiveState || hasUnpersistedProgressiveChunks
        return try makeSnapshot(
            cacheConfirmedTransactions: !provisional,
            isPartial: provisional
        )
    }

    private func persistBroadcastTransaction(_ transaction: Transaction, wallet: Wallet?, persister: Persister?) {
        guard let wallet, let persister else { return }
        let seen = UInt64(max(0, Date().timeIntervalSince1970))
        let canonicalTxid = transaction.computeTxid().description.lowercased()
        let spentOutpoints = Set(transaction.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        })

        // Drop any superseded local broadcast entries whose inputs conflict with this replacement
        // so reconciliation never attempts to resurrect a replaced lower-fee transaction.
        if !spentOutpoints.isEmpty {
            let conflictingKeys = recentlyBroadcastTxs.compactMap { key, entry -> String? in
                guard entry.txid != canonicalTxid else { return nil }
                return entry.spentOutpoints.isDisjoint(with: spentOutpoints) ? nil : key
            }
            for key in conflictingKeys {
                recentlyBroadcastTxs.removeValue(forKey: key)
            }
        }

        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: transaction, lastSeen: seen)])
        walletMutationVersion &+= 1
        recentlyBroadcastTxs[canonicalTxid] = RecentlyBroadcastTransaction(
            txid: canonicalTxid,
            transaction: transaction,
            spentOutpoints: spentOutpoints,
            broadcastUptime: ProcessInfo.processInfo.systemUptime,
            lastAppliedSeen: seen,
            walletGeneration: walletGeneration,
            network: activeNetwork
        )
        _ = try? wallet.persist(persister: persister)
        if let activeDatabasePath { applyFileProtection(atSQLitePath: activeDatabasePath) }
    }

    /// Reconciles recently broadcast local transactions after applying a server sync update so
    /// lagging Electrum/Esplora mempool indexers cannot prematurely evict a freshly sent spend
    /// and revert the user's local balance, while still honoring real conflicting spends (e.g. RBF)
    /// and avoiding premature drop of local protection on same-second resyncs or scanner-wallet waves.
    @discardableResult
    private func reconcileRecentlyBroadcastTransactions(
        on activeWallet: Wallet,
        syncStartUnixSeconds: UInt64,
        evictionCheckedBySync: Bool,
        serverObservedTxids: Set<String> = []
    ) -> Set<String> {
        guard !recentlyBroadcastTxs.isEmpty else { return [] }

        let canonicalTxs = activeWallet.transactions()
        var canonicalTxids = Set<String>(minimumCapacity: canonicalTxs.count)
        var confirmedTxids = Set<String>()
        var unconfirmedSeenByTxid: [String: UInt64] = [:]
        var spentOutpointsByTxid: [String: Set<UTXOOutpoint>] = Dictionary(minimumCapacity: canonicalTxs.count)
        for canonical in canonicalTxs {
            let txid = canonical.transaction.computeTxid().description.lowercased()
            canonicalTxids.insert(txid)
            switch canonical.chainPosition {
            case .confirmed:
                confirmedTxids.insert(txid)
            case .unconfirmed(let seenAt):
                if let seenAt {
                    unconfirmedSeenByTxid[txid] = seenAt
                }
            }
            var outpoints = Set<UTXOOutpoint>()
            for txin in canonical.transaction.input() {
                outpoints.insert(UTXOOutpoint(txid: txin.previousOutput.txid.description, vout: txin.previousOutput.vout))
            }
            spentOutpointsByTxid[txid] = outpoints
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowUnixSeconds = UInt64(max(0, Date().timeIntervalSince1970))
        var toRemove: [String] = []
        var supersededTxids = Set<String>()
        var expiredTxids = Set<String>()
        var toReapply: [(key: String, tx: Transaction, seen: UInt64, broadcastUptime: TimeInterval)] = []

        // Evaluate in deterministic broadcast order (parents before children) so conflicting or
        // expired parent transactions transitively invalidate dependent child spends.
        let orderedEntries = recentlyBroadcastTxs.sorted { lhs, rhs in
            if lhs.value.broadcastUptime != rhs.value.broadcastUptime {
                return lhs.value.broadcastUptime < rhs.value.broadcastUptime
            }
            return lhs.key < rhs.key
        }

        for (key, entry) in orderedEntries {
            guard entry.walletGeneration == walletGeneration, entry.network == activeNetwork else {
                toRemove.append(key)
                continue
            }

            var otherSpentOutpoints = Set<UTXOOutpoint>()
            for (otherTxid, outpoints) in spentOutpointsByTxid where otherTxid != entry.txid {
                otherSpentOutpoints.formUnion(outpoints)
            }

            let elapsed = max(0, nowUptime - entry.broadcastUptime)
            let action = PostBroadcastReconciliationPolicy.evaluate(
                txid: entry.txid,
                spentOutpoints: entry.spentOutpoints,
                elapsedSinceBroadcastSeconds: elapsed,
                lastAppliedSeenTimestamp: entry.lastAppliedSeen,
                canonicalTxidsAfterSync: canonicalTxids,
                spentOutpointsByOtherCanonicalTxs: otherSpentOutpoints,
                nowUnixSeconds: nowUnixSeconds,
                isConfirmedOnServer: confirmedTxids.contains(entry.txid),
                observedUnconfirmedLastSeen: unconfirmedSeenByTxid[entry.txid],
                serverObservedTxids: serverObservedTxids,
                syncStartUnixSeconds: syncStartUnixSeconds,
                evictionCheckedBySync: evictionCheckedBySync,
                supersededParentTxids: supersededTxids,
                expiredParentTxids: expiredTxids
            )

            switch action {
            case .confirmedByServer:
                toRemove.append(key)
            case .supersededByConflict:
                toRemove.append(key)
                supersededTxids.insert(entry.txid)
            case .expired:
                toRemove.append(key)
                expiredTxids.insert(entry.txid)
            case .keepTracking:
                break
            case .preserveLocal(let reapplyLastSeen):
                toReapply.append((key: key, tx: entry.transaction, seen: reapplyLastSeen, broadcastUptime: entry.broadcastUptime))
            }
        }

        for key in toRemove {
            recentlyBroadcastTxs.removeValue(forKey: key)
        }

        if !toReapply.isEmpty {
            let unconfirmedBatch = toReapply.map { UnconfirmedTx(tx: $0.tx, lastSeen: $0.seen) }
            activeWallet.applyUnconfirmedTxs(unconfirmedTxs: unconfirmedBatch)
            var restoredTxids = Set<String>(minimumCapacity: toReapply.count)
            for item in toReapply {
                recentlyBroadcastTxs[item.key]?.lastAppliedSeen = item.seen
                restoredTxids.insert(item.key)
            }
            walletMutationVersion &+= 1
            return restoredTxids
        }
        return []
    }

    // MARK: - Private Helpers

    /// Ephemerally probes the first 5 external receive addresses across BIP84 (Native SegWit),
    /// BIP86 (Taproot), BIP49 (Nested SegWit), and BIP44 (Legacy) using public-only in-memory
    /// BDK wallets over Breaker's active network/Tor route without creating any local database.
    func probeSeedScriptTypes(
        payload: SeedPayload,
        accountIndex: UInt32 = 0,
        configuration: ServerConfiguration
    ) async -> SeedScriptProbeReport {
        let network = configuration.network
        let scriptTypes = WatchOnlyScriptType.seedRecoveryProbeOrder
        let probeIndices: [UInt32] = [0, 1, 2, 3, 4]

        // Derive public-only ephemeral wallets and first addresses up front (offline, fast).
        var ephemeralWallets: [(scriptType: WatchOnlyScriptType, firstAddress: String, wallet: Wallet)] = []
        ephemeralWallets.reserveCapacity(scriptTypes.count)

        let targetNetwork = bdkNetwork(for: network)
        for scriptType in scriptTypes {
            do {
                let (rawExt, rawInt) = try buildMnemonicDescriptors(
                    payload: payload,
                    scriptType: scriptType,
                    accountIndex: accountIndex,
                    network: network
                )
                let pubExt = rawExt.asPublic()
                let pubInt = rawInt.asPublic()
                let firstAddress = try pubExt.deriveAddress(index: 0, network: targetNetwork).description
                let persister = try Persister.newInMemory()
                let tempWallet = try Wallet(
                    descriptor: pubExt,
                    changeDescriptor: pubInt,
                    network: targetNetwork,
                    persister: persister,
                    lookahead: 0
                )
                _ = tempWallet.revealAddressesTo(keychain: .external, index: 4)
                ephemeralWallets.append((scriptType, firstAddress, tempWallet))
            } catch {
                return SeedScriptProbeReport(
                    network: network,
                    accountIndex: accountIndex,
                    results: [],
                    didReachNetwork: false,
                    errorMessage: SecretRedactor.redact(error.localizedDescription)
                )
            }
        }

        // Resolve a verified working chain client respecting TorRoutingPolicy.
        let resolvedClient: ChainClient
        do {
            try Task.checkCancellation()
            let resolved = try await resolveWorkingChainClient(
                for: configuration,
                forceFresh: true,
                cacheFreshClient: false
            )
            resolvedClient = resolved.client
        } catch is CancellationError {
            return SeedScriptProbeReport(
                network: network,
                accountIndex: accountIndex,
                results: ephemeralWallets.map {
                    SeedScriptProbeResult(
                        scriptType: $0.scriptType,
                        accountIndex: accountIndex,
                        firstAddress: $0.firstAddress,
                        balanceSatoshis: 0,
                        transactionCount: 0
                    )
                },
                didReachNetwork: false,
                errorMessage: nil
            )
        } catch {
            return SeedScriptProbeReport(
                network: network,
                accountIndex: accountIndex,
                results: ephemeralWallets.map {
                    SeedScriptProbeResult(
                        scriptType: $0.scriptType,
                        accountIndex: accountIndex,
                        firstAddress: $0.firstAddress,
                        balanceSatoshis: 0,
                        transactionCount: 0
                    )
                },
                didReachNetwork: false,
                errorMessage: SecretRedactor.redact(error.localizedDescription)
            )
        }

        // Probe the 5 revealed external addresses per script type over the verified client.
        // For Esplora (stateless HTTP), probe all 4 in parallel; for Electrum (single verified
        // socket), issue 4 tiny 5-script batches sequentially over that warm socket so Tor never
        // has to open 4 separate circuits.
        var resultsByType: [WatchOnlyScriptType: SeedScriptProbeResult] = [:]
        var anySucceeded = false
        var lastError: String?

        switch resolvedClient {
        case .esplora(let esplora):
            let parallelRequests: UInt64 = configuration.torProxy.isEnabled ? 2 : 5
            let pool = networkIOPool
            await withTaskGroup(of: (WatchOnlyScriptType, SeedScriptProbeResult?, String?).self) { group in
                for item in ephemeralWallets {
                    group.addTask {
                        guard !Task.isCancelled else {
                            return (item.scriptType, nil, nil)
                        }
                        do {
                            let request = try item.wallet.startSyncWithSpkIndices(
                                externalIndices: probeIndices,
                                internalIndices: []
                            ).build()
                            let update = try await pool.run {
                                try esplora.sync(request: request, parallelRequests: parallelRequests)
                            }
                            try item.wallet.applyUpdate(update: update)
                            let bal = item.wallet.balance().total.toSat()
                            let txCount = item.wallet.transactions().count
                            return (
                                item.scriptType,
                                SeedScriptProbeResult(
                                    scriptType: item.scriptType,
                                    accountIndex: accountIndex,
                                    firstAddress: item.firstAddress,
                                    balanceSatoshis: bal,
                                    transactionCount: txCount
                                ),
                                nil
                            )
                        } catch {
                            return (item.scriptType, nil, SecretRedactor.redact(error.localizedDescription))
                        }
                    }
                }
                for await (type, probeResult, errorText) in group {
                    if let probeResult {
                        resultsByType[type] = probeResult
                        anySucceeded = true
                    } else if let errorText {
                        lastError = errorText
                    }
                }
            }

        case .electrum(let electrum):
            for item in ephemeralWallets {
                if Task.isCancelled { break }
                do {
                    let request = try item.wallet.startSyncWithSpkIndices(
                        externalIndices: probeIndices,
                        internalIndices: []
                    ).build()
                    let update = try await runBlockingNetworkIO {
                        try electrum.sync(
                            request: request,
                            batchSize: UInt64(probeIndices.count),
                            fetchPrevTxouts: false
                        )
                    }
                    try item.wallet.applyUpdate(update: update)
                    let bal = item.wallet.balance().total.toSat()
                    let txCount = item.wallet.transactions().count
                    resultsByType[item.scriptType] = SeedScriptProbeResult(
                        scriptType: item.scriptType,
                        accountIndex: accountIndex,
                        firstAddress: item.firstAddress,
                        balanceSatoshis: bal,
                        transactionCount: txCount
                    )
                    anySucceeded = true
                } catch is CancellationError {
                    break
                } catch {
                    lastError = SecretRedactor.redact(error.localizedDescription)
                }
            }
        }

        let orderedResults: [SeedScriptProbeResult] = ephemeralWallets.map { item in
            resultsByType[item.scriptType] ?? SeedScriptProbeResult(
                scriptType: item.scriptType,
                accountIndex: accountIndex,
                firstAddress: item.firstAddress,
                balanceSatoshis: 0,
                transactionCount: 0
            )
        }
        let failedTypes: [WatchOnlyScriptType] = ephemeralWallets.compactMap { item in
            resultsByType[item.scriptType] == nil ? item.scriptType : nil
        }

        return SeedScriptProbeReport(
            network: network,
            accountIndex: accountIndex,
            results: orderedResults,
            didReachNetwork: anySucceeded,
            errorMessage: anySucceeded ? nil : lastError,
            failedScriptTypes: failedTypes
        )
    }

    private nonisolated func buildDescriptors(
        source: WalletDescriptorSource,
        network: AppNetwork
    ) throws -> (external: Descriptor, internal: Descriptor) {
        switch source {
        case .secret(.mnemonic(let payload), let scriptType, let accountIndex):
            return try buildMnemonicDescriptors(
                payload: payload,
                scriptType: scriptType,
                accountIndex: accountIndex,
                network: network
            )
        case .secret(.importedWIF(let payload), _, _):
            do {
                let validatedWIF = try WIFKey.validate(payload.wif, for: network)
                // Use `Descriptor(descriptor: "wpkh(\(wif))", networkKind:)` — BDK 3.2.0's
                // `Descriptor.newWpkh(pk:)` accepts public-key hex only, not WIF private keys.
                let descriptor = try Descriptor(
                    descriptor: "wpkh(\(validatedWIF))",
                    networkKind: bdkNetworkKind(for: network)
                )
                // Single-key wallets open with Wallet.createSingle / loadSingle.
                // The second descriptor is unused for those wallets.
                return (descriptor, descriptor)
            } catch WIFKey.ValidationError.mainnetKeyRejected, WIFKey.ValidationError.testnetKeyRejected {
                throw WalletEngineError.importedKeyNetworkMismatch(target: network)
            } catch is WIFKey.ValidationError {
                throw WalletEngineError.invalidPrivateKey
            } catch {
                throw WalletEngineError.invalidPrivateKey
            }
        case .watchOnly(let config):
            return try buildWatchOnlyDescriptors(config: config, network: network)
        }
    }

    private nonisolated func buildWatchOnlyDescriptors(
        config: WatchOnlyWalletConfig,
        network: AppNetwork
    ) throws -> (external: Descriptor, internal: Descriptor) {
        let kind = bdkNetworkKind(for: network)
        let targetNetwork = bdkNetwork(for: network)

        if config.isDescriptorImport {
            guard config.isCompatible(with: network) else {
                throw WalletEngineError.watchOnlyNetworkMismatch(target: network)
            }
            let externalString: String
            let internalString: String
            if let original = config.originalDescriptor {
                do {
                    let validated = try OutputDescriptorValidator.validate(original, for: network)
                    externalString = validated.externalDescriptor
                    internalString = validated.internalDescriptor
                } catch OutputDescriptorValidator.ValidationError.invalidExtendedKey(.mainnetKeyRejected),
                        OutputDescriptorValidator.ValidationError.invalidExtendedKey(.testnetKeyRejected) {
                    throw WalletEngineError.watchOnlyNetworkMismatch(target: network)
                } catch {
                    throw WalletEngineError.invalidExtendedPublicKey
                }
            } else {
                guard !SecretRedactor.containsSecret(config.externalDescriptor),
                      !SecretRedactor.containsSecret(config.internalDescriptor)
                else {
                    throw WalletEngineError.invalidExtendedPublicKey
                }
                externalString = config.externalDescriptor
                internalString = config.internalDescriptor
            }
            do {
                let external = try Descriptor(descriptor: externalString, networkKind: kind)
                let internalDesc = try Descriptor(descriptor: internalString, networkKind: kind)
                _ = try external.deriveAddress(index: 0, network: targetNetwork)
                return (external, internalDesc)
            } catch {
                throw WalletEngineError.invalidExtendedPublicKey
            }
        }

        let validated: ExtendedPublicKey.Validated
        do {
            validated = try ExtendedPublicKey.validate(
                config.extendedPublicKey,
                for: network,
                scriptType: config.scriptType
            )
        } catch ExtendedPublicKey.ValidationError.mainnetKeyRejected,
                ExtendedPublicKey.ValidationError.testnetKeyRejected {
            throw WalletEngineError.watchOnlyNetworkMismatch(target: network)
        } catch {
            throw WalletEngineError.invalidExtendedPublicKey
        }

        do {
            let external = try Descriptor(descriptor: validated.externalDescriptor, networkKind: kind)
            let internalDesc = try Descriptor(descriptor: validated.internalDescriptor, networkKind: kind)
            // Verify curve point and address derivation succeed before accepting the descriptor.
            _ = try external.deriveAddress(index: 0, network: targetNetwork)
            return (external, internalDesc)
        } catch {
            throw WalletEngineError.invalidExtendedPublicKey
        }
    }

    private nonisolated func buildMnemonicDescriptors(
        payload: SeedPayload,
        scriptType: WatchOnlyScriptType,
        accountIndex: UInt32,
        network: AppNetwork
    ) throws -> (external: Descriptor, internal: Descriptor) {
        let mnemonic: Mnemonic
        do {
            mnemonic = try Mnemonic.fromString(mnemonic: payload.mnemonic)
        } catch {
            throw WalletEngineError.invalidMnemonic
        }

        let kind = bdkNetworkKind(for: network)
        let rootKey = DescriptorSecretKey(
            networkKind: kind,
            mnemonic: mnemonic,
            password: payload.passphrase
        )

        if accountIndex == 0 {
            switch scriptType {
            case .bip84NativeSegwit:
                return (
                    Descriptor.newBip84(secretKey: rootKey, keychainKind: .external, networkKind: kind),
                    Descriptor.newBip84(secretKey: rootKey, keychainKind: .internal, networkKind: kind)
                )
            case .bip86Taproot:
                return (
                    Descriptor.newBip86(secretKey: rootKey, keychainKind: .external, networkKind: kind),
                    Descriptor.newBip86(secretKey: rootKey, keychainKind: .internal, networkKind: kind)
                )
            case .bip49NestedSegwit:
                return (
                    Descriptor.newBip49(secretKey: rootKey, keychainKind: .external, networkKind: kind),
                    Descriptor.newBip49(secretKey: rootKey, keychainKind: .internal, networkKind: kind)
                )
            case .bip44Legacy:
                return (
                    Descriptor.newBip44(secretKey: rootKey, keychainKind: .external, networkKind: kind),
                    Descriptor.newBip44(secretKey: rootKey, keychainKind: .internal, networkKind: kind)
                )
            }
        }

        // Custom hardened account index (`m/<purpose>'/<coinType>'/<account>'`):
        // Derive the account key (whose BDK string is `[fp/purpose'/coin'/account']xprv.../*`),
        // strip any trailing `/*`, and wrap explicit `/0/*` and `/1/*` descriptors.
        let accountPath = try DerivationPath(
            path: scriptType.accountDerivationPath(for: network, account: accountIndex)
        )
        let accountKey = try rootKey.derive(path: accountPath)
        var baseKeyExpr = accountKey.description
        if baseKeyExpr.hasSuffix("/*") {
            baseKeyExpr.removeLast(2)
        }
        let external = try Descriptor(
            descriptor: scriptType.descriptorExpression(forKeyExpression: "\(baseKeyExpr)/0/*"),
            networkKind: kind
        )
        let internalDesc = try Descriptor(
            descriptor: scriptType.descriptorExpression(forKeyExpression: "\(baseKeyExpr)/1/*"),
            networkKind: kind
        )
        return (external, internalDesc)
    }

    private nonisolated func bdkNetwork(for network: AppNetwork) -> Network {
        switch network {
        case .mainnet: return .bitcoin
        case .testnet4: return .testnet4
        case .signet: return .signet
        }
    }

    private nonisolated func bdkNetworkKind(for network: AppNetwork) -> NetworkKind {
        switch network {
        case .mainnet: return .main
        case .testnet4, .signet: return .test
        }
    }

    private func candidateServerURLs(for configuration: ServerConfiguration) -> [String] {
        let primary = configuration.activeEsploraURL
        // Only auto-failover across built-in presets; never silently override a user's custom URL.
        guard configuration.activeEsploraPreset() != nil else {
            return [primary]
        }
        let availablePresets = SyncOptimizationPolicy.filteredAutoRoutePresets(
            configuration.network.esploraPresets,
            torEnabled: configuration.torProxy.isEnabled
        )
        var urls = [primary]
        for preset in availablePresets where preset.url.caseInsensitiveCompare(primary) != .orderedSame {
            urls.append(preset.url)
        }
        return urls
    }

    private func autoRouteContextKey(for configuration: ServerConfiguration) -> String {
        let tor = configuration.torProxy
        if tor.isEnabled && !tor.useCustomProxy {
            // Decouple embedded Tor route ranking from ephemeral `:auto` loopback ports so
            // foreground recovery port rotations reuse ranked remote servers without re-racing.
            return "\(configuration.network.rawValue)|tor:embedded"
        }
        return "\(configuration.network.rawValue)|tor:\(tor.isEnabled)|custom:\(tor.useCustomProxy)|h:\(tor.host)|p:\(tor.port)|hp:\(tor.httpTunnelPort ?? 0)"
    }

    /// Resolves the ordered list of server URLs to attempt.
    /// In Automatic mode, shares a single concurrent race across Electrum TLS presets with
    /// staggered Esplora HTTPS fallback (respecting Tor fail-closed) so both low-RTT
    /// (`preferHighThroughput: false`) and high-throughput (`preferHighThroughput: true`) callers
    /// reuse the exact same TLS probes:
    /// - For small incremental syncs: fastest verified Electrum server wins immediately (~40-80ms).
    /// - For full scans or large sweeps (> 20 scripts): prefers high-throughput Electrum servers
    ///   (`electrs` / `Frigate` / `Fulcrum`) with a short 400ms grace window if a rate-limited
    ///   `ElectrumX` server responds first, saving 5-8+ seconds during batch scans.
    /// - Esplora HTTPS fallback probes are skipped completely when Electrum responds quickly,
    ///   and launched immediately if all Electrum peers fail or exceed the head-start window.
    private func resolveCandidateServerURLs(
        for configuration: ServerConfiguration,
        preferHighThroughput: Bool = false
    ) async throws -> [String] {
        guard configuration.isAutomaticServer() else {
            return candidateServerURLs(for: configuration)
        }

        let presets = SyncOptimizationPolicy.filteredAutoRoutePresets(
            configuration.network.esploraPresets,
            torEnabled: configuration.torProxy.isEnabled
        )
        guard presets.count > 1 else {
            return candidateServerURLs(for: configuration)
        }

        let contextKey = autoRouteContextKey(for: configuration)
        let now = Date()
        if preferHighThroughput {
            if let cached = cachedAutoHighThroughputRoutes[contextKey],
               now.timeIntervalSince(cached.resolvedAt) < Self.autoRouteCacheTTLSeconds {
                return cached.rankedURLs
            }
        } else {
            if let cached = cachedAutoRoutes[contextKey],
               now.timeIntervalSince(cached.resolvedAt) < Self.autoRouteCacheTTLSeconds {
                return cached.rankedURLs
            }
        }

        let race: AutoRouteRace<ProbeHit>
        if let existing = inflightSharedRaces[contextKey] {
            race = existing
        } else {
            // Fail closed when Tor is enabled: never probe clearnet if the proxy isn't ready.
            if configuration.torProxy.isEnabled {
                async let electrumOKTask: Bool = (try? await TorProxyPreflight.verifyReachable(
                    settings: configuration.torProxy,
                    transport: .electrum
                )) != nil
                async let esploraOKTask: Bool = (try? await TorProxyPreflight.verifyReachable(
                    settings: configuration.torProxy,
                    transport: .esplora
                )) != nil
                let (electrumOK, esploraOK) = await (electrumOKTask, esploraOKTask)
                guard electrumOK || esploraOK else {
                    throw TorTransportError.proxyUnreachable(
                        host: configuration.torProxy.host,
                        port: configuration.torProxy.port,
                        isEmbedded: !configuration.torProxy.useCustomProxy
                    )
                }
            }

            // Re-check after potential Tor preflight suspension so concurrent callers share one race.
            if let existing = inflightSharedRaces[contextKey] {
                race = existing
            } else {
                let isDirect = !configuration.torProxy.isEnabled
                race = startSharedAutoRouteRace(
                    configuration: configuration,
                    presets: presets,
                    contextKey: contextKey,
                    preferHighThroughputHint: preferHighThroughput,
                    probeGeneration: expectedProbeGeneration(isDirect: isDirect)
                )
            }
        }

        let isDirect = !configuration.torProxy.isEnabled
        let winner = await race.awaitWinner(preferHighThroughput: preferHighThroughput)
        try Task.checkCancellation()
        guard let winner else {
            if race.probeGeneration != expectedProbeGeneration(isDirect: isDirect) {
                // Race was aborted by `invalidateTorClients()` (e.g. `:auto` port rotation) or
                // `invalidateNetworkClients()`, NOT because remote servers failed over Tor.
                throw CancellationError()
            }
            if configuration.torProxy.isEnabled {
                // All built-in presets were already raced concurrently over Tor and none responded.
                // Fail fast with TorTransportError so WalletStore immediately falls back to direct
                // encrypted TLS (and safely retries pre-signing broadcasts) instead of hanging
                // sequentially across every preset.
                throw TorTransportError.bootstrapFailed("Timed out reaching Bitcoin servers over Tor.")
            }
            var fallback: [String] = []
            if let firstElectrum = presets.first(where: { $0.transport == .electrum }) {
                fallback.append(firstElectrum.url)
            }
            if let firstEsplora = presets.first(where: { $0.transport == .esplora }) {
                fallback.append(firstEsplora.url)
            }
            return fallback.isEmpty ? candidateServerURLs(for: configuration) : fallback
        }

        let ranked = rankedURLs(preferring: winner.preset.url, in: presets)

        // Only mutate shared route/client caches if network clients were not invalidated mid-race.
        if race.probeGeneration == expectedProbeGeneration(isDirect: isDirect) {
            let resolvedNow = Date()
            cacheVerifiedProbeClientIfNeeded(winner)

            if preferHighThroughput {
                cachedAutoHighThroughputRoutes[contextKey] = (ranked, resolvedNow)
                if cachedAutoRoutes[contextKey] == nil {
                    cachedAutoRoutes[contextKey] = (ranked, resolvedNow)
                }
            } else {
                cachedAutoRoutes[contextKey] = (ranked, resolvedNow)
                if (winner.capability == .highThroughput || winner.transport == .esplora),
                   cachedAutoHighThroughputRoutes[contextKey] == nil
                {
                    cachedAutoHighThroughputRoutes[contextKey] = (ranked, resolvedNow)
                }
            }

            // Record newly discovered Electrum route hints synchronously here so
            // `currentRouteHint(for:)` immediately observes them even before background probe
            // Tasks run `recordVerifiedProbeHit`.
            let discovered = race.currentDiscoveredHintURLs()
            if let merged = PersistedAutoRouteHint.merged(
                existing: persistedRouteHintsByNetwork[configuration.network],
                fastestElectrumURL: isDirect ? discovered.fastestElectrumURL : nil,
                fastestHighThroughputURL: discovered.fastestHighThroughputURL,
                now: resolvedNow
            ) {
                persistedRouteHintsByNetwork[configuration.network] = merged
            }
        }
        logger.info("Auto-routed \(configuration.network.rawValue, privacy: .public) to \(winner.preset.name, privacy: .public) (\(winner.latencyMs)ms, cap=\(winner.capability.rawValue, privacy: .public))")
        return ranked
    }

    private func rankedURLs(
        preferring primaryURL: String,
        in presets: [AppNetwork.EsploraPreset]
    ) -> [String] {
        var ranked = [primaryURL]
        for preset in presets where preset.url.caseInsensitiveCompare(primaryURL) != .orderedSame {
            ranked.append(preset.url)
        }
        return ranked
    }

    private func clearCompletedSharedRace(
        forKey contextKey: String,
        matching race: AutoRouteRace<ProbeHit>,
        presets: [AppNetwork.EsploraPreset],
        isDirect: Bool
    ) {
        if race.probeGeneration == expectedProbeGeneration(isDirect: isDirect) {
            let winners = race.resolvedWinners()
            let now = Date()
            if let fastest = winners.fastest {
                cacheVerifiedProbeClientIfNeeded(fastest)
                if cachedAutoRoutes[contextKey] == nil {
                    cachedAutoRoutes[contextKey] = (rankedURLs(preferring: fastest.preset.url, in: presets), now)
                }
            }
            if let ht = winners.highThroughput {
                cacheVerifiedProbeClientIfNeeded(ht)
                if cachedAutoHighThroughputRoutes[contextKey] == nil {
                    cachedAutoHighThroughputRoutes[contextKey] = (rankedURLs(preferring: ht.preset.url, in: presets), now)
                }
            }
        }
        if inflightSharedRaces[contextKey] === race {
            inflightSharedRaces.removeValue(forKey: contextKey)
        }
    }

    /// Stores a verified probe client and its matching `electrumPopulatedState` atomically,
    /// without ever overwriting cache metadata if another client is already stored under `hit.cacheKey`.
    private func cacheVerifiedProbeClientIfNeeded(_ hit: ProbeHit) {
        if case .electrum = hit.client {
            serverCapabilityByURL[hit.preset.url.lowercased()] = hit.capability
        }
        verifiedServerKeys.insert(hit.cacheKey)
        guard cachedChainClients[hit.cacheKey] == nil else {
            return
        }
        storeCachedClient(hit.client, forKey: hit.cacheKey)
        if case .electrum = hit.client,
           let populatedGeneration = hit.populatedWalletGeneration,
           let populatedMutation = hit.populatedWalletMutationVersion,
           populatedGeneration == walletGeneration
        {
            electrumPopulatedState[hit.cacheKey] = (populatedGeneration, populatedMutation)
        }
    }

    private func recordVerifiedProbeHit(
        _ hit: ProbeHit,
        isFirstElectrum: Bool,
        isFirstHighThroughput: Bool,
        network: AppNetwork,
        contextKey: String,
        isDirect: Bool,
        presets: [AppNetwork.EsploraPreset],
        probeGeneration: UInt64
    ) {
        guard probeGeneration == expectedProbeGeneration(isDirect: isDirect) else { return }
        cacheVerifiedProbeClientIfNeeded(hit)

        let now = Date()
        if isFirstElectrum {
            cachedAutoRoutes[contextKey] = (rankedURLs(preferring: hit.preset.url, in: presets), now)
        }
        if isFirstHighThroughput {
            cachedAutoHighThroughputRoutes[contextKey] = (rankedURLs(preferring: hit.preset.url, in: presets), now)
        }
        if (isDirect && (isFirstElectrum || isFirstHighThroughput)) || (!isDirect && isFirstHighThroughput) {
            if let merged = PersistedAutoRouteHint.merged(
                existing: persistedRouteHintsByNetwork[network],
                fastestElectrumURL: (isDirect && isFirstElectrum) ? hit.preset.url : nil,
                fastestHighThroughputURL: isFirstHighThroughput ? hit.preset.url : nil,
                now: now
            ) {
                persistedRouteHintsByNetwork[network] = merged
            }
        }
    }

    private func startSharedAutoRouteRace(
        configuration: ServerConfiguration,
        presets: [AppNetwork.EsploraPreset],
        contextKey: String,
        preferHighThroughputHint: Bool,
        probeGeneration: UInt64
    ) -> AutoRouteRace<ProbeHit> {
        let network = configuration.network
        let torProxy = configuration.torProxy
        let queue = raceTimerQueue
        let pool = networkIOPool
        let isDirect = !torProxy.isEnabled

        // Order presets with any persisted fresh hint first (for both direct and Tor races) so
        // the known-fastest peer is dispatched first. `presets` are already filtered by transport.
        let orderedPresets: [AppNetwork.EsploraPreset] = {
            guard let hint = persistedRouteHintsByNetwork[network],
                  hint.isFresh(),
                  let hintedURL = hint.preferredURL(preferHighThroughput: !isDirect || preferHighThroughputHint),
                  let idx = presets.firstIndex(where: { $0.url.caseInsensitiveCompare(hintedURL) == .orderedSame }),
                  idx > 0
            else {
                return presets
            }
            var reordered = presets
            let preferred = reordered.remove(at: idx)
            reordered.insert(preferred, at: 0)
            return reordered
        }()

        let allElectrumPresets = orderedPresets.filter { $0.transport == .electrum }
        // Prioritize non-rate-limited Electrum servers and cap concurrent probes (4 on direct TLS,
        // 3 over Tor) so `networkIOPool` (8 lanes) always keeps >=4 lanes free for the 350ms
        // Esplora HTTPS fallback probes and the winning Wave-0 sync.
        let prioritizedElectrum = allElectrumPresets.sorted { lhs, rhs in
            let lCap = serverCapabilityByURL[lhs.url.lowercased()]
            let rCap = serverCapabilityByURL[rhs.url.lowercased()]
            let lPenalty = (lCap == .rateLimited) ? 1 : 0
            let rPenalty = (rCap == .rateLimited) ? 1 : 0
            return lPenalty < rPenalty
        }
        let electrumPresets = Array(prioritizedElectrum.prefix(isDirect ? 4 : 3))
        let esploraPresets = orderedPresets.filter { $0.transport == .esplora }
        let race = AutoRouteRace<ProbeHit>(
            electrumPresets: electrumPresets.count,
            esploraPresets: esploraPresets.count,
            probeGeneration: probeGeneration,
            onBothResolved: { [weak self] completedRace in
                Task { [weak self] in
                    await self?.clearCompletedSharedRace(
                        forKey: contextKey,
                        matching: completedRace,
                        presets: orderedPresets,
                        isDirect: isDirect
                    )
                }
            }
        )
        inflightSharedRaces[contextKey] = race

        let expectedGenesis = network.genesisBlockHash
        let timeoutSeconds = SyncOptimizationPolicy.autoRouteProbeTimeoutSeconds(torEnabled: torProxy.isEnabled)
        let hardDeadlineSeconds = SyncOptimizationPolicy.autoRouteHardDeadlineSeconds(torEnabled: torProxy.isEnabled)
        queue.asyncAfter(deadline: .now() + .seconds(hardDeadlineSeconds)) {
            race.forceTimeout()
        }

        let launchEsploraProbes: @Sendable () -> Void = {
            for preset in esploraPresets {
                pool.enqueue {
                    let proxy = torProxy.proxyEndpointString(for: .esplora)
                    if torProxy.isEnabled && proxy == nil {
                        race.recordFailure(transport: .esplora)
                        return
                    }
                    let start = Date()
                    do {
                        let c = EsploraClient(
                            url: preset.url,
                            proxy: proxy,
                            timeout: timeoutSeconds
                        )
                        let genesis = try c.getBlockHash(blockHeight: 0).description.lowercased()
                        guard genesis == expectedGenesis else {
                            race.recordFailure(transport: .esplora)
                            return
                        }
                        let latencyMs = max(1, Int((Date().timeIntervalSince(start) * 1000).rounded()))
                        let cacheKey = "\(network.rawValue)|\(preset.url)|\(proxy ?? "direct")"
                        let hit = ProbeHit(
                            preset: preset,
                            client: .esplora(c),
                            cacheKey: cacheKey,
                            capability: .unknown,
                            latencyMs: latencyMs,
                            populatedWalletGeneration: nil,
                            populatedWalletMutationVersion: nil
                        )
                        _ = race.recordSuccess(hit, graceQueue: queue)
                    } catch {
                        race.recordFailure(transport: .esplora)
                    }
                }
            }
        }

        if electrumPresets.isEmpty {
            if race.claimEsploraFallbackLaunch() {
                launchEsploraProbes()
            }
            return race
        }

        // Launch Electrum TLS probes immediately; defer Esplora HTTPS probes until either all
        // Electrum peers fail early or the brief head-start window expires with no Electrum winner.
        if !esploraPresets.isEmpty {
            let delayMs = SyncOptimizationPolicy.esploraFallbackProbeDelayMilliseconds(torEnabled: torProxy.isEnabled)
            queue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
                if race.claimEsploraFallbackLaunch() {
                    launchEsploraProbes()
                }
            }
        }

        for preset in electrumPresets {
            pool.enqueue { [weak self] in
                let proxy = torProxy.proxyEndpointString(for: .electrum)
                if torProxy.isEnabled && proxy == nil {
                    if race.recordFailure(transport: .electrum) {
                        launchEsploraProbes()
                    }
                    return
                }
                let start = Date()
                do {
                    let c = try ElectrumClient(
                        url: preset.url,
                        socks5: proxy,
                        timeout: UInt8(min(timeoutSeconds, 255)),
                        retry: 0,
                        validateDomain: true
                    )
                    let features = try c.serverFeatures()
                    let genesis = features.genesisHash.description.lowercased()
                    guard genesis == expectedGenesis else {
                        if race.recordFailure(transport: .electrum) {
                            launchEsploraProbes()
                        }
                        return
                    }
                    let capability = ElectrumServerCapability.classify(serverVersion: features.serverVersion)
                    // Defer `populateTxCache`/`populateAnchorCache` until the winning client is
                    // actually used by sync, avoiding N× redundant FFI work on losing probes.
                    let latencyMs = max(1, Int((Date().timeIntervalSince(start) * 1000).rounded()))
                    let cacheKey = "\(network.rawValue)|\(preset.url)|\(proxy ?? "direct")"
                    let hit = ProbeHit(
                        preset: preset,
                        client: .electrum(c),
                        cacheKey: cacheKey,
                        capability: capability,
                        latencyMs: latencyMs,
                        populatedWalletGeneration: nil,
                        populatedWalletMutationVersion: nil
                    )
                    let outcome = race.recordSuccess(hit, graceQueue: queue)
                    Task { [weak self] in
                        await self?.recordVerifiedProbeHit(
                            hit,
                            isFirstElectrum: outcome.isFirstElectrum,
                            isFirstHighThroughput: outcome.isFirstHighThroughput,
                            network: network,
                            contextKey: contextKey,
                            isDirect: isDirect,
                            presets: orderedPresets,
                            probeGeneration: probeGeneration
                        )
                    }
                } catch {
                    if race.recordFailure(transport: .electrum) {
                        launchEsploraProbes()
                    }
                }
            }
        }

        return race
    }

    private func configurationWithURL(_ url: String, base: ServerConfiguration) -> ServerConfiguration {
        var copy = base
        copy.esploraURLByNetwork[base.network] = url
        return copy
    }

    private func resolveWorkingChainClient(
        for configuration: ServerConfiguration,
        forceFresh: Bool = false,
        cacheFreshClient: Bool = true
    ) async throws -> (client: ChainClient, cacheKey: String, checkedOutHandle: CheckedOutClientHandle?, configuration: ServerConfiguration) {
        let allCandidates = try await resolveCandidateServerURLs(for: configuration)
        let candidates = configuration.torProxy.isEnabled ? Array(allCandidates.prefix(2)) : allCandidates
        var lastError: Error?
        for (index, url) in candidates.enumerated() {
            let attemptConfig = configurationWithURL(url, base: configuration)
            do {
                let (client, key, _, checkedOutHandle) = try await makeChainClient(
                    configuration: attemptConfig,
                    verifyNetworkImmediately: true,
                    forceFresh: forceFresh,
                    checkoutForExclusiveUse: cacheFreshClient,
                    cacheFreshClient: cacheFreshClient
                )
                return (client, key, checkedOutHandle, attemptConfig)
            } catch let engineError as WalletEngineError where {
                if case .wrongServerNetwork = engineError { return true }
                return false
            }() {
                throw engineError
            } catch let torError as TorTransportError {
                throw torError
            } catch let validationError as ServerConfiguration.ValidationError {
                throw validationError
            } catch {
                lastError = error
            }
            if index == 0 && configuration.isAutomaticServer() {
                let contextKey = autoRouteContextKey(for: configuration)
                cachedAutoRoutes.removeValue(forKey: contextKey)
                cachedAutoHighThroughputRoutes.removeValue(forKey: contextKey)
            }
        }
        if let engineError = lastError as? WalletEngineError {
            throw engineError
        }
        throw WalletEngineError.esploraFailure(SecretRedactor.redact(lastError?.localizedDescription ?? "Unable to reach server."))
    }

    /// Returns `true` when an Electrum/Esplora broadcast error reflects an explicit Bitcoin node
    /// mempool or consensus policy rejection (where failing over to another server cannot succeed
    /// and would only expose the transaction unnecessarily).
    private static func isLikelyMempoolPolicyRejection(_ error: Error) -> Bool {
        let lower = error.localizedDescription.lowercased()
        let policyMarkers = [
            "txn-mempool-conflict",
            "bad-txns-",
            "min relay fee not met",
            "mempool min fee not met",
            "insufficient fee",
            "too-long-mempool-chain",
            "missing inputs",
            "inputs-missingorspent",
            "mandatory-script-verify-flag",
            "non-mandatory-script-verify-flag",
            "already in block chain",
            "transaction already in block chain",
            "already known",
            "replacement-adds-unconfirmed",
            "dust",
            "non-final",
            "tx-size",
            "oversized",
        ]
        return policyMarkers.contains { lower.contains($0) }
    }

    private func broadcastSignedTransaction(
        _ transaction: Transaction,
        initialClient: ChainClient,
        initialKey: String?,
        configuration: ServerConfiguration,
        originalConfiguration: ServerConfiguration
    ) async throws {
        do {
            try await broadcastOnce(transaction, using: initialClient, network: configuration.network)
            return
        } catch is CancellationError {
            if let initialKey {
                evictCachedClient(forKey: initialKey)
            }
            throw CancellationError()
        } catch {
            if let initialKey {
                evictCachedClient(forKey: initialKey)
            }
            if error is TorTransportError
                || error is ServerConfiguration.ValidationError
                || Self.isLikelyMempoolPolicyRejection(error)
            {
                throw error
            }
            if case WalletEngineError.wrongServerNetwork = error {
                throw error
            }

            let initialURL = configuration.activeEsploraURL
            if originalConfiguration.isAutomaticServer() {
                let contextKey = autoRouteContextKey(for: originalConfiguration)
                cachedAutoRoutes.removeValue(forKey: contextKey)
                cachedAutoHighThroughputRoutes.removeValue(forKey: contextKey)
            }

            // Fail over to remaining verified candidate presets (capped to 2 total servers over Tor,
            // matching `sync`), or retry once with a fresh connection on single-server configs.
            let allCandidates = (try? await resolveCandidateServerURLs(for: originalConfiguration)) ?? []
            let boundedCandidates = originalConfiguration.torProxy.isEnabled
                ? Array(allCandidates.prefix(2))
                : allCandidates
            let fallbackURLs = boundedCandidates.filter {
                $0.caseInsensitiveCompare(initialURL) != .orderedSame
            }

            if fallbackURLs.isEmpty {
                let (freshClient, _, _, _) = try await makeChainClient(
                    configuration: configuration,
                    verifyNetworkImmediately: true,
                    forceFresh: true,
                    checkoutForExclusiveUse: false,
                    cacheFreshClient: false
                )
                try await broadcastOnce(transaction, using: freshClient, network: configuration.network)
                return
            }

            var lastError: Error = error
            for candidateURL in fallbackURLs {
                try Task.checkCancellation()
                let attemptConfig = configurationWithURL(candidateURL, base: originalConfiguration)
                do {
                    let (freshClient, _, _, _) = try await makeChainClient(
                        configuration: attemptConfig,
                        verifyNetworkImmediately: true,
                        forceFresh: true,
                        checkoutForExclusiveUse: false,
                        cacheFreshClient: false
                    )
                    try await broadcastOnce(transaction, using: freshClient, network: attemptConfig.network)
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch let torError as TorTransportError {
                    throw torError
                } catch let validationError as ServerConfiguration.ValidationError {
                    throw validationError
                } catch let engineError as WalletEngineError where {
                    if case .wrongServerNetwork = engineError { return true }
                    return false
                }() {
                    throw engineError
                } catch {
                    if Self.isLikelyMempoolPolicyRejection(error) {
                        throw error
                    }
                    lastError = error
                }
            }
            throw lastError
        }
    }

    private func broadcastOnce(
        _ transaction: Transaction,
        using client: ChainClient,
        network: AppNetwork
    ) async throws {
        switch client {
        case .electrum(let electrum):
            _ = try await runBlockingNetworkIO {
                try electrum.transactionBroadcast(tx: transaction)
            }
            logger.info("Broadcast transaction via Electrum on \(network.rawValue, privacy: .public)")
        case .esplora(let esplora):
            try await runBlockingNetworkIO {
                try esplora.broadcast(transaction: transaction)
            }
            logger.info("Broadcast transaction via Esplora on \(network.rawValue, privacy: .public)")
        }
    }

    private func makeChainClient(
        configuration: ServerConfiguration,
        verifyNetworkImmediately: Bool,
        forceFresh: Bool = false,
        checkoutForExclusiveUse: Bool = true,
        cacheFreshClient: Bool = true
    ) async throws -> (client: ChainClient, cacheKey: String, wasCached: Bool, checkedOutHandle: CheckedOutClientHandle?) {
        let validatedURL = try ServerConfiguration.validateEsploraURL(
            configuration.activeEsploraURL,
            torEnabled: configuration.torProxy.isEnabled
        )

        let transport = ServerConfiguration.transport(for: validatedURL)
        let proxy = configuration.torProxy.proxyEndpointString(for: transport)
        if configuration.torProxy.isEnabled {
            // Fail closed: never build a direct (clearnet) client while Tor mode is on.
            guard proxy != nil else {
                throw TorTransportError.invalidConfiguration(
                    "Built-in Tor isn't ready yet."
                )
            }
        }

        let cacheKey = "\(configuration.network.rawValue)|\(validatedURL)|\(proxy ?? "direct")"
        if !forceFresh, let cached = cachedChainClients[cacheKey] {
            if case .electrum = cached,
               !isClientInUse(cacheKey),
               SyncOptimizationPolicy.shouldEvictIdleElectrumSocket(lastUsedAt: clientLastUsedAt[cacheKey])
            {
                evictCachedClient(forKey: cacheKey)
            }
        }

        let client: ChainClient
        let wasCached: Bool
        var checkedOutHandle: CheckedOutClientHandle? = nil

        // Skip TorProxyPreflight when reusing an already-cached live client that is not in use.
        if !forceFresh,
           let cached = cachedChainClients[cacheKey],
           !( { if case .electrum = cached { return isClientInUse(cacheKey) } else { return false } }() )
        {
            client = cached
            wasCached = true
            if checkoutForExclusiveUse, case .electrum = cached {
                checkedOutHandle = checkOutClient(forKey: cacheKey)
            }
        } else {
            wasCached = false
            if configuration.torProxy.isEnabled {
                try await TorProxyPreflight.verifyReachable(
                    settings: configuration.torProxy,
                    transport: transport
                )
            }

            var populatedElectrumState: (generation: UInt64, mutationVersion: UInt64)?
            switch transport {
            case .electrum:
                let hadOpenWallet = (wallet != nil)
                let populatedWalletGeneration = walletGeneration
                let populatedMutationVersion = walletMutationVersion
                let cacheData: (txs: [Transaction], anchors: [TxAnchor]) = cacheFreshClient
                    ? Self.electrumCacheData(from: wallet)
                    : (txs: [], anchors: [])
                let existingTxs = cacheData.txs
                let existingAnchors = cacheData.anchors
                let electrumTimeout: UInt8 = configuration.torProxy.isEnabled ? 15 : 12
                let electrumRetry: UInt8 = configuration.torProxy.isEnabled ? 0 : 1
                let electrum: ElectrumClient
                do {
                    electrum = try await runBlockingNetworkIO {
                        let c = try ElectrumClient(
                            url: validatedURL,
                            socks5: proxy,
                            timeout: electrumTimeout,
                            retry: electrumRetry,
                            validateDomain: true
                        )
                        if !existingTxs.isEmpty {
                            c.populateTxCache(txs: existingTxs)
                        }
                        if !existingAnchors.isEmpty {
                            c.populateAnchorCache(anchors: existingAnchors)
                        }
                        return c
                    }
                } catch {
                    throw WalletEngineError.esploraFailure(SecretRedactor.redact(error.localizedDescription))
                }
                client = .electrum(electrum)
                if cacheFreshClient && hadOpenWallet && populatedWalletGeneration == walletGeneration {
                    populatedElectrumState = (populatedWalletGeneration, populatedMutationVersion)
                }
            case .esplora:
                let esploraTimeout: UInt64 = configuration.torProxy.isEnabled ? 20 : 15
                client = .esplora(
                    EsploraClient(
                        url: validatedURL,
                        proxy: proxy,
                        timeout: esploraTimeout
                    )
                )
            }
            // Only store into `cachedChainClients` when caller allows caching and no concurrent
            // caller currently owns `cacheKey` (never evict or share an in-use ElectrumClient).
            if cacheFreshClient && !isClientInUse(cacheKey) {
                storeCachedClient(client, forKey: cacheKey)
                if let populatedElectrumState {
                    electrumPopulatedState[cacheKey] = populatedElectrumState
                }
                if checkoutForExclusiveUse, case .electrum = client {
                    checkedOutHandle = checkOutClient(forKey: cacheKey)
                }
            }
        }

        if verifyNetworkImmediately {
            do {
                try await verifyServerNetwork(
                    client: client,
                    network: configuration.network,
                    url: validatedURL,
                    cacheKey: cacheKey
                )
            } catch {
                if let handleToEvict = checkedOutHandle {
                    evictCheckedOutClient(handleToEvict)
                } else if cacheFreshClient && !isClientInUse(cacheKey) {
                    evictCachedClient(forKey: cacheKey)
                }
                throw error
            }
        }
        return (client, cacheKey, wasCached, checkedOutHandle)
    }

    /// Confirms the server is on the expected chain by comparing its genesis block hash.
    ///
    /// Testnet and mainnet addresses share the same scripts, so a server URL pointing at the wrong
    /// chain would otherwise show that chain's coins under a "test coins" label and broadcast to it.
    private func serverCapability(for configuration: ServerConfiguration) -> ElectrumServerCapability {
        if let validatedURL = try? ServerConfiguration.validateEsploraURL(
            configuration.activeEsploraURL,
            torEnabled: configuration.torProxy.isEnabled
        ), let capability = serverCapabilityByURL[validatedURL.lowercased()] {
            return capability
        }
        let normalized = configuration.activeEsploraURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return serverCapabilityByURL[normalized] ?? .unknown
    }

    /// Fetches the current chain tip block height from an independent built-in preset server
    /// (verifying genesis block 0 and respecting `torProxy` fail-closed) to corroborate Travel Lock
    /// expiry when the active server is custom or loopback.
    func fetchCorroboratingPresetTipHeight(
        for network: AppNetwork,
        torProxy: TorProxySettings
    ) async throws -> UInt32 {
        let presets = Array(network.esploraPresets.prefix(3))
        var lastError: Error?
        for preset in presets {
            try Task.checkCancellation()
            let config = ServerConfiguration(
                network: network,
                esploraURLByNetwork: [network: preset.url],
                torProxy: torProxy
            )
            do {
                let (client, _, _, _) = try await makeChainClient(
                    configuration: config,
                    verifyNetworkImmediately: true,
                    forceFresh: true,
                    checkoutForExclusiveUse: false,
                    cacheFreshClient: false
                )
                let height: UInt32 = try await runBlockingNetworkIO {
                    switch client {
                    case .electrum(let electrum):
                        let notification = try electrum.blockHeadersSubscribe()
                        return UInt32(clamping: notification.height)
                    case .esplora(let esplora):
                        return try esplora.getHeight()
                    }
                }
                if height > 0 {
                    return height
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let torError as TorTransportError {
                throw torError
            } catch {
                lastError = error
            }
        }
        let detail = lastError.map { SecretRedactor.redact($0.localizedDescription) }
            ?? "Unable to corroborate block height from an independent server."
        throw WalletEngineError.esploraFailure(detail)
    }

    private func verifyServerNetwork(
        client: ChainClient,
        network: AppNetwork,
        url: String,
        cacheKey: String
    ) async throws {
        if verifiedServerKeys.contains(cacheKey) { return }
        let genesis: String
        do {
            switch client {
            case .electrum(let electrum):
                let features = try await runBlockingNetworkIO {
                    try electrum.serverFeatures()
                }
                genesis = features.genesisHash.description
                serverCapabilityByURL[url.lowercased()] = ElectrumServerCapability.classify(
                    serverVersion: features.serverVersion
                )
            case .esplora(let esplora):
                genesis = try await runBlockingNetworkIO {
                    try esplora.getBlockHash(blockHeight: 0).description
                }
            }
        } catch {
            throw WalletEngineError.esploraFailure(SecretRedactor.redact(error.localizedDescription))
        }
        let normalized = genesis.lowercased()
        guard normalized == network.genesisBlockHash else {
            logger.error("Server genesis mismatch for \(network.rawValue, privacy: .public)")
            throw WalletEngineError.wrongServerNetwork(
                expected: network,
                serverIsMainnet: normalized == AppNetwork.mainnetGenesisBlockHash
            )
        }
        verifiedServerKeys.insert(cacheKey)
    }

    /// Ensures at least one revealed external (receive) address is unused BEFORE `sync()` calls
    /// `wallet.persist(persister:)`, collapsing what used to be two SQLite fsyncs into one.
    private func ensureUnusedReceiveAddressRevealed(on activeWallet: Wallet) {
        let nextExt = activeWallet.nextDerivationIndex(keychain: .external)
        if !isSingleKeyWallet, nextExt > 0 {
            let latestIdx = nextExt - 1
            let latestIsUsed = activeWallet.listOutput().contains {
                $0.keychain == .external && $0.derivationIndex == latestIdx
            }
            if !latestIsUsed {
                return
            }
        }
        if activeWallet.listUnusedAddresses(keychain: .external).isEmpty {
            _ = activeWallet.nextUnusedAddress(keychain: .external)
        }
    }

    private func makeSnapshot(
        includeAddresses: Bool = true,
        cacheConfirmedTransactions: Bool = true,
        isPartial: Bool = false,
        includeUnusedReceiveAddresses: Bool = false,
        preloadedCanonicalTxs: [CanonicalTx]? = nil,
        didRecoverCorruptCache: Bool = false
    ) throws -> WalletSnapshot {
        guard let wallet, let persister else { throw WalletEngineError.walletNotLoaded }

        let bdkBalance = wallet.balance()
        let checkpointHeight = wallet.latestCheckpoint().height
        let chainTipHeight: UInt32? = checkpointHeight > 0 ? checkpointHeight : nil
        let canonicalTxs = preloadedCanonicalTxs ?? wallet.transactions()
        let utxos = makeUTXOItems(
            wallet: wallet,
            canonicalTxs: canonicalTxs,
            chainTipHeight: chainTipHeight
        )
        // Align `WalletBalanceSummary` trusted/untrusted pending split with our conservative
        // ancestor-walk UTXO classification so HomeView, SendView, and CoinSelectionSheet agree
        // on single-key wallets and transitive untrusted change.
        var classifiedTrustedPending: UInt64 = 0
        var classifiedUntrustedPending: UInt64 = 0
        for utxo in utxos {
            if utxo.isTrustedPending {
                let (next, overflow) = classifiedTrustedPending.addingReportingOverflow(utxo.amount.satoshis)
                classifiedTrustedPending = overflow ? UInt64.max : next
            } else if utxo.isUntrustedPending {
                let (next, overflow) = classifiedUntrustedPending.addingReportingOverflow(utxo.amount.satoshis)
                classifiedUntrustedPending = overflow ? UInt64.max : next
            }
        }
        let balance = WalletBalanceSummary(
            confirmed: BitcoinAmount(satoshis: bdkBalance.confirmed.toSat()),
            trustedPending: BitcoinAmount(satoshis: classifiedTrustedPending),
            untrustedPending: BitcoinAmount(satoshis: classifiedUntrustedPending),
            immature: BitcoinAmount(satoshis: bdkBalance.immature.toSat()),
            spendable: BitcoinAmount(satoshis: bdkBalance.confirmed.toSat()),
            total: BitcoinAmount(satoshis: bdkBalance.total.toSat())
        )

        // Prefer the latest revealed unused address so tapping "New Address" stays pinned
        // across background syncs instead of snapping back to an earlier skipped index.
        // During partial mid-scan snapshots, NEVER reveal or persist a new receive address.
        // Avoid calling `wallet.listUnusedAddresses` (which runs secp256k1 derivation for every
        // unused address across UniFFI) whenever `includeUnusedReceiveAddresses == false` and the
        // latest revealed external index is unused.
        let nextExternal = wallet.nextDerivationIndex(keychain: .external)
        let nextInternal = wallet.nextDerivationIndex(keychain: .internal)
        var unusedReceiveAddresses: Set<String> = []
        let currentReceiveAddress: String
        let currentReceiveIndex: UInt32

        if !includeUnusedReceiveAddresses, !isSingleKeyWallet, nextExternal > 0 {
            let latestIdx = nextExternal - 1
            let latestIsUsed = wallet.listOutput().contains {
                $0.keychain == .external && $0.derivationIndex == latestIdx
            }
            if !latestIsUsed {
                currentReceiveIndex = latestIdx
                currentReceiveAddress = cachedAddress(wallet: wallet, keychain: .external, index: latestIdx)
            } else {
                let unusedExternal = wallet.listUnusedAddresses(keychain: .external)
                if let latestUnused = unusedExternal.last {
                    currentReceiveIndex = latestUnused.index
                    currentReceiveAddress = latestUnused.address.description
                    addressCache[.external, default: [:]][latestUnused.index] = currentReceiveAddress
                } else if isPartial {
                    currentReceiveIndex = nextExternal
                    currentReceiveAddress = cachedAddress(wallet: wallet, keychain: .external, index: nextExternal)
                } else {
                    let revealed = wallet.nextUnusedAddress(keychain: .external)
                    currentReceiveIndex = revealed.index
                    currentReceiveAddress = revealed.address.description
                    addressCache[.external, default: [:]][revealed.index] = currentReceiveAddress
                    let didPersist = try wallet.persist(persister: persister)
                    if didPersist, let activeDatabasePath {
                        applyFileProtection(atSQLitePath: activeDatabasePath)
                    }
                }
            }
        } else {
            let unusedExternal = wallet.listUnusedAddresses(keychain: .external)
            if includeUnusedReceiveAddresses {
                unusedReceiveAddresses = Set(unusedExternal.map { info in
                    let addr = info.address.description
                    addressCache[.external, default: [:]][info.index] = addr
                    return addr
                })
            }
            if let latestUnused = unusedExternal.last {
                currentReceiveIndex = latestUnused.index
                currentReceiveAddress = latestUnused.address.description
                addressCache[.external, default: [:]][latestUnused.index] = currentReceiveAddress
            } else if isPartial {
                currentReceiveIndex = nextExternal
                currentReceiveAddress = cachedAddress(wallet: wallet, keychain: .external, index: nextExternal)
            } else {
                let revealed = wallet.nextUnusedAddress(keychain: .external)
                currentReceiveIndex = revealed.index
                currentReceiveAddress = revealed.address.description
                addressCache[.external, default: [:]][revealed.index] = currentReceiveAddress
                if includeUnusedReceiveAddresses {
                    unusedReceiveAddresses.insert(currentReceiveAddress)
                }
                let didPersist = try wallet.persist(persister: persister)
                if didPersist, let activeDatabasePath {
                    applyFileProtection(atSQLitePath: activeDatabasePath)
                }
            }
        }
        let revealedScriptCount = Int(
            clamping: UInt64(wallet.nextDerivationIndex(keychain: .external)) + UInt64(nextInternal)
        )
        let firstAddress = cachedAddress(wallet: wallet, keychain: .external, index: 0)

        let items: [WalletTransactionItem] = canonicalTxs.compactMap { canonical in
            let txidObj = canonical.transaction.computeTxid()
            let txidString = txidObj.description

            if cacheConfirmedTransactions, case .confirmed(let blockTime, _) = canonical.chainPosition {
                let key = ConfirmedTxCacheKey(
                    txid: txidString,
                    height: blockTime.blockId.height,
                    blockHash: blockTime.blockId.hash.description
                )
                if let cached = confirmedTxCache[key] {
                    let confirmations = WalletTransactionItem.confirmationCount(
                        isConfirmed: true,
                        confirmationHeight: blockTime.blockId.height,
                        chainTipHeight: chainTipHeight
                    )
                    return cached.withConfirmations(confirmations)
                }
            }

            guard let details = wallet.txDetails(txid: txidObj) else { return nil }

            let isConfirmed: Bool
            let height: UInt32?
            let blockHash: String?
            let timestamp: Date?

            switch details.chainPosition {
            case .confirmed(let confirmationBlockTime, _):
                isConfirmed = true
                height = confirmationBlockTime.blockId.height
                blockHash = confirmationBlockTime.blockId.hash.description
                timestamp = Date(timeIntervalSince1970: TimeInterval(confirmationBlockTime.confirmationTime))
            case .unconfirmed(let seenAt):
                isConfirmed = false
                height = nil
                blockHash = nil
                timestamp = seenAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            }

            let confirmations = WalletTransactionItem.confirmationCount(
                isConfirmed: isConfirmed,
                confirmationHeight: height,
                chainTipHeight: chainTipHeight
            )

            let targetBDKNetwork = bdkNetwork(for: activeNetwork)
            var receivedAddresses: [String] = []
            var seenReceived: Set<String> = []
            var externalOutputAddresses: [String] = []
            var seenExternal: Set<String> = []
            for txout in details.tx.output() {
                if isSingleKeyWallet {
                    if wallet.isMine(script: txout.scriptPubkey) {
                        if seenReceived.insert(firstAddress).inserted {
                            receivedAddresses.append(firstAddress)
                        }
                    } else if let extAddr = try? Address.fromScript(script: txout.scriptPubkey, network: targetBDKNetwork).description {
                        if seenExternal.insert(extAddr).inserted {
                            externalOutputAddresses.append(extAddr)
                        }
                    }
                } else if let deriv = wallet.derivationOfSpk(spk: txout.scriptPubkey) {
                    if deriv.keychain == .external {
                        let addr = cachedAddress(wallet: wallet, keychain: .external, index: deriv.index)
                        if seenReceived.insert(addr).inserted {
                            receivedAddresses.append(addr)
                        }
                    }
                } else if let extAddr = try? Address.fromScript(script: txout.scriptPubkey, network: targetBDKNetwork).description {
                    if seenExternal.insert(extAddr).inserted {
                        externalOutputAddresses.append(extAddr)
                    }
                }
            }

            let item = WalletTransactionItem(
                txid: details.txid.description,
                sentSatoshis: details.sent.toSat(),
                receivedSatoshis: details.received.toSat(),
                balanceDelta: details.balanceDelta,
                feeSatoshis: details.fee?.toSat(),
                feeRateSatPerVb: details.feeRate?.toSatPerVbCeil(),
                vsize: details.tx.vsize(),
                isConfirmed: isConfirmed,
                confirmationHeight: height,
                confirmations: confirmations,
                timestamp: timestamp,
                receivedAddresses: receivedAddresses,
                externalOutputAddresses: externalOutputAddresses
            )
            if cacheConfirmedTransactions, isConfirmed, let height, let blockHash {
                confirmedTxCache[ConfirmedTxCacheKey(txid: item.txid, height: height, blockHash: blockHash)] = item
            }
            return item
        }
        .sorted { lhs, rhs in
            // Unconfirmed transactions first, then highest block height (most recent), then timestamp, then deterministic txid.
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

        let addresses = includeAddresses
            ? makeAddressItems(wallet: wallet, canonicalTxs: canonicalTxs)
            : nil

        return WalletSnapshot(
            network: activeNetwork,
            balance: balance,
            currentReceiveAddress: currentReceiveAddress,
            currentReceiveIndex: currentReceiveIndex,
            firstReceiveAddress: firstAddress,
            unusedReceiveAddresses: unusedReceiveAddresses,
            transactions: items,
            utxos: utxos,
            addresses: addresses,
            chainTipHeight: chainTipHeight,
            lastSyncedAt: isPartial ? nil : lastSyncedAt,
            revealedScriptCount: revealedScriptCount,
            hasUnindexedLocalBroadcasts: !recentlyBroadcastTxs.isEmpty,
            didRecoverCorruptCache: didRecoverCorruptCache
        )
    }

    private struct LiveUTXOContext {
        let utxos: [WalletUTXO]
        let statesByOutpoint: [UTXOOutpoint: SendInputVerifier.LiveUTXOState]
        let bdkOutpointsByKey: [UTXOOutpoint: OutPoint]
        let immatureOutpoints: [OutPoint]
        let untrustedPendingOutpoints: [OutPoint]
        let frozenBDKOutpoints: [OutPoint]
        let confirmedSats: UInt64
        let unconfirmedSats: UInt64
    }

    private func makeLiveUTXOContext(
        wallet: Wallet,
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) -> LiveUTXOContext {
        let checkpointHeight = wallet.latestCheckpoint().height
        let chainTipHeight: UInt32? = checkpointHeight > 0 ? checkpointHeight : nil
        let canonicalTxs = wallet.transactions()
        let unspent = wallet.listUnspent()

        var bdkOutpointsByKey: [UTXOOutpoint: OutPoint] = Dictionary(minimumCapacity: unspent.count)
        for output in unspent {
            let key = UTXOOutpoint(txid: output.outpoint.txid.description, vout: output.outpoint.vout)
            bdkOutpointsByKey[key] = output.outpoint
        }

        let utxos = makeUTXOItems(
            wallet: wallet,
            canonicalTxs: canonicalTxs,
            chainTipHeight: chainTipHeight,
            preloadedUnspent: unspent
        )

        var statesByOutpoint: [UTXOOutpoint: SendInputVerifier.LiveUTXOState] = Dictionary(minimumCapacity: utxos.count)
        var immatureOutpoints: [OutPoint] = []
        var untrustedPendingOutpoints: [OutPoint] = []
        var frozenBDKOutpoints: [OutPoint] = []
        var confirmedSats: UInt64 = 0
        var unconfirmedSats: UInt64 = 0
        var prevTxPresenceByTxid: [String: Bool] = [:]

        for utxo in utxos {
            guard let bdkOutpoint = bdkOutpointsByKey[utxo.outpoint] else { continue }
            let hasPrevTx: Bool
            if let cached = prevTxPresenceByTxid[utxo.outpoint.txid] {
                hasPrevTx = cached
            } else {
                let present = wallet.txDetails(txid: bdkOutpoint.txid) != nil
                prevTxPresenceByTxid[utxo.outpoint.txid] = present
                hasPrevTx = present
            }
            statesByOutpoint[utxo.outpoint] = SendInputVerifier.LiveUTXOState(
                utxo: utxo,
                hasPreviousTransaction: hasPrevTx
            )
            if frozenOutpoints.contains(utxo.outpoint) {
                frozenBDKOutpoints.append(bdkOutpoint)
                continue
            }
            if utxo.isImmature {
                immatureOutpoints.append(bdkOutpoint)
            } else if utxo.isConfirmed {
                let (next, overflow) = confirmedSats.addingReportingOverflow(utxo.amount.satoshis)
                confirmedSats = overflow ? UInt64.max : next
            } else {
                let (next, overflow) = unconfirmedSats.addingReportingOverflow(utxo.amount.satoshis)
                unconfirmedSats = overflow ? UInt64.max : next
                if utxo.isUntrustedPending {
                    untrustedPendingOutpoints.append(bdkOutpoint)
                }
            }
        }

        return LiveUTXOContext(
            utxos: utxos,
            statesByOutpoint: statesByOutpoint,
            bdkOutpointsByKey: bdkOutpointsByKey,
            immatureOutpoints: immatureOutpoints,
            untrustedPendingOutpoints: untrustedPendingOutpoints,
            frozenBDKOutpoints: frozenBDKOutpoints,
            confirmedSats: confirmedSats,
            unconfirmedSats: unconfirmedSats
        )
    }

    /// Builds sorted `WalletUTXO` items from `wallet.listUnspent()`, classifying unconfirmed outputs
    /// conservatively via a cycle-guarded ancestor walk so `.trustedPending` only applies when the
    /// parent tx and every unconfirmed ancestor are wallet-originated.
    private func makeUTXOItems(
        wallet: Wallet,
        canonicalTxs: [CanonicalTx],
        chainTipHeight: UInt32?,
        preloadedUnspent: [LocalOutput]? = nil
    ) -> [WalletUTXO] {
        let unspent = preloadedUnspent ?? wallet.listUnspent()
        guard !unspent.isEmpty else { return [] }

        var canonicalByTxid: [String: CanonicalTx] = Dictionary(minimumCapacity: canonicalTxs.count)
        for canonical in canonicalTxs {
            let txid = canonical.transaction.computeTxid().description.lowercased()
            canonicalByTxid[txid] = canonical
        }

        // Lazy-build the set of all wallet-owned outputs only when at least one UTXO is unconfirmed.
        let hasAnyUnconfirmed = unspent.contains {
            if case .unconfirmed = $0.chainPosition { return true }
            return false
        }
        var walletOwnedOutpoints: Set<UTXOOutpoint> = []
        if hasAnyUnconfirmed {
            for output in wallet.listOutput() {
                walletOwnedOutpoints.insert(
                    UTXOOutpoint(txid: output.outpoint.txid.description, vout: output.outpoint.vout)
                )
            }
        }

        var trustedTxMemo: [String: Bool] = [:]
        func isTrustedUnconfirmedOrigin(txid: String, visiting: inout Set<String>) -> Bool {
            if let cached = trustedTxMemo[txid] {
                return cached
            }
            guard visiting.insert(txid).inserted else {
                // Defensive cycle guard: never treat cyclic/malformed graph as trusted.
                return false
            }
            defer { visiting.remove(txid) }

            guard let canonical = canonicalByTxid[txid] else {
                trustedTxMemo[txid] = false
                return false
            }
            if case .confirmed = canonical.chainPosition {
                trustedTxMemo[txid] = true
                return true
            }
            let tx = canonical.transaction
            let inputs = tx.input()
            guard !inputs.isEmpty, !tx.isCoinbase() else {
                trustedTxMemo[txid] = false
                return false
            }
            for txin in inputs {
                let prev = UTXOOutpoint(txid: txin.previousOutput.txid.description, vout: txin.previousOutput.vout)
                guard walletOwnedOutpoints.contains(prev) else {
                    trustedTxMemo[txid] = false
                    return false
                }
                guard isTrustedUnconfirmedOrigin(txid: prev.txid, visiting: &visiting) else {
                    trustedTxMemo[txid] = false
                    return false
                }
            }
            trustedTxMemo[txid] = true
            return true
        }

        let accountPath = activeScriptType.accountDerivationPath(for: activeNetwork, account: activeAccountIndex)
        let watchOnlyConfig = activeWatchOnlyConfig
        var items: [WalletUTXO] = []
        items.reserveCapacity(unspent.count)

        for output in unspent {
            let outpoint = UTXOOutpoint(txid: output.outpoint.txid.description, vout: output.outpoint.vout)
            let parentTx = canonicalByTxid[outpoint.txid]?.transaction
            let isCoinbase = parentTx?.isCoinbase() ?? false

            let status: UTXOConfirmationStatus
            let confirmations: UInt32
            let blockHeight: UInt32?
            let timestamp: Date?

            switch output.chainPosition {
            case .confirmed(let blockTime, _):
                let height = blockTime.blockId.height
                let confCount = WalletTransactionItem.confirmationCount(
                    isConfirmed: true,
                    confirmationHeight: height,
                    chainTipHeight: chainTipHeight
                )
                confirmations = confCount
                blockHeight = height
                timestamp = Date(timeIntervalSince1970: TimeInterval(blockTime.confirmationTime))
                if isCoinbase && confCount < WalletUTXO.coinbaseMaturityConfirmations {
                    status = .immature(
                        confirmations: confCount,
                        requiredConfirmations: WalletUTXO.coinbaseMaturityConfirmations
                    )
                } else {
                    status = .confirmed(confirmations: confCount, blockHeight: height)
                }

            case .unconfirmed(let seenAt):
                confirmations = 0
                blockHeight = nil
                timestamp = seenAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
                if isCoinbase {
                    status = .immature(
                        confirmations: 0,
                        requiredConfirmations: WalletUTXO.coinbaseMaturityConfirmations
                    )
                } else {
                    var visiting: Set<String> = []
                    let trusted = isTrustedUnconfirmedOrigin(txid: outpoint.txid, visiting: &visiting)
                    status = trusted ? .trustedPending : .untrustedPending
                }
            }

            let chain: WalletAddressChain
            let derivIndex: UInt32
            let keychainForAddress: KeychainKind
            let derivationPath: String?
            if isSingleKeyWallet {
                chain = .receive
                derivIndex = 0
                keychainForAddress = .external
                derivationPath = nil
            } else {
                chain = (output.keychain == .external) ? .receive : .change
                derivIndex = output.derivationIndex
                keychainForAddress = output.keychain
                if let watchOnlyConfig {
                    derivationPath = watchOnlyConfig.addressDerivationPath(
                        for: activeNetwork,
                        chain: chain,
                        index: derivIndex
                    )
                } else {
                    derivationPath = WalletAddressItem.bip84DerivationPath(
                        accountPath: accountPath,
                        chain: chain,
                        index: derivIndex
                    )
                }
            }

            let address = cachedAddress(wallet: wallet, keychain: keychainForAddress, index: derivIndex)

            items.append(
                WalletUTXO(
                    outpoint: outpoint,
                    amount: BitcoinAmount(satoshis: output.txout.value.toSat()),
                    chain: chain,
                    derivationIndex: derivIndex,
                    address: address,
                    derivationPath: derivationPath,
                    confirmationStatus: status,
                    confirmations: confirmations,
                    blockHeight: blockHeight,
                    timestamp: timestamp,
                    isCoinbase: isCoinbase
                )
            )
        }

        return WalletUTXOSortOrder.sorted(items, by: .confirmedLargest)
    }

    private func makeAddressItems(wallet: Wallet, canonicalTxs: [CanonicalTx]) -> [WalletAddressItem] {
        struct OutpointKey: Hashable {
            let txid: String
            let vout: UInt32
        }
        struct AddressKey: Hashable {
            let chain: WalletAddressChain
            let index: UInt32
        }

        var outpointToAddress: [OutpointKey: AddressKey] = [:]
        var txidsByAddress: [AddressKey: Set<String>] = [:]
        var balanceByAddress: [AddressKey: UInt64] = [:]
        var totalReceivedByAddress: [AddressKey: UInt64] = [:]
        var utxoCountByAddress: [AddressKey: Int] = [:]

        for output in wallet.listOutput() {
            let key: AddressKey
            if isSingleKeyWallet {
                key = AddressKey(chain: .receive, index: 0)
            } else {
                let chain: WalletAddressChain = (output.keychain == .external) ? .receive : .change
                key = AddressKey(chain: chain, index: output.derivationIndex)
            }

            let outpointTxid = output.outpoint.txid.description
            let opKey = OutpointKey(txid: outpointTxid, vout: output.outpoint.vout)
            outpointToAddress[opKey] = key
            txidsByAddress[key, default: []].insert(outpointTxid)

            let valueSats = output.txout.value.toSat()
            let prevReceived = totalReceivedByAddress[key, default: 0]
            let (nextReceived, receivedOverflow) = prevReceived.addingReportingOverflow(valueSats)
            totalReceivedByAddress[key] = receivedOverflow ? UInt64.max : nextReceived
            if !output.isSpent {
                let prevBalance = balanceByAddress[key, default: 0]
                let (nextBalance, balanceOverflow) = prevBalance.addingReportingOverflow(valueSats)
                balanceByAddress[key] = balanceOverflow ? UInt64.max : nextBalance
                utxoCountByAddress[key, default: 0] += 1
            }
        }

        for canonical in canonicalTxs {
            let tx = canonical.transaction
            let txid = tx.computeTxid().description

            for txout in tx.output() {
                if isSingleKeyWallet {
                    if wallet.isMine(script: txout.scriptPubkey) {
                        txidsByAddress[AddressKey(chain: .receive, index: 0), default: []].insert(txid)
                    }
                } else if let deriv = wallet.derivationOfSpk(spk: txout.scriptPubkey) {
                    let chain: WalletAddressChain = (deriv.keychain == .external) ? .receive : .change
                    txidsByAddress[AddressKey(chain: chain, index: deriv.index), default: []].insert(txid)
                }
            }

            for txin in tx.input() {
                let prev = OutpointKey(
                    txid: txin.previousOutput.txid.description,
                    vout: txin.previousOutput.vout
                )
                if let key = outpointToAddress[prev] {
                    txidsByAddress[key, default: []].insert(txid)
                }
            }
        }

        if isSingleKeyWallet {
            let address = cachedAddress(wallet: wallet, keychain: .external, index: 0)
            let key = AddressKey(chain: .receive, index: 0)
            let nextExternal = wallet.nextDerivationIndex(keychain: .external)
            let unusedExternal = Set(wallet.listUnusedAddresses(keychain: .external).map(\.index))
            let txCount = txidsByAddress[key]?.count ?? 0
            let isRevealed = 0 < nextExternal
            let isUsed = txCount > 0 || (isRevealed && !unusedExternal.contains(0))
            return [
                WalletAddressItem(
                    address: address,
                    chain: .receive,
                    index: 0,
                    derivationPath: nil,
                    isUsed: isUsed,
                    transactionCount: txCount,
                    balanceSatoshis: balanceByAddress[key] ?? 0,
                    totalReceivedSatoshis: totalReceivedByAddress[key] ?? 0,
                    utxoCount: utxoCountByAddress[key] ?? 0,
                    isRevealed: isRevealed
                ),
            ]
        }

        let accountPath = activeScriptType.accountDerivationPath(for: activeNetwork, account: activeAccountIndex)
        let watchOnlyConfig = activeWatchOnlyConfig
        var result: [WalletAddressItem] = []

        func appendChain(_ chain: WalletAddressChain, keychain: KeychainKind) {
            let nextIndex = wallet.nextDerivationIndex(keychain: keychain)
            let unusedIndices = Set(wallet.listUnusedAddresses(keychain: keychain).map(\.index))
            let highestTxIndex = txidsByAddress.keys
                .filter { $0.chain == chain }
                .map(\.index)
                .max()
            let txCoverage = highestTxIndex.map { $0 < UInt32.max ? $0 + 1 : UInt32.max } ?? 0
            // Never list unrevealed peeked addresses past `nextIndex`: normal incremental sync
            // (`startSyncWithRevealedSpks`) only monitors scripts that BDK has actually revealed.
            let count = max(nextIndex, txCoverage)

            for idx in 0..<count {
                let key = AddressKey(chain: chain, index: idx)
                let txCount = txidsByAddress[key]?.count ?? 0
                let isRevealed = idx < nextIndex
                guard isRevealed || txCount > 0 else { continue }
                let address = cachedAddress(wallet: wallet, keychain: keychain, index: idx)
                let isUsed = txCount > 0 || (isRevealed && !unusedIndices.contains(idx))
                let derivationPath: String
                if let watchOnlyConfig {
                    derivationPath = watchOnlyConfig.addressDerivationPath(
                        for: activeNetwork,
                        chain: chain,
                        index: idx
                    )
                } else {
                    derivationPath = WalletAddressItem.bip84DerivationPath(
                        accountPath: accountPath,
                        chain: chain,
                        index: idx
                    )
                }
                result.append(
                    WalletAddressItem(
                        address: address,
                        chain: chain,
                        index: idx,
                        derivationPath: derivationPath,
                        isUsed: isUsed,
                        transactionCount: txCount,
                        balanceSatoshis: balanceByAddress[key] ?? 0,
                        totalReceivedSatoshis: totalReceivedByAddress[key] ?? 0,
                        utxoCount: utxoCountByAddress[key] ?? 0,
                        isRevealed: isRevealed
                    )
                )
            }
        }

        appendChain(.receive, keychain: .external)
        appendChain(.change, keychain: .internal)
        return result
    }

    private func cachedAddress(wallet: Wallet, keychain: KeychainKind, index: UInt32) -> String {
        if let existing = addressCache[keychain]?[index] {
            return existing
        }
        let derived = wallet.peekAddress(keychain: keychain, index: index).address.description
        addressCache[keychain, default: [:]][index] = derived
        return derived
    }

    func hasAnyLocalDatabase() -> Bool {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) else {
            return false
        }
        let dir = base.appendingPathComponent("Breaker/wallets", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            return false
        }
        return entries.contains { $0.hasSuffix(".sqlite") }
    }

    private func walletStorageDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        var dir = base.appendingPathComponent("Breaker/wallets", isDirectory: true)
        var attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS)
        attrs[.protectionKey] = FileProtectionType.complete
        #endif
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: attrs)
        }
        try? FileManager.default.setAttributes(attrs, ofItemAtPath: dir.path)
        // Never back up local wallet databases to iCloud or Time Machine.
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? dir.setResourceValues(resourceValues)
        return dir
    }

    private nonisolated static func watchOnlyDatabaseTag(for walletID: UUID) -> String {
        String(walletID.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12))
    }

    private func databasePath(
        for network: AppNetwork,
        descriptorChecksum: String,
        walletID: UUID? = nil,
        isWatchOnly: Bool = false
    ) throws -> String {
        let dir = try walletStorageDirectory()
        let safeSuffix = descriptorChecksum.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(16)
        let fileName: String
        if isWatchOnly {
            if let walletID {
                fileName = "\(network.rawValue)-wo-\(Self.watchOnlyDatabaseTag(for: walletID))-\(safeSuffix).sqlite"
            } else {
                fileName = "\(network.rawValue)-wo-\(safeSuffix).sqlite"
            }
        } else {
            fileName = "\(network.rawValue)-\(safeSuffix).sqlite"
        }
        let fileURL = dir.appendingPathComponent(fileName)
        return fileURL.path
    }

    /// Classifies SQLite/BDK persistence errors that strictly represent on-disk cache corruption
    /// (excluding transient File Protection locks, permission errors, or SQLITE_BUSY/LOCKED).
    nonisolated static func isRecoverableSQLiteCorruption(_ error: Error) -> Bool {
        if let loadError = error as? LoadWithPersistError {
            switch loadError {
            case .InvalidChangeSet:
                return true
            case .CouldNotLoad:
                return false
            case .Persist(let message):
                return messageIndicatesSQLiteCorruption(message)
            }
        }
        if let persistenceError = error as? PersistenceError {
            switch persistenceError {
            case .Reason(let message):
                return messageIndicatesSQLiteCorruption(message)
            }
        }
        return false
    }

    private nonisolated static func messageIndicatesSQLiteCorruption(_ message: String) -> Bool {
        let lower = message.lowercased()
        // Never treat transient device-lock / permission / busy errors as corruption.
        let transientMarkers = [
            "permission denied",
            "operation not permitted",
            "authorization denied",
            "database is locked",
            "sqlite_busy",
            "sqlite_locked",
            "readonly",
            "read-only",
        ]
        if transientMarkers.contains(where: { lower.contains($0) }) {
            return false
        }
        let corruptionMarkers = [
            "not a database",
            "malformed",
            "corrupt",
            "sqlite_corrupt",
            "sqlite_notadb",
            "file is encrypted",
            "invalid changeset",
            "short read",
        ]
        return corruptionMarkers.contains(where: { lower.contains($0) })
    }

    private nonisolated static func removeSQLiteSidecarsAndFile(at path: String) {
        for candidate in [path, "\(path)-wal", "\(path)-shm", "\(path)-journal"] {
            if FileManager.default.fileExists(atPath: candidate) {
                try? FileManager.default.removeItem(atPath: candidate)
            }
        }
    }

    private final class OneShotThrowingResume<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Error>?
        private var completed = false
        private var bufferedResult: Result<Value, Error>?

        /// Installs `cont`. Returns `true` when installed pending future resolution, or `false`
        /// if the gate was already resolved (in which case `cont` has been resumed immediately).
        @discardableResult
        func install(_ cont: CheckedContinuation<Value, Error>) -> Bool {
            lock.lock()
            if completed, let result = bufferedResult {
                bufferedResult = nil
                lock.unlock()
                cont.resume(with: result)
                return false
            }
            continuation = cont
            lock.unlock()
            return true
        }

        func resolve(_ result: Result<Value, Error>) {
            lock.lock()
            guard !completed else {
                lock.unlock()
                return
            }
            completed = true
            let cont = continuation
            continuation = nil
            if cont == nil {
                bufferedResult = result
            }
            lock.unlock()
            cont?.resume(with: result)
        }
    }

    private func runBlockingNetworkIO<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await networkIOPool.run(operation)
    }

    private func mapInputVerification<T>(_ work: () throws -> T) throws -> T {
        do {
            return try work()
        } catch let error as SendInputVerifier.VerificationError {
            switch error {
            case .emptyManualSelection:
                throw WalletEngineError.noSelectedCoins
            case .duplicateManualSelection, .duplicateInput:
                throw WalletEngineError.duplicateSelectedCoin
            case .unknownOrSpentInput:
                throw WalletEngineError.selectedCoinUnavailable
            case .frozenInput:
                throw WalletEngineError.selectedCoinFrozen
            case .immatureInput(_, let remaining):
                throw WalletEngineError.selectedCoinImmature(remainingConfirmations: remaining)
            case .missingPreviousTransaction:
                throw WalletEngineError.couldNotPrepare(
                    "Full transaction data for one of the selected coins isn't available yet. Refresh your wallet and try again."
                )
            case .transactionAlreadyConfirmed:
                throw WalletEngineError.transactionAlreadyConfirmed
            case .noConflictingOriginalInput, .missingRequiredOriginalInputs:
                throw WalletEngineError.couldNotPrepare(
                    "The replacement transaction did not properly spend the original transaction's inputs."
                )
            case .manualSelectionMismatch, .unexpectedUnconfirmedInput, .accountingMismatch, .emptyInputs,
                 .inputTrustDowngraded, .inputValueMismatch, .arithmeticOverflow:
                throw WalletEngineError.couldNotPrepare(
                    "The prepared payment inputs could not be verified. Refresh your wallet and try again."
                )
            }
        }
    }

    private func mapPreSignInputVerificationError(_ error: SendInputVerifier.VerificationError) -> WalletEngineError {
        switch error {
        case .transactionAlreadyConfirmed:
            return .transactionAlreadyConfirmed
        case .frozenInput:
            return .selectedCoinFrozen
        case .unknownOrSpentInput, .immatureInput, .inputTrustDowngraded, .inputValueMismatch:
            return .selectedInputsChangedBeforeSigning
        case .missingPreviousTransaction, .duplicateInput, .manualSelectionMismatch,
             .accountingMismatch, .emptyInputs, .emptyManualSelection, .duplicateManualSelection,
             .unexpectedUnconfirmedInput, .arithmeticOverflow, .noConflictingOriginalInput,
             .missingRequiredOriginalInputs:
            return .transactionChangedBeforeSigning
        }
    }

    private func isInsufficientFundsOrEmpty(_ error: CreateTxError) -> Bool {
        switch error {
        case .InsufficientFunds, .NoUtxosSelected:
            return true
        case .CoinSelection(let message):
            return CoinSelectionErrorParser.parseInsufficientFunds(message) != nil
        default:
            return false
        }
    }

    private func mapConfirmedOnlyCreateTxError(
        _ error: CreateTxError,
        requestedAmountSats: UInt64?,
        isDrainMax: Bool,
        confirmedSats: UInt64,
        unconfirmedSats: UInt64
    ) -> WalletEngineError {
        switch error {
        case .InsufficientFunds(let needed, let available):
            if unconfirmedSats > 0 {
                let (combined, overflow) = available.addingReportingOverflow(unconfirmedSats)
                if overflow || combined >= needed {
                    return .insufficientConfirmedFunds(
                        neededSats: needed,
                        confirmedSats: available,
                        unconfirmedSats: unconfirmedSats
                    )
                }
            }
            return .insufficientFunds(neededSats: needed, availableSats: available)
        case .CoinSelection(let message):
            if let detail = CoinSelectionErrorParser.parseInsufficientFunds(message) {
                let avail = detail.availableSatoshis ?? confirmedSats
                let needed = detail.neededSatoshis
                    ?? max(BitcoinAmount.minimumRelayableSatoshis, requestedAmountSats ?? BitcoinAmount.minimumRelayableSatoshis)
                if unconfirmedSats > 0 {
                    let (combined, overflow) = avail.addingReportingOverflow(unconfirmedSats)
                    if overflow || combined >= needed {
                        return .insufficientConfirmedFunds(
                            neededSats: needed,
                            confirmedSats: avail,
                            unconfirmedSats: unconfirmedSats
                        )
                    }
                }
                return .insufficientFunds(neededSats: detail.neededSatoshis, availableSats: detail.availableSatoshis)
            }
            return mapCreateTxError(error, isManualSelection: false)
        case .NoUtxosSelected:
            if unconfirmedSats > 0 {
                let needed = isDrainMax
                    ? BitcoinAmount.minimumRelayableSatoshis
                    : max(BitcoinAmount.minimumRelayableSatoshis, requestedAmountSats ?? BitcoinAmount.minimumRelayableSatoshis)
                if unconfirmedSats >= needed {
                    return .insufficientConfirmedFunds(
                        neededSats: needed,
                        confirmedSats: confirmedSats,
                        unconfirmedSats: unconfirmedSats
                    )
                }
                return .insufficientFunds(neededSats: needed, availableSats: confirmedSats)
            }
            return .noSpendableCoins
        default:
            return mapCreateTxError(error, isManualSelection: false)
        }
    }

    private func mapCreateTxError(_ error: CreateTxError, isManualSelection: Bool = false) -> WalletEngineError {
        switch error {
        case .InsufficientFunds(let needed, let available):
            return isManualSelection
                ? .insufficientSelectedFunds(neededSats: needed, selectedSats: available)
                : .insufficientFunds(neededSats: needed, availableSats: available)
        case .OutputBelowDustLimit:
            return .amountBelowDust(minimumSats: BitcoinAmount.minimumRelayableSatoshis)
        case .NoUtxosSelected:
            return isManualSelection ? .noSelectedCoins : .noSpendableCoins
        case .FeeTooLow(let required), .FeeRateTooLow(let required):
            return .feeTooLow(detail: required)
        case .UnknownUtxo:
            return .selectedCoinUnavailable
        case .MissingNonWitnessUtxo:
            return .couldNotPrepare(
                "Full transaction data for one of the selected coins isn't available yet. Refresh your wallet and try again."
            )
        case .NoRecipients:
            return .amountBelowDust(minimumSats: BitcoinAmount.minimumRelayableSatoshis)
        case .CoinSelection(let message):
            if let detail = CoinSelectionErrorParser.parseInsufficientFunds(message) {
                return isManualSelection
                    ? .insufficientSelectedFunds(neededSats: detail.neededSatoshis, selectedSats: detail.availableSatoshis)
                    : .insufficientFunds(neededSats: detail.neededSatoshis, availableSats: detail.availableSatoshis)
            }
            return .couldNotPrepare(SecretRedactor.redact(message))
        default:
            return .couldNotPrepare(SecretRedactor.redact(error.localizedDescription))
        }
    }

    private func applyFileProtection(atSQLitePath path: String) {
        let candidates = [path, "\(path)-wal", "\(path)-shm", "\(path)-journal"]
        #if os(iOS)
        let attrs: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        #elseif os(macOS)
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #else
        let attrs: [FileAttributeKey: Any] = [:]
        #endif
        guard !attrs.isEmpty else { return }
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate) {
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: candidate)
        }
    }
}

/// In-memory `Persistence` adapter used solely to initialize ephemeral watch-only scanner wallets
/// with `activeWallet`'s existing chain checkpoints. Never writes to disk.
private final class EphemeralInMemoryPersistence: Persistence, @unchecked Sendable {
    private let lock = NSLock()
    private var aggregate: ChangeSet

    init(initialChangeSet: ChangeSet) {
        self.aggregate = initialChangeSet
    }

    func initialize() throws -> ChangeSet {
        lock.lock()
        defer { lock.unlock() }
        return aggregate
    }

    func persist(changeset: ChangeSet) throws {
        lock.lock()
        defer { lock.unlock() }
        aggregate = ChangeSet.fromMerge(left: aggregate, right: changeset)
    }
}
