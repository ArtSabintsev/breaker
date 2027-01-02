import XCTest
@testable import WalletCore

final class WalletProfileTests: XCTestCase {
    func testDefaultNamesAvoidCollisions() {
        XCTAssertEqual(WalletProfile.defaultName(existingNames: [], isImportedKey: false), "Main Wallet")
        XCTAssertEqual(WalletProfile.defaultName(existingNames: [], isImportedKey: true), "Imported Key")
        XCTAssertEqual(WalletProfile.defaultName(existingNames: ["Main Wallet"], isImportedKey: false), "Wallet 2")
        XCTAssertEqual(
            WalletProfile.defaultName(existingNames: ["Main Wallet", "Wallet 2"], isImportedKey: false),
            "Wallet 3"
        )
        XCTAssertEqual(
            WalletProfile.defaultName(existingNames: ["Main Wallet", "Wallet 3"], isImportedKey: false),
            "Wallet 4"
        )
        XCTAssertEqual(
            WalletProfile.defaultName(existingNames: ["Main Wallet"], isImportedKey: true),
            "Imported Key 2"
        )
    }

    func testNormalizedNameTrimsAndCapsLength() {
        XCTAssertEqual(WalletProfile.normalizedName("   ", fallback: "Wallet 2"), "Wallet 2")
        XCTAssertEqual(WalletProfile.normalizedName("  Savings  ", fallback: "Wallet 2"), "Savings")
        let long = String(repeating: "a", count: 60)
        XCTAssertEqual(WalletProfile.normalizedName(long, fallback: "Wallet 2").count, WalletProfile.maximumNameLength)
    }

