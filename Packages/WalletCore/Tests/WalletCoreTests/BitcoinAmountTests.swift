import XCTest
@testable import WalletCore

final class BitcoinAmountTests: XCTestCase {
    func testParseBTCExactIntegerArithmetic() throws {
        XCTAssertEqual(try BitcoinAmount.parseBTC("0.00000001").satoshis, 1)
        XCTAssertEqual(try BitcoinAmount.parseBTC("0.00125").satoshis, 125_000)
        XCTAssertEqual(try BitcoinAmount.parseBTC("1").satoshis, 100_000_000)
        XCTAssertEqual(try BitcoinAmount.parseBTC(".5").satoshis, 50_000_000)
        XCTAssertEqual(try BitcoinAmount.parseBTC("21000000").satoshis, 2_100_000_000_000_000)
        // Classic floating-point precision trap: 0.29 BTC * 1e8 in Double can drift
        XCTAssertEqual(try BitcoinAmount.parseBTC("0.29").satoshis, 29_000_000)
        XCTAssertEqual(try BitcoinAmount.parseBTC("19.99999999").satoshis, 1_999_999_999)
    }

    func testParseBTCRejectsInvalidInputs() {
        XCTAssertThrowsError(try BitcoinAmount.parseBTC("")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .empty)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseBTC("-0.1")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .negativeNotAllowed)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseBTC("0.000000001")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .tooManyDecimalPlaces)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseBTC("21000000.00000001")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .exceedsMaxSupply)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseBTC("1.2.3")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .invalidFormat)
        }
    }

    func testParseSatoshis() throws {
        XCTAssertEqual(try BitcoinAmount.parseSatoshis("25000").satoshis, 25_000)
        XCTAssertThrowsError(try BitcoinAmount.parseSatoshis("1,250,000")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .ambiguousDecimalSeparator)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseSatoshis("10,5")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .ambiguousDecimalSeparator)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseSatoshis("1,5")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .ambiguousDecimalSeparator)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseSatoshis("12.5")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .fractionalSatoshis)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseSatoshis("12a")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .invalidFormat)
        }
    }

    func testFormatting() {
        let amount = BitcoinAmount(satoshis: 125_000)
        XCTAssertEqual(amount.formattedBTC, "0.00125000 BTC")
        XCTAssertEqual(amount.btcDecimalString(trimTrailingZeros: true), "0.00125")
        XCTAssertEqual(amount.formattedSats, "125,000 sats")
        XCTAssertEqual(BitcoinAmount.formattedSignedDelta(50_000), "+50,000 sats")
        XCTAssertEqual(BitcoinAmount.formattedSignedDelta(-12_345), "-12,345 sats")
    }

    func testCommaDecimalSeparatorIsNeverSilentlyDropped() throws {
        // Strict BIP21 parsing rejects commas instead of turning "0,001" into "0001" (1 BTC).
        XCTAssertThrowsError(try BitcoinAmount.parseBTC("0,001")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .ambiguousDecimalSeparator)
        }
        // A person typing on a comma-decimal keyboard gets the amount they meant.
        XCTAssertEqual(try BitcoinAmount.parseUserBTC("0,001").satoshis, 100_000)
        XCTAssertEqual(try BitcoinAmount.parse("0,00125", unit: .btc).satoshis, 125_000)
        XCTAssertEqual(try BitcoinAmount.parse("0.00125", unit: .btc).satoshis, 125_000)
        // Ambiguous mixes are rejected rather than guessed.
        XCTAssertThrowsError(try BitcoinAmount.parseUserBTC("1,000.5")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .ambiguousDecimalSeparator)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseUserBTC("1,000,000")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .ambiguousDecimalSeparator)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseUserBTC("1,000")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .ambiguousDecimalSeparator)
        }
        XCTAssertThrowsError(try BitcoinAmount.parseBTC("+1")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .invalidFormat)
        }
    }

    func testFractionalSatoshisAreRejectedWithClearError() {
        XCTAssertThrowsError(try BitcoinAmount.parseSatoshis("25.000")) { error in
            XCTAssertEqual(error as? BitcoinAmount.ParseError, .fractionalSatoshis)
        }
    }
}
