import XCTest
@testable import WalletCore

final class AddressValidatorTests: XCTestCase {
    // Official BIP173 / BIP350 public test vector addresses
    private let validTestnetBech32 = "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"
    private let validTestnetBech32m = "tb1pqqqqp399et2xygdj5xreqhjjvcmzhxw4aywxecjdzew6hylgvsesf3hn0c"
    private let validMainnetBech32 = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
    private let validMainnetBech32m = "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0"

    func testAcceptsValidTestnetAddressesOnTestnet4AndSignet() throws {
        XCTAssertEqual(try AddressValidator.validate(validTestnetBech32, for: .testnet4), validTestnetBech32)
        XCTAssertEqual(try AddressValidator.validate(validTestnetBech32, for: .signet), validTestnetBech32)
        XCTAssertEqual(try AddressValidator.validate(validTestnetBech32m, for: .testnet4), validTestnetBech32m)
        // Uppercase Bech32 (common in QR codes) is valid and normalized to lowercase
        XCTAssertEqual(try AddressValidator.validate(validTestnetBech32.uppercased(), for: .testnet4), validTestnetBech32)
    }

    func testAcceptsValidMainnetAddressesAndRejectsTestnetOnMainnet() throws {
        XCTAssertEqual(try AddressValidator.validate(validMainnetBech32, for: .mainnet), validMainnetBech32)
        XCTAssertEqual(try AddressValidator.validate(validMainnetBech32m, for: .mainnet), validMainnetBech32m)
        XCTAssertEqual(try AddressValidator.validate(validMainnetBech32.uppercased(), for: .mainnet), validMainnetBech32)
        XCTAssertEqual(try AddressValidator.validate("1BgGZ9tcN4rm9KBzDn7KprQz87SZ26SAMH", for: .mainnet), "1BgGZ9tcN4rm9KBzDn7KprQz87SZ26SAMH")

        XCTAssertThrowsError(try AddressValidator.validate(validTestnetBech32, for: .mainnet)) { error in
            XCTAssertEqual(
                error as? AddressValidator.ValidationError,
                .wrongNetwork(detected: .testnetOrSignet, expected: .mainnet)
            )
        }
        XCTAssertThrowsError(try AddressValidator.validate("mrCDrCybB6J1vRfbwM5hemdJz73FwDBC8r", for: .mainnet)) { error in
            XCTAssertEqual(
                error as? AddressValidator.ValidationError,
                .wrongNetwork(detected: .testnetOrSignet, expected: .mainnet)
            )
        }
    }

    func testRejectsMainnetAddressOnTestnet() {
        XCTAssertThrowsError(try AddressValidator.validate(validMainnetBech32, for: .testnet4)) { error in
            XCTAssertEqual(
                error as? AddressValidator.ValidationError,
                .wrongNetwork(detected: .mainnet, expected: .testnet4)
            )
        }
        XCTAssertThrowsError(try AddressValidator.validate(validMainnetBech32m, for: .signet)) { error in
            XCTAssertEqual(
                error as? AddressValidator.ValidationError,
                .wrongNetwork(detected: .mainnet, expected: .signet)
            )
        }
    }

    func testRejectsCorruptedBech32ChecksumAndMixedCase() {
        let corrupted = "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsy"
        XCTAssertThrowsError(try AddressValidator.validate(corrupted, for: .testnet4)) { error in
            XCTAssertEqual(error as? AddressValidator.ValidationError, .invalidChecksum)
        }

        let mixedCase = "tb1QW508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"
        XCTAssertThrowsError(try AddressValidator.validate(mixedCase, for: .testnet4)) { error in
            XCTAssertEqual(error as? AddressValidator.ValidationError, .invalidFormat)
        }
    }

    func testChunkedFormatting() {
        XCTAssertEqual(
            AddressValidator.chunkedForDisplay("tb1qw508d6qe"),
            "tb1q w508 d6qe"
        )
    }

