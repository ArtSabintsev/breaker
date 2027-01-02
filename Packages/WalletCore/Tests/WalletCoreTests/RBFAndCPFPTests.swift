import XCTest
@testable import WalletCore

final class RBFAndCPFPTests: XCTestCase {
    private func makeUTXO(
        txid: String = String(repeating: "a", count: 64),
        vout: UInt32 = 0,
        sats: UInt64 = 100_000,
        status: UTXOConfirmationStatus = .confirmed(confirmations: 3, blockHeight: 850_000),
        confirmations: UInt32 = 3
    ) -> WalletUTXO {
        WalletUTXO(
            outpoint: UTXOOutpoint(txid: txid, vout: vout),
            amount: BitcoinAmount(satoshis: sats),
            chain: .receive,
            derivationIndex: vout,
            address: "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu",
            derivationPath: "m/84'/0'/0'/0/\(vout)",
            confirmationStatus: status,
            confirmations: confirmations,
            blockHeight: status.isConfirmed ? 850_000 : nil,
            timestamp: Date(timeIntervalSince1970: 1_720_000_000),
            isCoinbase: status.isImmature
        )
    }

    // MARK: - RBFFeePolicy Tests

    func testRBFFeePolicyRequirementsComputeBIP125Floors() throws {
        // Original tx: 141 vB, 282 sats (2 sat/vB). Replacement estimated 141 vB -> min increment 141 sats -> 423 sats (3 sat/vB).
        let reqs = try RBFFeePolicy.requirements(
            originalFeeSatoshis: 282,
            originalVsize: 141
        )
        XCTAssertEqual(reqs.originalFeeRateSatPerVb, 2)
        XCTAssertEqual(reqs.minimumFeeIncrementSatoshis, 141)
        XCTAssertEqual(reqs.minimumTotalFeeSatoshis, 423)
        XCTAssertEqual(reqs.minimumFeeRateSatPerVb, 3)
    }

    func testRBFFeePolicyLargerReplacementRequiresHigherAbsoluteFee() throws {
        // Original tx: 141 vB at 5 sat/vB (705 sats). Replacement adds a funding UTXO -> 209 vB.
        // Minimum total fee = 705 + 209 = 914 sats.
        // Minimum fee rate must be > 5 sat/vB -> 6 sat/vB.
        let reqs = try RBFFeePolicy.requirements(
            originalFeeSatoshis: 705,
            originalVsize: 141,
            estimatedReplacementVsize: 209
        )
        XCTAssertEqual(reqs.originalFeeRateSatPerVb, 5)
        XCTAssertEqual(reqs.minimumTotalFeeSatoshis, 914)
        XCTAssertEqual(reqs.minimumFeeRateSatPerVb, 6)
    }

    func testRBFFeePolicySmallerCancelReplacementEnforcesAbsoluteRule4Floor() throws {
        // Original tx: 141 vB (2 outputs) at 10 sat/vB (1,410 sats).
        // Cancel tx: 110 vB (1 output).
        // Rule 4 requires >= 1,410 + 110 = 1,520 sats -> ceil(1520 / 110) = 14 sat/vB!
        let reqs = try RBFFeePolicy.requirements(
            originalFeeSatoshis: 1_410,
            originalVsize: 141,
            estimatedReplacementVsize: 110
        )
        XCTAssertEqual(reqs.originalFeeRateSatPerVb, 10)
        XCTAssertEqual(reqs.minimumTotalFeeSatoshis, 1_520)
        XCTAssertEqual(reqs.minimumFeeRateSatPerVb, 14)

        // 11 sat/vB on 110 vB = 1,210 sats -> strictly higher rate (11 > 10), but FAILS Rule 4 absolute fee!
        XCTAssertThrowsError(
            try RBFFeePolicy.validateReplacement(
                originalFeeSatoshis: 1_410,
                originalVsize: 141,
                newFeeSatoshis: 1_210,
                newVsize: 110
            )
        ) { error in
            XCTAssertEqual(
                error as? RBFFeePolicy.ValidationError,
                .absoluteFeeIncreaseTooSmall(newFeeSatoshis: 1_210, minimumFeeSatoshis: 1_520)
            )
        }

        // 14 sat/vB on 110 vB = 1,540 sats -> passes BOTH Rule 3 and Rule 4.
        XCTAssertNoThrow(
            try RBFFeePolicy.validateReplacement(
                originalFeeSatoshis: 1_410,
                originalVsize: 141,
                newFeeSatoshis: 1_540,
                newVsize: 110
            )
        )
    }

