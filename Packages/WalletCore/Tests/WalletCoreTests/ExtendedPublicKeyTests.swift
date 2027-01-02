import XCTest
@testable import WalletCore

final class ExtendedPublicKeyTests: XCTestCase {
    /// BIP32 test vector 1 master public key (depth 0, public data).
    private let bip32MasterXpub = "xpub661MyMwAqRbcFtXgS5sYJABqqG9YLmC4Q1Rdap9gSE8NqtwybGhePY2gZ29ESFjqJoCu1Rupje8YtGqsefD265TMg7usUDFdp6W1EGMcet8"

    // Official BIP84 / BIP49 / BIP44 account vectors for mnemonic "abandon ... about" (empty passphrase).
    private let bip84MainnetXpub = "xpub6CatWdiZiodmUeTDp8LT5or8nmbKNcuyvz7WyksVFkKB4RHwCD3XyuvPEbvqAQY3rAPshWcMLoP2fMFMKHPJ4ZeZXYVUhLv1VMrjPC7PW6V"
    private let bip84MainnetZpub = "zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs"
    private let bip49MainnetXpub = "xpub6C6nQwHaWbSrzs5tZ1q7m5R9cPK9eYpNMFesiXsYrgc1P8bvLLAet9JfHjYXKjToD8cBRswJXXbbFpXgwsswVPAZzKMa1jUp2kVkGVUaJa7"
    private let bip49MainnetYpub = "ypub6Ww3ibxVfGzLrAH1PNcjyAWenMTbbAosGNB6VvmSEgytSER9azLDWCxoJwW7Ke7icmizBMXrzBx9979FfaHxHcrArf3zbeJJJUZPf663zsP"
    private let bip44MainnetXpub = "xpub6BosfCnifzxcFwrSzQiqu2DBVTshkCXacvNsWGYJVVhhawA7d4R5WSWGFNbi8Aw6ZRc1brxMyWMzG3DSSSSoekkudhUd9yLb6qx39T9nMdj"

    private let bip84TestnetTpub = "tpubDC8msFGeGuwnKG9Upg7DM2b4DaRqg3CUZa5g8v2SRQ6K4NSkxUgd7HsL2XVWbVm39yBA4LAxysQAm397zwQSQoQgewGiYZqrA9DsP4zbQ1M"
    private let bip84TestnetVpub = "vpub5Y6cjg78GGuNLsaPhmYsiw4gYX3HoQiRBiSwDaBXKUafCt9bNwWQiitDk5VZ5BVxYnQdwoTyXSs2JHRPAgjAvtbBrf8ZhDYe2jWAqvZVnsc"
    private let bip49TestnetTpub = "tpubDD7tXK8KeQ3YY83yWq755fHY2JW8Ha8Q765tknUM5rSvjPcGWfUppDFMpQ1ScziKfW3ZNtZvAD7M3u7bSs7HofjTD3KP3YxPK7X6hwV8Rk2"
    private let bip49TestnetUpub = "upub5EFU65HtV5TeiSHmZZm7FUffBGy8UKeqp7vw43jYbvZPpoVsgU93oac7Wk3u6moKegAEWtGNF8DehrnHtv21XXEMYRUocHqguyjknFHYfgY"
    private let bip44TestnetTpub = "tpubDC5FSnBiZDMmhiuCmWAYsLwgLYrrT9rAqvTySfuCCrgsWz8wxMXUS9Tb9iVMvcRbvFcAHGkMD5Kx8koh4GquNGNTfohfk7pgjhaPCdXpoba"

    func testParsesBIP32MasterXpub() throws {
        let parsed = try ExtendedPublicKey.parse(bip32MasterXpub)
        XCTAssertEqual(parsed.encoding, .bip32)
        XCTAssertFalse(parsed.isTestNetwork)
        XCTAssertEqual(parsed.depth, 0)
        XCTAssertEqual(parsed.parentFingerprintHex, "00000000")
        XCTAssertEqual(parsed.childNumber, 0)
        XCTAssertEqual(parsed.payload.count, 78)
        XCTAssertNil(parsed.impliedScriptType)
        XCTAssertEqual(parsed.defaultScriptType, .bip84NativeSegwit)
        XCTAssertTrue(parsed.requiresScriptTypeChoice)
    }

