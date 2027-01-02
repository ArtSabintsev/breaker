import XCTest
@testable import WalletCore

final class OutputDescriptorValidatorTests: XCTestCase {
    // Public BIP32/BIP84/BIP86 test vectors (mnemonic "abandon ... about", empty passphrase).
    private let mainnetBIP86Xpub = "xpub6BgBgsespWvERF3LHQu6CnqdvfEvtMcQjYrcRzx53QJjSxarj2afYWcLteoGVky7D3UKDP9QyrLprQ3VCECoY49yfdDEHGCtMMj92pReUsQ"
    private let mainnetBIP84Xpub = "xpub6CatWdiZiodmUeTDp8LT5or8nmbKNcuyvz7WyksVFkKB4RHwCD3XyuvPEbvqAQY3rAPshWcMLoP2fMFMKHPJ4ZeZXYVUhLv1VMrjPC7PW6V"
    private let mainnetBIP49Xpub = "xpub6C6nQwHaWbSrzs5tZ1q7m5R9cPK9eYpNMFesiXsYrgc1P8bvLLAet9JfHjYXKjToD8cBRswJXXbbFpXgwsswVPAZzKMa1jUp2kVkGVUaJa7"
    private let mainnetBIP44Xpub = "xpub6BosfCnifzxcFwrSzQiqu2DBVTshkCXacvNsWGYJVVhhawA7d4R5WSWGFNbi8Aw6ZRc1brxMyWMzG3DSSSSoekkudhUd9yLb6qx39T9nMdj"
    private let testnetBIP84Tpub = "tpubDC8msFGeGuwnKG9Upg7DM2b4DaRqg3CUZa5g8v2SRQ6K4NSkxUgd7HsL2XVWbVm39yBA4LAxysQAm397zwQSQoQgewGiYZqrA9DsP4zbQ1M"
    private let testnetBIP44Tpub = "tpubDC5FSnBiZDMmhiuCmWAYsLwgLYrrT9rAqvTySfuCCrgsWz8wxMXUS9Tb9iVMvcRbvFcAHGkMD5Kx8koh4GquNGNTfohfk7pgjhaPCdXpoba"

    func testValidatesTaprootMultipathDescriptorWithKeyOriginAndChecksum() throws {
        let body = "tr([73c5da0a/86'/0'/0']\(mainnetBIP86Xpub)/<0;1>/*)"
        let withChecksum = try XCTUnwrap(OutputDescriptorValidator.appendChecksum(to: body))

        let validated = try OutputDescriptorValidator.validate(withChecksum, for: .mainnet)
        XCTAssertEqual(validated.scriptType, .bip86Taproot)
        XCTAssertEqual(validated.network, .mainnet)
        XCTAssertEqual(validated.keyOrigin, "[73c5da0a/86'/0'/0']")
        XCTAssertTrue(validated.wasMultipath)
        XCTAssertEqual(validated.canonicalMultipathDescriptor, withChecksum)
        XCTAssertTrue(validated.externalDescriptor.hasPrefix("tr([73c5da0a/86'/0'/0']\(mainnetBIP86Xpub)/0/*)#"))
        XCTAssertTrue(validated.internalDescriptor.hasPrefix("tr([73c5da0a/86'/0'/0']\(mainnetBIP86Xpub)/1/*)#"))

        // Verify WatchOnlyWalletConfig preserves origin & descriptor metadata.
        let config = validated.watchOnlyConfig()
        XCTAssertTrue(config.isDescriptorImport)
        XCTAssertEqual(config.scriptType, .bip86Taproot)
        XCTAssertEqual(config.derivationPathLabel(for: .mainnet), "m/86'/0'/0'")
        XCTAssertEqual(config.publicMultipathDescriptor, withChecksum)
    }

