import XCTest
@testable import WalletCore

final class TravelLockPolicyTests: XCTestCase {
    // Sample canonical scriptPubKeys (P2WPKH, P2TR, P2WSH)
    private let vaultScript1: [UInt8] = [0x00, 0x14] + [UInt8](repeating: 0x11, count: 20)
    private let vaultScript2: [UInt8] = [0x51, 0x20] + [UInt8](repeating: 0x22, count: 32)
    private let vaultScript3: [UInt8] = [0x00, 0x20] + [UInt8](repeating: 0x33, count: 32)
    private let attackerScript: [UInt8] = [0x00, 0x14] + [UInt8](repeating: 0xaa, count: 20)
    private let sampleNonce: [UInt8] = Array(0..<32)
    private let sampleDomainState: [UInt8] = [0xde, 0xad, 0xbe, 0xef, 0x01, 0x02, 0x03, 0x04]

    private func makePolicy(
        network: AppNetwork = .mainnet,
        durationDays: Int = 7,
        activatedAtBlockHeight: UInt32 = 890_000,
        activatedAtWallClock: Date = Date(timeIntervalSince1970: 1_700_000_000),
        pinnedVaultScripts: [[UInt8]]? = nil,
        maxFeeRateSatPerVB: UInt64 = TravelLockPolicy.defaultMaxFeeRateSatPerVB,
        maxFeePercentOfOutput: UInt64 = TravelLockPolicy.defaultMaxFeePercentOfOutput,
        absoluteFeeFloorSatoshis: UInt64 = TravelLockPolicy.defaultAbsoluteFeeFloorSatoshis,
        unlockNonce: [UInt8]? = nil,
        biometryDomainState: [UInt8]? = nil
    ) throws -> TravelLockPolicy {
        try TravelLockPolicy(
            network: network,
            durationDays: durationDays,
            activatedAtBlockHeight: activatedAtBlockHeight,
            activatedAtWallClock: activatedAtWallClock,
            pinnedVaultScripts: pinnedVaultScripts ?? [vaultScript1],
            maxFeeRateSatPerVB: maxFeeRateSatPerVB,
            maxFeePercentOfOutput: maxFeePercentOfOutput,
            absoluteFeeFloorSatoshis: absoluteFeeFloorSatoshis,
            unlockNonce: unlockNonce ?? sampleNonce,
            biometryDomainState: biometryDomainState
        )
    }

    // MARK: - Duration & Block-Height Arithmetic (Zero #if DEBUG Shortcuts)

    func testValidDurationBounds1Through30Days() throws {
        let baseHeight: UInt32 = 900_000
        let activationDate = Date(timeIntervalSince1970: 1_750_000_000)

        let oneDay = try makePolicy(
            durationDays: 1,
            activatedAtBlockHeight: baseHeight,
            activatedAtWallClock: activationDate
        )
        XCTAssertEqual(oneDay.durationDays, 1)
        XCTAssertEqual(oneDay.unlockBlockHeight, baseHeight + 144)
        XCTAssertEqual(oneDay.minimumUnlockWallClock, activationDate.addingTimeInterval(86_400))

        let thirtyDays = try makePolicy(
            durationDays: 30,
            activatedAtBlockHeight: baseHeight,
            activatedAtWallClock: activationDate
        )
        XCTAssertEqual(thirtyDays.durationDays, 30)
        XCTAssertEqual(thirtyDays.unlockBlockHeight, baseHeight + 30 * 144)
        XCTAssertEqual(thirtyDays.unlockBlockHeight, baseHeight + 4_320)
        XCTAssertEqual(thirtyDays.minimumUnlockWallClock, activationDate.addingTimeInterval(30 * 86_400))
    }

    func testRejectsOutOfRangeDurationDays() {
        for invalid in [Int.min, -1, 0, 31, 365, Int.max] {
            XCTAssertThrowsError(try makePolicy(durationDays: invalid)) { error in
                XCTAssertEqual(error as? TravelLockPolicyError, .invalidDurationDays(invalid))
            }
        }
    }

