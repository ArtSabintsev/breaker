import XCTest
@testable import WalletCore

final class FeeEstimatorTests: XCTestCase {
    func testMonotonicPresetsFromEsploraEstimates() throws {
        let suggestions = try XCTUnwrap(FeeRateSuggestions.fromEsploraEstimates([
            1: 12.2,
            6: 5.4,
            24: 1.1,
        ]))
        XCTAssertEqual(suggestions.fastSatPerVb, 13)
        XCTAssertEqual(suggestions.normalSatPerVb, 6)
        XCTAssertEqual(suggestions.economySatPerVb, 2)
        XCTAssertTrue(suggestions.isLiveEstimate)
    }

    func testEmptyOrAllInvalidEsploraEstimatesReturnNil() {
        XCTAssertNil(FeeRateSuggestions.fromEsploraEstimates([:]))
        XCTAssertNil(FeeRateSuggestions.fromEsploraEstimates([1: -1.0, 6: 0.0, 24: .nan]))
        XCTAssertNil(FeeRateSuggestions.fromEsploraEstimates([1: .infinity, 6: -.infinity]))
    }

    func testHighFeeWarnings() {
        XCTAssertNil(FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: 100_000,
            feeSatoshis: 500,
            feeRateSatPerVb: 3
        ))
        XCTAssertNotNil(FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: 1_000,
            feeSatoshis: 300,
            feeRateSatPerVb: 2
        ))
        XCTAssertNotNil(FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: 10_000_000,
            feeSatoshis: 75_000,
            feeRateSatPerVb: 550
        ))
        // Absolute fee >= 100,000 sats warns even when rate < 100 sat/vB and fee < 10% of amount.
        let largeAbsoluteWarning = FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: 50_000_000,
            feeSatoshis: 3_366_000,
            feeRateSatPerVb: 99
        )
        XCTAssertNotNil(largeAbsoluteWarning)
        XCTAssertTrue(largeAbsoluteWarning?.contains("3,366,000 sats") == true)

        // All three triggered warnings are combined without early-return suppression.
        let combined = FeeWarningEvaluator.warningMessage(
            sendAmountSatoshis: 200_000,
            feeSatoshis: 150_000,
            feeRateSatPerVb: 150
        )
        XCTAssertNotNil(combined)
        XCTAssertTrue(combined?.contains("150 sat/vB") == true)
        XCTAssertTrue(combined?.contains("150,000 sats") == true)
        XCTAssertTrue(combined?.contains("75%") == true)
    }

    func testCustomFeeRateHasNoUpperCapAndEffectiveRate() {
        let suggestions = FeeRateSuggestions.mainnetFallback
        XCTAssertEqual(suggestions.satPerVb(for: .custom, custom: 0), 1)
        XCTAssertEqual(suggestions.satPerVb(for: .custom, custom: 50), 50)
        XCTAssertEqual(suggestions.satPerVb(for: .custom, custom: 99_999), 99_999)

        XCTAssertEqual(FeeRateSuggestions.effectiveSatPerVb(feeSatoshis: 282, vsize: 141), 2)
        XCTAssertEqual(FeeRateSuggestions.effectiveSatPerVb(feeSatoshis: 283, vsize: 141), 3)
        XCTAssertEqual(FeeRateSuggestions.effectiveSatPerVb(feeSatoshis: 0, vsize: 141), 1)
        XCTAssertEqual(FeeRateSuggestions.effectiveSatPerVb(feeSatoshis: 100, vsize: 0), 1)
    }

    func testFallbackIsMarkedAsNotLive() {
        XCTAssertFalse(FeeRateSuggestions.testnetFallback.isLiveEstimate)
        XCTAssertFalse(FeeRateSuggestions.mainnetFallback.isLiveEstimate)
        XCTAssertEqual(FeeRateSuggestions.fromEsploraEstimates([1: 3, 6: 2, 24: 1])?.isLiveEstimate, true)
    }

    func testServerEstimatesAreClamped() throws {
        let absurd = try XCTUnwrap(FeeRateSuggestions.fromEsploraEstimates([1: 1e300, 6: 1e12, 24: 5]))
        XCTAssertEqual(absurd.fastSatPerVb, FeeRateSuggestions.maximumServerSatPerVb)
        XCTAssertEqual(absurd.normalSatPerVb, FeeRateSuggestions.maximumServerSatPerVb)
        XCTAssertEqual(absurd.economySatPerVb, 5)
    }

    func testApproximateTypicalFee() {
        XCTAssertEqual(FeeRateSuggestions.approximateTypicalFee(satPerVb: 2).satoshis, 282)
    }

    func testWarnsAtHighFeeRate() {
        XCTAssertNotNil(FeeWarningEvaluator.warningMessage(sendAmountSatoshis: 10_000_000, feeSatoshis: 14_100, feeRateSatPerVb: 100))
        XCTAssertNil(FeeWarningEvaluator.warningMessage(sendAmountSatoshis: 10_000_000, feeSatoshis: 1_410, feeRateSatPerVb: 10))
    }

    func testMempoolPreciseFeeConversion() {
        let fees = FeeRateSuggestions.fromMempoolRecommended(
            fastest: 1.506,
            halfHour: 0.839,
            hour: 0.38,
            economy: 0.2
        )
        XCTAssertNotNil(fees)
        XCTAssertEqual(fees?.fastSatPerVb, 2)
        XCTAssertEqual(fees?.normalSatPerVb, 1)
        XCTAssertEqual(fees?.economySatPerVb, 1)
        XCTAssertEqual(fees?.isLiveEstimate, true)
    }

    func testElectrumBtcPerKvBFeeConversion() {
        let fees = FeeRateSuggestions.fromElectrumBtcPerKvB(
            fast: 0.000125,    // 12.5 sat/vB -> 13
            normal: 0.000054,  // 5.4 sat/vB -> 6
            economy: -1.0      // unavailable -> falls back to normal
        )
        XCTAssertNotNil(fees)
        XCTAssertEqual(fees?.fastSatPerVb, 13)
        XCTAssertEqual(fees?.normalSatPerVb, 6)
        XCTAssertEqual(fees?.economySatPerVb, 6)

        XCTAssertNil(FeeRateSuggestions.fromElectrumBtcPerKvB(fast: -1, normal: -1, economy: nil))
    }
}
