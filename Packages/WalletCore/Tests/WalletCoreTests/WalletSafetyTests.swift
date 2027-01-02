import XCTest
@testable import WalletCore

final class WalletSafetyTests: XCTestCase {
    func testFingerprintIsStableAndDoesNotContainAddress() {
        let address = "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"
        let first = WalletFingerprint.recordName(firstAddress: address)
        let second = WalletFingerprint.recordName(firstAddress: address.uppercased())
        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("wallet-"))
        XCTAssertFalse(first.contains("tb1q"))
        XCTAssertNotEqual(
            first,
            WalletFingerprint.recordName(firstAddress: "tb1qotheraddressxxxxxxxxxxxxxxxxxx")
        )
    }

    func testAmountUnitConversionKeepsTheSameValue() {
        XCTAssertEqual(BitcoinAmount.convertedInput("100000", from: .sats, to: .btc), "0.001")
        XCTAssertEqual(BitcoinAmount.convertedInput("0,001", from: .btc, to: .sats), "100000")
        XCTAssertEqual(BitcoinAmount.convertedInput("not-an-amount", from: .sats, to: .btc), "not-an-amount")
    }

    func testFailedSecretReadCountsAsStillPresent() {
        XCTAssertTrue(LocalSecretDeletion.secretStillPresent(loadThrew: true, loadedSecret: false))
        XCTAssertTrue(LocalSecretDeletion.secretStillPresent(loadThrew: false, loadedSecret: true))
        XCTAssertFalse(LocalSecretDeletion.secretStillPresent(loadThrew: false, loadedSecret: false))
    }

    func testSelfSendDoesNotSumChangeIntoRecipientAmount() {
        let script: [UInt8] = [0x00, 0x14] + Array(repeating: 0x11, count: 20)
        let outputs = [
            SendOutputVerifier.Output(script: script, valueSatoshis: 10_000),
            SendOutputVerifier.Output(script: script, valueSatoshis: 40_000),
        ]
        XCTAssertEqual(
            SendOutputVerifier.reviewedRecipientAmount(
                outputs: outputs,
                recipientScript: script,
                expectedAmount: 10_000,
                isDrain: false
            ),
            10_000
        )
        XCTAssertNil(
            SendOutputVerifier.reviewedRecipientAmount(
                outputs: outputs,
                recipientScript: script,
                expectedAmount: 9_000,
                isDrain: false
            )
        )
        let duplicatePayment = [
            SendOutputVerifier.Output(script: script, valueSatoshis: 10_000),
            SendOutputVerifier.Output(script: script, valueSatoshis: 10_000),
        ]
        XCTAssertNil(
            SendOutputVerifier.reviewedRecipientAmount(
                outputs: duplicatePayment,
                recipientScript: script,
                expectedAmount: 10_000,
                isDrain: false
            )
        )
        XCTAssertEqual(
            SendOutputVerifier.reviewedRecipientAmount(
                outputs: outputs,
                recipientScript: script,
                expectedAmount: nil,
                isDrain: true
            ),
            50_000
        )

        // Drain output overflow must return nil rather than saturating to UInt64.max.
        let overflowingDrain = [
            SendOutputVerifier.Output(script: script, valueSatoshis: UInt64.max),
            SendOutputVerifier.Output(script: script, valueSatoshis: 1),
        ]
        XCTAssertNil(
            SendOutputVerifier.reviewedRecipientAmount(
                outputs: overflowingDrain,
                recipientScript: script,
                expectedAmount: nil,
                isDrain: true
            )
        )
    }

    func testRejectsUnallocatedWitnessVersions() {
        // Public Bech32m witness-v2 vector with a valid checksum. Not a wallet secret.
        XCTAssertThrowsError(
            try AddressValidator.validate("tb1zqqqsyqcyq5rqwzqfpg9scrgwpugpzysnzs23v9ccrydpk8qarc0shpym8x", for: .testnet4)
        ) { error in
            XCTAssertEqual(error as? AddressValidator.ValidationError, .invalidFormat)
        }
    }
}
