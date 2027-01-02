import XCTest
@testable import WalletCore

final class WIFKeyTests: XCTestCase {
    func testRoundTripCompressedTestnetKey() throws {
        // Public scalar 1, compressed testnet WIF. Not a funded key.
        let secret = [UInt8](repeating: 0, count: 31) + [0x01]
        let wif = WIFKey.encodeCompressedTestnet(secret: secret)
        let decoded = try WIFKey.decode(wif)
        XCTAssertEqual(decoded.network, .test)
        XCTAssertTrue(decoded.compressed)
        XCTAssertEqual(decoded.secretBytes, secret)
        XCTAssertEqual(try WIFKey.validate(wif), wif)
        XCTAssertFalse(String(describing: decoded).contains(wif))
        XCTAssertTrue(String(describing: decoded).contains("<REDACTED>"))
    }

    func testAcceptsMainnetCompressedKeyOnMainnetAndRejectsCrossNetwork() throws {
        // Public scalar 1, compressed mainnet WIF (starts with K).
        let mainnet = "KwDiBf89QgGbjEhKnhXJuH7LrciVrZi3qYjgd9M7rFU73sVHnoWn"
        XCTAssertEqual(try WIFKey.validate(mainnet, for: .mainnet), mainnet)
        XCTAssertThrowsError(try WIFKey.validate(mainnet, for: .testnet4)) { error in
            XCTAssertEqual(error as? WIFKey.ValidationError, .mainnetKeyRejected)
        }
        let secret = [UInt8](repeating: 0, count: 31) + [0x01]
        let testnet = WIFKey.encodeCompressedTestnet(secret: secret)
        XCTAssertThrowsError(try WIFKey.validate(testnet, for: .mainnet)) { error in
            XCTAssertEqual(error as? WIFKey.ValidationError, .testnetKeyRejected)
        }
        let decoded = try WIFKey.decode(mainnet)
        XCTAssertEqual(decoded.network, .mainnet)
        XCTAssertTrue(decoded.compressed)
    }

    func testRejectsUncompressedTestnetKey() throws {
        // Public scalar 1, uncompressed testnet WIF (starts with 9).
        let uncompressed = "91gGn1HgSap6CbU12F6z3pJri26xzp7Ay1VW6NHCoEayNXwRpu2"
        XCTAssertThrowsError(try WIFKey.validate(uncompressed)) { error in
            XCTAssertEqual(error as? WIFKey.ValidationError, .uncompressedKeyRejected)
        }
    }

    func testRejectsCorruptedChecksumWithoutEchoingKey() {
        let secret = [UInt8](repeating: 0, count: 31) + [0x01]
        var wif = WIFKey.encodeCompressedTestnet(secret: secret)
        let last = wif.removeLast()
        wif.append(last == "1" ? "2" : "1")
        XCTAssertThrowsError(try WIFKey.validate(wif)) { error in
            let message = (error as? LocalizedError)?.errorDescription ?? ""
            XCTAssertFalse(message.contains(wif))
            XCTAssertEqual(error as? WIFKey.ValidationError, .invalidChecksum)
        }
    }

    func testRejectsZeroSecret() {
        let wif = WIFKey.encodeCompressedTestnet(secret: [UInt8](repeating: 0, count: 32))
        XCTAssertThrowsError(try WIFKey.decode(wif)) { error in
            XCTAssertEqual(error as? WIFKey.ValidationError, .invalidSecret)
        }
    }

    func testWIFPayloadRedactsSecret() throws {
        let secret = [UInt8](repeating: 0, count: 31) + [0x02]
        let wif = WIFKey.encodeCompressedTestnet(secret: secret)
        let payload = WIFPayload(wif: wif)
        XCTAssertFalse(String(describing: payload).contains(wif))
        XCTAssertFalse(String(reflecting: WalletSecret.importedWIF(payload)).contains(wif))
        var dumped = ""
        dump(payload, to: &dumped)
        XCTAssertFalse(dumped.contains(wif))
    }
}