    func testRBFFeePolicyRejectsEqualRateZeroVsizeAndOverflow() {
        XCTAssertThrowsError(
            try RBFFeePolicy.requirements(originalFeeSatoshis: 500, originalVsize: 0)
        ) { error in
            XCTAssertEqual(error as? RBFFeePolicy.ValidationError, .invalidOriginalTransaction)
        }

        XCTAssertThrowsError(
            try RBFFeePolicy.validateReplacement(
                originalFeeSatoshis: 500,
                originalVsize: 100,
                newFeeSatoshis: 500,
                newVsize: 100
            )
        ) { error in
            XCTAssertEqual(
                error as? RBFFeePolicy.ValidationError,
                .feeRateNotIncreased(currentSatPerVb: 5, minimumSatPerVb: 6)
            )
        }

        XCTAssertThrowsError(
            try RBFFeePolicy.requirements(
                originalFeeSatoshis: UInt64.max - 50,
                originalVsize: 141
            )
        ) { error in
            XCTAssertEqual(error as? RBFFeePolicy.ValidationError, .arithmeticOverflow)
        }
    }

    func testRBFFeePolicySuggestedPresetsAlwaysMeetMinimumAndStayMonotonic() {
        let lowLive = FeeRateSuggestions(fastSatPerVb: 4, normalSatPerVb: 2, economySatPerVb: 1)
        let presets = RBFFeePolicy.suggestedPresets(from: lowLive, minimumFeeRateSatPerVb: 10)
        XCTAssertGreaterThanOrEqual(presets.economy, 10)
        XCTAssertGreaterThan(presets.normal, presets.economy)
        XCTAssertGreaterThan(presets.fast, presets.normal)

        let highLive = FeeRateSuggestions(fastSatPerVb: 30, normalSatPerVb: 18, economySatPerVb: 12)
        let highPresets = RBFFeePolicy.suggestedPresets(from: highLive, minimumFeeRateSatPerVb: 5)
        XCTAssertEqual(highPresets.economy, 12)
        XCTAssertEqual(highPresets.normal, 18)
        XCTAssertEqual(highPresets.fast, 30)
    }

    // MARK: - CPFPFeeCalculator Tests

    func testCPFPFeeCalculatorExactPackageMath() throws {
        // Parent: 220 vB, 220 sats (1 sat/vB). Child: 110 vB. Combined: 330 vB.
        // Target package rate: 15 sat/vB -> total package fee = 15 * 330 = 4,950 sats.
        // Required child fee = 4,950 - 220 = 4,730 sats (~43 sat/vB child rate).
        let quote = try CPFPFeeCalculator.calculate(
            parentFeeSatoshis: 220,
            parentVsize: 220,
            childVsize: 110,
            totalInputSatoshis: 50_000,
            targetPackageFeeRateSatPerVb: 15
        )
        XCTAssertEqual(quote.parentFeeRateSatPerVb, 1)
        XCTAssertEqual(quote.packageVsize, 330)
        XCTAssertEqual(quote.childFeeSatoshis, 4_730)
        XCTAssertEqual(quote.childFeeRateSatPerVb, 43)
        XCTAssertEqual(quote.effectivePackageFeeRateSatPerVb, 15)
        XCTAssertEqual(quote.sweptOutputSatoshis, 50_000 - 4_730)
    }

