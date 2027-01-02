import XCTest
@testable import WalletCore

final class TransactionConfirmationTests: XCTestCase {
    func testConfirmationCountAcrossBlockHeightsAndEdgeCases() {
        // Unconfirmed always yields 0 regardless of tip height.
        XCTAssertEqual(
            WalletTransactionItem.confirmationCount(
                isConfirmed: false,
                confirmationHeight: nil,
                chainTipHeight: 900_000
            ),
            0
        )
        XCTAssertEqual(
            WalletTransactionItem.confirmationCount(
                isConfirmed: false,
                confirmationHeight: 900_000,
                chainTipHeight: 900_005
            ),
            0
        )

        // Same height as tip = 1 confirmation.
        XCTAssertEqual(
            WalletTransactionItem.confirmationCount(
                isConfirmed: true,
                confirmationHeight: 900_000,
                chainTipHeight: 900_000
            ),
            1
        )
        // 5 blocks later = 6 confirmations.
        XCTAssertEqual(
            WalletTransactionItem.confirmationCount(
                isConfirmed: true,
                confirmationHeight: 900_000,
                chainTipHeight: 900_005
            ),
            6
        )
        // Deeply confirmed.
        XCTAssertEqual(
            WalletTransactionItem.confirmationCount(
                isConfirmed: true,
                confirmationHeight: 900_000,
                chainTipHeight: 900_141
            ),
            142
        )

        // Missing or stale chain tip never underflows and keeps confirmed tx at >= 1.
        XCTAssertEqual(
            WalletTransactionItem.confirmationCount(
                isConfirmed: true,
                confirmationHeight: 900_000,
                chainTipHeight: nil
            ),
            1
        )
        XCTAssertEqual(
            WalletTransactionItem.confirmationCount(
                isConfirmed: true,
                confirmationHeight: 900_000,
                chainTipHeight: 899_999
            ),
            1
        )
        XCTAssertEqual(
            WalletTransactionItem.confirmationCount(
                isConfirmed: true,
                confirmationHeight: nil,
                chainTipHeight: 900_000
            ),
            1
        )

        // UInt32.max overflow guard.
        XCTAssertEqual(
            WalletTransactionItem.confirmationCount(
                isConfirmed: true,
                confirmationHeight: 0,
                chainTipHeight: UInt32.max
            ),
            UInt32.max
        )
    }

    func testConfirmationLifecycleFromZeroToSixPlus() {
        let zero = makeItem(isConfirmed: false, height: nil, confirmations: 0)
        XCTAssertEqual(zero.confirmations, 0)
        XCTAssertEqual(zero.confirmationState, .unconfirmed)
        XCTAssertFalse(zero.isFullyConfirmed)
        XCTAssertEqual(zero.clampedConfirmationsForProgress, 0)
        XCTAssertEqual(zero.confirmationProgressFraction, 0.0, accuracy: 0.0001)
        XCTAssertEqual(zero.confirmationRatioLabel, "0/6")
        XCTAssertNil(zero.estimatedMinutesToFinality)

        // Confirming stages 1/6 through 5/6.
        for count in UInt32(1)...UInt32(5) {
            let item = makeItem(isConfirmed: true, height: 900_000, confirmations: count)
            XCTAssertEqual(item.confirmations, count)
            XCTAssertEqual(item.confirmationState, .confirming(confirmations: count, target: 6))
            XCTAssertFalse(item.isFullyConfirmed)
            XCTAssertEqual(item.clampedConfirmationsForProgress, Int(count))
            XCTAssertEqual(item.confirmationProgressFraction, Double(count) / 6.0, accuracy: 0.0001)
            XCTAssertEqual(item.confirmationRatioLabel, "\(count)/6")
            XCTAssertEqual(item.estimatedMinutesToFinality, Int(6 - count) * 10)
        }

        // 6/6 reaches finalized.
        let six = makeItem(isConfirmed: true, height: 900_000, confirmations: 6)
        XCTAssertEqual(six.confirmations, 6)
        XCTAssertEqual(six.confirmationState, .finalized(confirmations: 6))
        XCTAssertTrue(six.isFullyConfirmed)
        XCTAssertEqual(six.clampedConfirmationsForProgress, 6)
        XCTAssertEqual(six.confirmationProgressFraction, 1.0, accuracy: 0.0001)
        XCTAssertEqual(six.confirmationRatioLabel, "6/6")
        XCTAssertNil(six.estimatedMinutesToFinality)

        // 100 confirmations clamps ratio to 6/6 while preserving exact count.
        let deep = makeItem(isConfirmed: true, height: 900_000, confirmations: 100)
        XCTAssertEqual(deep.confirmations, 100)
        XCTAssertEqual(deep.confirmationState, .finalized(confirmations: 100))
        XCTAssertTrue(deep.isFullyConfirmed)
        XCTAssertEqual(deep.clampedConfirmationsForProgress, 6)
        XCTAssertEqual(deep.confirmationRatioLabel, "6/6")
        XCTAssertNil(deep.estimatedMinutesToFinality)
    }

    func testInitEnforcesConfirmationInvariantsAndWithConfirmationsUpdatesCachedItem() {
        // Unconfirmed cannot carry nonzero confirmations.
        let forcedZero = makeItem(isConfirmed: false, height: nil, confirmations: 4)
        XCTAssertEqual(forcedZero.confirmations, 0)
        XCTAssertEqual(forcedZero.confirmationState, .unconfirmed)

        // Confirmed cannot carry 0 confirmations.
        let forcedOne = makeItem(isConfirmed: true, height: 900_000, confirmations: 0)
        XCTAssertEqual(forcedOne.confirmations, 1)
        XCTAssertEqual(forcedOne.confirmationState, .confirming(confirmations: 1, target: 6))

        // Cached confirmed item advances cleanly as chain tip grows.
        let updated = forcedOne.withConfirmations(4)
        XCTAssertEqual(updated.txid, forcedOne.txid)
        XCTAssertEqual(updated.confirmations, 4)
        XCTAssertEqual(updated.confirmationRatioLabel, "4/6")
        XCTAssertEqual(updated.confirmationState, .confirming(confirmations: 4, target: 6))
    }

    private func makeItem(
        isConfirmed: Bool,
        height: UInt32?,
        confirmations: UInt32
    ) -> WalletTransactionItem {
        WalletTransactionItem(
            txid: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            sentSatoshis: 0,
            receivedSatoshis: 50_000,
            balanceDelta: 50_000,
            feeSatoshis: 300,
            feeRateSatPerVb: 2,
            vsize: 141,
            isConfirmed: isConfirmed,
            confirmationHeight: height,
            confirmations: confirmations,
            timestamp: Date(timeIntervalSince1970: 1_750_000_000)
        )
    }
}
