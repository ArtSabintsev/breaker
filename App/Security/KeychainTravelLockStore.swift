import Darwin
import Foundation
import LocalAuthentication
import Security
import WalletCore

/// Overwrites uniquely-owned `Data` bytes using C11 `memset_s` so the compiler cannot
/// eliminate the zeroization store (dead-store elimination).
private func secureZero(_ data: inout Data) {
    let count = data.count
    guard count > 0 else { return }
    data.withUnsafeMutableBytes { buffer in
        guard let baseAddress = buffer.baseAddress else { return }
        _ = memset_s(baseAddress, count, 0, count)
    }
    data.removeAll(keepingCapacity: false)
}

/// Overwrites a `[UInt8]` buffer in place using C11 `memset_s` and clears its storage.
private func secureZero(_ bytes: inout [UInt8]) {
    let count = bytes.count
    guard count > 0 else { return }
    bytes.withUnsafeMutableBufferPointer { buffer in
        guard let baseAddress = buffer.baseAddress else { return }
        _ = memset_s(baseAddress, count, 0, count)
    }
    bytes.removeAll(keepingCapacity: false)
}

/// Snapshot of local biometric hardware capability and current enrollment domain state.
struct TravelLockBiometryCapability: Equatable, Sendable {
    /// `true` iff `.deviceOwnerAuthenticationWithBiometrics` is currently available and enrolled
    /// (never falls back to device passcode).
    let isAvailable: Bool
    /// Detected biometric modality (`.faceID`, `.touchID`, `.opticID`, or `.none`).
    let biometryType: LABiometryType
    /// Current `LAContext.evaluatedPolicyDomainState` digest source bytes when biometrics are enrolled.
    let domainState: Data?
    /// Plain-language reason biometrics are unavailable, when `isAvailable == false`.
    let unavailableReason: String?
}

/// Typed errors thrown by `KeychainTravelLockStore` when persisting, loading, or unlocking Travel Lock.
enum TravelLockStoreError: Error, Equatable, LocalizedError, Sendable {
    /// A Travel Lock policy is already active in Keychain (refuses to overwrite or shorten an active lock).
    case alreadyActive
    /// No active Travel Lock policy was found in Keychain when attempting unlock.
    case notActive
    /// Keychain could not be queried (e.g., device locked); callers MUST fail closed.
    case keychainUnavailable
    /// Cryptographic random byte generation (`SecRandomCopyBytes`) failed.
    case randomGenerationFailed(OSStatus)
    /// Creating the `.biometryCurrentSet` `SecAccessControl` object failed.
    case accessControlCreationFailed
    /// Hardware biometrics are unavailable or not enrolled and non-biometric fallback was not permitted.
    case biometryUnavailable(String)
    /// The `.biometryCurrentSet`-protected unlock nonce is gone or permanently invalidated because
    /// biometric enrollment changed after Travel Lock was activated.
    case biometricUnlockInvalidated
    /// User cancelled the biometric unlock prompt.
    case userCancelled
    /// Biometric authentication failed.
    case authenticationFailed
    /// Policy JSON serialization failed.
    case encodingFailed
    /// Policy in Keychain failed JSON decoding or integrity validation (fail-closed).
    case corruptedPolicy
    /// Underlying `TravelLockPolicy` validation or enforcement error.
    case policyError(TravelLockPolicyError)
    /// Underlying Apple Security framework `OSStatus` error code.
    case osStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .alreadyActive:
            return "Travel Lock is already active on this device and cannot be overwritten."
        case .notActive:
            return "Travel Lock is not currently active."
        case .keychainUnavailable:
            return "Travel Lock status is temporarily unavailable. Unlock your device and try again."
        case .randomGenerationFailed:
            return "Could not finish setting up Travel Lock. Please try again."
        case .accessControlCreationFailed:
            return "Could not enable biometric unlock for Travel Lock."
        case .biometryUnavailable(let reason):
            return reason
        case .biometricUnlockInvalidated:
            return "Device biometrics changed or were reset after Travel Lock was activated, so biometric unlock is no longer available. You can still send to your allowed saved addresses or recover using your backup."
        case .userCancelled:
            return "Biometric verification was cancelled."
        case .authenticationFailed:
            return "Biometric verification failed. Passcode fallback is disabled during Travel Lock."
        case .encodingFailed:
            return "Travel Lock settings could not be saved. Please try again."
        case .corruptedPolicy:
            return "Travel Lock settings could not be verified. Signing remains paused for safety."
        case .policyError(let error):
            return error.errorDescription
        case .osStatus(let status):
            return Self.message(forStatus: status)
        }
    }

    private static func message(forStatus status: OSStatus) -> String {
        switch status {
        case errSecInteractionNotAllowed:
            return "Your device is locked, so Travel Lock cannot be checked yet. Unlock your device and try again."
        case -34018: // errSecMissingEntitlement
            return "This build is missing a required system permission to use Travel Lock."
        case errSecUserCanceled:
            return "Biometric verification was cancelled."
        case errSecAuthFailed:
            return "Biometric verification failed. Passcode fallback is disabled during Travel Lock."
        default:
            return "Travel Lock could not be accessed right now (error \(status))."
        }
    }
}