    func testRejectsZeroActivationBlockHeight() {
        XCTAssertThrowsError(try makePolicy(activatedAtBlockHeight: 0)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidActivationBlockHeight)
        }
    }

    func testBlockHeightOverflowProtection() throws {
        // Exact boundary that fits in UInt32 for 1 day (144 blocks)
        let maxSafeOneDay = UInt32.max - 144
        let policy = try makePolicy(durationDays: 1, activatedAtBlockHeight: maxSafeOneDay)
        XCTAssertEqual(policy.unlockBlockHeight, UInt32.max)
        XCTAssertEqual(policy.remainingBlocks(currentTipHeight: UInt32.max), 0)
        XCTAssertTrue(policy.isTimeLockSatisfied(currentTipHeight: UInt32.max))
        XCTAssertFalse(policy.isTimeLockSatisfied(currentTipHeight: UInt32.max - 1))

        // One block higher overflows UInt32
        XCTAssertThrowsError(try makePolicy(durationDays: 1, activatedAtBlockHeight: maxSafeOneDay + 1)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .blockHeightOverflow)
        }

        // 30-day boundary (4,320 blocks)
        let maxSafeThirtyDays = UInt32.max - 4_320
        let policy30 = try makePolicy(durationDays: 30, activatedAtBlockHeight: maxSafeThirtyDays)
        XCTAssertEqual(policy30.unlockBlockHeight, UInt32.max)

        XCTAssertThrowsError(try makePolicy(durationDays: 30, activatedAtBlockHeight: maxSafeThirtyDays + 1)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .blockHeightOverflow)
        }

        XCTAssertThrowsError(try makePolicy(durationDays: 1, activatedAtBlockHeight: UInt32.max)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .blockHeightOverflow)
        }
    }

    // MARK: - Fail-Closed Tip & Clock Independence

    func testFailClosedWhenTipHeightIsNil() throws {
        let policy = try makePolicy(durationDays: 1, activatedAtBlockHeight: 890_000)

        XCTAssertNil(policy.remainingBlocks(currentTipHeight: nil))
        XCTAssertFalse(policy.isTimeLockSatisfied(currentTipHeight: nil))
        XCTAssertNil(policy.estimatedRemainingTimeInterval(currentTipHeight: nil))
        XCTAssertEqual(policy.progressFraction(currentTipHeight: nil), 0.0)

        XCTAssertThrowsError(
            try policy.verifyUnlockAuthorization(
                currentTipHeight: nil,
                unlockNonce: sampleNonce,
                currentBiometryDomainState: nil
            )
        ) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .chainTipUnavailable)
        }
    }

    func testClockForwardBy31DaysDoesNotUnlockBeforeBlockHeight() throws {
        // Policy activated 31 days ago in wall-clock time (simulating device clock advanced +31 days),
        // yet synced Bitcoin block height is still 1 block shy of unlockBlockHeight.
        let thirtyOneDaysAgo = Date().addingTimeInterval(-31 * 86_400)
        let policy = try makePolicy(
            durationDays: 1,
            activatedAtBlockHeight: 890_000,
            activatedAtWallClock: thirtyOneDaysAgo
        )
        XCTAssertLessThan(policy.minimumUnlockWallClock, Date())

        let oneBlockShort = policy.unlockBlockHeight - 1
        XCTAssertEqual(policy.remainingBlocks(currentTipHeight: oneBlockShort), 1)
        XCTAssertFalse(policy.isTimeLockSatisfied(currentTipHeight: oneBlockShort))

        XCTAssertThrowsError(
            try policy.verifyUnlockAuthorization(
                currentTipHeight: oneBlockShort,
                unlockNonce: sampleNonce,
                currentBiometryDomainState: nil
            )
        ) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .timeLockNotExpired(remainingBlocks: 1))
        }

        // Reaching exact unlockBlockHeight satisfies the time lock
        XCTAssertEqual(policy.remainingBlocks(currentTipHeight: policy.unlockBlockHeight), 0)
        XCTAssertTrue(policy.isTimeLockSatisfied(currentTipHeight: policy.unlockBlockHeight))
        XCTAssertEqual(policy.progressFraction(currentTipHeight: policy.unlockBlockHeight), 1.0)
        XCTAssertEqual(policy.estimatedRemainingTimeInterval(currentTipHeight: policy.unlockBlockHeight), 0)

        // Tip behind activation height (e.g. reorg) reports full remaining blocks and 0% progress
        XCTAssertEqual(policy.remainingBlocks(currentTipHeight: 889_990), 154)
        XCTAssertEqual(policy.progressFraction(currentTipHeight: 889_990), 0.0)
    }

    // MARK: - Minimized Keychain Footprint & Pinned Cold-Vault Allowlist

    func testPinnedVaultHashingAndAllowlistBoundaries() throws {
        // 0 vaults rejected
        XCTAssertThrowsError(try makePolicy(pinnedVaultScripts: [])) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidPinnedVaultCount(count: 0, min: 1, max: 3))
        }

        // 4 vaults rejected
        let fourthScript: [UInt8] = [0x00, 0x14] + [UInt8](repeating: 0x44, count: 20)
        XCTAssertThrowsError(
            try makePolicy(pinnedVaultScripts: [vaultScript1, vaultScript2, vaultScript3, fourthScript])
        ) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidPinnedVaultCount(count: 4, min: 1, max: 3))
        }

        // Empty script rejected
        XCTAssertThrowsError(try makePolicy(pinnedVaultScripts: [[]])) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .emptyVaultScript)
        }

        // Duplicate vault scripts rejected
        XCTAssertThrowsError(try makePolicy(pinnedVaultScripts: [vaultScript1, vaultScript1])) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .duplicateVaultDestination)
        }

        // 3 distinct vaults accepted and stored strictly as 64-char lowercase SHA-256 hex digests
        let policy = try makePolicy(pinnedVaultScripts: [vaultScript1, vaultScript2, vaultScript3])
        XCTAssertEqual(policy.pinnedVaultScriptHashes.count, 3)
        for hash in policy.pinnedVaultScriptHashes {
            XCTAssertTrue(TravelLockPolicy.isValidSHA256Hex(hash))
        }
        XCTAssertEqual(policy.pinnedVaultScriptHashes[0], TravelLockPolicy.scriptHashHex(for: vaultScript1))

        XCTAssertTrue(policy.isPinnedVaultScript(vaultScript1))
        XCTAssertTrue(policy.isPinnedVaultScript(Data(vaultScript2)))
        XCTAssertTrue(policy.isPinnedVaultScript(vaultScript3))
        XCTAssertFalse(policy.isPinnedVaultScript(attackerScript))
        XCTAssertFalse(policy.isPinnedVaultScript([]))

        XCTAssertNoThrow(try policy.validateRecipientScript(vaultScript2))
        XCTAssertThrowsError(try policy.validateRecipientScript(attackerScript)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .recipientNotPinnedVault)
        }

        // External outputs validation (RBF / multi-output check)
        let allowedOutputs = [
            SendOutputVerifier.Output(script: vaultScript1, valueSatoshis: 100_000),
            SendOutputVerifier.Output(script: vaultScript3, valueSatoshis: 200_000),
        ]
        XCTAssertNoThrow(try policy.validateAllExternalOutputsArePinnedVaults(allowedOutputs))

        // Self-only (0 external outputs: RBF cancel / CPFP) allowed
        XCTAssertNoThrow(try policy.validateAllExternalOutputsArePinnedVaults([]))

        // Any single unpinned external output fails closed
        let mixedOutputs = [
            SendOutputVerifier.Output(script: vaultScript1, valueSatoshis: 100_000),
            SendOutputVerifier.Output(script: attackerScript, valueSatoshis: 1_000),
        ]
        XCTAssertThrowsError(try policy.validateAllExternalOutputsArePinnedVaults(mixedOutputs)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .recipientNotPinnedVault)
        }
    }

    func testSerializedJSONContainsZeroPlaintextAddressesOrRawNonce() throws {
        let policy = try makePolicy(
            pinnedVaultScripts: [vaultScript1, vaultScript2],
            biometryDomainState: sampleDomainState
        )
        let encoded = try JSONEncoder().encode(policy)
        let jsonString = String(decoding: encoded, as: UTF8.self)

        // Ensure raw scripts, raw nonce, and raw domain state bytes do not appear in serialized JSON.
        let rawScript1Hex = vaultScript1.map { String(format: "%02x", $0) }.joined()
        let rawNonceHex = sampleNonce.map { String(format: "%02x", $0) }.joined()
        XCTAssertFalse(jsonString.contains(rawScript1Hex))
        XCTAssertFalse(jsonString.contains(rawNonceHex))
        XCTAssertFalse(jsonString.contains("deadbeef"))

        // Verify minimized Keychain schema contains strictly hashed digests and zero address/label keys.
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let forbiddenKeys = ["address", "addresses", "pinnedAddresses", "label", "labels", "name", "scriptPubKey", "unlockNonce"]
        for forbiddenKey in forbiddenKeys {
            XCTAssertNil(jsonObject[forbiddenKey], "Unexpected plaintext/secret key \(forbiddenKey) in serialized policy")
        }
        let storedHashes = try XCTUnwrap(jsonObject["pinnedVaultScriptHashes"] as? [String])
        XCTAssertEqual(storedHashes.count, 2)
        for hash in storedHashes {
            XCTAssertTrue(TravelLockPolicy.isValidSHA256Hex(hash))
        }

        // Round-trip decode succeeds
        let decoded = try JSONDecoder().decode(TravelLockPolicy.self, from: encoded)
        XCTAssertEqual(decoded, policy)

        // Description and Mirror redact hashes
        XCTAssertFalse(policy.description.contains(policy.unlockNonceHashHex))
        XCTAssertFalse(policy.debugDescription.contains(policy.unlockNonceHashHex))
        let mirrorDump = String(reflecting: policy)
        XCTAssertFalse(mirrorDump.contains(policy.unlockNonceHashHex))
    }

    // MARK: - Network Isolation

    func testNetworkMismatchRejected() throws {
        let policy = try makePolicy(network: .mainnet)
        XCTAssertNoThrow(try policy.validateNetwork(.mainnet))
        XCTAssertThrowsError(try policy.validateNetwork(.testnet4)) { error in
            XCTAssertEqual(
                error as? TravelLockPolicyError,
                .networkMismatch(lockedNetwork: .mainnet, attemptedNetwork: .testnet4)
            )
        }
        XCTAssertThrowsError(try policy.validateNetwork(.signet)) { error in
            XCTAssertEqual(
                error as? TravelLockPolicyError,
                .networkMismatch(lockedNetwork: .mainnet, attemptedNetwork: .signet)
            )
        }
    }

    // MARK: - Fee & RBF Griefing Caps (Overflow-Safe)

    func testFeeRateAndPercentageCaps() throws {
        let policy = try makePolicy(
            maxFeeRateSatPerVB: 500,
            maxFeePercentOfOutput: 10,
            absoluteFeeFloorSatoshis: 15_000
        )

        // Normal send: 100 sat/vB, 141 vB -> 14,100 sats fee (<= 15,000 floor) on 50,000 sat output -> allowed
        XCTAssertNoThrow(try policy.validateFee(feeSatoshis: 14_100, vsize: 141, recipientOutputSatoshis: 50_000))

        // Exact absolute floor (15,000 sats) on 50,000 sat output at 150 sat/vB -> allowed
        XCTAssertNoThrow(try policy.validateFee(feeSatoshis: 15_000, vsize: 100, recipientOutputSatoshis: 50_000))

        // Just above absolute floor (15,001 sats) on 150,000 sat output (> 10%) -> rejected
        XCTAssertThrowsError(
            try policy.validateFee(feeSatoshis: 15_001, vsize: 100, recipientOutputSatoshis: 150_000)
        ) { error in
            XCTAssertEqual(
                error as? TravelLockPolicyError,
                .feePercentExceedsCap(
                    feeSatoshis: 15_001,
                    outputSatoshis: 150_000,
                    maxPercent: 10,
                    floorSatoshis: 15_000
                )
            )
        }

        // Exact 10% boundary above floor: 20,000 sats on 200,000 sat output at 200 sat/vB -> allowed
        XCTAssertNoThrow(try policy.validateFee(feeSatoshis: 20_000, vsize: 100, recipientOutputSatoshis: 200_000))

        // 20,001 sats on 200,000 sat output -> rejected (> 10%)
        XCTAssertThrowsError(
            try policy.validateFee(feeSatoshis: 20_001, vsize: 100, recipientOutputSatoshis: 200_000)
        ) { error in
            XCTAssertEqual(
                error as? TravelLockPolicyError,
                .feePercentExceedsCap(
                    feeSatoshis: 20_001,
                    outputSatoshis: 200_000,
                    maxPercent: 10,
                    floorSatoshis: 15_000
                )
            )
        }

        // Exact 500 sat/vB boundary: 50,000 sats / 100 vB on 1,000,000 sat output -> allowed
        XCTAssertNoThrow(try policy.validateFee(feeSatoshis: 50_000, vsize: 100, recipientOutputSatoshis: 1_000_000))

        // Fractional overflow over 500 sat/vB: 50,001 sats / 100 vB -> ceiling 501 sat/vB -> rejected
        XCTAssertThrowsError(
            try policy.validateFee(feeSatoshis: 50_001, vsize: 100, recipientOutputSatoshis: 1_000_000)
        ) { error in
            XCTAssertEqual(
                error as? TravelLockPolicyError,
                .feeRateExceedsCap(actualSatPerVB: 501, maxSatPerVB: 500)
            )
        }

        // Fee rate cap applies even below absoluteFeeFloorSatoshis: 5,001 sats on 10 vB (501 sat/vB) -> rejected
        XCTAssertThrowsError(
            try policy.validateFee(feeSatoshis: 5_001, vsize: 10, recipientOutputSatoshis: 1_000_000)
        ) { error in
            XCTAssertEqual(
                error as? TravelLockPolicyError,
                .feeRateExceedsCap(actualSatPerVB: 501, maxSatPerVB: 500)
            )
        }

        // Pre-build fee rate validation
        XCTAssertNoThrow(try policy.validateFeeRate(satPerVB: 500))
        XCTAssertThrowsError(try policy.validateFeeRate(satPerVB: 501)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .feeRateExceedsCap(actualSatPerVB: 501, maxSatPerVB: 500))
        }

        // Zero vsize / zero output fail closed
        XCTAssertThrowsError(try policy.validateFee(feeSatoshis: 1_000, vsize: 0, recipientOutputSatoshis: 100_000)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidTransactionVsize)
        }
        XCTAssertThrowsError(try policy.validateFee(feeSatoshis: 1_000, vsize: 100, recipientOutputSatoshis: 0)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidOutputAmount)
        }
    }

    func testFeeValidationExtremeUInt64OverflowSafety() throws {
        let policy = try makePolicy(
            maxFeeRateSatPerVB: 500,
            maxFeePercentOfOutput: 10,
            absoluteFeeFloorSatoshis: 15_000
        )

        // UInt64.max fee against UInt64.max output with huge vsize: 100% > 10%, must reject without trapping
        XCTAssertThrowsError(
            try policy.validateFee(feeSatoshis: UInt64.max, vsize: UInt64.max, recipientOutputSatoshis: UInt64.max)
        ) { error in
            XCTAssertEqual(
                error as? TravelLockPolicyError,
                .feePercentExceedsCap(
                    feeSatoshis: UInt64.max,
                    outputSatoshis: UInt64.max,
                    maxPercent: 10,
                    floorSatoshis: 15_000
                )
            )
        }

        // UInt64.max / 10 fee against UInt64.max output with huge vsize: exact 10%, must succeed without overflow
        let exactTenPercentOfMax = UInt64.max / 10
        XCTAssertNoThrow(
            try policy.validateFee(
                feeSatoshis: exactTenPercentOfMax,
                vsize: UInt64.max,
                recipientOutputSatoshis: UInt64.max
            )
        )

        // Huge fee rate with small vsize must reject without overflow
        XCTAssertThrowsError(
            try policy.validateFee(feeSatoshis: UInt64.max, vsize: 100, recipientOutputSatoshis: UInt64.max)
        ) { error in
            if case .feeRateExceedsCap(_, let maxRate) = error as? TravelLockPolicyError {
                XCTAssertEqual(maxRate, 500)
            } else {
                XCTFail("Expected feeRateExceedsCap, got \(error)")
            }
        }
    }

    func testInvalidFeeCapConfigurationRejected() {
        XCTAssertThrowsError(try makePolicy(maxFeeRateSatPerVB: 0)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidFeeRateCap(0))
        }
        XCTAssertThrowsError(try makePolicy(maxFeePercentOfOutput: 0)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidFeePercentCap(0))
        }
        XCTAssertThrowsError(try makePolicy(maxFeePercentOfOutput: 101)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidFeePercentCap(101))
        }
    }

    // MARK: - Constant-Time Unlock Nonce & Biometry Domain State

    func testConstantTimeComparisons() {
        XCTAssertTrue(TravelLockPolicy.constantTimeEqual([1, 2, 3, 4], [1, 2, 3, 4]))
        XCTAssertFalse(TravelLockPolicy.constantTimeEqual([1, 2, 3, 4], [1, 2, 3, 5]))
        XCTAssertFalse(TravelLockPolicy.constantTimeEqual([1, 2, 3], [1, 2, 3, 4]))

        let hashA = TravelLockPolicy.sha256Hex(for: Array("alpha".utf8))
        let hashB = TravelLockPolicy.sha256Hex(for: Array("beta".utf8))
        XCTAssertTrue(TravelLockPolicy.constantTimeEqualHex(hashA, hashA))
        XCTAssertFalse(TravelLockPolicy.constantTimeEqualHex(hashA, hashB))
        // Uppercase hex must fail strict lowercase validation
        XCTAssertFalse(TravelLockPolicy.constantTimeEqualHex(hashA.uppercased(), hashA.uppercased()))
        XCTAssertFalse(TravelLockPolicy.constantTimeEqualHex("short", "short"))
    }

    func testUnlockNonceAndBiometryDomainStateVerification() throws {
        // Nonce length validation
        XCTAssertThrowsError(try makePolicy(unlockNonce: [UInt8](repeating: 1, count: 31))) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidUnlockNonceLength(31))
        }
        XCTAssertThrowsError(try makePolicy(unlockNonce: [UInt8](repeating: 1, count: 33))) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidUnlockNonceLength(33))
        }
        XCTAssertThrowsError(try makePolicy(biometryDomainState: [])) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidBiometryDomainState)
        }

        let policy = try makePolicy(
            durationDays: 2,
            activatedAtBlockHeight: 890_000,
            biometryDomainState: sampleDomainState
        )

        XCTAssertTrue(policy.verifyUnlockNonce(sampleNonce))
        XCTAssertTrue(policy.verifyUnlockNonce(Data(sampleNonce)))

        var flippedNonce = sampleNonce
        flippedNonce[31] ^= 0x01
        XCTAssertFalse(policy.verifyUnlockNonce(flippedNonce))
        XCTAssertFalse(policy.verifyUnlockNonce([]))

        XCTAssertTrue(policy.verifyBiometryDomainState(sampleDomainState))
        XCTAssertTrue(policy.verifyBiometryDomainState(Data(sampleDomainState)))

        // Nil, empty, or mutated domain state MUST fail closed when biometry was pinned
        XCTAssertFalse(policy.verifyBiometryDomainState([UInt8]?.none))
        XCTAssertFalse(policy.verifyBiometryDomainState(Data?.none))
        XCTAssertFalse(policy.verifyBiometryDomainState([UInt8]()))
        var mutatedDomainState = sampleDomainState
        mutatedDomainState[0] ^= 0x80
        XCTAssertFalse(policy.verifyBiometryDomainState(mutatedDomainState))

        // Full unlock authorization after unlockBlockHeight
        let expiredTip = policy.unlockBlockHeight
        XCTAssertNoThrow(
            try policy.verifyUnlockAuthorization(
                currentTipHeight: expiredTip,
                unlockNonce: sampleNonce,
                currentBiometryDomainState: sampleDomainState
            )
        )
        XCTAssertThrowsError(
            try policy.verifyUnlockAuthorization(
                currentTipHeight: expiredTip,
                unlockNonce: flippedNonce,
                currentBiometryDomainState: sampleDomainState
            )
        ) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidUnlockNonce)
        }
        XCTAssertThrowsError(
            try policy.verifyUnlockAuthorization(
                currentTipHeight: expiredTip,
                unlockNonce: sampleNonce,
                currentBiometryDomainState: mutatedDomainState
            )
        ) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .biometryDomainStateChanged)
        }
        XCTAssertThrowsError(
            try policy.verifyUnlockAuthorization(
                currentTipHeight: expiredTip,
                unlockNonce: sampleNonce,
                currentBiometryDomainState: nil
            )
        ) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .biometryDomainStateChanged)
        }
    }

    func testNonBiometricPolicyAllowsNilDomainState() throws {
        let policy = try makePolicy(durationDays: 1, activatedAtBlockHeight: 890_000, biometryDomainState: nil)
        XCTAssertNil(policy.biometryDomainStateHashHex)
        XCTAssertTrue(policy.verifyBiometryDomainState([UInt8]?.none))
        XCTAssertNoThrow(
            try policy.verifyUnlockAuthorization(
                currentTipHeight: policy.unlockBlockHeight,
                unlockNonce: sampleNonce,
                currentBiometryDomainState: nil
            )
        )
    }

    // MARK: - Fail-Closed Decoding Against Tampered/Corrupt Payloads

    func testTamperedJSONPayloadsFailClosedOnDecode() throws {
        let validPolicy = try makePolicy(durationDays: 7, activatedAtBlockHeight: 890_000)
        let validData = try JSONEncoder().encode(validPolicy)
        let baseObject = try XCTUnwrap(JSONSerialization.jsonObject(with: validData) as? [String: Any])

        // 1. Tampered unlockBlockHeight (shortened lock)
        var tamperedUnlock = baseObject
        tamperedUnlock["unlockBlockHeight"] = 890_001
        let tamperedUnlockData = try JSONSerialization.data(withJSONObject: tamperedUnlock)
        XCTAssertThrowsError(try JSONDecoder().decode(TravelLockPolicy.self, from: tamperedUnlockData)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .corruptedPolicy)
        }

        // 2. Tampered schema version
        var tamperedVersion = baseObject
        tamperedVersion["version"] = 99
        let tamperedVersionData = try JSONSerialization.data(withJSONObject: tamperedVersion)
        XCTAssertThrowsError(try JSONDecoder().decode(TravelLockPolicy.self, from: tamperedVersionData)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .unsupportedSchemaVersion(99))
        }

        // 3. Tampered durationDays = 0
        var tamperedDuration = baseObject
        tamperedDuration["durationDays"] = 0
        let tamperedDurationData = try JSONSerialization.data(withJSONObject: tamperedDuration)
        XCTAssertThrowsError(try JSONDecoder().decode(TravelLockPolicy.self, from: tamperedDurationData)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidDurationDays(0))
        }

        // 4. Empty pinnedVaultScriptHashes
        var tamperedVaults = baseObject
        tamperedVaults["pinnedVaultScriptHashes"] = [String]()
        let tamperedVaultsData = try JSONSerialization.data(withJSONObject: tamperedVaults)
        XCTAssertThrowsError(try JSONDecoder().decode(TravelLockPolicy.self, from: tamperedVaultsData)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidPinnedVaultCount(count: 0, min: 1, max: 3))
        }

        // 5. Malformed non-hex digest
        var tamperedNonceHash = baseObject
        tamperedNonceHash["unlockNonceHashHex"] = "not-a-valid-sha256-digest"
        let tamperedNonceHashData = try JSONSerialization.data(withJSONObject: tamperedNonceHash)
        XCTAssertThrowsError(try JSONDecoder().decode(TravelLockPolicy.self, from: tamperedNonceHashData)) { error in
            XCTAssertEqual(error as? TravelLockPolicyError, .invalidSHA256HexDigest)
        }
    }

    // MARK: - User-Facing Error Copy Hygiene

    func testUserFacingErrorDescriptionsAvoidStorageInternalsAndVaultJargon() {
        let allErrors: [TravelLockPolicyError] = [
            .unsupportedSchemaVersion(2),
            .invalidDurationDays(0),
            .invalidActivationBlockHeight,
            .blockHeightOverflow,
            .invalidPinnedVaultCount(count: 0, min: 1, max: 3),
            .emptyVaultScript,
            .duplicateVaultDestination,
            .invalidSHA256HexDigest,
            .invalidUnlockNonceLength(16),
            .invalidBiometryDomainState,
            .invalidFeeRateCap(0),
            .invalidFeePercentCap(0),
            .corruptedPolicy,
            .networkMismatch(lockedNetwork: .mainnet, attemptedNetwork: .testnet4),
            .recipientNotPinnedVault,
            .invalidTransactionVsize,
            .invalidOutputAmount,
            .feeRateExceedsCap(actualSatPerVB: 600, maxSatPerVB: 500),
            .feePercentExceedsCap(feeSatoshis: 20_000, outputSatoshis: 100_000, maxPercent: 10, floorSatoshis: 15_000),
            .chainTipUnavailable,
            .timeLockNotExpired(remainingBlocks: 10),
            .biometryDomainStateChanged,
            .invalidUnlockNonce,
        ]

        let forbiddenTerms = [
            "cold vault",
            "cold-vault",
            "cold storage",
            "hot wallet",
            "exchange",
            "keychain",
            "sha-256",
            "sha256",
            "hash",
            "icloud",
            "secure storage",
            "coercion",
            "kidnap",
            "mugging",
            "violence",
            "harm",
        ]

        for error in allErrors {
            let description = (error.errorDescription ?? "").lowercased()
            XCTAssertFalse(description.isEmpty, "Missing errorDescription for \(error)")
            for term in forbiddenTerms {
                XCTAssertFalse(
                    description.contains(term),
                    "Forbidden term '\(term)' found in \(error) description: \(description)"
                )
            }
        }
    }
}
