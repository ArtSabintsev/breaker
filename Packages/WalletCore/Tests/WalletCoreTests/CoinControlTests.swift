import Foundation
import WalletCore
import XCTest

final class CoinControlTests: XCTestCase {
    // MARK: - Helpers

    private func makeUTXO(
        txid: String = String(repeating: "a", count: 64),
        vout: UInt32 = 0,
        satoshis: UInt64,
        chain: WalletAddressChain = .receive,
        index: UInt32 = 0,
        status: UTXOConfirmationStatus = .confirmed(confirmations: 6, blockHeight: 850_000),
        isCoinbase: Bool = false
    ) -> WalletUTXO {
        let confirmations: UInt32
        let blockHeight: UInt32?
        switch status {
        case .confirmed(let c, let h):
            confirmations = c
            blockHeight = h
        case .immature(let c, _):
            confirmations = c
            blockHeight = 850_000
        case .trustedPending, .untrustedPending:
            confirmations = 0
            blockHeight = nil
        }
        return WalletUTXO(
            outpoint: UTXOOutpoint(txid: txid, vout: vout),
            amount: BitcoinAmount(satoshis: satoshis),
            chain: chain,
            derivationIndex: index,
            address: "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu",
            derivationPath: "m/84'/0'/0'/\(chain.bip44ChainIndex)/\(index)",
            confirmationStatus: status,
            confirmations: confirmations,
            blockHeight: blockHeight,
            timestamp: Date(timeIntervalSince1970: 1_720_000_000),
            isCoinbase: isCoinbase
        )
    }

    private func makePreparedInput(from utxo: WalletUTXO) -> PreparedSendInput {
        PreparedSendInput(
            outpoint: utxo.outpoint,
            amount: utxo.amount,
            chain: utxo.chain,
            derivationIndex: utxo.derivationIndex,
            address: utxo.address,
            confirmationStatus: utxo.confirmationStatus,
            confirmations: utxo.confirmations
        )
    }

    // MARK: - 1. UTXOOutpoint, Confirmation Status, Sorting, Uneconomical

    func testOutpointNormalizesCaseAndSortsDeterministically() {
        let upper = UTXOOutpoint(txid: "ABCDEF" + String(repeating: "0", count: 58), vout: 1)
        let lower = UTXOOutpoint(txid: "abcdef" + String(repeating: "0", count: 58), vout: 1)
        let vout0 = UTXOOutpoint(txid: "abcdef" + String(repeating: "0", count: 58), vout: 0)

        XCTAssertEqual(upper, lower)
        XCTAssertEqual(upper.hashValue, lower.hashValue)
        XCTAssertTrue(vout0 < lower)
        XCTAssertEqual(lower.shortDisplay, "abcdef\u{2026}0000:1")
    }

    func testTrustRanksAndUneconomicalDetection() {
        XCTAssertGreaterThan(
            UTXOConfirmationStatus.confirmed(confirmations: 1, blockHeight: 1).trustRank,
            UTXOConfirmationStatus.trustedPending.trustRank
        )
        XCTAssertGreaterThan(
            UTXOConfirmationStatus.trustedPending.trustRank,
            UTXOConfirmationStatus.untrustedPending.trustRank
        )
        XCTAssertGreaterThan(
            UTXOConfirmationStatus.untrustedPending.trustRank,
            UTXOConfirmationStatus.immature(confirmations: 50, requiredConfirmations: 100).trustRank
        )

        let smallUTXO = makeUTXO(satoshis: 680)
        XCTAssertTrue(smallUTXO.isUneconomical(atFeeRateSatPerVb: 10)) // 68 * 10 = 680
        XCTAssertFalse(smallUTXO.isUneconomical(atFeeRateSatPerVb: 9)) // 68 * 9 = 612

        let immature = makeUTXO(
            satoshis: 500_000,
            status: .immature(confirmations: 42, requiredConfirmations: 100),
            isCoinbase: true
        )
        XCTAssertTrue(immature.isImmature)
        XCTAssertFalse(immature.isSpendable)
        XCTAssertEqual(immature.remainingMaturityConfirmations, 58)
    }