    func testValidatesAllFourSingleSigPublicDescriptorWrappersAndHardenedOriginNormalization() throws {
        let cases: [(body: String, expectedType: WatchOnlyScriptType, expectedOrigin: String?)] = [
            ("tr([73c5da0a/86h/0h/0h]\(mainnetBIP86Xpub)/0/*)", .bip86Taproot, "[73c5da0a/86'/0'/0']"),
            ("wpkh([73c5da0a/84'/0'/0']\(mainnetBIP84Xpub)/<0;1>/*)", .bip84NativeSegwit, "[73c5da0a/84'/0'/0']"),
            ("sh(wpkh(\(mainnetBIP49Xpub)/0/*))", .bip49NestedSegwit, nil),
            ("pkh(\(mainnetBIP44Xpub)/<0;1>/*)", .bip44Legacy, nil),
        ]

        for entry in cases {
            let validated = try OutputDescriptorValidator.validate(entry.body, for: .mainnet)
            XCTAssertEqual(validated.scriptType, entry.expectedType)
            XCTAssertEqual(validated.keyOrigin, entry.expectedOrigin)
            XCTAssertTrue(validated.externalDescriptor.contains("/0/*)#") || validated.externalDescriptor.contains("/0/*))#"))
            XCTAssertTrue(validated.internalDescriptor.contains("/1/*)#") || validated.internalDescriptor.contains("/1/*))#"))
        }
    }

    func testValidatesTestnetDescriptorsAndRejectsCrossNetwork() throws {
        let testnetTr = "tr([73c5da0a/86'/1'/0']\(testnetBIP84Tpub)/<0;1>/*)"
        let validatedT4 = try OutputDescriptorValidator.validate(testnetTr, for: .testnet4)
        XCTAssertEqual(validatedT4.scriptType, .bip86Taproot)
        let validatedSignet = try OutputDescriptorValidator.validate(testnetTr, for: .signet)
        XCTAssertEqual(validatedSignet.scriptType, .bip86Taproot)

        // Testnet descriptor on Mainnet must fail.
        XCTAssertThrowsError(try OutputDescriptorValidator.validate(testnetTr, for: .mainnet)) { error in
            XCTAssertEqual(
                error as? OutputDescriptorValidator.ValidationError,
                .invalidExtendedKey(.testnetKeyRejected)
            )
        }

        // Mainnet descriptor on Testnet4 / Signet must fail.
        let mainnetTr = "tr(\(mainnetBIP86Xpub)/<0;1>/*)"
        XCTAssertThrowsError(try OutputDescriptorValidator.validate(mainnetTr, for: .testnet4)) { error in
            XCTAssertEqual(
                error as? OutputDescriptorValidator.ValidationError,
                .invalidExtendedKey(.mainnetKeyRejected)
            )
        }
        XCTAssertThrowsError(try OutputDescriptorValidator.validate(mainnetTr, for: .signet)) { error in
            XCTAssertEqual(
                error as? OutputDescriptorValidator.ValidationError,
                .invalidExtendedKey(.mainnetKeyRejected)
            )
        }
    }

