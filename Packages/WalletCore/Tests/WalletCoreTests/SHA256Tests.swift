import XCTest
@testable import WalletCore

final class SHA256Tests: XCTestCase {
    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    func testFIPS180_4EmptyAndShortVectors() {
        XCTAssertEqual(
            hex(PureSHA256.hash([])),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            hex(PureSHA256.hash(Array("abc".utf8))),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testPaddingBoundaries55_56_64Bytes() {
        // 55 bytes: fits in a single 64-byte SHA-256 block (55 + 1 pad byte + 8 length bytes = 64).
        let bytes55 = [UInt8](repeating: UInt8(ascii: "a"), count: 55)
        XCTAssertEqual(
            hex(PureSHA256.hash(bytes55)),
            "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"
        )

        // 56 bytes (FIPS 180-4 / NIST 448-bit vector): spills length into a second 64-byte block.
        let nist56 = Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)
        XCTAssertEqual(nist56.count, 56)
        XCTAssertEqual(
            hex(PureSHA256.hash(nist56)),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )

        // 64 bytes: exact one-block message requiring a full trailing padding block.
        let bytes64 = [UInt8](repeating: UInt8(ascii: "a"), count: 64)
        XCTAssertEqual(
            hex(PureSHA256.hash(bytes64)),
            "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"
        )
    }

    func testMultiBlockVectors() {
        // FIPS 180-4 / NIST 896-bit (112-byte) multi-block vector.
        let nist112 = Array(
            "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu".utf8
        )
        XCTAssertEqual(nist112.count, 112)
        XCTAssertEqual(
            hex(PureSHA256.hash(nist112)),
            "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"
        )

        // Multi-block 1,000,000 repetitions of "a" (FIPS 180-4 long message vector).
        let oneMillionAs = [UInt8](repeating: UInt8(ascii: "a"), count: 1_000_000)
        XCTAssertEqual(
            hex(PureSHA256.hash(oneMillionAs)),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        )
    }

    func testDoubleHashAndBitcoinGenesisBlockHeader() {
        XCTAssertEqual(
            hex(PureSHA256.doubleHash([])),
            "5df6e0e2761359d30a8275058e299fcc0381534545f55cf43e41983f5d4c9456"
        )
        XCTAssertEqual(
            hex(PureSHA256.doubleHash(Array("hello".utf8))),
            "9595c9df90075148eb06860365df33584b75bff782a510c6cd4883a419833d50"
        )

        // Raw 80-byte Bitcoin mainnet genesis block header.
        let genesisHeader: [UInt8] = [
            0x01, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x3b, 0xa3, 0xed, 0xfd, 0x7a, 0x7b, 0x12, 0xb2, 0x7a, 0xc7, 0x2c, 0x3e,
            0x67, 0x76, 0x8f, 0x61, 0x7f, 0xc8, 0x1b, 0xc3, 0x88, 0x8a, 0x51, 0x32,
            0x3a, 0x9f, 0xb8, 0xaa, 0x4b, 0x1e, 0x5e, 0x4a,
            0x29, 0xab, 0x5f, 0x49,
            0xff, 0xff, 0x00, 0x1d,
            0x1d, 0xac, 0x2b, 0x7c,
        ]
        let blockHashDisplayOrder = Array(PureSHA256.doubleHash(genesisHeader).reversed())
        XCTAssertEqual(hex(blockHashDisplayOrder), AppNetwork.mainnetGenesisBlockHash)
    }
}