    func testConvertsXpubToZpubAndBack() throws {
        let zpub = try ExtendedPublicKey.slip132NativeSegwit(fromBIP32PublicKey: bip32MasterXpub)
        XCTAssertTrue(zpub.hasPrefix("zpub"))
        XCTAssertNotEqual(zpub, bip32MasterXpub)

        let parsedZ = try ExtendedPublicKey.parse(zpub)
        XCTAssertEqual(parsedZ.encoding, .slip132NativeSegwit)
        XCTAssertFalse(parsedZ.isTestNetwork)
        XCTAssertEqual(parsedZ.impliedScriptType, .bip84NativeSegwit)
        XCTAssertFalse(parsedZ.requiresScriptTypeChoice)

        let roundTrip = try ExtendedPublicKey.bip32PublicKey(from: zpub)
        XCTAssertEqual(roundTrip, bip32MasterXpub)

        let pair = try ExtendedPublicKey.watchOnlyPair(fromAccountPublicKey: bip32MasterXpub)
        XCTAssertEqual(pair.xpub, bip32MasterXpub)
        XCTAssertEqual(pair.zpub, zpub)
    }

    func testOfficialBIP84MainnetZpubAndXpubDescriptors() throws {
        let validatedZ = try ExtendedPublicKey.validate(bip84MainnetZpub, for: .mainnet)
        XCTAssertEqual(validatedZ.parsed.encoding, .slip132NativeSegwit)
        XCTAssertEqual(validatedZ.parsed.depth, 3)
        XCTAssertEqual(validatedZ.parsed.parentFingerprintHex, "7ef32bdb")
        XCTAssertEqual(validatedZ.parsed.childNumber, 0x8000_0000)
        XCTAssertEqual(validatedZ.scriptType, .bip84NativeSegwit)
        XCTAssertEqual(validatedZ.bip32PublicKey, bip84MainnetXpub)
        XCTAssertEqual(validatedZ.externalDescriptor, "wpkh(\(bip84MainnetXpub)/0/*)")
        XCTAssertEqual(validatedZ.internalDescriptor, "wpkh(\(bip84MainnetXpub)/1/*)")

        // Explicitly passing a conflicting script type for zpub must fail.
        XCTAssertThrowsError(
            try ExtendedPublicKey.validate(bip84MainnetZpub, for: .mainnet, scriptType: .bip44Legacy)
        ) { error in
            XCTAssertEqual(
                error as? ExtendedPublicKey.ValidationError,
                .scriptTypeMismatch(expected: .bip84NativeSegwit, provided: .bip44Legacy)
            )
        }

        // Standard xpub defaults to BIP84 Native SegWit and allows explicit script selection.
        let validatedXDefault = try ExtendedPublicKey.validate(bip84MainnetXpub, for: .mainnet)
        XCTAssertEqual(validatedXDefault.scriptType, .bip84NativeSegwit)
        XCTAssertEqual(validatedXDefault.externalDescriptor, validatedZ.externalDescriptor)
        XCTAssertEqual(validatedXDefault.internalDescriptor, validatedZ.internalDescriptor)
    }

    func testOfficialBIP49MainnetYpubAndNestedSegwitDescriptors() throws {
        let validatedY = try ExtendedPublicKey.validate(bip49MainnetYpub, for: .mainnet)
        XCTAssertEqual(validatedY.parsed.encoding, .slip132NestedSegwit)
        XCTAssertEqual(validatedY.parsed.depth, 3)
        XCTAssertEqual(validatedY.parsed.parentFingerprintHex, "3d05ff75")
        XCTAssertEqual(validatedY.parsed.childNumber, 0x8000_0000)
        XCTAssertEqual(validatedY.parsed.impliedScriptType, .bip49NestedSegwit)
        XCTAssertFalse(validatedY.parsed.requiresScriptTypeChoice)
        XCTAssertEqual(validatedY.scriptType, .bip49NestedSegwit)
        XCTAssertEqual(validatedY.bip32PublicKey, bip49MainnetXpub)
        XCTAssertEqual(validatedY.externalDescriptor, "sh(wpkh(\(bip49MainnetXpub)/0/*))")
        XCTAssertEqual(validatedY.internalDescriptor, "sh(wpkh(\(bip49MainnetXpub)/1/*))")

        // Round-trip xpub <-> ypub conversion.
        XCTAssertEqual(try ExtendedPublicKey.slip132NestedSegwit(fromBIP32PublicKey: bip49MainnetXpub), bip49MainnetYpub)
        XCTAssertEqual(try ExtendedPublicKey.bip32PublicKey(from: bip49MainnetYpub), bip49MainnetXpub)

        // Conflicting script type on ypub is rejected.
        XCTAssertThrowsError(
            try ExtendedPublicKey.validate(bip49MainnetYpub, for: .mainnet, scriptType: .bip84NativeSegwit)
        ) { error in
            XCTAssertEqual(
                error as? ExtendedPublicKey.ValidationError,
                .scriptTypeMismatch(expected: .bip49NestedSegwit, provided: .bip84NativeSegwit)
            )
        }
    }

