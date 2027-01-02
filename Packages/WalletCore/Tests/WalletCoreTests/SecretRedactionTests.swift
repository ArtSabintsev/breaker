import XCTest
@testable import WalletCore

final class SecretRedactionTests: XCTestCase {
    // Public BIP39 test vector only
    private let publicTestVector = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    func testSeedPayloadNeverExposesMnemonicInDescription() {
        let payload = SeedPayload(mnemonic: publicTestVector, passphrase: "my-secret-passphrase")
        XCTAssertFalse(String(describing: payload).contains("abandon"))
        XCTAssertFalse(String(describing: payload).contains("my-secret-passphrase"))
        XCTAssertFalse(String(reflecting: payload).contains("abandon"))
        XCTAssertFalse(String(reflecting: payload).contains("my-secret-passphrase"))
        XCTAssertTrue(payload.hasPassphrase)
    }

    func testEmptyPassphraseNormalizedToNil() {
        let payload = SeedPayload(mnemonic: publicTestVector, passphrase: "")
        XCTAssertNil(payload.passphrase)
        XCTAssertFalse(payload.hasPassphrase)
    }

    func testRedactorScrubsMnemonicAndExtendedPrivateKeys() {
        let leaked = "Error importing \(publicTestVector) with key tprv8ZgxMBicQKsPd7Uf69XL1XwhmjHopUGep8GuEiJDZmbQz6o58LninorQAfcKZWARbtRtfnLcJ5MQ2AtHcQJCCRUcMRvmDUjyEmNUWwx8UbK"
        let redacted = SecretRedactor.redact(leaked)
        XCTAssertFalse(redacted.contains("abandon"))
        XCTAssertFalse(redacted.contains("tprv8Zgx"))
        XCTAssertTrue(redacted.contains("<REDACTED_MNEMONIC>"))
        XCTAssertTrue(redacted.contains("<REDACTED_TPRV>"))
    }

    func testRedactorScrubsMultilineMnemonicAndSecretDescriptors() {
        let multiline = "Seed:\nabandon\tabandon  abandon\nabandon abandon abandon abandon abandon abandon abandon abandon about"
        let redactedMultiline = SecretRedactor.redact(multiline)
        XCTAssertFalse(redactedMultiline.contains("abandon"))
        XCTAssertTrue(redactedMultiline.contains("<REDACTED_MNEMONIC>"))

        let descriptor = "Failed loading wpkh(tprv8ZgxMBicQKsPd7Uf69XL1XwhmjHopUGep8GuEiJDZmbQz6o58LninorQAfcKZWARbtRtfnLcJ5MQ2AtHcQJCCRUcMRvmDUjyEmNUWwx8UbK/84'/1'/0'/0/*)"
        let redactedDesc = SecretRedactor.redact(descriptor)
        XCTAssertFalse(redactedDesc.contains("tprv8Zgx"))
        XCTAssertTrue(redactedDesc.contains("<REDACTED_DESCRIPTOR>"))
    }

    func testRedactorScrubsWIFWithoutRedactingTxid() {
        // Synthetic testnet WIF-shaped string (52 Base58 chars starting with 'c') and a 64-hex txid
        let fakeWIF = "cMahea7zqjxrtgAbB7LSGbcQUr1uX1ojuat9jZodMN87JcbXMTcA"
        let sampleTxid = "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b"
        let message = "Failed signing key \(fakeWIF) for tx \(sampleTxid)"
        let redacted = SecretRedactor.redact(message)
        XCTAssertFalse(redacted.contains(fakeWIF))
        XCTAssertTrue(redacted.contains("<REDACTED_WIF>"))
        XCTAssertTrue(redacted.contains(sampleTxid))
    }

    func testInMemorySecretStoreRoundTrip() throws {
        let store = InMemorySecretStore()
        XCTAssertNil(try store.loadSeed())
        let payload = SeedPayload(mnemonic: publicTestVector, passphrase: nil)
        try store.saveSeed(payload)
        XCTAssertEqual(try store.loadSeed(), payload)
        try store.deleteSeed()
        XCTAssertNil(try store.loadSeed())
    }

    func testRedactorScrubsNumberedMnemonicLists() {
        let numbered = (1...12).map { index in
            "\(index). " + (index == 12 ? "about" : "abandon")
        }.joined(separator: " ")
        let redacted = SecretRedactor.redact("Backup: \(numbered)")
        XCTAssertFalse(redacted.contains("abandon"))
        XCTAssertTrue(redacted.contains("<REDACTED_MNEMONIC>"))
        XCTAssertTrue(SecretRedactor.containsSecret(numbered))

        // Attached-numbered mnemonics ("1.abandon 2.abandon ... 12.about") must also be caught.
        let attached = (1...12).map { index in
            "\(index)." + (index == 12 ? "about" : "abandon")
        }.joined(separator: " ")
        let redactedAttached = SecretRedactor.redact(attached)
        XCTAssertFalse(redactedAttached.contains("abandon"))
        XCTAssertTrue(redactedAttached.contains("<REDACTED_MNEMONIC>"))
        XCTAssertTrue(SecretRedactor.containsSecret(attached))
    }