    func testCPFPFeeCalculatorGuardsDustTargetRateOverflowAndMempoolLimits() {
        // Target <= parent rate rejected
        XCTAssertThrowsError(
            try CPFPFeeCalculator.calculate(
                parentFeeSatoshis: 1_000,
                parentVsize: 200,
                childVsize: 110,
                totalInputSatoshis: 50_000,
                targetPackageFeeRateSatPerVb: 5
            )
        ) { error in
            XCTAssertEqual(
                error as? CPFPFeeCalculator.CalculationError,
                .targetRateNotAboveParent(parentFeeRateSatPerVb: 5, targetSatPerVb: 5)
            )
        }

        // Dust boundary: totalInput 5,000, childFee 4,730 -> remaining 270 < 546 minimumRelayableSatoshis
        XCTAssertThrowsError(
            try CPFPFeeCalculator.calculate(
                parentFeeSatoshis: 220,
                parentVsize: 220,
                childVsize: 110,
                totalInputSatoshis: 5_000,
                targetPackageFeeRateSatPerVb: 15
            )
        ) { error in
            XCTAssertEqual(
                error as? CPFPFeeCalculator.CalculationError,
                .insufficientInputForFeeAndDust(
                    availableSatoshis: 5_000,
                    requiredFeeSatoshis: 4_730,
                    minimumOutputSatoshis: BitcoinAmount.minimumRelayableSatoshis
                )
            )
        }

        // Exact dust boundary passes: 4,730 + 546 = 5,276
        XCTAssertNoThrow(
            try CPFPFeeCalculator.calculate(
                parentFeeSatoshis: 220,
                parentVsize: 220,
                childVsize: 110,
                totalInputSatoshis: 5_276,
                targetPackageFeeRateSatPerVb: 15
            )
        )

        // Mempool ancestor count limit (> 25)
        XCTAssertThrowsError(
            try CPFPFeeCalculator.calculate(
                parentFeeSatoshis: 220,
                parentVsize: 220,
                childVsize: 110,
                totalInputSatoshis: 50_000,
                targetPackageFeeRateSatPerVb: 15,
                ancestorCountIncludingChild: 26
            )
        ) { error in
            XCTAssertEqual(
                error as? CPFPFeeCalculator.CalculationError,
                .mempoolPackageCountLimitExceeded(count: 26, limit: 25)
            )
        }

        // Mempool package size limit (> 101 kvB)
        XCTAssertThrowsError(
            try CPFPFeeCalculator.calculate(
                parentFeeSatoshis: 220,
                parentVsize: 100_950,
                childVsize: 110,
                totalInputSatoshis: 500_000,
                targetPackageFeeRateSatPerVb: 15
            )
        ) { error in
            XCTAssertEqual(
                error as? CPFPFeeCalculator.CalculationError,
                .mempoolPackageSizeLimitExceeded(vsize: 101_060, limitVsize: 101_000)
            )
        }

        // Overflow guard
        XCTAssertThrowsError(
            try CPFPFeeCalculator.calculate(
                parentFeeSatoshis: 220,
                parentVsize: 220,
                childVsize: 110,
                totalInputSatoshis: 50_000,
                targetPackageFeeRateSatPerVb: UInt64.max
            )
        ) { error in
            XCTAssertEqual(error as? CPFPFeeCalculator.CalculationError, .arithmeticOverflow)
        }

        // Immature UTXO guard
        let immature = makeUTXO(status: .immature(confirmations: 12, requiredConfirmations: 100), confirmations: 12)
        XCTAssertThrowsError(try CPFPFeeCalculator.validateMaturity(utxos: [immature])) { error in
            XCTAssertEqual(
                error as? CPFPFeeCalculator.CalculationError,
                .immatureOutput(remainingConfirmations: 88)
            )
        }
    }

    // MARK: - SendInputVerifier RBF Tests