    func testOfficialBIP44MainnetXpubAllowsExplicitScriptSelection() throws {
        let validatedLegacy = try ExtendedPublicKey.validate(bip44MainnetXpub, for: .mainnet, scriptType: .bip44Legacy)
        XCTAssertEqual(validatedLegacy.parsed.encoding, .bip32)
        XCTAssertTrue(validatedLegacy.parsed.requiresScriptTypeChoice)
        XCTAssertEqual(validatedLegacy.scriptType, .bip44Legacy)
        XCTAssertEqual(validatedLegacy.externalDescriptor, "pkh(\(bip44MainnetXpub)/0/*)")
        XCTAssertEqual(validatedLegacy.internalDescriptor, "pkh(\(bip44MainnetXpub)/1/*)")

        let validatedNested = try ExtendedPublicKey.validate(bip44MainnetXpub, for: .mainnet, scriptType: .bip49NestedSegwit)
        XCTAssertEqual(validatedNested.externalDescriptor, "sh(wpkh(\(bip44MainnetXpub)/0/*))")

        let validatedNative = try ExtendedPublicKey.validate(bip44MainnetXpub, for: .mainnet, scriptType: .bip84NativeSegwit)
        XCTAssertEqual(validatedNative.externalDescriptor, "wpkh(\(bip44MainnetXpub)/0/*)")
    }

