import XCTest
@testable import WalletCore

final class BIP39ValidatorTests: XCTestCase {
    // Official public BIP39 English test vectors from the Trezor BIP39 specification.
    // These are public test vectors only — NEVER use these for real funds.
    private let valid12WordVector = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    private let valid12WordVector2 = "legal winner thank year wave sausage worth useful legal winner thank yellow"
    private let valid24WordVector = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon art"

    func testValidPublicBIP39Vectors() throws {
        XCTAssertEqual(try BIP39Validator.validate(valid12WordVector), valid12WordVector)
        XCTAssertEqual(try BIP39Validator.validate(valid12WordVector2), valid12WordVector2)
        XCTAssertEqual(try BIP39Validator.validate(valid24WordVector), valid24WordVector)
    }

    func testNormalizationTrimsWhitespaceAndLowercases() throws {
        let messy = "  ABANDON\tabandon\n  Abandon abandon abandon abandon abandon abandon abandon abandon abandon ABOUT  "
        XCTAssertEqual(try BIP39Validator.validate(messy), valid12WordVector)
    }

    func testRejectsBadChecksum() {
        let badChecksum = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon"
        XCTAssertThrowsError(try BIP39Validator.validate(badChecksum)) { error in
            XCTAssertEqual(error as? BIP39Validator.ValidationError, .invalidChecksum)
        }
    }

    func testRejectsUnknownWordsWithoutEchoingWords() {
        let badWords = "abandon abandn abandon abandon abandon abandon abandon abandon abandon abandon abandon aboot"
        XCTAssertThrowsError(try BIP39Validator.validate(badWords)) { error in
            guard let validationError = error as? BIP39Validator.ValidationError else {
                return XCTFail("Unexpected error type")
            }
            XCTAssertEqual(validationError, .unknownWords(positions: [2, 12]))
            let description = validationError.localizedDescription
            XCTAssertFalse(description.contains("abandn"))
            XCTAssertFalse(description.contains("abandon"))
        }
    }

    func testRejectsUnsupportedWordCount() {
        XCTAssertThrowsError(try BIP39Validator.validate("abandon abandon about")) { error in
            XCTAssertEqual(error as? BIP39Validator.ValidationError, .unsupportedWordCount(actual: 3))
        }
    }

    func testWordlistHasExactly2048Words() {
        XCTAssertEqual(BIP39Wordlist.english.count, 2048)
        XCTAssertEqual(BIP39Wordlist.english.first, "abandon")
        XCTAssertEqual(BIP39Wordlist.english.last, "zoo")
    }

    func testLiveTypingDoesNotFlagPartialLastWord() {
        XCTAssertEqual(BIP39Validator.invalidWordPositionsWhileTyping(in: "abandon aban"), [])
        XCTAssertEqual(BIP39Validator.invalidWordPositionsWhileTyping(in: "abandon aban "), [2])
        XCTAssertEqual(BIP39Validator.invalidWordPositionsWhileTyping(in: "abandn abandon"), [1])
        XCTAssertEqual(BIP39Validator.invalidWordPositionsWhileTyping(in: "abandon zzzz"), [2])
    }

    func testParsePastedWordsAndSuggestions() {
        let numbered = "1. abandon  2) ability\n3:able, 4.about"
        XCTAssertEqual(BIP39Validator.parsePastedWords(numbered), ["abandon", "ability", "able", "about"])
        let bulleted = "- abandon.\n- 2.ability.\n#3:able"
        XCTAssertEqual(BIP39Validator.parsePastedWords(bulleted), ["abandon", "ability", "able"])
        XCTAssertEqual(BIP39Validator.suggestions(for: "aban"), ["abandon"])
        XCTAssertEqual(BIP39Validator.suggestions(for: "ab", limit: 3), ["abandon", "ability", "able"])
        XCTAssertTrue(BIP39Validator.isValidWord("abandon"))
        XCTAssertFalse(BIP39Validator.isValidWord("abandn"))
    }

    func testValidates15And18And21WordBIP39Vectors() throws {
        // Official BIP39 zero-entropy vectors (verified SHA-256 checksums):
        let valid15 = Array(repeating: "abandon", count: 14).joined(separator: " ") + " address"
        XCTAssertEqual(try BIP39Validator.validate(valid15), valid15)

        let valid18 = Array(repeating: "abandon", count: 17).joined(separator: " ") + " agent"
        XCTAssertEqual(try BIP39Validator.validate(valid18), valid18)

        let valid21 = Array(repeating: "abandon", count: 20).joined(separator: " ") + " admit"
        XCTAssertEqual(try BIP39Validator.validate(valid21), valid21)
    }

    func testNFKDNormalizationAcceptsFullwidthAndLigaturePastedWords() throws {
        // Fullwidth ASCII "ａｂａｎｄｏｎ" and PDF ligatures "ﬁeld" / "ﬂag" normalize via NFKD.
        let fullwidth = "ａｂａｎｄｏｎ " + Array(repeating: "abandon", count: 10).joined(separator: " ") + " ａｂｏｕｔ"
        XCTAssertEqual(try BIP39Validator.validate(fullwidth), valid12WordVector)
        XCTAssertEqual(BIP39Validator.parsePastedWords("1. \u{FB01}eld 2. \u{FB02}ag"), ["field", "flag"])
        XCTAssertTrue(BIP39Validator.isValidWord("\u{FB01}eld"))
        XCTAssertEqual(BIP39Validator.suggestions(for: "\u{FB01}el", limit: 3), ["field"])
    }
}