/// Persists Breaker's Travel Lock policy and `.biometryCurrentSet`-protected 32-byte unlock nonce
/// exclusively in the local Data Protection Keychain.
///
/// Security invariants:
/// - **Local device only**: Every item uses `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`,
///   `kSecAttrSynchronizable = kCFBooleanFalse`, and on macOS `kSecUseDataProtectionKeychain = kCFBooleanTrue`.
///   Nothing ever syncs to iCloud Keychain or restores to another device.
/// - **Minimized Keychain footprint**: The policy item (`com.artsabintsev.breaker.travellock.policy` / `active`)
///   contains ONLY `TravelLockPolicy` JSON with SHA-256 hashes of 1...3 pinned cold-vault `scriptPubKey`s
///   (zero plaintext addresses or contact labels).
/// - **Hardware-pinned unlock nonce**: The 32-byte random unlock nonce (`com.artsabintsev.breaker.travellock.nonce` / `unlock`)
///   is protected by `SecAccessControlCreateWithFlags(..., .biometryCurrentSet)` on biometric-capable
///   hardware — zero passcode fallback, and permanently invalidated if any face/fingerprint is added or reset.
///   Reads attach a fresh `LAContext` with `localizedFallbackTitle = ""` and zero reuse duration.
/// - **Fail-closed reads**: `loadPolicy()` throws on any Keychain error other than `errSecItemNotFound`
///   and on any corrupt/tampered JSON payload; `policyPresence()` returns `.unknown` on transient errors.
/// - **Memory zeroization**: All mutable nonce and serialization buffers are scrubbed with C11 `memset_s`
///   inside `defer` blocks after releasing bridged `CFDictionary` / `CFTypeRef` handles in `autoreleasepool`.
final class KeychainTravelLockStore: @unchecked Sendable {
    /// Keychain service identifier for the serialized `TravelLockPolicy` item.
    static let defaultPolicyService = "com.artsabintsev.breaker.travellock.policy"
    /// Keychain account identifier for the active `TravelLockPolicy` item.
    static let defaultPolicyAccount = "active"

    /// Keychain service identifier for the 32-byte random `unlockNonce` item.
    static let defaultNonceService = "com.artsabintsev.breaker.travellock.nonce"
    /// Keychain account identifier for the 32-byte random `unlockNonce` item.
    static let defaultNonceAccount = "unlock"

    /// Process-wide write lock serializing Keychain mutations (`save`, `clearAll`) across all
    /// `KeychainTravelLockStore` instances so concurrent activations can never delete a live
    /// policy's unlock nonce. Never held across `LAContext` biometric UI prompts.
    private static let writeLock = NSLock()

    private let policyService: String
    private let policyAccount: String
    private let nonceService: String
    private let nonceAccount: String