    func testSendInputVerifierAcceptsSpentOriginalInputsPlusLiveFundingUTXO() throws {
        let origUTXO = makeUTXO(txid: String(repeating: "1", count: 64), vout: 0, sats: 100_000)
        let extraUTXO = makeUTXO(txid: String(repeating: "2", count: 64), vout: 1, sats: 50_000)

        let originalInputs = [
            origUTXO.outpoint: SendInputVerifier.LiveUTXOState(utxo: origUTXO, hasPreviousTransaction: true),
        ]
        // Notice: `origUTXO` is NOT in `liveUTXOs` because BDK marks it spent by the unconfirmed original tx!
        let liveUTXOs = [
            extraUTXO.outpoint: SendInputVerifier.LiveUTXOState(utxo: extraUTXO, hasPreviousTransaction: true),
        ]

        let result = try SendInputVerifier.verifyReplacementInputs(
            psbtInputOutpoints: [origUTXO.outpoint, extraUTXO.outpoint],
            originalTxid: String(repeating: "9", count: 64),
            originalTxIsUnconfirmed: true,
            originalTxInputsByOutpoint: originalInputs,
            liveUTXOsByOutpoint: liveUTXOs,
            requireAllOriginalInputs: true,
            totalOutputSatoshis: 147_500,
            feeSatoshis: 2_500
        )

        XCTAssertEqual(result.inputs.count, 2)
        XCTAssertEqual(result.totalInputSatoshis, 150_000)
        XCTAssertEqual(result.addedFundingCount, 1)

        // Pre-signing re-verification succeeds while still unconfirmed
        XCTAssertNoThrow(
            try SendInputVerifier.verifyReplacementBeforeSigning(
                psbtInputOutpoints: [origUTXO.outpoint, extraUTXO.outpoint],
                reviewedInputs: result.inputs,
                originalTxid: String(repeating: "9", count: 64),
                originalTxIsUnconfirmed: true,
                originalTxInputsByOutpoint: originalInputs,
                liveUTXOsByOutpoint: liveUTXOs,
                requireAllOriginalInputs: true,
                totalOutputSatoshis: 147_500,
                feeSatoshis: 2_500
            )
        )

        // If originalTx confirmed while the user was reviewing -> aborts cleanly BEFORE signing!
        XCTAssertThrowsError(
            try SendInputVerifier.verifyReplacementBeforeSigning(
                psbtInputOutpoints: [origUTXO.outpoint, extraUTXO.outpoint],
                reviewedInputs: result.inputs,
                originalTxid: String(repeating: "9", count: 64),
                originalTxIsUnconfirmed: false,
                originalTxInputsByOutpoint: originalInputs,
                liveUTXOsByOutpoint: liveUTXOs,
                requireAllOriginalInputs: true,
                totalOutputSatoshis: 147_500,
                feeSatoshis: 2_500
            )
        ) { error in
            XCTAssertEqual(
                error as? SendInputVerifier.VerificationError,
                .transactionAlreadyConfirmed(txid: String(repeating: "9", count: 64))
            )
        }
    }

    func testSendInputVerifierRejectsNonConflictingOrMissingNonWitnessUTXOReplacement() {
        let origUTXO = makeUTXO(txid: String(repeating: "1", count: 64), vout: 0, sats: 100_000)
        let otherUTXO = makeUTXO(txid: String(repeating: "2", count: 64), vout: 0, sats: 100_000)

        let originalInputs = [
            origUTXO.outpoint: SendInputVerifier.LiveUTXOState(utxo: origUTXO, hasPreviousTransaction: true),
        ]
        let liveUTXOs = [
            otherUTXO.outpoint: SendInputVerifier.LiveUTXOState(utxo: otherUTXO, hasPreviousTransaction: true),
        ]

        // Spending only `otherUTXO` does NOT conflict with originalTx -> rejected!
        XCTAssertThrowsError(
            try SendInputVerifier.verifyReplacementInputs(
                psbtInputOutpoints: [otherUTXO.outpoint],
                originalTxid: String(repeating: "9", count: 64),
                originalTxIsUnconfirmed: true,
                originalTxInputsByOutpoint: originalInputs,
                liveUTXOsByOutpoint: liveUTXOs,
                requireAllOriginalInputs: false,
                totalOutputSatoshis: 98_000,
                feeSatoshis: 2_000
            )
        ) { error in
            XCTAssertEqual(
                error as? SendInputVerifier.VerificationError,
                .noConflictingOriginalInput(originalTxid: String(repeating: "9", count: 64))
            )
        }

        // Missing non_witness_utxo rejected (CVE-2020-14199)
        let originalMissingPrevTx = [
            origUTXO.outpoint: SendInputVerifier.LiveUTXOState(utxo: origUTXO, hasPreviousTransaction: false),
        ]
        XCTAssertThrowsError(
            try SendInputVerifier.verifyReplacementInputs(
                psbtInputOutpoints: [origUTXO.outpoint],
                originalTxid: String(repeating: "9", count: 64),
                originalTxIsUnconfirmed: true,
                originalTxInputsByOutpoint: originalMissingPrevTx,
                liveUTXOsByOutpoint: [:],
                requireAllOriginalInputs: true,
                totalOutputSatoshis: 98_000,
                feeSatoshis: 2_000
            )
        ) { error in
            XCTAssertEqual(
                error as? SendInputVerifier.VerificationError,
                .missingPreviousTransaction(origUTXO.outpoint)
            )
        }
    }

    // MARK: - SendOutputVerifier RBF & Self-Only Tests

