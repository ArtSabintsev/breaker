import Foundation

/// Typed errors thrown when constructing, decoding, or enforcing a `TravelLockPolicy`.
public enum TravelLockPolicyError: Error, Equatable, LocalizedError, Sendable {
    /// Policy schema version is unsupported or unrecognized.
    case unsupportedSchemaVersion(Int)
    /// Requested Travel Lock duration fell outside `1...30` days.
    case invalidDurationDays(Int)
    /// Activation block height was `0` (chain tip not synced).
    case invalidActivationBlockHeight
    /// Computing `activatedAtBlockHeight + durationDays * blocksPerDay` overflowed `UInt32`.
    case blockHeightOverflow
    /// Pinned cold-vault list was empty or exceeded `TravelLockPolicy.maximumPinnedVaults` (3).
    case invalidPinnedVaultCount(count: Int, min: Int, max: Int)
    /// A pinned cold-vault `scriptPubKey` was empty.
    case emptyVaultScript
    /// Two or more pinned cold-vault destinations resolved to the same `scriptPubKey` hash.
    case duplicateVaultDestination
    /// A stored SHA-256 hex digest was not strictly 64 lowercase hexadecimal characters.
    case invalidSHA256HexDigest
    /// Unlock nonce was not exactly `TravelLockPolicy.unlockNonceByteLength` (32) bytes.
    case invalidUnlockNonceLength(Int)
    /// Non-nil biometry domain state was empty.
    case invalidBiometryDomainState
    /// Fee rate cap was invalid (must be at least `1` sat/vB).
    case invalidFeeRateCap(UInt64)
    /// Fee-to-output percentage cap was outside `1...100`.
    case invalidFeePercentCap(UInt64)
    /// Decoded policy failed internal consistency checks (tampered or corrupt Keychain payload).
    case corruptedPolicy
    /// Active Bitcoin network does not match the network locked into the policy.
    case networkMismatch(lockedNetwork: AppNetwork, attemptedNetwork: AppNetwork)
    /// Outgoing recipient `scriptPubKey` is not in the Keychain-pinned cold-vault allowlist.
    case recipientNotPinnedVault
    /// Transaction virtual size was `0` (cannot verify fee rate).
    case invalidTransactionVsize
    /// Transaction output amount was `0` (cannot verify fee-to-output ratio).
    case invalidOutputAmount
    /// Transaction fee rate exceeded the Travel Lock `maxFeeRateSatPerVB` cap.
    case feeRateExceedsCap(actualSatPerVB: UInt64, maxSatPerVB: UInt64)
    /// Transaction fee exceeded `maxFeePercentOfOutput`% of the output above `absoluteFeeFloorSatoshis`.
    case feePercentExceedsCap(
        feeSatoshis: UInt64,
        outputSatoshis: UInt64,
        maxPercent: UInt64,
        floorSatoshis: UInt64
    )
    /// Live chain tip height is unavailable (offline/unsynced); Travel Lock fails closed.
    case chainTipUnavailable
    /// Current synced block height has not yet reached `unlockBlockHeight`.
    case timeLockNotExpired(remainingBlocks: UInt32)
    /// Biometric enrollment state changed since Travel Lock activation (e.g., new face/fingerprint added or reset).
    case biometryDomainStateChanged
    /// Provided unlock nonce did not match the policy's `unlockNonceHashHex`.
    case invalidUnlockNonce

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported Travel Lock settings version (\(version))."
        case .invalidDurationDays:
            return "Travel Lock duration must be between \(TravelLockPolicy.minimumDurationDays) and \(TravelLockPolicy.maximumDurationDays) days."
        case .invalidActivationBlockHeight:
            return "Travel Lock requires a synced Bitcoin block height before activation."
        case .blockHeightOverflow:
            return "Travel Lock unlock block height exceeded the supported range."
        case .invalidPinnedVaultCount(_, let min, let max):
            return "Choose between \(min) and \(max) allowed saved addresses for Travel Lock."
        case .emptyVaultScript:
            return "One of the selected allowed addresses could not be validated."
        case .duplicateVaultDestination:
            return "Each allowed saved address must be unique."
        case .invalidSHA256HexDigest:
            return "Travel Lock settings could not be verified."
        case .invalidUnlockNonceLength:
            return "Travel Lock unlock verification could not be prepared."
        case .invalidBiometryDomainState:
            return "Biometric enrollment state could not be verified."
        case .invalidFeeRateCap:
            return "Travel Lock maximum fee rate must be at least 1 sat/vB."
        case .invalidFeePercentCap:
            return "Travel Lock maximum fee percentage must be between 1% and 100%."
        case .corruptedPolicy:
            return "Travel Lock settings could not be verified."
        case .networkMismatch(let lockedNetwork, let attemptedNetwork):
            return "Travel Lock is locked to \(lockedNetwork.displayName) and cannot sign on \(attemptedNetwork.displayName)."
        case .recipientNotPinnedVault:
            return "Travel Lock is active. Outgoing payments can only be sent to your allowed saved addresses."
        case .invalidTransactionVsize:
            return "Transaction size could not be verified under Travel Lock."
        case .invalidOutputAmount:
            return "Transaction output amount could not be verified under Travel Lock."
        case .feeRateExceedsCap(let actualSatPerVB, let maxSatPerVB):
            return "Transaction fee rate (\(actualSatPerVB) sat/vB) exceeds the Travel Lock cap (\(maxSatPerVB) sat/vB)."
        case .feePercentExceedsCap(_, _, let maxPercent, _):
            return "Transaction fee exceeds the Travel Lock cap (\(maxPercent)% of the output amount)."
        case .chainTipUnavailable:
            return "Sync with your Bitcoin server to verify the current block height before unlocking Travel Lock."
        case .timeLockNotExpired(let remainingBlocks):
            let unit = remainingBlocks == 1 ? "block" : "blocks"
            return "Travel Lock cannot be disabled yet (\(remainingBlocks) \(unit) remaining until unlock block height)."
        case .biometryDomainStateChanged:
            return "Device biometrics changed after Travel Lock was activated, so biometric unlock is no longer available. You can still send to your allowed saved addresses or recover using your backup."
        case .invalidUnlockNonce:
            return "Biometric unlock verification failed."
        }
    }
}