    init(
        policyService: String = KeychainTravelLockStore.defaultPolicyService,
        policyAccount: String = KeychainTravelLockStore.defaultPolicyAccount,
        nonceService: String = KeychainTravelLockStore.defaultNonceService,
        nonceAccount: String = KeychainTravelLockStore.defaultNonceAccount
    ) {
        self.policyService = policyService
        self.policyAccount = policyAccount
        self.nonceService = nonceService
        self.nonceAccount = nonceAccount
    }

    // MARK: - Biometry Capability Inspection

    /// Evaluates live biometric capability and captures `LAContext.evaluatedPolicyDomainState`
    /// strictly via `.deviceOwnerAuthenticationWithBiometrics` (zero passcode fallback).
    ///
    /// Note: Call off `@MainActor` when possible because `LAContext.canEvaluatePolicy` uses XPC.
    func evaluateBiometryCapability() -> TravelLockBiometryCapability {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        context.touchIDAuthenticationAllowableReuseDuration = 0

        var nsError: NSError?
        let available = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &nsError)
        let biometryType = context.biometryType
        let domainState = available ? context.evaluatedPolicyDomainState : nil

        if available {
            return TravelLockBiometryCapability(
                isAvailable: true,
                biometryType: biometryType,
                domainState: domainState,
                unavailableReason: nil
            )
        }

        let reason: String
        if let laError = nsError as? LAError {
            switch laError.code {
            case .biometryNotEnrolled:
                reason = "Set up Face ID or Touch ID in device settings before activating biometric Travel Lock."
            case .biometryLockout:
                reason = "Biometrics are temporarily locked out. Unlock biometrics in device settings first."
            case .biometryNotAvailable:
                reason = "This device does not support Face ID or Touch ID."
            case .passcodeNotSet:
                reason = "Set a device passcode and enroll biometrics before activating Travel Lock."
            default:
                reason = "Biometric authentication is not currently available on this device."
            }
        } else {
            reason = "Biometric authentication is not currently available on this device."
        }