    func testTestnetVpubUpubTpubValidationAndCrossNetworkRejection() throws {
        for testNet in [AppNetwork.testnet4, AppNetwork.signet] {
            let v = try ExtendedPublicKey.validate(bip84TestnetVpub, for: testNet)
            XCTAssertEqual(v.scriptType, .bip84NativeSegwit)
            XCTAssertEqual(v.bip32PublicKey, bip84TestnetTpub)
            XCTAssertEqual(v.externalDescriptor, "wpkh(\(bip84TestnetTpub)/0/*)")

            let u = try ExtendedPublicKey.validate(bip49TestnetUpub, for: testNet)
            XCTAssertEqual(u.scriptType, .bip49NestedSegwit)
            XCTAssertEqual(u.bip32PublicKey, bip49TestnetTpub)
            XCTAssertEqual(u.externalDescriptor, "sh(wpkh(\(bip49TestnetTpub)/0/*))")
            XCTAssertEqual(try ExtendedPublicKey.slip132NestedSegwit(fromBIP32PublicKey: bip49TestnetTpub), bip49TestnetUpub)

            let t = try ExtendedPublicKey.validate(bip44TestnetTpub, for: testNet, scriptType: .bip44Legacy)
            XCTAssertEqual(t.scriptType, .bip44Legacy)
            XCTAssertEqual(t.externalDescriptor, "pkh(\(bip44TestnetTpub)/0/*)")

            // Mainnet keys rejected on test networks.
            XCTAssertThrowsError(try ExtendedPublicKey.validate(bip84MainnetZpub, for: testNet)) { error in
                XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .mainnetKeyRejected)
            }
            XCTAssertThrowsError(try ExtendedPublicKey.validate(bip49MainnetYpub, for: testNet)) { error in
                XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .mainnetKeyRejected)
            }
            XCTAssertThrowsError(try ExtendedPublicKey.validate(bip44MainnetXpub, for: testNet)) { error in
                XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .mainnetKeyRejected)
            }
        }

        // Testnet keys rejected on Mainnet.
        XCTAssertThrowsError(try ExtendedPublicKey.validate(bip84TestnetVpub, for: .mainnet)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .testnetKeyRejected)
        }
        XCTAssertThrowsError(try ExtendedPublicKey.validate(bip49TestnetUpub, for: .mainnet)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .testnetKeyRejected)
        }
        XCTAssertThrowsError(try ExtendedPublicKey.validate(bip44TestnetTpub, for: .mainnet)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .testnetKeyRejected)
        }
    }

    func testRejectsExtendedPrivateKeys() {
        let xprv = "xprv9s21ZrQH143K3QTDL4LXw2F7HEK3wJUD2nW2nRk4stbPy6cq3jPPqjiChkVvvNKmPGJxWUtg6LnF5kejMRNNU3TGtRBeJgk33yuGBxrMPHi"
        XCTAssertThrowsError(try ExtendedPublicKey.parse(xprv)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .privateKeyRejected)
        }
        XCTAssertThrowsError(try ExtendedPublicKey.parse(xprv.uppercased())) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .privateKeyRejected)
        }
        XCTAssertThrowsError(try ExtendedPublicKey.watchOnlyPair(fromAccountPublicKey: xprv))
    }

    func testRejectsCorruptedChecksum() {
        var corrupted = bip32MasterXpub
        corrupted.removeLast()
        corrupted.append("1")
        XCTAssertThrowsError(try ExtendedPublicKey.parse(corrupted)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .invalidChecksum)
        }
    }

    func testConvertsTestnetTpubToVpub() throws {
        let pair = try ExtendedPublicKey.watchOnlyPair(fromAccountPublicKey: bip84TestnetTpub)
        XCTAssertEqual(pair.xpub, bip84TestnetTpub)
        XCTAssertEqual(pair.zpub, bip84TestnetVpub)

        let back = try ExtendedPublicKey.bip32PublicKey(from: pair.zpub)
        XCTAssertEqual(back, bip84TestnetTpub)
    }

    func testRejectsPublicVersionWithPrivateKeyDataOrInvalidKeyPrefix() throws {
        let parsed = try ExtendedPublicKey.parse(bip32MasterXpub)

        // 0x00 prefix is a private scalar disguised with public version bytes -> privateKeyRejected
        var privateScalar = parsed.payload
        privateScalar[45] = 0x00
        let forgedPrivate = Base58Check.encode(privateScalar)
        XCTAssertThrowsError(try ExtendedPublicKey.parse(forgedPrivate)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .privateKeyRejected)
        }

        // 0x04 prefix is malformed / non-compressed -> invalidKeyData (NOT privateKeyRejected)
        var malformedPrefix = parsed.payload
        malformedPrefix[45] = 0x04
        let badPrefix = Base58Check.encode(malformedPrefix)
        XCTAssertThrowsError(try ExtendedPublicKey.parse(badPrefix)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .invalidKeyData)
        }

        // All-zero x-coordinate -> invalidKeyData
        var zeroX = parsed.payload
        zeroX.replaceSubrange(46..<78, with: [UInt8](repeating: 0, count: 32))
        XCTAssertThrowsError(try ExtendedPublicKey.parse(Base58Check.encode(zeroX))) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .invalidKeyData)
        }
    }

    func testRejectsDepthZeroWithNonZeroFingerprintOrChildNumber() throws {
        let parsed = try ExtendedPublicKey.parse(bip32MasterXpub)

        var badFingerprint = parsed.payload
        badFingerprint[5] = 0x01
        XCTAssertThrowsError(try ExtendedPublicKey.parse(Base58Check.encode(badFingerprint))) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .invalidKeyData)
        }

        var badChild = parsed.payload
        badChild[12] = 0x01
        XCTAssertThrowsError(try ExtendedPublicKey.parse(Base58Check.encode(badChild))) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .invalidKeyData)
        }
    }

    func testRejectsMultisigSLIP132VersionsAsUnsupported() throws {
        let parsed = try ExtendedPublicKey.parse(bip84MainnetXpub)
        // Zpub (P2WSH multisig) version bytes: 0x02aa7ed3
        var multisigZpub = parsed.payload
        multisigZpub.replaceSubrange(0..<4, with: [0x02, 0xaa, 0x7e, 0xd3])
        XCTAssertThrowsError(try ExtendedPublicKey.parse(Base58Check.encode(multisigZpub))) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .unsupportedVersion)
        }
    }

    func testShortBase58IsInvalidFormatNotChecksum() {
        XCTAssertThrowsError(try ExtendedPublicKey.parse("abc")) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .invalidFormat)
        }
    }

    func testBIP86TaprootScriptTypeMetadataAndXpubValidation() throws {
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.purpose, 86)
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.bipLabel, "BIP86")
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.shortName, "Taproot")
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.displayName, "Taproot (BIP86)")
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.addressPrefixHint(for: .mainnet), "bc1p\u{2026}")
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.addressPrefixHint(for: .testnet4), "tb1p\u{2026}")
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.addressPrefixHint(for: .signet), "tb1p\u{2026}")
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.accountDerivationPath(for: .mainnet, account: 0), "m/86'/0'/0'")
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.accountDerivationPath(for: .mainnet, account: 3), "m/86'/0'/3'")
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.accountDerivationPath(for: .signet, account: 0), "m/86'/1'/0'")

        // Modern-only creation types must exclude BIP44 & BIP49.
        XCTAssertEqual(WatchOnlyScriptType.modernCreationTypes, [.bip84NativeSegwit, .bip86Taproot])
        XCTAssertTrue(WatchOnlyScriptType.bip84NativeSegwit.isModernCreationOption)
        XCTAssertTrue(WatchOnlyScriptType.bip86Taproot.isModernCreationOption)
        XCTAssertFalse(WatchOnlyScriptType.bip49NestedSegwit.isModernCreationOption)
        XCTAssertFalse(WatchOnlyScriptType.bip44Legacy.isModernCreationOption)

        // Probe order covers all 4 standards starting with modern formats.
        XCTAssertEqual(
            WatchOnlyScriptType.seedRecoveryProbeOrder,
            [.bip84NativeSegwit, .bip86Taproot, .bip49NestedSegwit, .bip44Legacy]
        )

        // Standard BIP32 xpub/tpub accepts explicit .bip86Taproot and generates tr(...) descriptors.
        let validatedMainnet = try ExtendedPublicKey.validate(
            bip84MainnetXpub,
            for: .mainnet,
            scriptType: .bip86Taproot
        )
        XCTAssertEqual(validatedMainnet.scriptType, .bip86Taproot)
        XCTAssertEqual(validatedMainnet.externalDescriptor, "tr(\(bip84MainnetXpub)/0/*)")
        XCTAssertEqual(validatedMainnet.internalDescriptor, "tr(\(bip84MainnetXpub)/1/*)")

        let validatedTestnet = try ExtendedPublicKey.validate(
            bip84TestnetTpub,
            for: .testnet4,
            scriptType: .bip86Taproot
        )
        XCTAssertEqual(validatedTestnet.scriptType, .bip86Taproot)
        XCTAssertEqual(validatedTestnet.externalDescriptor, "tr(\(bip84TestnetTpub)/0/*)")
        XCTAssertEqual(validatedTestnet.internalDescriptor, "tr(\(bip84TestnetTpub)/1/*)")

        // SLIP-132 zpub/ypub cannot be forced to Taproot.
        XCTAssertThrowsError(
            try ExtendedPublicKey.validate(bip84MainnetZpub, for: .mainnet, scriptType: .bip86Taproot)
        ) { error in
            XCTAssertEqual(
                error as? ExtendedPublicKey.ValidationError,
                .scriptTypeMismatch(expected: .bip84NativeSegwit, provided: .bip86Taproot)
            )
        }
        XCTAssertThrowsError(
            try ExtendedPublicKey.validate(bip49MainnetYpub, for: .mainnet, scriptType: .bip86Taproot)
        ) { error in
            XCTAssertEqual(
                error as? ExtendedPublicKey.ValidationError,
                .scriptTypeMismatch(expected: .bip49NestedSegwit, provided: .bip86Taproot)
            )
        }
    }

    func testPerScriptInputWeightAndOverflowSafeVsizeCalculations() {
        // Exact per-script satisfaction weights + SegWit marker/flag:
        // BIP84: 108 WU + 2 WU, BIP86: 66 WU + 2 WU, BIP49: 200 WU + 2 WU, BIP44: 428 WU + 0 WU
        XCTAssertEqual(WatchOnlyScriptType.bip84NativeSegwit.inputSatisfactionWeightUnits, 108)
        XCTAssertEqual(WatchOnlyScriptType.bip84NativeSegwit.segwitMarkerAndFlagWeightUnits, 2)
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.inputSatisfactionWeightUnits, 66)
        XCTAssertEqual(WatchOnlyScriptType.bip86Taproot.segwitMarkerAndFlagWeightUnits, 2)
        XCTAssertEqual(WatchOnlyScriptType.bip49NestedSegwit.inputSatisfactionWeightUnits, 200)
        XCTAssertEqual(WatchOnlyScriptType.bip49NestedSegwit.segwitMarkerAndFlagWeightUnits, 2)
        XCTAssertEqual(WatchOnlyScriptType.bip44Legacy.inputSatisfactionWeightUnits, 428)
        XCTAssertEqual(WatchOnlyScriptType.bip44Legacy.segwitMarkerAndFlagWeightUnits, 0)

        // Base 1-in/2-out unsigned weight (e.g. 40 header + 164 input + 124*2 outputs = 452 WU)
        let unsignedBaseWU: UInt64 = 452
        XCTAssertEqual(
            WatchOnlyScriptType.bip84NativeSegwit.estimatedSignedTransactionWeightUnits(
                unsignedTxWeight: unsignedBaseWU,
                inputCount: 1
            ),
            452 + 2 + 108
        )
        XCTAssertEqual(
            WatchOnlyScriptType.bip86Taproot.estimatedSignedTransactionWeightUnits(
                unsignedTxWeight: unsignedBaseWU,
                inputCount: 1
            ),
            452 + 2 + 66
        )
        XCTAssertEqual(
            WatchOnlyScriptType.bip49NestedSegwit.estimatedSignedTransactionWeightUnits(
                unsignedTxWeight: unsignedBaseWU,
                inputCount: 1
            ),
            452 + 2 + 200
        )
        XCTAssertEqual(
            WatchOnlyScriptType.bip44Legacy.estimatedSignedTransactionWeightUnits(
                unsignedTxWeight: unsignedBaseWU,
                inputCount: 1
            ),
            452 + 0 + 428
        )

        // Multi-input Taproot is materially smaller than P2WPKH, P2SH-P2WPKH, and P2PKH.
        let tr2 = P2WPKHTransactionWeight.estimatedVBytes(inputCount: 2, hasChangeOutput: true, scriptType: .bip86Taproot)
        let segwit2 = P2WPKHTransactionWeight.estimatedVBytes(inputCount: 2, hasChangeOutput: true, scriptType: .bip84NativeSegwit)
        let nested2 = P2WPKHTransactionWeight.estimatedVBytes(inputCount: 2, hasChangeOutput: true, scriptType: .bip49NestedSegwit)
        let legacy2 = P2WPKHTransactionWeight.estimatedVBytes(inputCount: 2, hasChangeOutput: true, scriptType: .bip44Legacy)
        XCTAssertLessThan(tr2, segwit2)
        XCTAssertLessThan(segwit2, nested2)
        XCTAssertLessThan(nested2, legacy2)

        // Overflow safety: huge input count or unsigned weight returns nil rather than trapping.
        XCTAssertNil(
            WatchOnlyScriptType.bip44Legacy.estimatedSignedTransactionWeightUnits(
                unsignedTxWeight: 100,
                inputCount: UInt64.max
            )
        )
        XCTAssertNil(
            WatchOnlyScriptType.bip86Taproot.estimatedSignedTransactionWeightUnits(
                unsignedTxWeight: UInt64.max,
                inputCount: 1
            )
        )
    }

    func testRejectsOversizedAndOutOfRangeBase58WithoutCPUHang() {
        let oversized = String(repeating: "A", count: 50_000)
        XCTAssertThrowsError(try ExtendedPublicKey.parse(oversized)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .invalidFormat)
        }
        let tooShort = String(repeating: "A", count: 99)
        XCTAssertThrowsError(try ExtendedPublicKey.parse(tooShort)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .invalidFormat)
        }
        let tooLong = String(repeating: "A", count: 121)
        XCTAssertThrowsError(try ExtendedPublicKey.parse(tooLong)) { error in
            XCTAssertEqual(error as? ExtendedPublicKey.ValidationError, .invalidFormat)
        }
    }
}