/// Pure-Swift, immutable policy governing Breaker's non-overridable Travel Lock anti-theft mode.
///
/// Security invariants:
/// - **Zero `#if DEBUG` shortcuts**: Duration is strictly `1...30` days (`days * 144` blocks)
///   across Debug and Release builds. Tests verify expiration deterministically by injecting
///   synthetic `currentTipHeight` values.
/// - **Minimized Keychain footprint**: Persists ONLY lowercase 64-char hex SHA-256 hashes of
///   1...3 pinned cold-vault `scriptPubKey`s (`pinnedVaultScriptHashes`) — zero plaintext
///   Bitcoin addresses, contact names, or wallet labels.
/// - **UI terminology mapping**: Internal `pinnedVault` identifiers correspond to the 1...3
///   "allowed saved addresses" shown in Travel Lock UI.
/// - **Block-height anchored expiration**: `isTimeLockSatisfied(currentTipHeight:)` requires
///   a synced `currentTipHeight >= unlockBlockHeight` and NEVER trusts system wall clock (`Date`).
///   When `currentTipHeight` is `nil` (offline/unsynced), expiration fails closed (`false`).
/// - **Constant-time verification**: Both `unlockNonceHashHex` (SHA-256 of the 32-byte
///   `.biometryCurrentSet`-protected unlock nonce) and optional `biometryDomainStateHashHex`
///   are verified in constant time.
/// - **Overflow-safe integer math**: Block height addition and 128-bit fee-cap validation
///   never trap on extreme inputs.
/// - **Fail-closed decoding**: `init(from:)` validates every invariant so corrupt or tampered
///   Keychain payloads are rejected immediately.
public struct TravelLockPolicy: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Current serialized schema version.
    public static let schemaVersion: Int = 1

    /// Nominal Bitcoin blocks per day (`24 * 6 = 144`).
    public static let blocksPerDay: UInt32 = 144

    /// Minimum Travel Lock duration in days (`1` day = `144` blocks).
    public static let minimumDurationDays: Int = 1

    /// Maximum Travel Lock duration in days (`30` days = `4,320` blocks).
    public static let maximumDurationDays: Int = 30

    /// Minimum number of pinned cold-vault destinations required at activation.
    public static let minimumPinnedVaults: Int = 1

    /// Maximum number of pinned cold-vault destinations allowed at activation.
    public static let maximumPinnedVaults: Int = 3

    /// Default maximum miner fee rate (`500 sat/vB`) to prevent spiteful fee-burn / RBF griefing.
    public static let defaultMaxFeeRateSatPerVB: UInt64 = 500

    /// Default maximum miner fee as a percentage of the output amount (`10%`) above `defaultAbsoluteFeeFloorSatoshis`.
    public static let defaultMaxFeePercentOfOutput: UInt64 = 10

    /// Default absolute satoshi floor (`15,000` sats) below which the percentage cap does not block
    /// sweeping small UTXOs to cold storage (the `maxFeeRateSatPerVB` cap still applies unconditionally).
    public static let defaultAbsoluteFeeFloorSatoshis: UInt64 = 15_000

    /// Required byte length of the random unlock nonce stored under `.biometryCurrentSet`.
    public static let unlockNonceByteLength: Int = 32

    /// Exact length of a canonical lowercase hexadecimal SHA-256 digest.
    public static let sha256HexLength: Int = 64

    /// Nominal seconds per Bitcoin block (`600` s = 10 minutes), used only for display estimates
    /// and the informational `minimumUnlockWallClock` reference timestamp.
    public static let secondsPerBlockEstimate: TimeInterval = 600

    /// Policy schema version (currently `1`).
    public let version: Int
    /// Locked Bitcoin network (`mainnet`, `testnet4`, or `signet`).
    public let network: AppNetwork
    /// Lock duration in days (`1...30`).
    public let durationDays: Int
    /// Synced Bitcoin block height when Travel Lock was activated.
    public let activatedAtBlockHeight: UInt32
    /// Target Bitcoin block height (`activatedAtBlockHeight + durationDays * 144`) required before unlock.
    public let unlockBlockHeight: UInt32
    /// Device wall-clock timestamp recorded at activation.
    public let activatedAtWallClock: Date
    /// Secondary wall-clock estimate (`activatedAtWallClock + durationDays * 86,400 s`).
    /// Never sufficient to unlock Travel Lock on its own.
    public let minimumUnlockWallClock: Date
    /// 1...3 distinct lowercase 64-char hex SHA-256 digests of pinned cold-vault `scriptPubKey` bytes.
    public let pinnedVaultScriptHashes: [String]
    /// Maximum allowed transaction fee rate in sat/vB while Travel Lock is active.
    public let maxFeeRateSatPerVB: UInt64
    /// Maximum allowed transaction fee as an integer percentage (`1...100`) of output value
    /// whenever `feeSatoshis > absoluteFeeFloorSatoshis`.
    public let maxFeePercentOfOutput: UInt64
    /// Absolute fee floor in satoshis below which the percentage cap is waived so small UTXOs
    /// remain sweepable to cold storage.
    public let absoluteFeeFloorSatoshis: UInt64
    /// Lowercase 64-char hex SHA-256 digest of the 32-byte random `unlockNonce`.
    public let unlockNonceHashHex: String
    /// Optional lowercase 64-char hex SHA-256 digest of `LAContext.evaluatedPolicyDomainState`
    /// captured at activation (nil only on hardware without biometrics when explicitly permitted).
    public let biometryDomainStateHashHex: String?

    private enum CodingKeys: String, CodingKey {
        case version
        case network
        case durationDays
        case activatedAtBlockHeight
        case unlockBlockHeight
        case activatedAtWallClock
        case minimumUnlockWallClock
        case pinnedVaultScriptHashes
        case maxFeeRateSatPerVB
        case maxFeePercentOfOutput
        case absoluteFeeFloorSatoshis
        case unlockNonceHashHex
        case biometryDomainStateHashHex
    }

    /// Creates a validated `TravelLockPolicy` from raw cold-vault `scriptPubKey` byte arrays,
    /// a 32-byte random `unlockNonce`, and an optional `LAContext.evaluatedPolicyDomainState`.
    ///
    /// Raw scripts, the unlock nonce, and the biometry domain state are hashed immediately with
    /// `PureSHA256` and are never retained inside the policy struct.
    public init(
        network: AppNetwork,
        durationDays: Int,
        activatedAtBlockHeight: UInt32,
        activatedAtWallClock: Date = Date(),
        pinnedVaultScripts: [[UInt8]],
        maxFeeRateSatPerVB: UInt64 = TravelLockPolicy.defaultMaxFeeRateSatPerVB,
        maxFeePercentOfOutput: UInt64 = TravelLockPolicy.defaultMaxFeePercentOfOutput,
        absoluteFeeFloorSatoshis: UInt64 = TravelLockPolicy.defaultAbsoluteFeeFloorSatoshis,
        unlockNonce: [UInt8],
        biometryDomainState: [UInt8]? = nil
    ) throws {
        guard unlockNonce.count == Self.unlockNonceByteLength else {
            throw TravelLockPolicyError.invalidUnlockNonceLength(unlockNonce.count)
        }

        let biometryHashHex: String?
        if let biometryDomainState {
            guard !biometryDomainState.isEmpty else {
                throw TravelLockPolicyError.invalidBiometryDomainState
            }
            biometryHashHex = Self.sha256Hex(for: biometryDomainState)
        } else {
            biometryHashHex = nil
        }

        guard (Self.minimumPinnedVaults...Self.maximumPinnedVaults).contains(pinnedVaultScripts.count) else {
            throw TravelLockPolicyError.invalidPinnedVaultCount(
                count: pinnedVaultScripts.count,
                min: Self.minimumPinnedVaults,
                max: Self.maximumPinnedVaults
            )
        }

        var scriptHashes: [String] = []
        scriptHashes.reserveCapacity(pinnedVaultScripts.count)
        for script in pinnedVaultScripts {
            guard !script.isEmpty else {
                throw TravelLockPolicyError.emptyVaultScript
            }
            scriptHashes.append(Self.scriptHashHex(for: script))
        }

        try self.init(
            network: network,
            durationDays: durationDays,
            activatedAtBlockHeight: activatedAtBlockHeight,
            activatedAtWallClock: activatedAtWallClock,
            pinnedVaultScriptHashes: scriptHashes,
            maxFeeRateSatPerVB: maxFeeRateSatPerVB,
            maxFeePercentOfOutput: maxFeePercentOfOutput,
            absoluteFeeFloorSatoshis: absoluteFeeFloorSatoshis,
            unlockNonceHashHex: Self.sha256Hex(for: unlockNonce),
            biometryDomainStateHashHex: biometryHashHex
        )
    }

    /// Creates a validated `TravelLockPolicy` directly from precomputed lowercase SHA-256 hex digests.
    public init(
        network: AppNetwork,
        durationDays: Int,
        activatedAtBlockHeight: UInt32,
        activatedAtWallClock: Date = Date(),
        pinnedVaultScriptHashes: [String],
        maxFeeRateSatPerVB: UInt64 = TravelLockPolicy.defaultMaxFeeRateSatPerVB,
        maxFeePercentOfOutput: UInt64 = TravelLockPolicy.defaultMaxFeePercentOfOutput,
        absoluteFeeFloorSatoshis: UInt64 = TravelLockPolicy.defaultAbsoluteFeeFloorSatoshis,
        unlockNonceHashHex: String,
        biometryDomainStateHashHex: String? = nil
    ) throws {
        let computedUnlockHeight = try Self.computeUnlockBlockHeight(
            activatedAtBlockHeight: activatedAtBlockHeight,
            durationDays: durationDays
        )
        let durationBlocks = UInt32(durationDays) * Self.blocksPerDay
        let estimatedSeconds = TimeInterval(durationBlocks) * Self.secondsPerBlockEstimate

        self.version = Self.schemaVersion
        self.network = network
        self.durationDays = durationDays
        self.activatedAtBlockHeight = activatedAtBlockHeight
        self.unlockBlockHeight = computedUnlockHeight
        self.activatedAtWallClock = activatedAtWallClock
        self.minimumUnlockWallClock = activatedAtWallClock.addingTimeInterval(estimatedSeconds)
        self.pinnedVaultScriptHashes = pinnedVaultScriptHashes
        self.maxFeeRateSatPerVB = maxFeeRateSatPerVB
        self.maxFeePercentOfOutput = maxFeePercentOfOutput
        self.absoluteFeeFloorSatoshis = absoluteFeeFloorSatoshis
        self.unlockNonceHashHex = unlockNonceHashHex
        self.biometryDomainStateHashHex = biometryDomainStateHashHex

        try validateIntegrity()
    }

    /// Decodes a `TravelLockPolicy` and immediately enforces all integrity invariants (fail-closed).
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decode(Int.self, forKey: .version)
        self.network = try container.decode(AppNetwork.self, forKey: .network)
        self.durationDays = try container.decode(Int.self, forKey: .durationDays)
        self.activatedAtBlockHeight = try container.decode(UInt32.self, forKey: .activatedAtBlockHeight)
        self.unlockBlockHeight = try container.decode(UInt32.self, forKey: .unlockBlockHeight)
        self.activatedAtWallClock = try container.decode(Date.self, forKey: .activatedAtWallClock)
        self.minimumUnlockWallClock = try container.decode(Date.self, forKey: .minimumUnlockWallClock)
        self.pinnedVaultScriptHashes = try container.decode([String].self, forKey: .pinnedVaultScriptHashes)
        self.maxFeeRateSatPerVB = try container.decode(UInt64.self, forKey: .maxFeeRateSatPerVB)
        self.maxFeePercentOfOutput = try container.decode(UInt64.self, forKey: .maxFeePercentOfOutput)
        self.absoluteFeeFloorSatoshis = try container.decode(UInt64.self, forKey: .absoluteFeeFloorSatoshis)
        self.unlockNonceHashHex = try container.decode(String.self, forKey: .unlockNonceHashHex)
        self.biometryDomainStateHashHex = try container.decodeIfPresent(String.self, forKey: .biometryDomainStateHashHex)

        try validateIntegrity()
    }

    // MARK: - Block-Height Time Lock (Fail-Closed)

    /// Computes `activatedAtBlockHeight + durationDays * 144` with strict bounds and overflow checks.
    public static func computeUnlockBlockHeight(
        activatedAtBlockHeight: UInt32,
        durationDays: Int
    ) throws -> UInt32 {
        guard (minimumDurationDays...maximumDurationDays).contains(durationDays) else {
            throw TravelLockPolicyError.invalidDurationDays(durationDays)
        }
        guard activatedAtBlockHeight > 0 else {
            throw TravelLockPolicyError.invalidActivationBlockHeight
        }
        let (durationBlocks, multOverflow) = UInt32(durationDays).multipliedReportingOverflow(by: blocksPerDay)
        guard !multOverflow else {
            throw TravelLockPolicyError.blockHeightOverflow
        }
        let (unlockHeight, addOverflow) = activatedAtBlockHeight.addingReportingOverflow(durationBlocks)
        guard !addOverflow else {
            throw TravelLockPolicyError.blockHeightOverflow
        }
        return unlockHeight
    }

    /// Returns the number of Bitcoin blocks remaining before `unlockBlockHeight` is reached,
    /// or `nil` when `currentTipHeight` is unavailable (offline / unsynced).
    ///
    /// Callers MUST treat `nil` as locked (fail-closed), never as `0`.
    public func remainingBlocks(currentTipHeight: UInt32?) -> UInt32? {
        guard let currentTipHeight else { return nil }
        if currentTipHeight >= unlockBlockHeight {
            return 0
        }
        return unlockBlockHeight - currentTipHeight
    }

    /// Returns `true` ONLY when `currentTipHeight` is known (non-nil) AND `currentTipHeight >= unlockBlockHeight`.
    ///
    /// Strictly fails closed (`false`) when `currentTipHeight` is `nil` and never consults wall-clock `Date`.
    public func isTimeLockSatisfied(currentTipHeight: UInt32?) -> Bool {
        guard let currentTipHeight else { return false }
        guard unlockBlockHeight > activatedAtBlockHeight else { return false }
        return currentTipHeight >= unlockBlockHeight
    }

    /// Returns an estimated remaining duration in seconds (`remainingBlocks * 600`) for UI display,
    /// or `nil` when `currentTipHeight` is unavailable.
    public func estimatedRemainingTimeInterval(currentTipHeight: UInt32?) -> TimeInterval? {
        guard let remaining = remainingBlocks(currentTipHeight: currentTipHeight) else {
            return nil
        }
        return TimeInterval(remaining) * Self.secondsPerBlockEstimate
    }

    /// Returns fractional block-height progress in `0.0...1.0` for UI display (`0.0` when tip is unavailable).
    public func progressFraction(currentTipHeight: UInt32?) -> Double {
        guard let currentTipHeight, unlockBlockHeight > activatedAtBlockHeight else {
            return 0.0
        }
        if currentTipHeight <= activatedAtBlockHeight {
            return 0.0
        }
        if currentTipHeight >= unlockBlockHeight {
            return 1.0
        }
        let elapsed = currentTipHeight - activatedAtBlockHeight
        let total = unlockBlockHeight - activatedAtBlockHeight
        return min(1.0, max(0.0, Double(elapsed) / Double(total)))
    }

    // MARK: - Network & Pinned Cold-Vault Verification

    /// Ensures `activeNetwork` matches the network locked into this Travel Lock policy.
    public func validateNetwork(_ activeNetwork: AppNetwork) throws {
        guard activeNetwork == network else {
            throw TravelLockPolicyError.networkMismatch(
                lockedNetwork: network,
                attemptedNetwork: activeNetwork
            )
        }
    }

    /// Returns `true` if `scriptPubKey` hashes (SHA-256) to one of the 1...3 pinned cold-vault hashes.
    ///
    /// Scans all pinned hashes using constant-time hex comparison and rejects empty scripts.
    public func isPinnedVaultScript(_ scriptPubKey: [UInt8]) -> Bool {
        guard !scriptPubKey.isEmpty else { return false }
        let candidateHash = Self.scriptHashHex(for: scriptPubKey)
        var matched = false
        for pinnedHash in pinnedVaultScriptHashes {
            if Self.constantTimeEqualHex(candidateHash, pinnedHash) {
                matched = true
            }
        }
        return matched
    }

    /// `Data` convenience overload for `isPinnedVaultScript(_:)`.
    public func isPinnedVaultScript(_ scriptPubKey: Data) -> Bool {
        isPinnedVaultScript(Array(scriptPubKey))
    }

    /// Validates that a single outgoing recipient `scriptPubKey` belongs to the pinned cold-vault set.
    public func validateRecipientScript(_ scriptPubKey: [UInt8]) throws {
        guard isPinnedVaultScript(scriptPubKey) else {
            throw TravelLockPolicyError.recipientNotPinnedVault
        }
    }

    /// Validates that every external (non-wallet-owned) transaction output pays a pinned cold-vault script.
    ///
    /// Used by both primary sends and RBF `bumpFee` replacement verification. An empty list
    /// (100% self-only RBF cancel or CPFP acceleration) is permitted because no funds leave the wallet.
    public func validateAllExternalOutputsArePinnedVaults(_ externalOutputs: [SendOutputVerifier.Output]) throws {
        for output in externalOutputs {
            try validateRecipientScript(output.script)
        }
    }

    // MARK: - Fee & RBF/CPFP Griefing Caps (Overflow-Safe)

    /// Pre-build check ensuring a requested fee rate (`sat/vB`) does not exceed `maxFeeRateSatPerVB`.
    public func validateFeeRate(satPerVB: UInt64) throws {
        guard satPerVB <= maxFeeRateSatPerVB else {
            throw TravelLockPolicyError.feeRateExceedsCap(
                actualSatPerVB: satPerVB,
                maxSatPerVB: maxFeeRateSatPerVB
            )
        }
    }

    /// Overflow-safe validation of a prepared or signed transaction's fee against Travel Lock's
    /// fee-rate cap (`maxFeeRateSatPerVB`) and fee-to-output percentage cap (`maxFeePercentOfOutput`
    /// above `absoluteFeeFloorSatoshis`).
    ///
    /// Enforces:
    /// 1. `vsize > 0` and `recipientOutputSatoshis > 0`.
    /// 2. Exact rational fee rate `feeSatoshis / vsize <= maxFeeRateSatPerVB` using 128-bit multiplication
    ///    (equivalent to `ceil(feeSatoshis / vsize) <= maxFeeRateSatPerVB` with zero overflow).
    /// 3. When `feeSatoshis > absoluteFeeFloorSatoshis`, exact 128-bit ratio
    ///    `feeSatoshis * 100 <= recipientOutputSatoshis * maxFeePercentOfOutput`.
    public func validateFee(
        feeSatoshis: UInt64,
        vsize: UInt64,
        recipientOutputSatoshis: UInt64
    ) throws {
        guard vsize > 0 else {
            throw TravelLockPolicyError.invalidTransactionVsize
        }
        guard recipientOutputSatoshis > 0 else {
            throw TravelLockPolicyError.invalidOutputAmount
        }

        // Exact 128-bit fee-rate check: feeSatoshis <= maxFeeRateSatPerVB * vsize.
        let maxFeeAtRateCap = maxFeeRateSatPerVB.multipliedFullWidth(by: vsize)
        if maxFeeAtRateCap.high == 0 && feeSatoshis > maxFeeAtRateCap.low {
            let actualRate = FeeRateSuggestions.effectiveSatPerVb(feeSatoshis: feeSatoshis, vsize: vsize)
            throw TravelLockPolicyError.feeRateExceedsCap(
                actualSatPerVB: actualRate,
                maxSatPerVB: maxFeeRateSatPerVB
            )
        }

        // Exact 128-bit percentage check above absoluteFeeFloorSatoshis:
        // feeSatoshis * 100 <= recipientOutputSatoshis * maxFeePercentOfOutput.
        if feeSatoshis > absoluteFeeFloorSatoshis {
            let lhs = feeSatoshis.multipliedFullWidth(by: 100)
            let rhs = recipientOutputSatoshis.multipliedFullWidth(by: maxFeePercentOfOutput)
            let exceedsPercent = (lhs.high > rhs.high) || (lhs.high == rhs.high && lhs.low > rhs.low)
            if exceedsPercent {
                throw TravelLockPolicyError.feePercentExceedsCap(
                    feeSatoshis: feeSatoshis,
                    outputSatoshis: recipientOutputSatoshis,
                    maxPercent: maxFeePercentOfOutput,
                    floorSatoshis: absoluteFeeFloorSatoshis
                )
            }
        }
    }

    // MARK: - Constant-Time Unlock Nonce & Biometry Domain State Verification

    /// Verifies `candidateNonce` (must be exactly 32 bytes) against `unlockNonceHashHex` in constant time.
    public func verifyUnlockNonce(_ candidateNonce: [UInt8]) -> Bool {
        guard candidateNonce.count == Self.unlockNonceByteLength else { return false }
        let candidateHash = Self.sha256Hex(for: candidateNonce)
        return Self.constantTimeEqualHex(candidateHash, unlockNonceHashHex)
    }

    /// `Data` convenience overload for `verifyUnlockNonce(_:)`.
    public func verifyUnlockNonce(_ candidateNonce: Data) -> Bool {
        verifyUnlockNonce(Array(candidateNonce))
    }

    /// Verifies `currentDomainState` (`LAContext.evaluatedPolicyDomainState`) against
    /// `biometryDomainStateHashHex` in constant time.
    ///
    /// - When `biometryDomainStateHashHex` is `nil` (policy activated on non-biometric hardware),
    ///   returns `true`.
    /// - When `biometryDomainStateHashHex` is non-nil, fails closed (`false`) if
    ///   `currentDomainState` is `nil`, empty, or hashes to a different digest.
    public func verifyBiometryDomainState(_ currentDomainState: [UInt8]?) -> Bool {
        guard let expectedHash = biometryDomainStateHashHex else {
            return true
        }
        guard let currentDomainState, !currentDomainState.isEmpty else {
            return false
        }
        let currentHash = Self.sha256Hex(for: currentDomainState)
        return Self.constantTimeEqualHex(currentHash, expectedHash)
    }

    /// `Data?` convenience overload for `verifyBiometryDomainState(_:)`.
    public func verifyBiometryDomainState(_ currentDomainState: Data?) -> Bool {
        verifyBiometryDomainState(currentDomainState.map { Array($0) })
    }

    /// Performs the complete fail-closed post-expiry unlock verification:
    /// 1. Verifies `currentTipHeight` is known and `>= unlockBlockHeight`.
    /// 2. Verifies `currentBiometryDomainState` matches `biometryDomainStateHashHex` (if pinned).
    /// 3. Verifies `unlockNonce` (32 bytes) matches `unlockNonceHashHex` in constant time.
    public func verifyUnlockAuthorization(
        currentTipHeight: UInt32?,
        unlockNonce: [UInt8],
        currentBiometryDomainState: [UInt8]?
    ) throws {
        guard let currentTipHeight else {
            throw TravelLockPolicyError.chainTipUnavailable
        }
        guard isTimeLockSatisfied(currentTipHeight: currentTipHeight) else {
            let remaining = remainingBlocks(currentTipHeight: currentTipHeight)
                ?? (unlockBlockHeight > activatedAtBlockHeight ? unlockBlockHeight - activatedAtBlockHeight : 1)
            throw TravelLockPolicyError.timeLockNotExpired(remainingBlocks: remaining)
        }
        guard verifyBiometryDomainState(currentBiometryDomainState) else {
            throw TravelLockPolicyError.biometryDomainStateChanged
        }
        guard verifyUnlockNonce(unlockNonce) else {
            throw TravelLockPolicyError.invalidUnlockNonce
        }
    }

    /// `Data` convenience overload for `verifyUnlockAuthorization(currentTipHeight:unlockNonce:currentBiometryDomainState:)`.
    public func verifyUnlockAuthorization(
        currentTipHeight: UInt32?,
        unlockNonce: Data,
        currentBiometryDomainState: Data?
    ) throws {
        try verifyUnlockAuthorization(
            currentTipHeight: currentTipHeight,
            unlockNonce: Array(unlockNonce),
            currentBiometryDomainState: currentBiometryDomainState.map { Array($0) }
        )
    }

    // MARK: - Integrity Validation

    /// Validates all internal policy invariants (bounds, overflow-safe height equality, digest format,
    /// deduplication, and fee caps). Invoked automatically by every initializer including `init(from:)`.
    public func validateIntegrity() throws {
        guard version == Self.schemaVersion else {
            throw TravelLockPolicyError.unsupportedSchemaVersion(version)
        }
        let expectedUnlockHeight = try Self.computeUnlockBlockHeight(
            activatedAtBlockHeight: activatedAtBlockHeight,
            durationDays: durationDays
        )
        guard unlockBlockHeight == expectedUnlockHeight else {
            throw TravelLockPolicyError.corruptedPolicy
        }
        guard minimumUnlockWallClock >= activatedAtWallClock else {
            throw TravelLockPolicyError.corruptedPolicy
        }
        guard (Self.minimumPinnedVaults...Self.maximumPinnedVaults).contains(pinnedVaultScriptHashes.count) else {
            throw TravelLockPolicyError.invalidPinnedVaultCount(
                count: pinnedVaultScriptHashes.count,
                min: Self.minimumPinnedVaults,
                max: Self.maximumPinnedVaults
            )
        }
        var seenHashes = Set<String>()
        for hash in pinnedVaultScriptHashes {
            guard Self.isValidSHA256Hex(hash) else {
                throw TravelLockPolicyError.invalidSHA256HexDigest
            }
            guard seenHashes.insert(hash).inserted else {
                throw TravelLockPolicyError.duplicateVaultDestination
            }
        }
        guard maxFeeRateSatPerVB >= 1 else {
            throw TravelLockPolicyError.invalidFeeRateCap(maxFeeRateSatPerVB)
        }
        guard (1...100).contains(maxFeePercentOfOutput) else {
            throw TravelLockPolicyError.invalidFeePercentCap(maxFeePercentOfOutput)
        }
        guard Self.isValidSHA256Hex(unlockNonceHashHex) else {
            throw TravelLockPolicyError.invalidSHA256HexDigest
        }
        if let biometryHash = biometryDomainStateHashHex {
            guard Self.isValidSHA256Hex(biometryHash) else {
                throw TravelLockPolicyError.invalidSHA256HexDigest
            }
        }
    }

    // MARK: - Hashing & Constant-Time Helpers

    /// Computes the canonical lowercase 64-char hex SHA-256 hash of a `scriptPubKey`.
    public static func scriptHashHex(for scriptPubKey: [UInt8]) -> String {
        sha256Hex(for: scriptPubKey)
    }

    /// `Data` convenience overload for `scriptHashHex(for:)`.
    public static func scriptHashHex(for scriptPubKey: Data) -> String {
        sha256Hex(for: Array(scriptPubKey))
    }

    /// Computes the canonical lowercase 64-char hex FIPS 180-4 SHA-256 digest of `bytes`.
    public static func sha256Hex(for bytes: [UInt8]) -> String {
        lowercaseHex(PureSHA256.hash(bytes))
    }

    /// `Data` convenience overload for `sha256Hex(for:)`.
    public static func sha256Hex(for data: Data) -> String {
        sha256Hex(for: Array(data))
    }

    /// Returns `true` iff `value` is strictly 64 lowercase ASCII hexadecimal characters (`0-9`, `a-f`).
    public static func isValidSHA256Hex(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == sha256HexLength else { return false }
        for byte in utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39 // '0'...'9'
            let isLowerHex = byte >= 0x61 && byte <= 0x66 // 'a'...'f'
            if !isDigit && !isLowerHex {
                return false
            }
        }
        return true
    }

    /// Constant-time equality comparison for two byte slices.
    ///
    /// Always compares every byte when lengths match so timing does not leak matching prefixes.
    public static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for index in 0..<lhs.count {
            diff |= lhs[index] ^ rhs[index]
        }
        return diff == 0
    }

    /// Constant-time equality comparison for two canonical 64-char lowercase hex SHA-256 digests.
    public static func constantTimeEqualHex(_ lhs: String, _ rhs: String) -> Bool {
        guard isValidSHA256Hex(lhs), isValidSHA256Hex(rhs) else { return false }
        return constantTimeEqual(Array(lhs.utf8), Array(rhs.utf8))
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func lowercaseHex(_ bytes: [UInt8]) -> String {
        var output = [UInt8]()
        output.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            output.append(hexDigits[Int(byte >> 4)])
            output.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    // MARK: - Redacted Descriptions

    public var description: String {
        "TravelLockPolicy(network: \(network.rawValue), durationDays: \(durationDays), activatedAtBlock: \(activatedAtBlockHeight), unlockBlock: \(unlockBlockHeight), pinnedVaultCount: \(pinnedVaultScriptHashes.count), hasBiometryPin: \(biometryDomainStateHashHex != nil))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "version": version,
                "network": network,
                "durationDays": durationDays,
                "activatedAtBlockHeight": activatedAtBlockHeight,
                "unlockBlockHeight": unlockBlockHeight,
                "pinnedVaultCount": pinnedVaultScriptHashes.count,
                "maxFeeRateSatPerVB": maxFeeRateSatPerVB,
                "maxFeePercentOfOutput": maxFeePercentOfOutput,
                "absoluteFeeFloorSatoshis": absoluteFeeFloorSatoshis,
                "unlockNonceHashHex": "<REDACTED>",
                "biometryDomainStateHashHex": biometryDomainStateHashHex == nil ? "nil" : "<REDACTED>",
            ],
            displayStyle: .struct
        )
    }
}