    func testSendOutputVerifierSelfOnlyRejectsAnyExternalOutput() {
        let ownScript: [UInt8] = [0x00, 0x14, 1, 2, 3]
        let externalScript: [UInt8] = [0x00, 0x14, 9, 8, 7]

        XCTAssertEqual(
            SendOutputVerifier.verifySelfOnlyOutputs(
                outputs: [SendOutputVerifier.Output(script: ownScript, valueSatoshis: 95_000)],
                expectedTotalOutputSatoshis: 95_000,
                isOwnedByWallet: { $0 == ownScript }
            ),
            95_000
        )

        // Adding any external output fails immediately
        XCTAssertNil(
            SendOutputVerifier.verifySelfOnlyOutputs(
                outputs: [
                    SendOutputVerifier.Output(script: ownScript, valueSatoshis: 94_000),
                    SendOutputVerifier.Output(script: externalScript, valueSatoshis: 1_000),
                ],
                expectedTotalOutputSatoshis: 95_000,
                isOwnedByWallet: { $0 == ownScript }
            )
        )
    }

    func testSendOutputVerifierReplacementPreservesExternalOutputsExactly() {
        let recipientScript: [UInt8] = [0x00, 0x14, 9, 8, 7]
        let changeScript: [UInt8] = [0x00, 0x14, 1, 2, 3]
        let attackerScript: [UInt8] = [0x00, 0x14, 6, 6, 6]

        let origExternal = [SendOutputVerifier.Output(script: recipientScript, valueSatoshis: 30_000)]

        // Exact external output preserved + lower change -> valid
        let valid = SendOutputVerifier.verifyReplacementOutputsPreserved(
            originalExternalOutputs: origExternal,
            replacementOutputs: [
                SendOutputVerifier.Output(script: recipientScript, valueSatoshis: 30_000),
                SendOutputVerifier.Output(script: changeScript, valueSatoshis: 68_000),
            ],
            isOwnedByWallet: { $0 == changeScript }
        )
        XCTAssertEqual(valid?.externalTotalSatoshis, 30_000)
        XCTAssertEqual(valid?.changeTotalSatoshis, 68_000)

        // Shrinking recipient output -> rejected!
        XCTAssertNil(
            SendOutputVerifier.verifyReplacementOutputsPreserved(
                originalExternalOutputs: origExternal,
                replacementOutputs: [
                    SendOutputVerifier.Output(script: recipientScript, valueSatoshis: 29_500),
                    SendOutputVerifier.Output(script: changeScript, valueSatoshis: 68_000),
                ],
                isOwnedByWallet: { $0 == changeScript }
            )
        )

        // Sneaking in an unexpected external output -> rejected!
        XCTAssertNil(
            SendOutputVerifier.verifyReplacementOutputsPreserved(
                originalExternalOutputs: origExternal,
                replacementOutputs: [
                    SendOutputVerifier.Output(script: recipientScript, valueSatoshis: 30_000),
                    SendOutputVerifier.Output(script: attackerScript, valueSatoshis: 1_000),
                    SendOutputVerifier.Output(script: changeScript, valueSatoshis: 67_000),
                ],
                isOwnedByWallet: { $0 == changeScript }
            )
        )
    }