    func testDefaultUTXOSortOrdersConfirmedLargestBeforePendingAndImmature() {
        let confirmedSmall = makeUTXO(txid: String(repeating: "1", count: 64), satoshis: 10_000)
        let confirmedLarge = makeUTXO(txid: String(repeating: "2", count: 64), satoshis: 100_000)
        let trusted = makeUTXO(txid: String(repeating: "3", count: 64), satoshis: 500_000, chain: .change, status: .trustedPending)
        let untrusted = makeUTXO(txid: String(repeating: "4", count: 64), satoshis: 900_000, status: .untrustedPending)
        let immature = makeUTXO(
            txid: String(repeating: "5", count: 64),
            satoshis: 1_000_000,
            status: .immature(confirmations: 10, requiredConfirmations: 100),
            isCoinbase: true
        )

        let sorted = WalletUTXOSortOrder.sorted(
            [immature, untrusted, confirmedSmall, trusted, confirmedLarge],
            by: .confirmedLargest
        )
        XCTAssertEqual(
            sorted.map(\.outpoint),
            [confirmedLarge.outpoint, confirmedSmall.outpoint, trusted.outpoint, untrusted.outpoint, immature.outpoint]
        )
    }

    // MARK: - 2. P2WPKH Weight, Varint Overhead, Overflow Safety, Dust Warnings

    func testP2WPKHWeightMatchesStandardVBytesAndVarintThresholds() {
        XCTAssertEqual(P2WPKHTransactionWeight.estimatedWeightUnits(inputCount: 0, hasChangeOutput: true), 0)
        XCTAssertEqual(P2WPKHTransactionWeight.estimatedVBytes(inputCount: 0, hasChangeOutput: true), 0)
        XCTAssertEqual(P2WPKHTransactionWeight.estimatedFeeSatoshis(inputCount: 0, hasChangeOutput: true, satPerVb: 10), 0)

        // 1-in / 2-out P2WPKH = 40 + 2 + 272 + 124 + 124 = 562 WU -> ceil(562 / 4) = 141 vB
        XCTAssertEqual(P2WPKHTransactionWeight.estimatedVBytes(inputCount: 1, hasChangeOutput: true), 141)
        // 1-in / 1-out P2WPKH = 40 + 2 + 272 + 124 = 438 WU -> ceil(438 / 4) = 110 vB
        XCTAssertEqual(P2WPKHTransactionWeight.estimatedVBytes(inputCount: 1, hasChangeOutput: false), 110)

        // CompactSize varint jumps by +8 WU (+2 vB) at 253 inputs
        let wu252 = P2WPKHTransactionWeight.estimatedWeightUnits(inputCount: 252, hasChangeOutput: false)
        let wu253 = P2WPKHTransactionWeight.estimatedWeightUnits(inputCount: 253, hasChangeOutput: false)
        XCTAssertEqual(wu253 - wu252, P2WPKHTransactionWeight.p2wpkhInputWU + 8)

        // Address output size detection
        XCTAssertEqual(P2WPKHTransactionWeight.recipientOutputVBytes(forAddress: "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu"), 31)
        XCTAssertEqual(P2WPKHTransactionWeight.recipientOutputVBytes(forAddress: "bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr"), 43)
        XCTAssertEqual(P2WPKHTransactionWeight.recipientOutputVBytes(forAddress: "3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy"), 32)
        XCTAssertEqual(P2WPKHTransactionWeight.recipientOutputVBytes(forAddress: "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"), 34)

        // Overflow safety on extreme sat/vB
        XCTAssertEqual(
            P2WPKHTransactionWeight.estimatedFeeSatoshis(inputCount: 5, hasChangeOutput: true, satPerVb: UInt64.max),
            UInt64.max
        )
        XCTAssertEqual(
            P2WPKHTransactionWeight.singleInputMarginalFeeSatoshis(satPerVb: UInt64.max),
            UInt64.max
        )

        // Exact weight-unit fee math matches BDK `FeeRate::fee_wu` (`ceil(wu * rate / 4)`) without over-rounding:
        // 1-in / 1-out = 438 WU -> at 100 sat/vB: 43,800 / 4 = 10,950 sats (NOT 110 * 100 = 11,000)
        XCTAssertEqual(
            P2WPKHTransactionWeight.estimatedFeeSatoshis(inputCount: 1, hasChangeOutput: false, satPerVb: 100),
            10_950
        )
        // Exact-fit 89,050 sat send from a 100,000 sat UTXO at 100 sat/vB must NOT be false-blocked!
        let exactFitUTXO = makeUTXO(txid: String(repeating: "e", count: 64), satoshis: 100_000)
        let exactFit = SendFundingAssessment.evaluate(
            utxos: [exactFitUTXO],
            coinSelection: .manual(outpoints: [exactFitUTXO.outpoint]),
            requestedAmountSatoshis: 89_050,
            isSendMax: false,
            feeRateSatPerVb: 100
        )
        XCTAssertEqual(exactFit.status, .coveredByConfirmed)
        XCTAssertEqual(exactFit.estimatedFeeSats, 10_950)
        XCTAssertEqual(exactFit.estimatedSurplusToFeeSats, 0)
    }