    func testRedactorScrubsUppercaseExtendedPrivateKeys() {
        let upper = "XPRV9S21ZRQH143K3QTDL4LXW2F7HEK3WJUD2NW2NRK4STBPY6CQ3JPPQJICHKVVVNKMPGJXWUTG6LNF5KEJMRNNU3TGTRBEJGK33YUGBXRMPHI"
        let redacted = SecretRedactor.redact("Pasted \(upper)")
        XCTAssertFalse(redacted.contains("XPRV9S21"))
        XCTAssertTrue(redacted.contains("<REDACTED_XPRV>"))
        XCTAssertTrue(SecretRedactor.containsSecret(upper))
    }

    func testContainsSecretIgnoresPublicData() {
        XCTAssertFalse(SecretRedactor.containsSecret("tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"))
        XCTAssertFalse(SecretRedactor.containsSecret("bitcoin:tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx?amount=0.001&label=Coffee"))
        XCTAssertFalse(SecretRedactor.containsSecret("I want to buy an apple and a banana"))
        XCTAssertTrue(SecretRedactor.containsSecret(publicTestVector))
    }

    func testSeedPayloadDumpIsRedacted() {
        let payload = SeedPayload(mnemonic: publicTestVector, passphrase: "my-secret-passphrase")
        var dumped = ""
        dump(payload, to: &dumped)
        XCTAssertFalse(dumped.contains("abandon"))
        XCTAssertFalse(dumped.contains("my-secret-passphrase"))
    }

    func testPassphraseIsNormalizedToNFKD() {
        let precomposed = "caf\u{00E9}"      // é as one code point
        let decomposed = "cafe\u{0301}"      // e + combining acute accent
        let a = SeedPayload(mnemonic: publicTestVector, passphrase: precomposed)
        let b = SeedPayload(mnemonic: publicTestVector, passphrase: decomposed)
        XCTAssertEqual(a.passphrase.map { Array($0.unicodeScalars) }, b.passphrase.map { Array($0.unicodeScalars) })
        XCTAssertTrue(BIP39Validator.passphraseHasEdgeWhitespace("secret "))
        XCTAssertTrue(BIP39Validator.passphraseHasEdgeWhitespace(" secret"))
        XCTAssertFalse(BIP39Validator.passphraseHasEdgeWhitespace("two words"))
    }

    func testInMemorySecretStoreRefusesToOverwriteExistingSeed() throws {
        let store = InMemorySecretStore()
        let first = SeedPayload(mnemonic: publicTestVector, passphrase: nil)
        try store.saveSeed(first)
        XCTAssertThrowsError(try store.saveSeed(SeedPayload(mnemonic: publicTestVector, passphrase: "other"))) { error in
            XCTAssertEqual(error as? SecretStoreError, .alreadyExists)
        }
        XCTAssertEqual(try store.loadSeed(), first)
    }

    func testRedactorHasZeroFalsePositivesOnTaprootXpubPublicDescriptorAndTxid() throws {
        // Valid BIP350 Mainnet Taproot address whose Bech32 payload has '0' followed by '9' + 50 Base58 chars.
        let taprootPoC = "bc1p6x344k09wcz6ts6df8xd59wtg2pzgfj8cy6uh7cy9ms4d82nsxzsdtudug"
        XCTAssertEqual(try AddressValidator.validate(taprootPoC, for: .mainnet), taprootPoC)
        XCTAssertFalse(SecretRedactor.containsSecret(taprootPoC))
        XCTAssertEqual(SecretRedactor.redact(taprootPoC), taprootPoC)

        // Valid-shaped 111-char xpub whose interior Base58 payload contains "tPrV".
        let xpubWithInteriorTprv = "xpub6CatWdiZiodmUeTDp8LT5or8nmbKNcuyvz7WtPrVFkKB4RHwCD3XyuvPEbvqAQY3rAPshWcMLoP2fMFMKHPJ4ZeZXYVUhLv1VMrjPC7PW6V"
        XCTAssertFalse(SecretRedactor.containsSecret(xpubWithInteriorTprv))
        XCTAssertEqual(SecretRedactor.redact(xpubWithInteriorTprv), xpubWithInteriorTprv)

        // Public watch-only descriptor MUST NOT be falsely flagged as a secret descriptor.
        let publicDescriptor = "wpkh(xpub6CatWdiZiodmUeTDp8LT5or8nmbKNcuyvz7WyksVFkKB4RHwCD3XyuvPEbvqAQY3rAPshWcMLoP2fMFMKHPJ4ZeZXYVUhLv1VMrjPC7PW6V/0/*)"
        XCTAssertFalse(SecretRedactor.containsSecret(publicDescriptor))
        XCTAssertEqual(SecretRedactor.redact(publicDescriptor), publicDescriptor)

        // 64-hex txid with '0' followed by 'c' + 51 non-zero hex chars MUST NOT be redacted as WIF.
        let txidWithZeroThenC = "deadbeef120c123456789abcdef123456789abcdef123456789abcdef1234567"
        XCTAssertEqual(txidWithZeroThenC.count, 64)
        XCTAssertFalse(SecretRedactor.containsSecret(txidWithZeroThenC))
        XCTAssertEqual(SecretRedactor.redact(txidWithZeroThenC), txidWithZeroThenC)

        // Normal verbose English error messages must not trigger mnemonic redaction.
        let normalError = "Not enough funds to cover the amount plus the network fee. You need 100,000 sats, but only 50,000 sats is ready to spend."
        XCTAssertFalse(SecretRedactor.containsSecret(normalError))
    }