    func testInMemorySecretStoreMultiAccountIsolation() throws {
        let store = InMemorySecretStore()
        let seedA = WalletSecret.mnemonic(SeedPayload(mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about", passphrase: nil))
        let seedB = WalletSecret.mnemonic(SeedPayload(mnemonic: "legal winner thank year wave sausage worth useful legal winner thank yellow", passphrase: "vault"))

        try store.saveSecret(seedA, account: WalletProfile.legacyKeychainAccount)
        try store.saveSecret(seedB, account: "wallet-2")

        // Saving again to an existing account must fail (add-only protection).
        XCTAssertThrowsError(try store.saveSecret(seedB, account: "wallet-2")) { error in
            XCTAssertEqual(error as? SecretStoreError, .alreadyExists)
        }

        XCTAssertEqual(try store.loadSecret(account: WalletProfile.legacyKeychainAccount), seedA)
        XCTAssertEqual(try store.loadSecret(account: "wallet-2"), seedB)
        XCTAssertEqual(Set(try store.listStoredAccounts()), Set([WalletProfile.legacyKeychainAccount, "wallet-2"]))

        try store.deleteSecret(account: WalletProfile.legacyKeychainAccount)
        XCTAssertNil(try store.loadSecret(account: WalletProfile.legacyKeychainAccount))
        XCTAssertEqual(try store.loadSecret(account: "wallet-2"), seedB)
        XCTAssertEqual(try store.listStoredAccounts(), ["wallet-2"])
    }

    func testWatchOnlyWalletProfileHasZeroKeychainAccountAndCorrectCapabilities() throws {
        let zpub = "zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs"
        let validated = try ExtendedPublicKey.validate(zpub, for: .mainnet)
        let config = validated.watchOnlyConfig()
        let profile = WalletProfile(
            name: "Coldcard Vault",
            watchOnly: config,
            fingerprint: "watchonly-wallet-1234"
        )

        XCTAssertEqual(profile.kind, .watchOnly)
        XCTAssertTrue(profile.isWatchOnly)
        XCTAssertFalse(profile.isImportedKey)
        XCTAssertFalse(profile.isSeedWallet)
        XCTAssertFalse(profile.hasPassphrase)
        XCTAssertEqual(profile.keychainAccount, "")
        XCTAssertNil(profile.secretKeychainAccount)
        XCTAssertEqual(profile.scriptType, .bip84NativeSegwit)
        XCTAssertEqual(profile.typeLabel, "Watch-Only \u{00B7} Native SegWit")
        XCTAssertEqual(profile.shortTypeLabel, "Watch-Only")

        let caps = profile.capabilities
        XCTAssertFalse(caps.canSign)
        XCTAssertFalse(caps.canSend)
        XCTAssertTrue(caps.canReceive)
        XCTAssertTrue(caps.canGenerateMultipleReceiveAddresses)
        XCTAssertFalse(caps.canExportSeed)
        XCTAssertFalse(caps.canExportWIF)
        XCTAssertTrue(caps.canExportWatchOnlyKeys)
        XCTAssertTrue(caps.isWatchOnly)
        XCTAssertFalse(caps.storesPrivateKeyInKeychain)

        XCTAssertEqual(config.derivationPathLabel(for: .mainnet), "m/84'/0'/0'")
        XCTAssertEqual(config.addressDerivationPath(for: .mainnet, chain: .receive, index: 0), "m/84'/0'/0'/0/0")
        XCTAssertEqual(config.addressDerivationPath(for: .mainnet, chain: .change, index: 2), "m/84'/0'/0'/1/2")

        // Round-trip Codable persistence.
        let encoded = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(WalletProfile.self, from: encoded)
        XCTAssertEqual(decoded, profile)
        XCTAssertEqual(decoded.watchOnly, config)
        XCTAssertNil(decoded.secretKeychainAccount)
    }

    func testLegacyWalletProfileJSONDecodesWithoutKindField() throws {
        let seedJSON = """
        {
          "id": "11111111-1111-4111-8111-111111111111",
          "name": "Main Wallet",
          "keychainAccount": "primary-bip39-seed",
          "isImportedKey": false,
          "hasPassphrase": true,
          "fingerprint": "wallet-abcdef",
          "createdAt": 0
        }
        """
        let wifJSON = """
        {
          "id": "22222222-2222-4222-8222-222222222222",
          "name": "Imported Key",
          "keychainAccount": "wallet-22222222-2222-4222-8222-222222222222",
          "isImportedKey": true,
          "hasPassphrase": false,
          "fingerprint": "wallet-999999",
          "createdAt": 0
        }
        """

        let decodedSeed = try JSONDecoder().decode(WalletProfile.self, from: Data(seedJSON.utf8))
        XCTAssertEqual(decodedSeed.kind, .seed)
        XCTAssertFalse(decodedSeed.isWatchOnly)
        XCTAssertFalse(decodedSeed.isImportedKey)
        XCTAssertTrue(decodedSeed.hasPassphrase)
        XCTAssertEqual(decodedSeed.secretKeychainAccount, "primary-bip39-seed")
        XCTAssertTrue(decodedSeed.capabilities.canSign)
        XCTAssertTrue(decodedSeed.capabilities.canExportSeed)
        XCTAssertFalse(decodedSeed.capabilities.canExportWIF)

        let decodedWIF = try JSONDecoder().decode(WalletProfile.self, from: Data(wifJSON.utf8))
        XCTAssertEqual(decodedWIF.kind, .singleKey)
        XCTAssertFalse(decodedWIF.isWatchOnly)
        XCTAssertTrue(decodedWIF.isImportedKey)
        XCTAssertEqual(decodedWIF.secretKeychainAccount, "wallet-22222222-2222-4222-8222-222222222222")
        XCTAssertTrue(decodedWIF.capabilities.canSign)
        XCTAssertFalse(decodedWIF.capabilities.canExportSeed)
        XCTAssertTrue(decodedWIF.capabilities.canExportWIF)
        XCTAssertFalse(decodedWIF.capabilities.canGenerateMultipleReceiveAddresses)
    }

    func testDefaultNamesForWatchOnlyWallets() {
        XCTAssertEqual(WalletProfile.defaultName(existingNames: [], kind: .watchOnly), "Watch-Only")
        XCTAssertEqual(WalletProfile.defaultName(existingNames: ["Main Wallet"], kind: .watchOnly), "Watch-Only 2")
        XCTAssertEqual(
            WalletProfile.defaultName(existingNames: ["Watch-Only", "Watch-Only 2"], kind: .watchOnly),
            "Watch-Only 3"
        )
    }

    func testSeedProfilePersistsScriptTypeAndAccountIndexWithBackwardCompatibleDecode() throws {
        // 1. Taproot account #2 round-trips cleanly.
        let taprootProfile = WalletProfile(
            name: "Taproot Vault",
            keychainAccount: "wallet-taproot",
            isImportedKey: false,
            hasPassphrase: true,
            scriptType: .bip86Taproot,
            accountIndex: 2,
            fingerprint: "wallet-tr-2"
        )
        XCTAssertEqual(taprootProfile.scriptType, .bip86Taproot)
        XCTAssertEqual(taprootProfile.accountIndex, 2)
        XCTAssertEqual(taprootProfile.nonDefaultSeedScriptLabel, "Taproot #2")
        XCTAssertEqual(taprootProfile.typeLabel, "Recovery Phrase + Passphrase \u{00B7} Taproot #2")

        let encoded = try JSONEncoder().encode(taprootProfile)
        let decoded = try JSONDecoder().decode(WalletProfile.self, from: encoded)
        XCTAssertEqual(decoded, taprootProfile)
        XCTAssertEqual(decoded.scriptType, .bip86Taproot)
        XCTAssertEqual(decoded.accountIndex, 2)

        // 2. Default BIP84 account #0 seed has nil nonDefaultSeedScriptLabel (zero UI clutter).
        let defaultSeed = WalletProfile(
            name: "Main Wallet",
            keychainAccount: "wallet-default",
            isImportedKey: false,
            hasPassphrase: false
        )
        XCTAssertEqual(defaultSeed.scriptType, .bip84NativeSegwit)
        XCTAssertEqual(defaultSeed.accountIndex, 0)
        XCTAssertNil(defaultSeed.nonDefaultSeedScriptLabel)
        XCTAssertEqual(defaultSeed.typeLabel, "Recovery Phrase")

        // 3. Legacy JSON without `scriptType` or `accountIndex` decodes as BIP84 + account 0.
        let legacyJSON = """
        {
          "id": "33333333-3333-4333-8333-333333333333",
          "name": "Legacy JSON Seed",
          "keychainAccount": "primary-bip39-seed",
          "isImportedKey": false,
          "hasPassphrase": false,
          "kind": "seed",
          "fingerprint": "wallet-legacy",
          "createdAt": 0
        }
        """
        let decodedLegacy = try JSONDecoder().decode(WalletProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.scriptType, .bip84NativeSegwit)
        XCTAssertEqual(decodedLegacy.accountIndex, 0)
    }

    func testWatchOnlyDescriptorConfigRoundTripAndLegacyDecodeCompatibility() throws {
        let xpub = "xpub6BgBgsespWvERF3LHQu6CnqdvfEvtMcQjYrcRzx53QJjSxarj2afYWcLteoGVky7D3UKDP9QyrLprQ3VCECoY49yfdDEHGCtMMj92pReUsQ"
        let desc = "tr([73c5da0a/86'/0'/0']\(xpub)/<0;1>/*)"
        let validated = try OutputDescriptorValidator.validate(desc, for: .mainnet)
        let config = validated.watchOnlyConfig()
        let profile = WalletProfile(
            name: "Taproot Watch",
            watchOnly: config,
            fingerprint: "watchonly-tr-1"
        )

        let encoded = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(WalletProfile.self, from: encoded)
        XCTAssertEqual(decoded, profile)
        XCTAssertEqual(decoded.scriptType, .bip86Taproot)
        XCTAssertEqual(decoded.watchOnly?.isDescriptorImport, true)
        XCTAssertEqual(decoded.watchOnly?.keyOrigin, "[73c5da0a/86'/0'/0']")
        XCTAssertEqual(decoded.watchOnly?.externalDescriptor, validated.externalDescriptor)
        XCTAssertEqual(decoded.watchOnly?.internalDescriptor, validated.internalDescriptor)
        XCTAssertEqual(decoded.watchOnly?.derivationPathLabel(for: .mainnet), "m/86'/0'/0'")
    }

    func testSeedPayloadScriptTypeAndAccountIndexBackwardCompatibleDecode() throws {
        // Legacy Keychain payload without scriptType/accountIndex decodes cleanly with nil fields.
        let legacyJSON = #"{"mnemonic":"abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about","createdAt":0}"#
        let legacy = try JSONDecoder().decode(SeedPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.scriptType)
        XCTAssertNil(legacy.accountIndex)

        // New payload persists scriptType & accountIndex across reinstalls.
        let modern = SeedPayload(
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
            passphrase: nil,
            scriptType: .bip86Taproot,
            accountIndex: 2
        )
        let roundTripped = try JSONDecoder().decode(SeedPayload.self, from: JSONEncoder().encode(modern))
        XCTAssertEqual(roundTripped.scriptType, .bip86Taproot)
        XCTAssertEqual(roundTripped.accountIndex, 2)
    }
}