    func testChunkedRowsProducesBalancedRectanglesWithUnbrokenTrailingChecksum() {
        // 42-char Bech32 -> 2 flush 21-char rows: [6, 5, 5, 5] / [5, 5, 5, 6]
        let bech32Rows = AddressValidator.chunkedRows(validMainnetBech32)
        XCTAssertEqual(bech32Rows.map(\.count), [4, 4])
        XCTAssertEqual(bech32Rows.map { $0.map(\.count) }, [[6, 5, 5, 5], [5, 5, 5, 6]])
        XCTAssertEqual(bech32Rows.first?.first, "bc1qw5")
        XCTAssertEqual(bech32Rows.last?.last, "v8f3t4")
        XCTAssertEqual(bech32Rows.flatMap { $0 }.joined(), validMainnetBech32)

        // 62-char Bech32m / Taproot -> 3 balanced rows: [6, 5, 5, 5] / [5, 5, 5, 5] / [5, 5, 5, 6]
        let taprootRows = AddressValidator.chunkedRows(validMainnetBech32m)
        XCTAssertEqual(taprootRows.map(\.count), [4, 4, 4])
        XCTAssertEqual(
            taprootRows.map { $0.map(\.count) },
            [[6, 5, 5, 5], [5, 5, 5, 5], [5, 5, 5, 6]]
        )
        XCTAssertEqual(taprootRows.first?.first, "bc1p0x")
        XCTAssertEqual(taprootRows.last?.last, "zk5jj0")
        XCTAssertEqual(taprootRows.flatMap { $0 }.joined(), validMainnetBech32m)

        // 34-char Legacy / P2SH Base58 -> 2 flush 17-char rows: [6, 5, 6] / [6, 5, 6]
        let legacyAddress = "3MM24MRKTxorAmg2r1F7U8ZhBWREnpfZfG"
        let legacyRows = AddressValidator.chunkedRows(legacyAddress)
        XCTAssertEqual(legacyRows.map(\.count), [3, 3])
        XCTAssertEqual(legacyRows.map { $0.map(\.count) }, [[6, 5, 6], [6, 5, 6]])
        XCTAssertEqual(legacyRows.first?.first, "3MM24M")
        XCTAssertEqual(legacyRows.last?.last, "npfZfG")
        XCTAssertEqual(legacyRows.flatMap { $0 }.joined(), legacyAddress)

        // 35-char Base58 P2SH -> 2 balanced rows: [6, 6, 6] / [6, 5, 6]
        let testnetP2SH = "2N3vVYSK5XRgVSGWy21PnsRmBUywSQNdCsf"
        let p2shRows = AddressValidator.chunkedRows(testnetP2SH)
        XCTAssertEqual(p2shRows.map(\.count), [3, 3])
        XCTAssertEqual(p2shRows.map { $0.map(\.count) }, [[6, 6, 6], [6, 5, 6]])
        XCTAssertEqual(p2shRows.first?.first, "2N3vVY")
        XCTAssertEqual(p2shRows.last?.last, "QNdCsf")
        XCTAssertEqual(p2shRows.flatMap { $0 }.joined(), testnetP2SH)

        // Narrow / Accessibility row limits preserve 6-char anchors and distribute evenly
        let narrowBech32 = AddressValidator.chunkedRows(validMainnetBech32, maxChunksPerRow: 3)
        XCTAssertEqual(narrowBech32.map(\.count), [3, 3, 2])
        XCTAssertEqual(narrowBech32.first?.first, "bc1qw5")
        XCTAssertEqual(narrowBech32.last?.last, "v8f3t4")
        XCTAssertEqual(narrowBech32.flatMap { $0 }.joined(), validMainnetBech32)

        let axBech32 = AddressValidator.chunkedRows(validMainnetBech32, maxChunksPerRow: 2)
        XCTAssertEqual(axBech32.map(\.count), [2, 2, 2, 2])
        XCTAssertEqual(axBech32.flatMap { $0 }.joined(), validMainnetBech32)

        // Empty address
        XCTAssertTrue(AddressValidator.chunkedRows("").isEmpty)
        XCTAssertTrue(AddressValidator.verificationChunks(for: "").isEmpty)
    }

    func testVerificationChunksHighlightSymmetricSixCharAnchors() {
        // Bech32 (`bc1q`): symmetric 6-char start (`bc1qw5`) + 6-char checksum (`v8f3t4`)
        let bech32Chunks = AddressValidator.verificationChunks(for: validMainnetBech32)
        XCTAssertEqual(bech32Chunks.count, 8)
        XCTAssertEqual(bech32Chunks.map(\.isEmphasized), [true, false, false, false, false, false, false, true])
        XCTAssertEqual(bech32Chunks.first?.text, "bc1qw5")
        XCTAssertEqual(bech32Chunks.last?.text, "v8f3t4")

        // Taproot (`bc1p`): symmetric 6-char start (`bc1p0x`) + 6-char checksum (`zk5jj0`)
        let taprootChunks = AddressValidator.verificationChunks(for: validMainnetBech32m)
        XCTAssertEqual(taprootChunks.count, 12)
        XCTAssertEqual(taprootChunks.first?.text, "bc1p0x")
        XCTAssertEqual(taprootChunks.last?.text, "zk5jj0")
        XCTAssertEqual(taprootChunks.filter(\.isEmphasized).count, 2)
        XCTAssertTrue(taprootChunks.first?.isEmphasized == true)
        XCTAssertTrue(taprootChunks.last?.isEmphasized == true)

        // Base58 (`3...`): symmetric 6-char start (`3MM24M`) + 6-char end (`npfZfG`)
        let legacyChunks = AddressValidator.verificationChunks(for: "3MM24MRKTxorAmg2r1F7U8ZhBWREnpfZfG")
        XCTAssertEqual(legacyChunks.count, 6)
        XCTAssertEqual(legacyChunks.map(\.isEmphasized), [true, false, false, false, false, true])
        XCTAssertEqual(legacyChunks.first?.text, "3MM24M")
        XCTAssertEqual(legacyChunks.last?.text, "npfZfG")
    }

    func testBase58CheckValidationAndNetworkIsolation() throws {
        // Valid testnet P2PKH & P2SH addresses
        let testnetP2PKH = "mrCDrCybB6J1vRfbwM5hemdJz73FwDBC8r"
        let testnetP2SH = "2N3vVYSK5XRgVSGWy21PnsRmBUywSQNdCsf"
        let mainnetP2PKH = "1BgGZ9tcN4rm9KBzDn7KprQz87SZ26SAMH"

        XCTAssertEqual(try AddressValidator.validate(testnetP2PKH, for: .testnet4), testnetP2PKH)
        XCTAssertEqual(try AddressValidator.validate(testnetP2SH, for: .signet), testnetP2SH)

        XCTAssertThrowsError(try AddressValidator.validate(mainnetP2PKH, for: .testnet4)) { error in
            XCTAssertEqual(
                error as? AddressValidator.ValidationError,
                .wrongNetwork(detected: .mainnet, expected: .testnet4)
            )
        }

        let corruptedBase58 = "mrCDrCybB6J1vRfbwM5hemdJz73FwDBC8s"
        XCTAssertThrowsError(try AddressValidator.validate(corruptedBase58, for: .testnet4)) { error in
            XCTAssertEqual(error as? AddressValidator.ValidationError, .invalidChecksum)
        }
    }
}