    func testRedactorScrubsTypoPartialDelimitedMnemonicsHexSeedsAndExtendedDescriptors() {
        // 12-word phrase with a typo in the middle (word #6) must still be fully redacted.
        let oneTypo = "abandon ability able about above absnt absorb abstract absurd abuse access accident"
        XCTAssertTrue(SecretRedactor.containsSecret(oneTypo))
        XCTAssertFalse(SecretRedactor.redact(oneTypo).contains("abandon"))
        XCTAssertFalse(SecretRedactor.redact(oneTypo).contains("accident"))
        XCTAssertTrue(SecretRedactor.redact(oneTypo).contains("<REDACTED_MNEMONIC>"))

        // 12-word phrase with two typos in the middle.
        let twoTypos = "abandon ability able about above absnt absorb abstract absrd abuse access accident"
        XCTAssertTrue(SecretRedactor.containsSecret(twoTypos))
        XCTAssertFalse(SecretRedactor.redact(twoTypos).contains("abandon"))

        // Partial 8-word mnemonic.
        let partial8 = "abandon ability able about above absent absorb abstract"
        XCTAssertTrue(SecretRedactor.containsSecret(partial8))
        XCTAssertFalse(SecretRedactor.redact(partial8).contains("abandon"))

        // Bulleted, dash-numbered, hyphen/slash/pipe/dot-delimited backups.
        let bulleted = (1...12).map { "- " + ($0 == 12 ? "about" : "abandon") }.joined(separator: "\n")
        XCTAssertTrue(SecretRedactor.containsSecret(bulleted))
        XCTAssertFalse(SecretRedactor.redact(bulleted).contains("abandon"))

        let dashNumbered = (1...12).map { "\($0) - " + ($0 == 12 ? "about" : "abandon") }.joined(separator: " ")
        XCTAssertTrue(SecretRedactor.containsSecret(dashNumbered))
        XCTAssertFalse(SecretRedactor.redact(dashNumbered).contains("abandon"))

        for sep in ["-", "/", "|", ".", "_"] {
            let joined = Array(repeating: "abandon", count: 11).joined(separator: sep) + sep + "about"
            XCTAssertTrue(SecretRedactor.containsSecret(joined), "Expected redaction for separator '\(sep)'")
            XCTAssertFalse(SecretRedactor.redact(joined).contains("abandon"))
        }

        // Normal snake_case identifiers and error codes must NOT false-positive.
        let snakeCaseError = "RPC error: err_invalid_tx_out_script_pubkey_mismatch in block_header_verify_failed"
        XCTAssertFalse(SecretRedactor.containsSecret(snakeCaseError))
        XCTAssertEqual(SecretRedactor.redact(snakeCaseError), snakeCaseError)

        // 64-hex private key inside descriptor parens + multi/pk/combo wrappers.
        let hexKey = String(repeating: "a1", count: 32)
        for wrapper in ["wpkh(\(hexKey))", "pk(\(hexKey))", "combo(\(hexKey))", "multi(1,\(hexKey))", "sortedmulti(1,\(hexKey))"] {
            let redacted = SecretRedactor.redact("Error: \(wrapper)")
            XCTAssertFalse(redacted.contains(hexKey), "Failed to redact \(wrapper)")
            XCTAssertTrue(redacted.contains("<REDACTED_DESCRIPTOR>"))
        }

        // Standalone 128-hex (64-byte) BIP39 seed.
        let hexSeed = String(repeating: "5e", count: 64)
        let redactedSeed = SecretRedactor.redact("Seed bytes: \(hexSeed)")
        XCTAssertFalse(redactedSeed.contains(hexSeed))
        XCTAssertTrue(redactedSeed.contains("<REDACTED_SEED_HEX>"))
    }

    func testDescriptorRedactionIsLinearAgainstRepeatedPrefixReDoS() {
        let adversarial = String(repeating: "wpkh(", count: 10_000) + "a"
        let start = Date()
        let redacted = SecretRedactor.redact(adversarial)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(redacted, adversarial)
        XCTAssertLessThan(elapsed, 1.0, "Descriptor redaction should complete in linear time without backtracking")
    }
}