    func testFeeWarningEvaluatorSurplusToFeeThresholds() {
        // Small dust burn (150 sats, effective rate 2 vs 1 requested) should NOT trigger hard warning dialog
        XCTAssertNil(
            FeeWarningEvaluator.warningMessage(
                sendAmountSatoshis: 100_000,
                feeSatoshis: 260,
                feeRateSatPerVb: 2,
                requestedFeeRateSatPerVb: 1,
                surplusToFeeSatoshis: 150
            )
        )

        // Notable burn (>= 1000 sats) triggers warning even when fee < 10% and rate < 100 sat/vB
        let bigBurn = FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: 1_000_000,
            feeSatoshis: 2_500,
            feeRateSatPerVb: 23,
            requestedFeeRateSatPerVb: 10,
            surplusToFeeSatoshis: 1_400
        )
        XCTAssertNotNil(bigBurn)
        XCTAssertTrue(bigBurn?.contains("1,400 sats") == true)

        // >= 300 sats burn that doubles effective rate triggers warning
        let doubledRateBurn = FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: 100_000,
            feeSatoshis: 450,
            feeRateSatPerVb: 4,
            requestedFeeRateSatPerVb: 1,
            surplusToFeeSatoshis: 340
        )
        XCTAssertNotNil(doubledRateBurn)
        XCTAssertTrue(doubledRateBurn?.contains("340 sats") == true)
    }

    // MARK: - 3. SendFundingAssessment (Including Exact 0.001 + 0.001 Bug Case)

    func testExactZeroPointZeroZeroOneConfirmedPlusUnconfirmedScenario() {
        let confirmed = makeUTXO(
            txid: String(repeating: "1", count: 64),
            satoshis: 100_000,
            status: .confirmed(confirmations: 3, blockHeight: 850_000)
        )
        let unconfirmed = makeUTXO(
            txid: String(repeating: "2", count: 64),
            satoshis: 100_000,
            status: .untrustedPending
        )
        let utxos = [confirmed, unconfirmed]

        // Case A: Sending 0.001 BTC (100,000 sats) in Automatic confirmedOnly -> exact fee-overage diagnosis!
        let exactCase = SendFundingAssessment.evaluate(
            utxos: utxos,
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: 100_000,
            isSendMax: false,
            feeRateSatPerVb: 6
        )
        let expected1In1OutFee = P2WPKHTransactionWeight.estimatedFeeSatoshis(inputCount: 1, hasChangeOutput: false, satPerVb: 6)
        XCTAssertEqual(
            exactCase.status,
            .requiresUnconfirmedForFee(
                confirmedSats: 100_000,
                neededWithFeeSats: 100_000 + expected1In1OutFee,
                maxConfirmedSendSats: 100_000 - expected1In1OutFee,
                pendingAvailableSats: 100_000
            )
        )
        XCTAssertEqual(exactCase.estimatedMaxConfirmedSendSats, 100_000 - expected1In1OutFee)

        // Case B: Sending 0.0005 BTC (50,000 sats) in same wallet -> ZERO unconfirmed warning!
        let smallerSend = SendFundingAssessment.evaluate(
            utxos: utxos,
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: 50_000,
            isSendMax: false,
            feeRateSatPerVb: 6
        )
        XCTAssertEqual(smallerSend.status, .coveredByConfirmed)

        // Case C: Sending 0.0015 BTC (150,000 sats) -> requires unconfirmed for amount
        let largerSend = SendFundingAssessment.evaluate(
            utxos: utxos,
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: 150_000,
            isSendMax: false,
            feeRateSatPerVb: 6
        )
        if case .requiresUnconfirmedForAmount(let conf, let needed, let pending) = largerSend.status {
            XCTAssertEqual(conf, 100_000)
            XCTAssertGreaterThan(needed, 150_000)
            XCTAssertEqual(pending, 100_000)
        } else {
            XCTFail("Expected .requiresUnconfirmedForAmount, got \(largerSend.status)")
        }

        // Case D: Send Max Confirmed -> coveredByConfirmed, drains only 100_000 - fee
        let maxConfirmed = SendFundingAssessment.evaluate(
            utxos: utxos,
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: nil,
            isSendMax: true,
            feeRateSatPerVb: 6
        )
        XCTAssertEqual(maxConfirmed.status, .coveredByConfirmed)
        XCTAssertEqual(maxConfirmed.estimatedMaxSelectedSendSats, 100_000 - expected1In1OutFee)
    }

    func testFundingAssessmentOnlyUnconfirmedAndManualSelectionEdgeCases() {
        let pending = makeUTXO(
            txid: String(repeating: "a", count: 64),
            satoshis: 50_000,
            status: .untrustedPending
        )
        let autoOnlyPending = SendFundingAssessment.evaluate(
            utxos: [pending],
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: 10_000,
            isSendMax: false,
            feeRateSatPerVb: 2
        )
        XCTAssertEqual(autoOnlyPending.status, .onlyUnconfirmedAvailable(pendingAvailableSats: 50_000))

        // Manual selection of the pending coin succeeds and flags unconfirmed breakdown
        let manualPending = SendFundingAssessment.evaluate(
            utxos: [pending],
            coinSelection: .manual(outpoints: [pending.outpoint]),
            requestedAmountSatoshis: 10_000,
            isSendMax: false,
            feeRateSatPerVb: 2
        )
        XCTAssertEqual(
            manualPending.status,
            .manualSelectionIncludesUnconfirmed(confirmedSats: 0, trustedPendingSats: 0, untrustedPendingSats: 50_000)
        )

        // Manual selection with dust leftover reports surplus-to-fee accurately
        // 1-in/1-out at 1 sat/vB = 110 sats; 1-in/2-out at 1 sat/vB = 141 sats.
        // 50,000 - 49,700 - 110 = 190 sats surplus (< 294 dust after 2-out fee of 141).
        let manualDustSurplus = SendFundingAssessment.evaluate(
            utxos: [pending],
            coinSelection: .manual(outpoints: [pending.outpoint]),
            requestedAmountSatoshis: 49_700,
            isSendMax: false,
            feeRateSatPerVb: 1
        )
        XCTAssertNil(manualDustSurplus.estimatedChangeSats)
        XCTAssertEqual(manualDustSurplus.estimatedSurplusToFeeSats, 190)
        XCTAssertEqual(manualDustSurplus.estimatedFeeSats, 300)

        // Manual selection when previously selected coin disappeared on sync stays blocked in manual mode
        let missingOutpoint = UTXOOutpoint(txid: String(repeating: "f", count: 64), vout: 0)
        let manualGone = SendFundingAssessment.evaluate(
            utxos: [pending],
            coinSelection: .manual(outpoints: [missingOutpoint]),
            requestedAmountSatoshis: 10_000,
            isSendMax: false,
            feeRateSatPerVb: 2
        )
        XCTAssertEqual(manualGone.status, .noCoinsSelected)
    }

    // MARK: - 4. SendInputVerifier & SendOutputVerifier.verifyAllOutputs

    func testSendInputVerifierEnforcesManualEqualityConfirmedOnlyAndTrustNonDowngrade() throws {
        let u1 = makeUTXO(txid: String(repeating: "1", count: 64), vout: 0, satoshis: 100_000)
        let u2 = makeUTXO(txid: String(repeating: "2", count: 64), vout: 0, satoshis: 50_000, chain: .change, status: .trustedPending)
        let u3 = makeUTXO(txid: String(repeating: "3", count: 64), vout: 0, satoshis: 40_000, status: .untrustedPending)
        let immature = makeUTXO(
            txid: String(repeating: "4", count: 64),
            vout: 0,
            satoshis: 500_000,
            status: .immature(confirmations: 20, requiredConfirmations: 100),
            isCoinbase: true
        )

        let live: [UTXOOutpoint: SendInputVerifier.LiveUTXOState] = Dictionary(
            uniqueKeysWithValues: [u1, u2, u3, immature].map {
                ($0.outpoint, SendInputVerifier.LiveUTXOState(utxo: $0, hasPreviousTransaction: true))
            }
        )

        // Manual validation rejects empty, duplicate, unknown, immature, missing prevTx
        XCTAssertThrowsError(
            try SendInputVerifier.validateManualSelection(requestedOutpoints: [], liveUTXOsByOutpoint: live)
        ) { XCTAssertEqual($0 as? SendInputVerifier.VerificationError, .emptyManualSelection) }

        XCTAssertThrowsError(
            try SendInputVerifier.validateManualSelection(requestedOutpoints: [u1.outpoint, u1.outpoint], liveUTXOsByOutpoint: live)
        ) { XCTAssertEqual($0 as? SendInputVerifier.VerificationError, .duplicateManualSelection(u1.outpoint)) }

        XCTAssertThrowsError(
            try SendInputVerifier.validateManualSelection(requestedOutpoints: [immature.outpoint], liveUTXOsByOutpoint: live)
        ) { XCTAssertEqual($0 as? SendInputVerifier.VerificationError, .immatureInput(immature.outpoint, remainingConfirmations: 80)) }

        var missingPrevLive = live
        missingPrevLive[u1.outpoint] = SendInputVerifier.LiveUTXOState(utxo: u1, hasPreviousTransaction: false)
        XCTAssertThrowsError(
            try SendInputVerifier.validateManualSelection(requestedOutpoints: [u1.outpoint], liveUTXOsByOutpoint: missingPrevLive)
        ) { XCTAssertEqual($0 as? SendInputVerifier.VerificationError, .missingPreviousTransaction(u1.outpoint)) }

        // Automatic confirmedOnly rejects unconfirmed PSBT input
        XCTAssertThrowsError(
            try SendInputVerifier.verifyPreparedInputs(
                psbtInputOutpoints: [u2.outpoint],
                liveUTXOsByOutpoint: live,
                coinSelection: .automatic(policy: .confirmedOnly),
                totalOutputSatoshis: 49_000,
                feeSatoshis: 1_000
            )
        ) { XCTAssertEqual($0 as? SendInputVerifier.VerificationError, .unexpectedUnconfirmedInput(u2.outpoint)) }

        // Manual selection rejects BDK pulling an extra unselected UTXO
        XCTAssertThrowsError(
            try SendInputVerifier.verifyPreparedInputs(
                psbtInputOutpoints: [u1.outpoint, u2.outpoint],
                liveUTXOsByOutpoint: live,
                coinSelection: .manual(outpoints: [u1.outpoint]),
                totalOutputSatoshis: 149_000,
                feeSatoshis: 1_000
            )
        ) { error in
            guard case .manualSelectionMismatch = error as? SendInputVerifier.VerificationError else {
                return XCTFail("Expected manualSelectionMismatch, got \(error)")
            }
        }

        // Valid mixed spend (u1 confirmed + u2 trustedPending)
        let prepared = try SendInputVerifier.verifyPreparedInputs(
            psbtInputOutpoints: [u1.outpoint, u2.outpoint],
            liveUTXOsByOutpoint: live,
            coinSelection: .manual(outpoints: [u1.outpoint, u2.outpoint]),
            totalOutputSatoshis: 148_500,
            feeSatoshis: 1_500
        )
        XCTAssertEqual(prepared.totalInputSatoshis, 150_000)
        XCTAssertEqual(prepared.inputs.count, 2)

        // Pre-signing: upgrading u2 from trustedPending -> confirmed succeeds!
        var upgradedLive = live
        let u2Confirmed = makeUTXO(
            txid: u2.outpoint.txid,
            vout: u2.outpoint.vout,
            satoshis: 50_000,
            chain: .change,
            status: .confirmed(confirmations: 1, blockHeight: 850_001)
        )
        upgradedLive[u2.outpoint] = SendInputVerifier.LiveUTXOState(utxo: u2Confirmed, hasPreviousTransaction: true)
        XCTAssertNoThrow(
            try SendInputVerifier.verifyBeforeSigning(
                psbtInputOutpoints: [u1.outpoint, u2.outpoint],
                reviewedInputs: prepared.inputs,
                liveUTXOsByOutpoint: upgradedLive,
                totalOutputSatoshis: 148_500,
                feeSatoshis: 1_500
            )
        )

        // Pre-signing: per-input reorg downgrade of u1 (confirmed -> untrustedPending) in a mixed tx MUST fail!
        var reorgedLive = live
        let u1Reorged = makeUTXO(
            txid: u1.outpoint.txid,
            vout: u1.outpoint.vout,
            satoshis: 100_000,
            status: .untrustedPending
        )
        reorgedLive[u1.outpoint] = SendInputVerifier.LiveUTXOState(utxo: u1Reorged, hasPreviousTransaction: true)
        XCTAssertThrowsError(
            try SendInputVerifier.verifyBeforeSigning(
                psbtInputOutpoints: [u1.outpoint, u2.outpoint],
                reviewedInputs: prepared.inputs,
                liveUTXOsByOutpoint: reorgedLive,
                totalOutputSatoshis: 148_500,
                feeSatoshis: 1_500
            )
        ) { error in
            guard case .inputTrustDowngraded(let op, _, _) = error as? SendInputVerifier.VerificationError else {
                return XCTFail("Expected inputTrustDowngraded, got \(error)")
            }
            XCTAssertEqual(op, u1.outpoint)
        }

        // Pre-signing: spent/disappeared input fails cleanly
        var spentLive = live
        spentLive.removeValue(forKey: u2.outpoint)
        XCTAssertThrowsError(
            try SendInputVerifier.verifyBeforeSigning(
                psbtInputOutpoints: [u1.outpoint, u2.outpoint],
                reviewedInputs: prepared.inputs,
                liveUTXOsByOutpoint: spentLive,
                totalOutputSatoshis: 148_500,
                feeSatoshis: 1_500
            )
        ) { XCTAssertEqual($0 as? SendInputVerifier.VerificationError, .unknownOrSpentInput(u2.outpoint)) }

        // Post-signing input parity check
        XCTAssertNoThrow(
            try SendInputVerifier.verifyAfterSigning(
                signedInputOutpoints: [u1.outpoint, u2.outpoint],
                reviewedInputs: prepared.inputs
            )
        )
        XCTAssertThrowsError(
            try SendInputVerifier.verifyAfterSigning(
                signedInputOutpoints: [u1.outpoint, u3.outpoint],
                reviewedInputs: prepared.inputs
            )
        )
    }

    func testSendOutputVerifierVerifyAllOutputsCatchesUnownedExtraMatchingScript() {
        let externalRecipient: [UInt8] = [0x00, 0x14, 0x01, 0x02]
        let walletChange: [UInt8] = [0x00, 0x14, 0xaa, 0xbb]

        // Normal send: recipient + owned change passes
        let ok = SendOutputVerifier.verifyAllOutputs(
            outputs: [
                .init(script: externalRecipient, valueSatoshis: 30_000),
                .init(script: walletChange, valueSatoshis: 69_000),
            ],
            recipientScript: externalRecipient,
            expectedRecipientAmount: 30_000,
            isDrain: false,
            isOwnedByWallet: { $0 == walletChange }
        )
        XCTAssertEqual(ok?.recipientSatoshis, 30_000)
        XCTAssertEqual(ok?.changeSatoshis, 69_000)

        // Attack: second output paying the EXTERNAL recipient script (NOT owned by wallet!) MUST fail!
        let malicious = SendOutputVerifier.verifyAllOutputs(
            outputs: [
                .init(script: externalRecipient, valueSatoshis: 30_000),
                .init(script: externalRecipient, valueSatoshis: 69_000),
            ],
            recipientScript: externalRecipient,
            expectedRecipientAmount: 30_000,
            isDrain: false,
            isOwnedByWallet: { $0 == walletChange }
        )
        XCTAssertNil(malicious)

        // Self-send where recipient script IS owned by wallet: extra matching-script output counts as change
        let selfSend = SendOutputVerifier.verifyAllOutputs(
            outputs: [
                .init(script: walletChange, valueSatoshis: 30_000),
                .init(script: walletChange, valueSatoshis: 69_000),
            ],
            recipientScript: walletChange,
            expectedRecipientAmount: 30_000,
            isDrain: false,
            isOwnedByWallet: { $0 == walletChange }
        )
        XCTAssertEqual(selfSend?.recipientSatoshis, 30_000)
        XCTAssertEqual(selfSend?.changeSatoshis, 69_000)
    }

    func testCoinSelectionErrorParserHandlesBDK2InsufficientFundsFormats() {
        let bdkMessage = "Insufficient funds: 0.00100000 BTC available of 0.00100548 BTC needed"
        let parsed = CoinSelectionErrorParser.parseInsufficientFunds(bdkMessage)
        XCTAssertEqual(parsed?.availableSatoshis, 100_000)
        XCTAssertEqual(parsed?.neededSatoshis, 100_548)

        let satMessage = "Insufficient funds: 50000 sat available of 60548 sat needed"
        let parsedSats = CoinSelectionErrorParser.parseInsufficientFunds(satMessage)
        XCTAssertEqual(parsedSats?.availableSatoshis, 50_000)
        XCTAssertEqual(parsedSats?.neededSatoshis, 60_548)

        let generic = CoinSelectionErrorParser.parseInsufficientFunds("insufficient funds")
        XCTAssertNotNil(generic)
        XCTAssertNil(generic?.availableSatoshis)
        XCTAssertNil(generic?.neededSatoshis)

        // Leading decimal point must NOT be stripped into whole BTC (1000x trap)
        let leadingDot = CoinSelectionErrorParser.parseInsufficientFunds(
            "Insufficient funds: .001 BTC available of .002 BTC needed"
        )
        XCTAssertEqual(leadingDot?.availableSatoshis, 100_000)
        XCTAssertEqual(leadingDot?.neededSatoshis, 200_000)

        XCTAssertNil(CoinSelectionErrorParser.parseInsufficientFunds("Output below dust limit"))
    }

    func testAdversarialRound1RegressionsInFundingAssessmentAndInputVerifier() {
        let confirmed = makeUTXO(txid: String(repeating: "1", count: 64), satoshis: 100_000)
        let tinyPending = makeUTXO(
            txid: String(repeating: "2", count: 64),
            satoshis: 100, // uneconomical at 6 sat/vB (costs 408 sats to spend)
            status: .untrustedPending
        )
        let largePending = makeUTXO(
            txid: String(repeating: "3", count: 64),
            satoshis: 100_000,
            status: .untrustedPending
        )

        // 1a. Under confirmedOnly, insufficientFunds when total < needed uses consistent confirmed pool + confirmed fee
        let tooBig = SendFundingAssessment.evaluate(
            utxos: [confirmed, largePending],
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: 500_000,
            isSendMax: false,
            feeRateSatPerVb: 6
        )
        let expected1InFee = P2WPKHTransactionWeight.estimatedFeeSatoshis(inputCount: 1, hasChangeOutput: false, satPerVb: 6)
        XCTAssertEqual(
            tooBig.status,
            .insufficientFunds(availableSats: 100_000, neededWithFeeSats: 500_000 + expected1InFee)
        )

        // 1b. Uneconomical pending coin does NOT advertise pendingAvailableSats > 0 in requiresUnconfirmedForFee
        let uneconomicalPendingCase = SendFundingAssessment.evaluate(
            utxos: [confirmed, tinyPending],
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: 100_000,
            isSendMax: false,
            feeRateSatPerVb: 6
        )
        if case .requiresUnconfirmedForFee(_, _, let maxConf, let pendingAdvertised) = uneconomicalPendingCase.status {
            XCTAssertGreaterThan(maxConf, 0)
            XCTAssertEqual(pendingAdvertised, 0)
        } else {
            XCTFail("Expected .requiresUnconfirmedForFee, got \(uneconomicalPendingCase.status)")
        }

        // 1b'. Confirmed balance too small to clear dust after fee returns .dustAfterFee (never maxConfirmedSendSats == 0 misleadingly)
        let dustConfirmed = makeUTXO(txid: String(repeating: "4", count: 64), satoshis: 800)
        let dustCase = SendFundingAssessment.evaluate(
            utxos: [dustConfirmed],
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: 800,
            isSendMax: false,
            feeRateSatPerVb: 6
        )
        if case .dustAfterFee(let avail, _) = dustCase.status {
            XCTAssertEqual(avail, 800)
        } else {
            XCTFail("Expected .dustAfterFee, got \(dustCase.status)")
        }

        // 1c. confirmedFirstAllowUnconfirmed evaluates 2-input plan for 0.001 + 0.001 -> send 0.001
        let allowUnconfirmed = SendFundingAssessment.evaluate(
            utxos: [confirmed, largePending],
            coinSelection: .automatic(policy: .confirmedFirstAllowUnconfirmed),
            requestedAmountSatoshis: 100_000,
            isSendMax: false,
            feeRateSatPerVb: 6
        )
        XCTAssertEqual(allowUnconfirmed.estimatedInputCount, 2)
        XCTAssertEqual(
            allowUnconfirmed.status,
            .manualSelectionIncludesUnconfirmed(confirmedSats: 100_000, trustedPendingSats: 0, untrustedPendingSats: 100_000)
        )

        // 6a. Duplicate UTXOs in caller array never crash evaluateManual
        let dupSafe = SendFundingAssessment.evaluate(
            utxos: [confirmed, confirmed],
            coinSelection: .manual(outpoints: [confirmed.outpoint]),
            requestedAmountSatoshis: 10_000,
            isSendMax: false,
            feeRateSatPerVb: 2
        )
        XCTAssertEqual(dupSafe.status, .coveredByConfirmed)

        // 6b. Direct verifyPreparedInputs rejects duplicate manual outpoints
        let live: [UTXOOutpoint: SendInputVerifier.LiveUTXOState] = [
            confirmed.outpoint: .init(utxo: confirmed, hasPreviousTransaction: true),
        ]
        XCTAssertThrowsError(
            try SendInputVerifier.verifyPreparedInputs(
                psbtInputOutpoints: [confirmed.outpoint],
                liveUTXOsByOutpoint: live,
                coinSelection: .manual(outpoints: [confirmed.outpoint, confirmed.outpoint]),
                totalOutputSatoshis: 99_000,
                feeSatoshis: 1_000
            )
        ) { XCTAssertEqual($0 as? SendInputVerifier.VerificationError, .duplicateManualSelection(confirmed.outpoint)) }
    }
}
