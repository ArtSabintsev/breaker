import XCTest
@testable import WalletCore

final class BIP21URITests: XCTestCase {
    private let testnetAddress = "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"
    private let mainnetAddress = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"

    func testParsePlainAddress() throws {
        let parsed = try BIP21URI.parse(testnetAddress, expectedNetwork: .testnet4)
        XCTAssertEqual(parsed.address, testnetAddress)
        XCTAssertNil(parsed.amount)
        XCTAssertNil(parsed.label)
        XCTAssertNil(parsed.message)
    }

    func testParseFullBIP21URI() throws {
        let raw = "bitcoin:\(testnetAddress)?amount=0.0025&label=Faucet%20Return&message=Test%20payment"
        let parsed = try BIP21URI.parse(raw, expectedNetwork: .testnet4)
        XCTAssertEqual(parsed.address, testnetAddress)
        XCTAssertEqual(parsed.amount, BitcoinAmount(satoshis: 250_000))
        XCTAssertEqual(parsed.label, "Faucet Return")
        XCTAssertEqual(parsed.message, "Test payment")
    }

    func testIgnoresOptionalUnknownParamsButRejectsRequiredParams() throws {
        let withLightning = "bitcoin:\(testnetAddress)?amount=0.001&lightning=lnbc123"
        let parsed = try BIP21URI.parse(withLightning, expectedNetwork: .testnet4)
        XCTAssertEqual(parsed.amount, BitcoinAmount(satoshis: 100_000))

        let withRequired = "bitcoin:\(testnetAddress)?req-something=1"
        XCTAssertThrowsError(try BIP21URI.parse(withRequired, expectedNetwork: .testnet4)) { error in
            XCTAssertEqual(error as? BIP21URI.ParseError, .unsupportedRequiredParameter("req-something"))
        }
    }

    func testParsesMainnetURIAndRejectsTestnetOnMainnet() throws {
        let raw = "bitcoin:\(mainnetAddress)?amount=0.1"
        let parsed = try BIP21URI.parse(raw, expectedNetwork: .mainnet)
        XCTAssertEqual(parsed.address, mainnetAddress)
        XCTAssertEqual(parsed.amount, BitcoinAmount(satoshis: 10_000_000))

        XCTAssertThrowsError(try BIP21URI.parse("bitcoin:\(testnetAddress)?amount=0.1", expectedNetwork: .mainnet)) { error in
            XCTAssertEqual(
                error as? BIP21URI.ParseError,
                .invalidAddress(.wrongNetwork(detected: .testnetOrSignet, expected: .mainnet))
            )
        }
    }

    func testRejectsMainnetURIOnTestnet4() {
        let raw = "bitcoin:\(mainnetAddress)?amount=0.1"
        XCTAssertThrowsError(try BIP21URI.parse(raw, expectedNetwork: .testnet4)) { error in
            XCTAssertEqual(
                error as? BIP21URI.ParseError,
                .invalidAddress(.wrongNetwork(detected: .mainnet, expected: .testnet4))
            )
        }
    }

    func testRejectsNonBitcoinScheme() {
        XCTAssertThrowsError(try BIP21URI.parse("lightning:lnbc1xyz", expectedNetwork: .testnet4)) { error in
            XCTAssertEqual(error as? BIP21URI.ParseError, .unsupportedScheme("lightning"))
        }
    }

    func testRoundTripURIString() throws {
        let original = BIP21URI(
            address: testnetAddress,
            amount: BitcoinAmount(satoshis: 12_345),
            label: "Coffee"
        )
        let encoded = original.uriString
        let decoded = try BIP21URI.parse(encoded, expectedNetwork: .testnet4)
        XCTAssertEqual(decoded, original)
    }

    func testHandlesUnencodedSpacesAndRejectsDuplicateAmount() throws {
        // Unencoded space in label must not crash Foundation URLComponents
        let unencoded = "bitcoin:\(testnetAddress)?amount=0.001&label=Test Wallet"
        let parsed = try BIP21URI.parse(unencoded, expectedNetwork: .testnet4)
        XCTAssertEqual(parsed.amount, BitcoinAmount(satoshis: 100_000))
        XCTAssertEqual(parsed.label, "Test Wallet")

        let duplicateAmount = "bitcoin:\(testnetAddress)?amount=0.001&amount=1.0"
        XCTAssertThrowsError(try BIP21URI.parse(duplicateAmount, expectedNetwork: .testnet4)) { error in
            XCTAssertEqual(error as? BIP21URI.ParseError, .duplicateAmount)
        }
    }

    func testLabelAndMessageAreSanitized() throws {
        let longLabel = String(repeating: "A", count: 500)
        let raw = "bitcoin:\(testnetAddress)?label=\(longLabel)&message=Pay%E2%80%AEsupport%0A"
        let parsed = try BIP21URI.parse(raw, expectedNetwork: .testnet4)
        XCTAssertEqual(parsed.label?.count, BIP21URI.maxDisplayTextLength + 1)
        XCTAssertEqual(parsed.message, "Paysupport")
    }

    func testBIP21AmountWithCommaIsRejected() {
        XCTAssertThrowsError(try BIP21URI.parse("bitcoin:\(testnetAddress)?amount=0,001", expectedNetwork: .testnet4)) { error in
            XCTAssertEqual(error as? BIP21URI.ParseError, .invalidAmount(.ambiguousDecimalSeparator))
        }
    }

    func testRejectsMalformedPercentEncodingPreventingReqBypass() {
        XCTAssertThrowsError(
            try BIP21URI.parse("bitcoin:\(testnetAddress)?req%2Dfoo%ZZ=1", expectedNetwork: .testnet4)
        ) { error in
            XCTAssertEqual(error as? BIP21URI.ParseError, .invalidQueryEncoding)
        }
        XCTAssertThrowsError(
            try BIP21URI.parse("bitcoin:\(testnetAddress)?label=Hello%ZZ", expectedNetwork: .testnet4)
        ) { error in
            XCTAssertEqual(error as? BIP21URI.ParseError, .invalidQueryEncoding)
        }
    }

    func testRejectsZeroAmountInBIP21URI() {
        XCTAssertThrowsError(
            try BIP21URI.parse("bitcoin:\(testnetAddress)?amount=0", expectedNetwork: .testnet4)
        ) { error in
            XCTAssertEqual(error as? BIP21URI.ParseError, .invalidAmount(.negativeNotAllowed))
        }
        XCTAssertThrowsError(
            try BIP21URI.parse("bitcoin:\(testnetAddress)?amount=0.00000000", expectedNetwork: .testnet4)
        ) { error in
            XCTAssertEqual(error as? BIP21URI.ParseError, .invalidAmount(.negativeNotAllowed))
        }
    }

    func testSanitizedDisplayTextStripsUnicodeFormatAndZeroWidthScalars() {
        let spoofed = "Pay\u{061C}\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}\u{00AD}Now"
        XCTAssertEqual(BIP21URI.sanitizedDisplayText(spoofed), "PayNow")

        // Unicode Line Separator (U+2028) and Paragraph Separator (U+2029) must also be stripped
        // to prevent multi-line visual spoofing.
        let multilineSpoof = "Alice\u{2028}Amount: 0.0001\u{2029}Bob"
        XCTAssertEqual(BIP21URI.sanitizedDisplayText(multilineSpoof), "AliceAmount: 0.0001Bob")
    }
}
