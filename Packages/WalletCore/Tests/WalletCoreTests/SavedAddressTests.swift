import XCTest
@testable import WalletCore

final class SavedAddressTests: XCTestCase {
    // Official BIP173 / BIP350 / Base58Check public test vectors
    private let mainnetBech32 = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
    private let mainnetBech32m = "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0"
    private let mainnetP2PKH = "1BgGZ9tcN4rm9KBzDn7KprQz87SZ26SAMH"
    private let mainnetP2SH = "3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy"
    private let testnetBech32 = "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"
    private let testnetBech32m = "tb1pqqqqp399et2xygdj5xreqhjjvcmzhxw4aywxecjdzew6hylgvsesf3hn0c"
    private let testnetP2PKH = "mrCDrCybB6J1vRfbwM5hemdJz73FwDBC8r"
    private let testnetP2SH = "2N3vVYSK5XRgVSGWy21PnsRmBUywSQNdCsf"

    // MARK: - Creation & Normalization

    func testCreationTrimsWhitespaceAndNormalizesAddress() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let id = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

        let (entries, created) = try SavedAddressBook.adding(
            name: "  Alice Vault  \n",
            address: "  \(mainnetBech32.uppercased())  ",
            network: .mainnet,
            to: [],
            id: id,
            now: now
        )

        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(created.id, id)
        XCTAssertEqual(created.name, "Alice Vault")
        XCTAssertEqual(created.address, mainnetBech32)
        XCTAssertEqual(created.network, .mainnet)
        XCTAssertEqual(created.createdAt, now)
        XCTAssertEqual(created.updatedAt, now)
        XCTAssertNil(created.lastUsedAt)
        XCTAssertEqual(created.normalizedAddressKey, mainnetBech32)
    }

    func testAcceptsAllValidAddressTypesOnMatchingNetworks() throws {
        let mainnetAddresses = [mainnetBech32, mainnetBech32m, mainnetP2PKH, mainnetP2SH]
        var book: [SavedAddress] = []
        for (idx, addr) in mainnetAddresses.enumerated() {
            let result = try SavedAddressBook.adding(
                name: "Mainnet \(idx)",
                address: addr,
                network: .mainnet,
                to: book
            )
            book = result.entries
        }
        XCTAssertEqual(book.count, 4)

        let testnetAddresses = [testnetBech32, testnetBech32m, testnetP2PKH, testnetP2SH]
        for (idx, addr) in testnetAddresses.enumerated() {
            let result = try SavedAddressBook.adding(
                name: "Testnet \(idx)",
                address: addr,
                network: .testnet4,
                to: book
            )
            book = result.entries
        }
        XCTAssertEqual(book.count, 8)
    }

    // MARK: - Validation Errors

    func testRejectsEmptyAndTooLongNames() {
        XCTAssertThrowsError(
            try SavedAddressBook.adding(name: "   ", address: mainnetBech32, network: .mainnet, to: [])
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .emptyName)
        }

        let maxName = String(repeating: "A", count: SavedAddress.maximumNameLength)
        XCTAssertNoThrow(
            try SavedAddressBook.adding(name: maxName, address: mainnetBech32, network: .mainnet, to: [])
        )

        let tooLongName = String(repeating: "A", count: SavedAddress.maximumNameLength + 1)
        XCTAssertThrowsError(
            try SavedAddressBook.adding(name: tooLongName, address: mainnetBech32, network: .mainnet, to: [])
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .nameTooLong(maxLength: SavedAddress.maximumNameLength))
        }
    }

    func testRejectsEmptyInvalidAndWrongNetworkAddresses() {
        XCTAssertThrowsError(
            try SavedAddress.validateAddress("   ", expectedNetwork: .mainnet)
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .emptyAddress)
        }

        XCTAssertThrowsError(
            try SavedAddress.validateAddress("not-a-bitcoin-address", expectedNetwork: .mainnet)
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .invalidAddress(.invalidFormat))
        }

        let corruptedBech32 = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t5"
        XCTAssertThrowsError(
            try SavedAddress.validateAddress(corruptedBech32, expectedNetwork: .mainnet)
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .invalidAddress(.invalidChecksum))
        }

        XCTAssertThrowsError(
            try SavedAddress.validateAddress(testnetBech32, expectedNetwork: .mainnet)
        ) { error in
            XCTAssertEqual(
                error as? SavedAddressError,
                .invalidAddress(.wrongNetwork(detected: .testnetOrSignet, expected: .mainnet))
            )
        }

        XCTAssertThrowsError(
            try SavedAddress.validateAddress(mainnetBech32, expectedNetwork: .testnet4)
        ) { error in
            XCTAssertEqual(
                error as? SavedAddressError,
                .invalidAddress(.wrongNetwork(detected: .mainnet, expected: .testnet4))
            )
        }

        XCTAssertThrowsError(
            try SavedAddress.validateAddress(mainnetP2PKH, expectedNetwork: .signet)
        ) { error in
            XCTAssertEqual(
                error as? SavedAddressError,
                .invalidAddress(.wrongNetwork(detected: .mainnet, expected: .signet))
            )
        }
    }

    func testRejectsBIP21URIsExplicitly() {
        XCTAssertThrowsError(
            try SavedAddress.validateAddress("bitcoin:\(mainnetBech32)", expectedNetwork: .mainnet)
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .bip21URINotAllowed)
        }

        XCTAssertThrowsError(
            try SavedAddress.validateAddress("BITCOIN:\(mainnetBech32)?amount=0.25&label=Alice", expectedNetwork: .mainnet)
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .bip21URINotAllowed)
        }
    }

    // MARK: - Secret & Extended Key Rejection

    func testRejectsSecretMaterialAndExtendedKeys() {
        let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let mainnetCompressedWIF = "KwDiBf89QgGbjEhKnhXJuH7LrciVrZi3qYjgd9M7rFU73sVHnoWn"
        let mainnetUncompressedWIF = "5HueCGU8rMjxEXxiPuD5BDku4MkFqeZyd4dZ1jvhTVqvbTLvyTJ"
        let testnetCompressedWIF = "cMahea7zqjxrtgAbB7LSGbcQUr1uX1ojuat9jZodMN87JcbXMTcA"
        let xprv = "xprv9s21ZrQH143K3QTDL4LXw2F7HEK3wJUD2nW2nRk4stbPy6cq3jPPqjiChkVvvNKmPGJxWUtg6LnF5kejMRNNU3TGtRBeJgk33yuGBxrMPHi"
        let tprv = "tprv8ZgxMBicQKsPd7Uf69XL1XwhmjHopUGep8GuEiJDZmbQz6o58LninorQAfcKZWARbtRtfnLcJ5MQ2AtHcQJCCRUcMRvmDUjyEmNUWwx8UbK"
        let secretDescriptor = "wpkh(\(xprv)/84h/0h/0h/0/*)"
        let hexSeed = String(repeating: "ab", count: 64)

        for secret in [mnemonic, mainnetCompressedWIF, mainnetUncompressedWIF, testnetCompressedWIF, xprv, tprv, secretDescriptor, hexSeed] {
            XCTAssertThrowsError(
                try SavedAddress.validateAddress(secret, expectedNetwork: .mainnet),
                "Expected secret rejection for input"
            ) { error in
                XCTAssertEqual(error as? SavedAddressError, .secretMaterialNotAllowed)
            }
        }

        // Also reject secrets accidentally pasted into the name field (including secrets
        // longer than maximumNameLength, which must surface as secret errors).
        XCTAssertGreaterThan(mnemonic.count, SavedAddress.maximumNameLength)
        XCTAssertGreaterThan(xprv.count, SavedAddress.maximumNameLength)

        for secretName in [mainnetCompressedWIF, mnemonic, xprv] {
            XCTAssertThrowsError(
                try SavedAddress.validateName(secretName)
            ) { error in
                XCTAssertEqual(error as? SavedAddressError, .secretMaterialNotAllowed)
            }
        }

        // Reject extended public keys and watch-only descriptors.
        let xpub = "xpub6CatWdiZiodmUeTDp8LT5or8nmbKNcuyvz7WyksVFkKB4RHwCD3XyuvPEbvqAQY3rAPshWcMLoP2fMFMKHPJ4ZeZXYuUhLv1VmrjPc7PW6V"
        let zpub = "zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs"
        let tpub = "tpubDC8msFGeGuwnKG9Upg7DM2b4DaRqg3CUZa5g8v2SRQ6K4NSkxUgd7HsL2XVWbVm39yBA4LAxysQAm397zwQSQoQgewGiYZqrA9DsPjmTRQ"
        let publicDescriptor = "wpkh(\(xpub)/0/*)"

        for extPub in [xpub, zpub, tpub, publicDescriptor] {
            XCTAssertThrowsError(
                try SavedAddress.validateAddress(extPub, expectedNetwork: .mainnet),
                "Expected extended public key rejection for input"
            ) { error in
                XCTAssertEqual(error as? SavedAddressError, .extendedPublicKeyNotAllowed)
            }
        }
    }

    // MARK: - Canonical Keys & Duplicate Detection

    func testNormalizedAddressKeyBech32CaseInsensitiveAndBase58CaseSensitive() {
        XCTAssertEqual(
            SavedAddress.normalizedAddressKey(for: "  \(mainnetBech32.uppercased())  "),
            mainnetBech32
        )
        XCTAssertEqual(
            SavedAddress.normalizedAddressKey(for: testnetBech32.uppercased()),
            testnetBech32
        )
        // Base58 preserves exact case
        XCTAssertEqual(
            SavedAddress.normalizedAddressKey(for: "  \(mainnetP2PKH)  "),
            mainnetP2PKH
        )
        XCTAssertNotEqual(
            SavedAddress.normalizedAddressKey(for: mainnetP2PKH),
            SavedAddress.normalizedAddressKey(for: mainnetP2PKH.lowercased())
        )
    }

    func testDuplicateDetectionCatchesBech32CaseInsensitivelyAndNamesExistingContact() throws {
        let (entries, _) = try SavedAddressBook.adding(
            name: "Alice Cold",
            address: mainnetBech32,
            network: .mainnet,
            to: []
        )

        XCTAssertThrowsError(
            try SavedAddressBook.adding(
                name: "Duplicate Alice",
                address: mainnetBech32.uppercased(),
                network: .mainnet,
                to: entries
            )
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .duplicateAddress(existingName: "Alice Cold"))
            XCTAssertTrue(error.localizedDescription.contains("Alice Cold"))
        }
    }

    func testDuplicateDetectionIsCaseSensitiveForBase58ComparisonKeys() {
        let entry = SavedAddress(name: "Legacy Alice", address: mainnetP2PKH, network: .mainnet)
        XCTAssertEqual(
            SavedAddressBook.duplicate(forAddress: mainnetP2PKH, network: .mainnet, in: [entry])?.id,
            entry.id
        )
        XCTAssertNil(
            SavedAddressBook.duplicate(forAddress: mainnetP2PKH.lowercased(), network: .mainnet, in: [entry])
        )
    }

    // MARK: - Edit & Delete

    func testUpdatePreservesMetadataAndAllowsEditingOwnNameWithoutSelfDuplicateError() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = Date(timeIntervalSince1970: 1_700_001_000)
        let t2 = Date(timeIntervalSince1970: 1_700_002_000)

        let (book1, alice) = try SavedAddressBook.adding(
            name: "Alice",
            address: mainnetBech32,
            network: .mainnet,
            to: [],
            now: t0
        )
        let (book2, _) = SavedAddressBook.markingUsed(
            address: mainnetBech32.uppercased(),
            network: .mainnet,
            in: book1,
            at: t1
        )
        let (book3, bob) = try SavedAddressBook.adding(
            name: "Bob",
            address: mainnetBech32m,
            network: .mainnet,
            to: book2,
            now: t1
        )

        // Updating Alice's name while keeping the same address preserves createdAt & lastUsedAt.
        let (book4, updatedAlice) = try SavedAddressBook.updating(
            id: alice.id,
            name: "Alice Hardware",
            address: mainnetBech32.uppercased(),
            in: book3,
            now: t2
        )
        XCTAssertEqual(updatedAlice.id, alice.id)
        XCTAssertEqual(updatedAlice.name, "Alice Hardware")
        XCTAssertEqual(updatedAlice.address, mainnetBech32)
        XCTAssertEqual(updatedAlice.createdAt, t0)
        XCTAssertEqual(updatedAlice.updatedAt, t2)
        XCTAssertEqual(updatedAlice.lastUsedAt, t1)

        // Updating Alice's address to Bob's address must throw duplicateAddress naming Bob.
        XCTAssertThrowsError(
            try SavedAddressBook.updating(
                id: alice.id,
                name: "Alice Hardware",
                address: bob.address,
                in: book4,
                now: t2
            )
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .duplicateAddress(existingName: "Bob"))
        }

        // Updating Alice's address to a brand-new address clears lastUsedAt.
        let (book5, movedAlice) = try SavedAddressBook.updating(
            id: alice.id,
            name: "Alice Hardware",
            address: mainnetP2PKH,
            in: book4,
            now: t2
        )
        XCTAssertEqual(movedAlice.address, mainnetP2PKH)
        XCTAssertNil(movedAlice.lastUsedAt)

        // Deleting removes only the targeted entry.
        let afterDelete = SavedAddressBook.deleting(id: alice.id, from: book5)
        XCTAssertEqual(afterDelete.map(\.id), [bob.id])

        // Updating a non-existent ID throws `.notFound`.
        XCTAssertThrowsError(
            try SavedAddressBook.updating(
                id: UUID(),
                name: "Ghost",
                address: mainnetBech32,
                in: afterDelete
            )
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .notFound)
        }
    }

    // MARK: - Network Isolation (Mainnet vs Testnet4 vs Signet)

    func testNetworkIsolationAcrossMainnetTestnet4AndSignet() throws {
        var book: [SavedAddress] = []
        let (b1, mainnetContact) = try SavedAddressBook.adding(
            name: "Mainnet Vault",
            address: mainnetBech32,
            network: .mainnet,
            to: book
        )
        book = b1

        // Same `tb1...` address can be saved independently on Testnet4 and Signet without colliding.
        let (b2, testnet4Contact) = try SavedAddressBook.adding(
            name: "Testnet4 Faucet",
            address: testnetBech32,
            network: .testnet4,
            to: book
        )
        book = b2

        let (b3, signetContact) = try SavedAddressBook.adding(
            name: "Signet Faucet",
            address: testnetBech32,
            network: .signet,
            to: book
        )
        book = b3

        XCTAssertEqual(SavedAddressBook.entries(in: book, for: .mainnet).map(\.id), [mainnetContact.id])
        XCTAssertEqual(SavedAddressBook.entries(in: book, for: .testnet4).map(\.id), [testnet4Contact.id])
        XCTAssertEqual(SavedAddressBook.entries(in: book, for: .signet).map(\.id), [signetContact.id])

        XCTAssertTrue(mainnetContact.matches(network: .mainnet))
        XCTAssertFalse(mainnetContact.matches(network: .testnet4))
        XCTAssertFalse(mainnetContact.matches(network: .signet))
        XCTAssertTrue(testnet4Contact.matches(network: .testnet4))
        XCTAssertFalse(testnet4Contact.matches(network: .signet))

        // Lookup by address respects exact network boundaries.
        XCTAssertEqual(SavedAddressBook.findMatch(address: testnetBech32, in: book, for: .testnet4)?.id, testnet4Contact.id)
        XCTAssertEqual(SavedAddressBook.findMatch(address: testnetBech32, in: book, for: .signet)?.id, signetContact.id)
        XCTAssertNil(SavedAddressBook.findMatch(address: testnetBech32, in: book, for: .mainnet))
        XCTAssertNil(SavedAddressBook.findMatch(address: mainnetBech32, in: book, for: .testnet4))

        // Marking used on Testnet4 does NOT touch the Signet entry with the same tb1 address.
        let usedAt = Date(timeIntervalSince1970: 1_700_005_000)
        let (b4, matched) = SavedAddressBook.markingUsed(
            address: testnetBech32,
            network: .testnet4,
            in: book,
            at: usedAt
        )
        XCTAssertEqual(matched?.id, testnet4Contact.id)
        XCTAssertEqual(SavedAddressBook.entries(in: b4, for: .testnet4).first?.lastUsedAt, usedAt)
        XCTAssertNil(SavedAddressBook.entries(in: b4, for: .signet).first?.lastUsedAt)
    }

    // MARK: - Search & Deterministic Sorting

    func testDefaultSortingOrdersRecentlyUsedFirstThenAlphabetically() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = Date(timeIntervalSince1970: 1_700_001_000)
        let t2 = Date(timeIntervalSince1970: 1_700_002_000)

        let zetaUsedOld = SavedAddress(
            name: "Zeta",
            address: mainnetBech32,
            network: .mainnet,
            createdAt: t0,
            lastUsedAt: t1
        )
        let betaUsedRecent = SavedAddress(
            name: "Beta",
            address: mainnetBech32m,
            network: .mainnet,
            createdAt: t0,
            lastUsedAt: t2
        )
        let alphaUnused = SavedAddress(
            name: "alpha",
            address: mainnetP2PKH,
            network: .mainnet,
            createdAt: t1,
            lastUsedAt: nil
        )
        let charlieUnused = SavedAddress(
            name: "Charlie",
            address: mainnetP2SH,
            network: .mainnet,
            createdAt: t0,
            lastUsedAt: nil
        )

        let sorted = SavedAddressBook.sorted([charlieUnused, alphaUnused, zetaUsedOld, betaUsedRecent])
        XCTAssertEqual(sorted.map(\.name), ["Beta", "Zeta", "alpha", "Charlie"])
    }

    func testSearchMatchesNameAndAddressCaseInsensitively() {
        let alice = SavedAddress(
            name: "Alice Vault",
            address: mainnetBech32,
            network: .mainnet
        )
        let bob = SavedAddress(
            name: "Bob Exchange",
            address: mainnetP2PKH,
            network: .mainnet
        )
        let testnetEntry = SavedAddress(
            name: "Alice Test",
            address: testnetBech32,
            network: .testnet4
        )
        let all = [alice, bob, testnetEntry]

        XCTAssertEqual(SavedAddressBook.filter(all, for: .mainnet, query: "alice").map(\.id), [alice.id])
        XCTAssertEqual(SavedAddressBook.filter(all, for: .mainnet, query: "VAULT").map(\.id), [alice.id])
        XCTAssertEqual(SavedAddressBook.filter(all, for: .mainnet, query: "87sz26samh").map(\.id), [bob.id])
        XCTAssertEqual(SavedAddressBook.filter(all, for: .mainnet, query: "   ").map(\.id), [alice.id, bob.id])
        XCTAssertTrue(SavedAddressBook.filter(all, for: .mainnet, query: "does-not-exist").isEmpty)
        XCTAssertEqual(SavedAddressBook.filter(all, for: nil, query: "alice").map(\.id), [testnetEntry.id, alice.id])
    }

    // MARK: - Codable Round-Trip & Legacy Migration

    func testCodableRoundTripPreservesAllFields() throws {
        let original = [
            SavedAddress(
                id: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
                name: "Cold Storage",
                address: mainnetBech32m,
                network: .mainnet,
                createdAt: Date(timeIntervalSince1970: 1_700_000_123),
                updatedAt: Date(timeIntervalSince1970: 1_700_000_456),
                lastUsedAt: Date(timeIntervalSince1970: 1_700_000_789)
            ),
            SavedAddress(
                id: UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!,
                name: "Testnet Buddy",
                address: testnetP2PKH,
                network: .testnet4,
                createdAt: Date(timeIntervalSince1970: 1_700_001_000),
                updatedAt: Date(timeIntervalSince1970: 1_700_001_000),
                lastUsedAt: nil
            ),
        ]

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode([SavedAddress].self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testCodableDecodesLegacySavedAddressesJSONContainingNoteField() throws {
        let tCreated = Date(timeIntervalSinceReferenceDate: 750_000_123)
        let tUpdated = Date(timeIntervalSinceReferenceDate: 750_000_456)
        let tLastUsed = Date(timeIntervalSinceReferenceDate: 750_000_789)
        let id1 = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let id2 = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!

        // Mirrors the exact JSON schema written to `saved-addresses.v1.json` by earlier builds
        // that persisted a `"note"` key (both non-null and explicit null).
        let legacyJSON = """
        [
          {
            "id": "\(id1.uuidString)",
            "name": "Cold Storage",
            "address": "\(mainnetBech32m)",
            "network": "mainnet",
            "note": "Legacy hardware vault note",
            "createdAt": 750000123,
            "updatedAt": 750000456,
            "lastUsedAt": 750000789
          },
          {
            "id": "\(id2.uuidString)",
            "name": "Testnet Buddy",
            "address": "\(testnetP2PKH)",
            "network": "testnet4",
            "note": null,
            "createdAt": 750000123,
            "updatedAt": 750000123
          }
        ]
        """

        let decoded = try JSONDecoder().decode([SavedAddress].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(
            decoded[0],
            SavedAddress(
                id: id1,
                name: "Cold Storage",
                address: mainnetBech32m,
                network: .mainnet,
                createdAt: tCreated,
                updatedAt: tUpdated,
                lastUsedAt: tLastUsed
            )
        )
        XCTAssertEqual(
            decoded[1],
            SavedAddress(
                id: id2,
                name: "Testnet Buddy",
                address: testnetP2PKH,
                network: .testnet4,
                createdAt: tCreated,
                updatedAt: tCreated,
                lastUsedAt: nil
            )
        )
    }

    // MARK: - Unicode Bidi & Control-Character Sanitization

    func testValidateNameStripsBidiOverridesFormatAndControlCharacters() throws {
        // Bidi RLO (U+202E), LRI/PDI (U+2066/U+2069), LRM/RLM (U+200E/U+200F), ALM (U+061C),
        // zero-width spoofing chars (U+200B/U+200D/U+FEFF), ASCII control chars, and line/paragraph separators.
        let spoofedName = " \u{202E}Alice\u{2066} \u{200B}Vault\u{2069}\u{200E}\u{061C}\u{0007}\u{0000}\u{2028} "
        let cleanedName = try SavedAddress.validateName(spoofedName)
        XCTAssertEqual(cleanedName, "Alice Vault")

        // Name containing only bidi/control/format characters becomes empty and must fail.
        XCTAssertThrowsError(
            try SavedAddress.validateName("\u{202E}\u{200B}\u{2066}\u{061C}\u{0000}\u{0007}")
        ) { error in
            XCTAssertEqual(error as? SavedAddressError, .emptyName)
        }
    }

    func testSecretSmuggledWithZeroWidthOrMultilineCharactersIsStillRejected() {
        let obfuscatedWIF = "KwDi\u{200B}Bf89QgGbjEhKnhXJuH7LrciVrZi3qYjgd9M7rFU73sVHnoWn"
        let obfuscatedXprv = "xp\u{200B}rv9s21ZrQH143K3QTDL4LXw2F7HEK3wJUD2nW2nRk4stbPy6cq3jPPqjiChkVvvNKmPGJxWUtg6LnF5kejMRNNU3TGtRBeJgk33yuGBxrMPHi"
        let multilineMnemonic = [
            "abandon", "abandon", "abandon", "abandon", "abandon", "abandon",
            "abandon", "abandon", "abandon", "abandon", "abandon", "about",
        ].joined(separator: "\n")

        for secret in [obfuscatedWIF, obfuscatedXprv, multilineMnemonic] {
            XCTAssertThrowsError(try SavedAddress.validateName(secret)) { error in
                XCTAssertEqual(error as? SavedAddressError, .secretMaterialNotAllowed)
            }
        }
    }
}