    func testRBFInputVerifierRejectsFrozenAddedFundingButAllowsRequiredOriginalInput() throws {
        let localTxidA = String(repeating: "a", count: 64)
        let localTxidB = String(repeating: "b", count: 64)
        let localTxidC = String(repeating: "c", count: 64)
        let origOutpoint = UTXOOutpoint(txid: localTxidA, vout: 0)
        let spareFrozen = UTXOOutpoint(txid: localTxidB, vout: 1)

        let origUTXO = WalletUTXO(
            outpoint: origOutpoint,
            amount: BitcoinAmount(satoshis: 100_000),
            chain: .receive,
            derivationIndex: 0,
            address: "bc1qexample0",
            derivationPath: "m/84'/0'/0'/0/0",
            confirmationStatus: .confirmed(confirmations: 10, blockHeight: 800_000),
            confirmations: 10,
            blockHeight: 800_000,
            timestamp: nil
        )
        let spareUTXO = WalletUTXO(
            outpoint: spareFrozen,
            amount: BitcoinAmount(satoshis: 50_000),
            chain: .receive,
            derivationIndex: 1,
            address: "bc1qexample1",
            derivationPath: "m/84'/0'/0'/0/1",
            confirmationStatus: .confirmed(confirmations: 5, blockHeight: 800_005),
            confirmations: 5,
            blockHeight: 800_005,
            timestamp: nil
        )

        let origMap = [origOutpoint: SendInputVerifier.LiveUTXOState(utxo: origUTXO, hasPreviousTransaction: true)]
        let liveMap = [spareFrozen: SendInputVerifier.LiveUTXOState(utxo: spareUTXO, hasPreviousTransaction: true)]

        // Required original input is still allowed even if listed in frozenOutpoints.
        let allowed = try SendInputVerifier.verifyReplacementInputs(
            psbtInputOutpoints: [origOutpoint],
            originalTxid: localTxidC,
            originalTxIsUnconfirmed: true,
            originalTxInputsByOutpoint: origMap,
            liveUTXOsByOutpoint: liveMap,
            requireAllOriginalInputs: true,
            totalOutputSatoshis: 98_000,
            feeSatoshis: 2_000,
            frozenOutpoints: [origOutpoint]
        )
        XCTAssertEqual(allowed.totalInputSatoshis, 100_000)

        // Newly added spare funding input MUST be rejected if frozen.
        XCTAssertThrowsError(
            try SendInputVerifier.verifyReplacementInputs(
                psbtInputOutpoints: [origOutpoint, spareFrozen],
                originalTxid: localTxidC,
                originalTxIsUnconfirmed: true,
                originalTxInputsByOutpoint: origMap,
                liveUTXOsByOutpoint: liveMap,
                requireAllOriginalInputs: true,
                totalOutputSatoshis: 147_000,
                feeSatoshis: 3_000,
                frozenOutpoints: [spareFrozen]
            )
        ) { error in
            XCTAssertEqual(error as? SendInputVerifier.VerificationError, .frozenInput(spareFrozen))
        }
    }

    func testPerScriptCPFPAndFundingAssessmentWeights() {
        let localTxidA = String(repeating: "a", count: 64)
        let p2wpkhChild = CPFPFeeCalculator.estimatedChildVsize(inputCount: 2, scriptType: .bip84NativeSegwit)
        let taprootChild = CPFPFeeCalculator.estimatedChildVsize(inputCount: 2, scriptType: .bip86Taproot)
        let nestedChild = CPFPFeeCalculator.estimatedChildVsize(inputCount: 2, scriptType: .bip49NestedSegwit)
        let legacyChild = CPFPFeeCalculator.estimatedChildVsize(inputCount: 2, scriptType: .bip44Legacy)

        XCTAssertLessThan(taprootChild, nestedChild)
        XCTAssertLessThan(p2wpkhChild, nestedChild)
        XCTAssertLessThan(nestedChild, legacyChild)
        XCTAssertEqual(legacyChild, 340) // 10 + 2*148 + 34

        let smallUTXO = WalletUTXO(
            outpoint: UTXOOutpoint(txid: localTxidA, vout: 0),
            amount: BitcoinAmount(satoshis: 1_000),
            chain: .receive,
            derivationIndex: 0,
            address: "bc1qsmall",
            derivationPath: "m/84'/0'/0'/0/0",
            confirmationStatus: .confirmed(confirmations: 10, blockHeight: 800_000),
            confirmations: 10,
            blockHeight: 800_000,
            timestamp: nil
        )
        // At 10 sat/vB: Taproot (58 vB = 575 sats) is economical; Legacy (148 vB = 1,480 sats) is NOT.
        XCTAssertFalse(smallUTXO.isUneconomical(atFeeRateSatPerVb: 10, scriptType: .bip86Taproot))
        XCTAssertTrue(smallUTXO.isUneconomical(atFeeRateSatPerVb: 10, scriptType: .bip44Legacy))

        let assessmentLegacy = SendFundingAssessment.evaluate(
            utxos: [smallUTXO],
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: nil,
            isSendMax: true,
            feeRateSatPerVb: 2,
            scriptType: .bip44Legacy
        )
        let assessmentSegwit = SendFundingAssessment.evaluate(
            utxos: [smallUTXO],
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: nil,
            isSendMax: true,
            feeRateSatPerVb: 2,
            scriptType: .bip84NativeSegwit
        )
        XCTAssertGreaterThan(assessmentLegacy.estimatedFeeSats, assessmentSegwit.estimatedFeeSats)
    }
}
