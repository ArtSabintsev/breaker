import Foundation
import WalletCore
import XCTest

final class ConsolidationPlannerTests: XCTestCase {
    private func makeUTXO(
        txidChar: Character,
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
            outpoint: UTXOOutpoint(txid: String(repeating: String(txidChar), count: 64), vout: vout),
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

    func testRecommendedConfirmedOutpointsSkipsUneconomicalFrozenAndUnconfirmed() {
        // At 10 sat/vB for BIP84 (68 vB input), marginal input fee is 680 sats.
        let large = makeUTXO(txidChar: "1", satoshis: 100_000)
        let medium = makeUTXO(txidChar: "2", satoshis: 10_000)
        let exactThreshold = makeUTXO(txidChar: "3", satoshis: 680) // uneconomical (<= 680)
        let tiny = makeUTXO(txidChar: "4", satoshis: 400) // uneconomical
        let frozen = makeUTXO(txidChar: "5", satoshis: 200_000)
        let unconfirmed = makeUTXO(txidChar: "6", satoshis: 50_000, status: .trustedPending)
        let immature = makeUTXO(
            txidChar: "7",
            satoshis: 500_000,
            status: .immature(confirmations: 20, requiredConfirmations: 100),
            isCoinbase: true
        )

        let recommendation = ConsolidationPlanner.recommendedConfirmedOutpoints(
            from: [large, medium, exactThreshold, tiny, frozen, unconfirmed, immature],
            frozenOutpoints: [frozen.outpoint],
            feeRateSatPerVb: 10,
            scriptType: .bip84NativeSegwit
        )

        XCTAssertEqual(recommendation.selectedOutpoints, [large.outpoint, medium.outpoint])
        XCTAssertEqual(recommendation.skippedUneconomicalCount, 2)
    }

    func testEvaluateRequiresAtLeastTwoSpendableInputs() {
        let u1 = makeUTXO(txidChar: "a", satoshis: 50_000)
        let u2 = makeUTXO(txidChar: "b", satoshis: 60_000)

        // Single spendable coin in wallet -> insufficientAvailableCoins
        let onlyOneAvailable = ConsolidationPlanner.evaluate(
            utxos: [u1],
            selectedOutpoints: [u1.outpoint],
            feeRateSatPerVb: 5
        )
        XCTAssertEqual(onlyOneAvailable.status, .insufficientAvailableCoins(availableCount: 1))
        XCTAssertFalse(onlyOneAvailable.canConsolidate)

        // Two available, zero selected -> needsMoreSelected(0)
        let noneSelected = ConsolidationPlanner.evaluate(
            utxos: [u1, u2],
            selectedOutpoints: [],
            feeRateSatPerVb: 5
        )
        XCTAssertEqual(noneSelected.status, .needsMoreSelected(selectedCount: 0))
        XCTAssertFalse(noneSelected.canConsolidate)

        // Two available, only one selected (even if passed twice) -> needsMoreSelected(1)
        let duplicateSingle = ConsolidationPlanner.evaluate(
            utxos: [u1, u2],
            selectedOutpoints: [u1.outpoint, u1.outpoint],
            feeRateSatPerVb: 5
        )
        XCTAssertEqual(duplicateSingle.status, .needsMoreSelected(selectedCount: 1))
        XCTAssertEqual(duplicateSingle.selectedCount, 1)
        XCTAssertFalse(duplicateSingle.canConsolidate)
    }

    func testEvaluateFrozenCoinExcludedFromPoolAndSelection() {
        let u1 = makeUTXO(txidChar: "a", satoshis: 50_000)
        let u2 = makeUTXO(txidChar: "b", satoshis: 60_000)

        let assessment = ConsolidationPlanner.evaluate(
            utxos: [u1, u2],
            selectedOutpoints: [u1.outpoint, u2.outpoint],
            feeRateSatPerVb: 5,
            frozenOutpoints: [u2.outpoint]
        )

        XCTAssertEqual(assessment.status, .insufficientAvailableCoins(availableCount: 1))
        XCTAssertEqual(assessment.availableSpendableCount, 1)
        XCTAssertEqual(assessment.selectedCount, 1)
        XCTAssertFalse(assessment.canConsolidate)
    }

    func testEvaluateReadyAndComputesSingleOutputFeeAndUneconomicalFlags() {
        let u1 = makeUTXO(txidChar: "a", satoshis: 50_000)
        let u2 = makeUTXO(txidChar: "b", satoshis: 600) // uneconomical at 10 sat/vB (680 sats)
        let u3 = makeUTXO(txidChar: "c", satoshis: 25_000, status: .untrustedPending)

        let assessment = ConsolidationPlanner.evaluate(
            utxos: [u1, u2, u3],
            selectedOutpoints: [u1.outpoint, u2.outpoint, u3.outpoint],
            feeRateSatPerVb: 10,
            scriptType: .bip84NativeSegwit
        )

        XCTAssertEqual(
            assessment.status,
            .ready(includesTrustedPending: false, includesUntrustedPending: true)
        )
        XCTAssertTrue(assessment.canConsolidate)
        XCTAssertTrue(assessment.includesUnconfirmedInputs)
        XCTAssertEqual(assessment.selectedCount, 3)
        XCTAssertEqual(assessment.selectedTotalSatoshis, 75_600)
        XCTAssertEqual(assessment.uneconomicalSelectedCount, 1)
        XCTAssertEqual(assessment.uneconomicalSelectedOutpoints, [u2.outpoint])

        let expectedFee = P2WPKHTransactionWeight.estimatedFeeSatoshis(
            inputCount: 3,
            hasChangeOutput: false,
            satPerVb: 10,
            recipientOutputVBytes: WatchOnlyScriptType.bip84NativeSegwit.changeOutputVBytes,
            scriptType: .bip84NativeSegwit
        )
        XCTAssertEqual(assessment.estimatedFeeSatoshis, expectedFee)
        XCTAssertEqual(assessment.estimatedOutputSatoshis, 75_600 - expectedFee)
    }

    func testEvaluateRejectsDustAfterFee() {
        let u1 = makeUTXO(txidChar: "a", satoshis: 600)
        let u2 = makeUTXO(txidChar: "b", satoshis: 600)

        let assessment = ConsolidationPlanner.evaluate(
            utxos: [u1, u2],
            selectedOutpoints: [u1.outpoint, u2.outpoint],
            feeRateSatPerVb: 10,
            scriptType: .bip84NativeSegwit
        )

        guard case .dustAfterFee(let selectedSats, let estFee) = assessment.status else {
            return XCTFail("Expected dustAfterFee, got \(assessment.status)")
        }
        XCTAssertEqual(selectedSats, 1_200)
        XCTAssertGreaterThan(estFee, 1_200)
        XCTAssertEqual(assessment.estimatedOutputSatoshis, 0)
        XCTAssertFalse(assessment.canConsolidate)
    }

    func testEvaluateHandlesOverflowSafely() {
        let u1 = makeUTXO(txidChar: "a", satoshis: UInt64.max - 10)
        let u2 = makeUTXO(txidChar: "b", satoshis: 1_000)

        let assessment = ConsolidationPlanner.evaluate(
            utxos: [u1, u2],
            selectedOutpoints: [u1.outpoint, u2.outpoint],
            feeRateSatPerVb: 5
        )

        XCTAssertEqual(assessment.selectedTotalSatoshis, UInt64.max)
        XCTAssertTrue(assessment.canConsolidate)
    }

    func testPreparedConsolidationPreviewAggregatesInputsAndPendingTotals() {
        let u1 = makeUTXO(txidChar: "a", satoshis: 40_000)
        let u2 = makeUTXO(txidChar: "b", satoshis: 15_000, chain: .change, status: .trustedPending)
        let u3 = makeUTXO(txidChar: "c", satoshis: 10_000, status: .untrustedPending)
        let inputs = [u1, u2, u3].map {
            PreparedSendInput(
                outpoint: $0.outpoint,
                amount: $0.amount,
                chain: $0.chain,
                derivationIndex: $0.derivationIndex,
                address: $0.address,
                confirmationStatus: $0.confirmationStatus,
                confirmations: $0.confirmations
            )
        }

        let preview = PreparedConsolidationPreview(
            walletID: UUID(),
            network: .mainnet,
            destinationAddress: "bc1qnjg0jd8228aq7egyzacy8cys3knf9xvrerkf9g",
            destinationDerivationIndex: 5,
            amount: BitcoinAmount(satoshis: 63_000),
            fee: BitcoinAmount(satoshis: 2_000),
            feeRateSatPerVb: 8,
            requestedFeeRateSatPerVb: 8,
            estimatedVsize: 246,
            selectedInputs: inputs,
            psbtBase64: "cHNidP8="
        )

        XCTAssertEqual(preview.inputCount, 3)
        XCTAssertEqual(preview.totalInputAmount.satoshis, 65_000)
        XCTAssertTrue(preview.spendsUnconfirmedInputs)
        XCTAssertTrue(preview.spendsTrustedPendingInputs)
        XCTAssertTrue(preview.spendsUntrustedUnconfirmedInputs)
        XCTAssertEqual(preview.trustedPendingInputAmount.satoshis, 15_000)
        XCTAssertEqual(preview.untrustedUnconfirmedInputAmount.satoshis, 10_000)
    }
}