        return TravelLockBiometryCapability(
            isAvailable: false,
            biometryType: biometryType,
            domainState: nil,
            unavailableReason: reason
        )
    }

    // MARK: - Presence & Fail-Closed Load

    /// Metadata-only presence check for the active Travel Lock policy without reading payload bytes.
    ///
    /// Returns `.unknown` on any transient/locked Keychain error so callers fail closed.
    func policyPresence() -> KeychainItemPresence {
        var query = basePolicyQuery()
        query[kSecReturnData as String] = kCFBooleanFalse as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return .present
        case errSecItemNotFound:
            return .absent
        default:
            return .unknown
        }
    }

    /// Loads and integrity-verifies the active `TravelLockPolicy` directly from Keychain.
    ///
    /// - Returns: The verified `TravelLockPolicy`, or `nil` ONLY when `errSecItemNotFound` proves
    ///   no Travel Lock policy is stored.
    /// - Throws: `TravelLockStoreError.osStatus` on any Keychain read failure (e.g., locked device)
    ///   and `TravelLockStoreError.corruptedPolicy` on decoding/integrity failure. Callers MUST fail
    ///   closed on any thrown error.
    func loadPolicy() throws -> TravelLockPolicy? {
        var query = basePolicyQuery()
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        return try autoreleasepool {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)

            if status == errSecItemNotFound {
                return nil
            }
            guard status == errSecSuccess, var data = item as? Data else {
                throw TravelLockStoreError.osStatus(status)
            }
            item = nil
            defer {
                secureZero(&data)
            }

            do {
                let policy = try JSONDecoder().decode(TravelLockPolicy.self, from: data)
                try policy.validateIntegrity()
                return policy
            } catch {
                throw TravelLockStoreError.corruptedPolicy
            }
        }
    }

    // MARK: - Activation (Atomic Nonce + Policy Write)

    /// Generates a 32-byte cryptographically random unlock nonce, persists it in Keychain
    /// (protected by `.biometryCurrentSet` on biometric-capable hardware), and persists the
    /// integrity-validated `TravelLockPolicy` atomically.
    ///
    /// The raw 32-byte unlock nonce is scrubbed from memory via `memset_s` before returning.
    /// Refuses to overwrite an already-active Travel Lock (`TravelLockStoreError.alreadyActive`).
    func activate(
        network: AppNetwork,
        durationDays: Int,
        activatedAtBlockHeight: UInt32,
        activatedAtWallClock: Date = Date(),
        pinnedVaultScripts: [[UInt8]],
        maxFeeRateSatPerVB: UInt64 = TravelLockPolicy.defaultMaxFeeRateSatPerVB,
        maxFeePercentOfOutput: UInt64 = TravelLockPolicy.defaultMaxFeePercentOfOutput,
        absoluteFeeFloorSatoshis: UInt64 = TravelLockPolicy.defaultAbsoluteFeeFloorSatoshis,
        allowNonBiometricFallback: Bool = false
    ) throws -> TravelLockPolicy {
        let capability = evaluateBiometryCapability()
        let protectWithBiometryCurrentSet: Bool
        let domainStateBytes: [UInt8]?

        if capability.isAvailable {
            guard let rawDomainState = capability.domainState, !rawDomainState.isEmpty else {
                throw TravelLockStoreError.biometryUnavailable(
                    "Could not read biometric enrollment state. Try locking and unlocking your device first."
                )
            }
            protectWithBiometryCurrentSet = true
            domainStateBytes = Array(rawDomainState)
        } else {
            guard allowNonBiometricFallback else {
                throw TravelLockStoreError.biometryUnavailable(
                    capability.unavailableReason ?? "Biometric authentication is required to activate Travel Lock."
                )
            }
            protectWithBiometryCurrentSet = false
            domainStateBytes = nil
        }

        // Fast-fail before RNG work if a policy is already active or Keychain is unavailable.
        // The authoritative serialized check still happens inside `save(...)` under `writeLock`.
        switch policyPresence() {
        case .present:
            throw TravelLockStoreError.alreadyActive
        case .unknown:
            throw TravelLockStoreError.keychainUnavailable
        case .absent:
            break
        }

        var nonceData = try generateUnlockNonce()
        defer {
            secureZero(&nonceData)
        }
        var nonceBytes = Array(nonceData)
        defer {
            secureZero(&nonceBytes)
        }

        let policy: TravelLockPolicy
        do {
            policy = try TravelLockPolicy(
                network: network,
                durationDays: durationDays,
                activatedAtBlockHeight: activatedAtBlockHeight,
                activatedAtWallClock: activatedAtWallClock,
                pinnedVaultScripts: pinnedVaultScripts,
                maxFeeRateSatPerVB: maxFeeRateSatPerVB,
                maxFeePercentOfOutput: maxFeePercentOfOutput,
                absoluteFeeFloorSatoshis: absoluteFeeFloorSatoshis,
                unlockNonce: nonceBytes,
                biometryDomainState: domainStateBytes
            )
        } catch let error as TravelLockPolicyError {
            throw TravelLockStoreError.policyError(error)
        }

        try save(
            policy: policy,
            unlockNonce: nonceData,
            protectWithBiometryCurrentSet: protectWithBiometryCurrentSet
        )
        return policy
    }

    /// Generates `TravelLockPolicy.unlockNonceByteLength` (32) cryptographically random bytes.
    func generateUnlockNonce() throws -> Data {
        var bytes = Data(count: TravelLockPolicy.unlockNonceByteLength)
        let status: OSStatus = bytes.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress else {
                return errSecAllocate
            }
            return SecRandomCopyBytes(kSecRandomDefault, TravelLockPolicy.unlockNonceByteLength, baseAddress)
        }
        guard status == errSecSuccess else {
            secureZero(&bytes)
            throw TravelLockStoreError.randomGenerationFailed(status)
        }
        return bytes
    }

    /// Persists both `unlockNonce` and `policy` into the local Data Protection Keychain.
    ///
    /// Add-only with respect to an active policy: throws `.alreadyActive` if a policy item exists
    /// and rolls back the nonce item if persisting the policy item fails.
    func save(
        policy: TravelLockPolicy,
        unlockNonce: Data,
        protectWithBiometryCurrentSet: Bool
    ) throws {
        guard unlockNonce.count == TravelLockPolicy.unlockNonceByteLength else {
            throw TravelLockStoreError.policyError(.invalidUnlockNonceLength(unlockNonce.count))
        }
        do {
            try policy.validateIntegrity()
        } catch let error as TravelLockPolicyError {
            throw TravelLockStoreError.policyError(error)
        }
        guard policy.verifyUnlockNonce(unlockNonce) else {
            throw TravelLockStoreError.policyError(.invalidUnlockNonce)
        }

        var encodedPolicy: Data
        do {
            encodedPolicy = try JSONEncoder().encode(policy)
        } catch {
            throw TravelLockStoreError.encodingFailed
        }
        defer {
            secureZero(&encodedPolicy)
        }

        var nonceCopy = Data(unlockNonce)
        defer {
            secureZero(&nonceCopy)
        }

        // Check device-owner-auth availability before acquiring `writeLock` (never hold lock across XPC).
        let canUseOwnerAuthForNonBiometricFallback: Bool
        if !protectWithBiometryCurrentSet {
            let authCheckContext = LAContext()
            canUseOwnerAuthForNonBiometricFallback = authCheckContext.canEvaluatePolicy(
                .deviceOwnerAuthentication,
                error: nil
            )
        } else {
            canUseOwnerAuthForNonBiometricFallback = false
        }

        // Serialize the entire check -> orphan cleanup -> nonce add -> policy add sequence so two
        // racing activations can never delete each other's live unlock nonce.
        Self.writeLock.lock()
        defer {
            Self.writeLock.unlock()
        }

        switch policyPresence() {
        case .present:
            throw TravelLockStoreError.alreadyActive
        case .unknown:
            throw TravelLockStoreError.keychainUnavailable
        case .absent:
            break
        }

        // Remove any orphaned nonce item left over from an interrupted prior attempt
        // (strictly inside `writeLock` after verifying policy is `.absent`).
        _ = SecItemDelete(baseNonceQuery() as CFDictionary)

        // 1. Add the 32-byte unlock nonce item first:
        //    - Biometric hardware: `.biometryCurrentSet` (zero passcode fallback).
        //    - Explicit non-biometric fallback (e.g., Mac mini without Touch ID): `.userPresence`
        //      when device passcode/password is set, otherwise `WhenUnlockedThisDeviceOnly`.
        let nonceStatus: OSStatus = try autoreleasepool {
            var addNonceQuery = baseNonceQuery()
            addNonceQuery[kSecValueData as String] = nonceCopy

            if protectWithBiometryCurrentSet {
                var cfError: Unmanaged<CFError>?
                guard let accessControl = SecAccessControlCreateWithFlags(
                    kCFAllocatorDefault,
                    kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                    .biometryCurrentSet,
                    &cfError
                ) else {
                    _ = cfError?.takeRetainedValue()
                    addNonceQuery.removeAll()
                    throw TravelLockStoreError.accessControlCreationFailed
                }
                // Do NOT also set `kSecAttrAccessible` when `kSecAttrAccessControl` is specified.
                addNonceQuery[kSecAttrAccessControl as String] = accessControl
            } else if canUseOwnerAuthForNonBiometricFallback {
                var cfError: Unmanaged<CFError>?
                if let accessControl = SecAccessControlCreateWithFlags(
                    kCFAllocatorDefault,
                    kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                    .userPresence,
                    &cfError
                ) {
                    addNonceQuery[kSecAttrAccessControl as String] = accessControl
                } else {
                    _ = cfError?.takeRetainedValue()
                    addNonceQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                }
            } else {
                addNonceQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }

            let status = SecItemAdd(addNonceQuery as CFDictionary, nil)
            addNonceQuery.removeAll()
            return status
        }
        guard nonceStatus == errSecSuccess else {
            throw TravelLockStoreError.osStatus(nonceStatus)
        }

        // 2. Add the Travel Lock policy item.
        //    - On `errSecDuplicateItem`, a live policy already exists: NEVER delete the nonce item.
        //    - On any other failure, roll back the newly inserted nonce item we just wrote.
        let policyStatus: OSStatus = autoreleasepool {
            var addPolicyQuery = basePolicyQuery()
            addPolicyQuery[kSecValueData as String] = encodedPolicy
            addPolicyQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let status = SecItemAdd(addPolicyQuery as CFDictionary, nil)
            addPolicyQuery.removeAll()
            return status
        }

        switch policyStatus {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            throw TravelLockStoreError.alreadyActive
        default:
            _ = SecItemDelete(baseNonceQuery() as CFDictionary)
            throw TravelLockStoreError.osStatus(policyStatus)
        }
    }

    // MARK: - Post-Expiry Biometric Unlock & Clear

    /// Verifies block-height expiration, biometric enrollment continuity, and the `.biometryCurrentSet`
    /// unlock nonce, then immediately clears both Travel Lock Keychain items upon success.
    ///
    /// Security invariants:
    /// - Re-reads `TravelLockPolicy` directly from Keychain (never trusts in-memory UI state).
    /// - Enforces `currentTipHeight >= policy.unlockBlockHeight` BEFORE prompting biometrics.
    /// - Uses a fresh `LAContext` with `localizedFallbackTitle = ""` (zero passcode fallback)
    ///   and `touchIDAuthenticationAllowableReuseDuration = 0`.
    /// - Scrubs the retrieved 32-byte nonce with `memset_s` immediately after constant-time verification.
    /// - Must be invoked off `@MainActor` because Keychain biometric retrieval blocks while prompting.
    func unlockAndClear(
        currentTipHeight: UInt32?,
        localizedReason: String = "Unlock Travel Lock"
    ) throws {
        guard let policy = try loadPolicy() else {
            throw TravelLockStoreError.notActive
        }

        guard let tipHeight = currentTipHeight else {
            throw TravelLockStoreError.policyError(.chainTipUnavailable)
        }
        guard policy.isTimeLockSatisfied(currentTipHeight: tipHeight) else {
            let remaining = policy.remainingBlocks(currentTipHeight: tipHeight) ?? 1
            throw TravelLockStoreError.policyError(.timeLockNotExpired(remainingBlocks: remaining))
        }

        let hasBiometryPin = policy.biometryDomainStateHashHex != nil
        let context = LAContext()
        if hasBiometryPin {
            // Strictly suppress passcode fallback on biometric-pinned Travel Lock policies.
            context.localizedFallbackTitle = ""
        }
        context.localizedCancelTitle = "Cancel"
        context.localizedReason = localizedReason
        context.touchIDAuthenticationAllowableReuseDuration = 0

        let currentDomainState: Data?
        if hasBiometryPin {
            var nsError: NSError?
            let canBiometry = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &nsError)
            if !canBiometry {
                if let laError = nsError as? LAError {
                    switch laError.code {
                    case .biometryLockout:
                        throw TravelLockStoreError.biometryUnavailable(
                            "Biometrics are locked out. Unlock biometrics in device settings and try again."
                        )
                    case .biometryNotAvailable:
                        throw TravelLockStoreError.biometryUnavailable(
                            "Biometric hardware is currently unavailable (for example, Touch ID while a Mac lid is closed). Make biometrics available and try again."
                        )
                    case .biometryNotEnrolled, .passcodeNotSet:
                        throw TravelLockStoreError.policyError(.biometryDomainStateChanged)
                    case .userCancel, .appCancel, .systemCancel:
                        throw TravelLockStoreError.userCancelled
                    default:
                        throw TravelLockStoreError.biometryUnavailable(
                            "Biometric authentication is currently unavailable. Try again."
                        )
                    }
                }
                throw TravelLockStoreError.biometryUnavailable(
                    "Biometric authentication is currently unavailable. Try again."
                )
            }

            currentDomainState = context.evaluatedPolicyDomainState
            guard policy.verifyBiometryDomainState(currentDomainState) else {
                throw TravelLockStoreError.policyError(.biometryDomainStateChanged)
            }
        } else {
            currentDomainState = nil
        }

        var nonceData = try loadUnlockNonce(using: context, hasBiometryPin: hasBiometryPin)
        defer {
            secureZero(&nonceData)
        }
        var nonceBytes = Array(nonceData)
        defer {
            secureZero(&nonceBytes)
        }

        do {
            try policy.verifyUnlockAuthorization(
                currentTipHeight: tipHeight,
                unlockNonce: nonceBytes,
                currentBiometryDomainState: currentDomainState.map { Array($0) }
            )
        } catch let error as TravelLockPolicyError {
            throw TravelLockStoreError.policyError(error)
        }

        try clearAll()
    }

    /// Reads the raw 32-byte unlock nonce from Keychain using a fresh `LAContext` with
    /// `localizedFallbackTitle = ""` (zero passcode fallback).
    ///
    /// Callers MUST zeroize the returned `Data` buffer as soon as verification completes.
    /// Prefer `unlockAndClear(currentTipHeight:localizedReason:)` so the raw nonce never escapes this store.
    func loadUnlockNonce(localizedReason: String = "Unlock Travel Lock") throws -> Data {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        context.localizedCancelTitle = "Cancel"
        context.localizedReason = localizedReason
        context.touchIDAuthenticationAllowableReuseDuration = 0
        return try loadUnlockNonce(using: context, hasBiometryPin: true)
    }

    // MARK: - Deletion (Unlock & Panic Wipe / Fresh Reinstall Wipe)

    /// Deletes BOTH the Travel Lock policy item and the unlock nonce item via `SecItemDelete`.
    ///
    /// Always attempts both deletions even if the first returns an error so partial failure
    /// never leaves an orphaned item behind during a wipe.
    func clearAll() throws {
        Self.writeLock.lock()
        defer {
            Self.writeLock.unlock()
        }

        let policyStatus = SecItemDelete(basePolicyQuery() as CFDictionary)
        let nonceStatus = SecItemDelete(baseNonceQuery() as CFDictionary)

        if policyStatus != errSecSuccess && policyStatus != errSecItemNotFound {
            throw TravelLockStoreError.osStatus(policyStatus)
        }
        if nonceStatus != errSecSuccess && nonceStatus != errSecItemNotFound {
            throw TravelLockStoreError.osStatus(nonceStatus)
        }
    }

    // MARK: - Private Keychain Queries

    private func basePolicyQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: policyService,
            kSecAttrAccount as String: policyAccount,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        #endif
        return query
    }

    private func baseNonceQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: nonceService,
            kSecAttrAccount as String: nonceAccount,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        #endif
        return query
    }

    private func loadUnlockNonce(using context: LAContext, hasBiometryPin: Bool) throws -> Data {
        var query = baseNonceQuery()
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context

        return try autoreleasepool {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)

            switch status {
            case errSecSuccess:
                guard var data = item as? Data else {
                    item = nil
                    throw TravelLockStoreError.osStatus(errSecInternalError)
                }
                item = nil
                guard data.count == TravelLockPolicy.unlockNonceByteLength else {
                    secureZero(&data)
                    throw TravelLockStoreError.corruptedPolicy
                }
                return data
            case errSecItemNotFound:
                throw hasBiometryPin
                    ? TravelLockStoreError.biometricUnlockInvalidated
                    : TravelLockStoreError.notActive
            case errSecUserCanceled:
                throw TravelLockStoreError.userCancelled
            case errSecAuthFailed:
                throw TravelLockStoreError.authenticationFailed
            default:
                throw TravelLockStoreError.osStatus(status)
            }
        }
    }
}