    func testRejectsCorruptedOrMalformedDescriptorChecksum() throws {
        let body = "tr(\(mainnetBIP86Xpub)/<0;1>/*)"
        var withChecksum = try XCTUnwrap(OutputDescriptorValidator.appendChecksum(to: body))
        let last = withChecksum.removeLast()
        withChecksum.append(last == "q" ? "p" : "q")

        XCTAssertThrowsError(try OutputDescriptorValidator.validate(withChecksum, for: .mainnet)) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .invalidChecksum)
        }

        XCTAssertThrowsError(try OutputDescriptorValidator.validate("\(body)#short", for: .mainnet)) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .invalidChecksum)
        }

        XCTAssertThrowsError(try OutputDescriptorValidator.validate("\(body)#12345678#extra", for: .mainnet)) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .invalidChecksum)
        }
    }

    func testStrictlyRejectsAllPrivateKeyMaterialInDescriptors() throws {
        let xprv = "xprv9s21ZrQH143K3QTDL4LXw2F7HEK3wJUD2nW2nRk4stbPy6cq3jPPqjiChkVvvNKmPGJxWUtg6LnF5kejMRNNU3TGtRBeJgk33yuGBxrMPHi"
        let tprv = "tprv8ZgxMBicQKsPd7Uf69XL1XwhmjHopUGep8GuEiJDZmbQz6o58LninorQAfcKZWARbtRtfnLcJ5MQ2AtHcQJCCRUcMRvmDUjyEmNUWwx8UbK"
        let wif = "KyZpNDKnfs94vbrwhJneDi77V6jF64PWPF8x5cdJb8ifgg2DUc9d"
        let hexScalar = String(repeating: "a1", count: 32)

        // Extended private keys
        XCTAssertThrowsError(try OutputDescriptorValidator.validate("tr(\(xprv)/<0;1>/*)", for: .mainnet)) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .privateKeyRejected)
        }
        XCTAssertThrowsError(try OutputDescriptorValidator.validate("wpkh(\(tprv)/0/*)", for: .testnet4)) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .privateKeyRejected)
        }

        // WIF private key inside descriptor
        XCTAssertThrowsError(try OutputDescriptorValidator.validate("wpkh(\(wif))", for: .mainnet)) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .privateKeyRejected)
        }

        // Raw 64-hex key inside descriptor
        XCTAssertThrowsError(try OutputDescriptorValidator.validate("tr(\(hexScalar))", for: .mainnet)) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .privateKeyRejected)
        }

        // Forged 0x00 scalar payload wearing xpub version bytes
        let parsed = try ExtendedPublicKey.parse(mainnetBIP86Xpub)
        var forgedPayload = parsed.payload
        forgedPayload[45] = 0x00
        let forgedXpub = Base58Check.encode(forgedPayload)
        XCTAssertThrowsError(try OutputDescriptorValidator.validate("tr(\(forgedXpub)/<0;1>/*)", for: .mainnet)) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .privateKeyRejected)
        }
    }

    func testRejectsMultisigScriptTreesHardenedPublicStepsAndMalformedPaths() {
        // Taproot script tree
        XCTAssertThrowsError(
            try OutputDescriptorValidator.validate("tr(\(mainnetBIP86Xpub)/0/*,{pk(\(mainnetBIP84Xpub)/0/*)})", for: .mainnet)
        ) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .unsupportedDescriptor)
        }

        // Multisig / wsh / combo
        XCTAssertThrowsError(
            try OutputDescriptorValidator.validate("wsh(sortedmulti(2,\(mainnetBIP84Xpub)/0/*,\(mainnetBIP49Xpub)/0/*))", for: .mainnet)
        ) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .unsupportedDescriptor)
        }
        XCTAssertThrowsError(
            try OutputDescriptorValidator.validate("combo(\(mainnetBIP84Xpub)/0/*)", for: .mainnet)
        ) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .unsupportedDescriptor)
        }

        // Hardened derivation after extended public key
        XCTAssertThrowsError(
            try OutputDescriptorValidator.validate("tr(\(mainnetBIP86Xpub)/0'/*)", for: .mainnet)
        ) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .hardenedDerivationNotAllowed)
        }
        XCTAssertThrowsError(
            try OutputDescriptorValidator.validate("wpkh(\(mainnetBIP84Xpub)/0h/*)", for: .mainnet)
        ) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .hardenedDerivationNotAllowed)
        }

        // Unsupported multipath / fixed non-wildcard path
        XCTAssertThrowsError(
            try OutputDescriptorValidator.validate("tr(\(mainnetBIP86Xpub)/<0;1;2>/*)", for: .mainnet)
        ) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .invalidDerivationPath)
        }
        XCTAssertThrowsError(
            try OutputDescriptorValidator.validate("tr(\(mainnetBIP86Xpub)/0/0)", for: .mainnet)
        ) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .invalidDerivationPath)
        }

        // Malformed key origin
        XCTAssertThrowsError(
            try OutputDescriptorValidator.validate("tr([zzzz/86'/0'/0']\(mainnetBIP86Xpub)/<0;1>/*)", for: .mainnet)
        ) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .invalidKeyOrigin)
        }

        // Oversized input
        let oversized = "tr(" + String(repeating: "a", count: OutputDescriptorValidator.maximumLength + 10) + ")"
        XCTAssertThrowsError(try OutputDescriptorValidator.validate(oversized, for: .mainnet)) { error in
            XCTAssertEqual(error as? OutputDescriptorValidator.ValidationError, .tooLong)
        }
    }

    func testLooksLikeDescriptorDistinguishesDescriptorsFromBareKeys() {
        XCTAssertTrue(OutputDescriptorValidator.looksLikeDescriptor("tr(\(mainnetBIP86Xpub)/<0;1>/*)"))
        XCTAssertTrue(OutputDescriptorValidator.looksLikeDescriptor("wpkh(\(mainnetBIP84Xpub)/0/*)"))
        XCTAssertTrue(OutputDescriptorValidator.looksLikeDescriptor("sh(wpkh(\(mainnetBIP49Xpub)/0/*))"))
        XCTAssertTrue(OutputDescriptorValidator.looksLikeDescriptor("pkh(\(testnetBIP44Tpub)/0/*)"))
        XCTAssertFalse(OutputDescriptorValidator.looksLikeDescriptor(mainnetBIP86Xpub))
        XCTAssertFalse(OutputDescriptorValidator.looksLikeDescriptor(""))
    }
}
