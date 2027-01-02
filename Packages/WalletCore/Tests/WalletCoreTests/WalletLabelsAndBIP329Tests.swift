import Foundation
import WalletCore
import XCTest

final class WalletLabelsAndBIP329Tests: XCTestCase {
    // MARK: - Helpers

    private let txidA = String(repeating: "a", count: 64)
    private let txidB = String(repeating: "b", count: 64)
    private let txidC = String(repeating: "c", count: 64)
    private let mainnetAddr1 = "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu"
    private let mainnetAddr2 = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
    private let testnetAddr1 = "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"

    private func makeUTXO(
        txid: String,
        vout: UInt32 = 0,
        satoshis: UInt64,
        address: String? = nil,
        chain: WalletAddressChain = .receive,
        status: UTXOConfirmationStatus = .confirmed(confirmations: 6, blockHeight: 850_000)
    ) -> WalletUTXO {
        let confirmations: UInt32
        let blockHeight: UInt32?
        switch status {
        case .confirmed(let c, let h):
            confirmations = c
            blockHeight = h
        case .immature(let c, _):
            confirmations = c
            blockHeight = 850_000
        case .trustedPending, .untrustedPending:
            confirmations = 0
            blockHeight = nil
        }
        return WalletUTXO(
            outpoint: UTXOOutpoint(txid: txid, vout: vout),
            amount: BitcoinAmount(satoshis: satoshis),
            chain: chain,
            derivationIndex: 0,
            address: address ?? mainnetAddr1,
            derivationPath: "m/84'/0'/0'/\(chain.bip44ChainIndex)/0",
            confirmationStatus: status,
            confirmations: confirmations,
            blockHeight: blockHeight,
            timestamp: Date(timeIntervalSince1970: 1_720_000_000)
        )
    }

    // MARK: - 1. SendInputVerifier Frozen-UTXO Rejection

    func testSendInputVerifierRejectsFrozenInputsAcrossAllStages() throws {
        let u1 = makeUTXO(txid: txidA, vout: 0, satoshis: 100_000)
        let u2 = makeUTXO(txid: txidB, vout: 1, satoshis: 50_000)
        let live: [UTXOOutpoint: SendInputVerifier.LiveUTXOState] = [
            u1.outpoint: .init(utxo: u1, hasPreviousTransaction: true),
            u2.outpoint: .init(utxo: u2, hasPreviousTransaction: true),
        ]
        let frozen: Set<UTXOOutpoint> = [u2.outpoint]

        // 1. validateManualSelection rejects frozen coin
        XCTAssertThrowsError(
            try SendInputVerifier.validateManualSelection(
                requestedOutpoints: [u1.outpoint, u2.outpoint],
                liveUTXOsByOutpoint: live,
                frozenOutpoints: frozen
            )
        ) { error in
            XCTAssertEqual(error as? SendInputVerifier.VerificationError, .frozenInput(u2.outpoint))
        }

        // 2. verifyPreparedInputs rejects frozen coin even in automatic mode
        XCTAssertThrowsError(
            try SendInputVerifier.verifyPreparedInputs(
                psbtInputOutpoints: [u2.outpoint],
                liveUTXOsByOutpoint: live,
                coinSelection: .automatic(policy: .confirmedOnly),
                totalOutputSatoshis: 49_000,
                feeSatoshis: 1_000,
                frozenOutpoints: frozen
            )
        ) { error in
            XCTAssertEqual(error as? SendInputVerifier.VerificationError, .frozenInput(u2.outpoint))
        }

        // 3. Prepare cleanly while unfrozen, then freeze before signing -> verifyBeforeSigning MUST reject!
        let prepared = try SendInputVerifier.verifyPreparedInputs(
            psbtInputOutpoints: [u1.outpoint, u2.outpoint],
            liveUTXOsByOutpoint: live,
            coinSelection: .manual(outpoints: [u1.outpoint, u2.outpoint]),
            totalOutputSatoshis: 148_500,
            feeSatoshis: 1_500,
            frozenOutpoints: []
        )
        XCTAssertThrowsError(
            try SendInputVerifier.verifyBeforeSigning(
                psbtInputOutpoints: [u1.outpoint, u2.outpoint],
                reviewedInputs: prepared.inputs,
                liveUTXOsByOutpoint: live,
                totalOutputSatoshis: 148_500,
                feeSatoshis: 1_500,
                frozenOutpoints: frozen
            )
        ) { error in
            XCTAssertEqual(error as? SendInputVerifier.VerificationError, .frozenInput(u2.outpoint))
        }

        // 4. verifyAfterSigning also rejects any frozen input defensively
        XCTAssertThrowsError(
            try SendInputVerifier.verifyAfterSigning(
                signedInputOutpoints: [u1.outpoint, u2.outpoint],
                reviewedInputs: prepared.inputs,
                frozenOutpoints: frozen
            )
        ) { error in
            XCTAssertEqual(error as? SendInputVerifier.VerificationError, .frozenInput(u2.outpoint))
        }
    }

    // MARK: - 2. WalletBalanceSummary & SendFundingAssessment Frozen Math

    func testWalletBalanceSummaryAppliesFrozenConfirmedAndPendingOverflowSafely() {
        let confUnfrozen = makeUTXO(txid: txidA, vout: 0, satoshis: 100_000)
        let confFrozen = makeUTXO(txid: txidB, vout: 0, satoshis: 60_000)
        let pendingFrozen = makeUTXO(txid: txidC, vout: 0, satoshis: 15_000, status: .untrustedPending)
        let spentExternally = UTXOOutpoint(txid: String(repeating: "f", count: 64), vout: 9)

        let raw = WalletBalanceSummary(
            confirmed: BitcoinAmount(satoshis: 160_000),
            trustedPending: .zero,
            untrustedPending: BitcoinAmount(satoshis: 15_000),
            immature: .zero,
            spendable: BitcoinAmount(satoshis: 160_000),
            total: BitcoinAmount(satoshis: 175_000)
        )

        // Freezing 0 coins returns identical spendable == confirmed, frozen == 0
        let noneFrozen = raw.applyingFrozenUTXOs(
            utxos: [confUnfrozen, confFrozen, pendingFrozen],
            frozenOutpoints: []
        )
        XCTAssertEqual(noneFrozen.frozen, .zero)
        XCTAssertFalse(noneFrozen.hasFrozen)
        XCTAssertEqual(noneFrozen.spendable.satoshis, 160_000)
        XCTAssertEqual(noneFrozen.total.satoshis, 175_000)

        // Freezing confirmed + pending + an externally spent outpoint ignores the spent outpoint cleanly
        let adjusted = raw.applyingFrozenUTXOs(
            utxos: [confUnfrozen, confFrozen, pendingFrozen],
            frozenOutpoints: [confFrozen.outpoint, pendingFrozen.outpoint, spentExternally]
        )
        XCTAssertTrue(adjusted.hasFrozen)
        XCTAssertEqual(adjusted.confirmed.satoshis, 160_000)
        XCTAssertEqual(adjusted.frozen.satoshis, 75_000) // 60_000 confirmed + 15_000 pending
        XCTAssertEqual(adjusted.spendable.satoshis, 100_000) // 160_000 - 60_000 confirmed frozen
        XCTAssertEqual(adjusted.total.satoshis, 175_000)

        // Underflow protection when frozen UTXO sum exceeds confirmed (e.g. stale snapshot edge case)
        let smallRaw = WalletBalanceSummary(
            confirmed: BitcoinAmount(satoshis: 10_000),
            trustedPending: .zero,
            untrustedPending: .zero,
            immature: .zero,
            spendable: BitcoinAmount(satoshis: 10_000),
            total: BitcoinAmount(satoshis: 10_000)
        )
        let clamped = smallRaw.applyingFrozenUTXOs(utxos: [confFrozen], frozenOutpoints: [confFrozen.outpoint])
        XCTAssertEqual(clamped.spendable, .zero)
        XCTAssertEqual(clamped.frozen.satoshis, 10_000)
    }

    func testSendFundingAssessmentExcludesFrozenUTXOsFromSendMaxAndManualSelection() {
        let unfrozen = makeUTXO(txid: txidA, vout: 0, satoshis: 50_000)
        let frozen = makeUTXO(txid: txidB, vout: 0, satoshis: 200_000)
        let frozenSet: Set<UTXOOutpoint> = [frozen.outpoint]

        // Automatic Send Max drains ONLY the 50,000 sat unfrozen coin
        let maxAssessment = SendFundingAssessment.evaluate(
            utxos: [unfrozen, frozen],
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: nil,
            isSendMax: true,
            feeRateSatPerVb: 5,
            frozenOutpoints: frozenSet
        )
        XCTAssertEqual(maxAssessment.confirmedAvailableSats, 50_000)
        XCTAssertEqual(maxAssessment.estimatedInputCount, 1)
        let expected1InFee = P2WPKHTransactionWeight.estimatedFeeSatoshis(inputCount: 1, hasChangeOutput: false, satPerVb: 5)
        XCTAssertEqual(maxAssessment.estimatedMaxSelectedSendSats, 50_000 - expected1InFee)

        // Requesting 100,000 sats fails with insufficientFunds against unfrozen 50,000 sats
        let overAssessment = SendFundingAssessment.evaluate(
            utxos: [unfrozen, frozen],
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: 100_000,
            isSendMax: false,
            feeRateSatPerVb: 5,
            frozenOutpoints: frozenSet
        )
        if case .insufficientFunds(let available, _) = overAssessment.status {
            XCTAssertEqual(available, 50_000)
        } else {
            XCTFail("Expected insufficientFunds, got \(overAssessment.status)")
        }

        // Stale manual selection pointing only to a frozen UTXO reports noCoinsSelected
        let staleManual = SendFundingAssessment.evaluate(
            utxos: [unfrozen, frozen],
            coinSelection: .manual(outpoints: [frozen.outpoint]),
            requestedAmountSatoshis: 10_000,
            isSendMax: false,
            feeRateSatPerVb: 5,
            frozenOutpoints: frozenSet
        )
        XCTAssertEqual(staleManual.status, .noCoinsSelected)

        // When ALL coins are frozen -> noSpendableCoins
        let allFrozen = SendFundingAssessment.evaluate(
            utxos: [frozen],
            coinSelection: .automatic(policy: .confirmedOnly),
            requestedAmountSatoshis: 10_000,
            isSendMax: false,
            feeRateSatPerVb: 5,
            frozenOutpoints: frozenSet
        )
        XCTAssertEqual(allFrozen.status, .noSpendableCoins)
    }

    // MARK: - 3. Effective Label Inheritance & Non-Destructive Resolution

    func testEffectiveLabelInheritanceForUTXOAndTransactionDoesNotMutateStore() throws {
        var labels = WalletLabels()
        try labels.setTransactionLabel("Parent tx label", forTxid: txidA)
        try labels.setAddressLabel("Freelance invoice #14", forAddress: mainnetAddr1.uppercased())

        let utxo = makeUTXO(txid: txidA, vout: 0, satoshis: 125_000, address: mainnetAddr1)

        // Priority 2: address label beats parent tx label when explicit output label is absent
        let inheritedFromAddr = labels.effectiveLabel(for: utxo)
        XCTAssertEqual(inheritedFromAddr, EffectiveLabel(text: "Freelance invoice #14", source: .address))
        XCTAssertTrue(inheritedFromAddr?.isInherited == true)
        XCTAssertNil(labels.explicitOutputLabel(for: utxo.outpoint))

        // Priority 3: parent tx label when neither output nor address label exists
        let utxoOtherAddr = makeUTXO(txid: txidA, vout: 1, satoshis: 50_000, address: mainnetAddr2)
        let inheritedFromTx = labels.effectiveLabel(for: utxoOtherAddr)
        XCTAssertEqual(inheritedFromTx, EffectiveLabel(text: "Parent tx label", source: .transaction))
        XCTAssertTrue(inheritedFromTx?.isInherited == true)

        // Priority 1: explicit output label overrides address and parent tx label
        try labels.setOutputLabel("Exchange withdrawal – KYC", for: utxo.outpoint)
        let explicit = labels.effectiveLabel(for: utxo)
        XCTAssertEqual(explicit, EffectiveLabel(text: "Exchange withdrawal – KYC", source: .explicit))
        XCTAssertFalse(explicit?.isInherited == true)

        // Transaction fallback: explicit tx -> receive address -> saved address for outgoing
        let incomingTx = WalletTransactionItem(
            txid: txidB,
            sentSatoshis: 0,
            receivedSatoshis: 125_000,
            balanceDelta: 125_000,
            feeSatoshis: 300,
            feeRateSatPerVb: 2,
            vsize: 141,
            isConfirmed: true,
            confirmationHeight: 850_000,
            confirmations: 6,
            timestamp: Date(),
            receivedAddresses: [mainnetAddr1],
            externalOutputAddresses: []
        )
        XCTAssertEqual(
            labels.effectiveLabel(for: incomingTx),
            EffectiveLabel(text: "Freelance invoice #14", source: .address)
        )

        let contact = SavedAddress(name: "Alice Hardware", address: mainnetAddr2, network: .mainnet)
        let outgoingTx = WalletTransactionItem(
            txid: txidC,
            sentSatoshis: 50_000,
            receivedSatoshis: 0,
            balanceDelta: -50_000,
            feeSatoshis: 300,
            feeRateSatPerVb: 2,
            vsize: 141,
            isConfirmed: true,
            confirmationHeight: 850_000,
            confirmations: 6,
            timestamp: Date(),
            receivedAddresses: [],
            externalOutputAddresses: [mainnetAddr2]
        )
        XCTAssertEqual(
            labels.effectiveLabel(for: outgoingTx, savedAddresses: [contact], network: .mainnet),
            EffectiveLabel(text: "Alice Hardware", source: .savedAddress)
        )
        // Cross-network SavedAddress MUST NOT match on Testnet4
        XCTAssertNil(
            labels.effectiveLabel(for: outgoingTx, savedAddresses: [contact], network: .testnet4)
        )
    }

    // MARK: - 4. Secret-Paste Rejection, Sanitization & Scope Isolation

    func testSecretPasteRejectionAndSanitizationInLabels() throws {
        var labels = WalletLabels()
        let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let multiLineMnemonic = "abandon\nabandon\nabandon\nabandon\nabandon\nabandon\nabandon\nabandon\nabandon\nabandon\nabandon\nabout"
        let wif = "KwDiBf89QgGbjEhKnhXJuH7LrciVrZi3qYjgd9M7rFU73sVHnoWn"
        let xprv = "xprv9s21ZrQH143K3QTDL4LXw2F7HEK3wJUD2nW2nRk4stbPy6cq3jPPqjiChkVvvNKmPGJxWUtg6LnF5kejMRNNU3TGtRBeJgk33yuGBxrMPHi"

        for secret in [mnemonic, multiLineMnemonic, wif, xprv] {
            XCTAssertThrowsError(try labels.setTransactionLabel(secret, forTxid: txidA)) { error in
                XCTAssertEqual(error as? WalletLabelError, .secretMaterialNotAllowed)
            }
            XCTAssertThrowsError(try labels.setAddressLabel(secret, forAddress: mainnetAddr1)) { error in
                XCTAssertEqual(error as? WalletLabelError, .secretMaterialNotAllowed)
            }
        }

        // Overlong note (> 280 chars) rejected
        let tooLong = String(repeating: "x", count: WalletLabels.maximumLabelLength + 1)
        XCTAssertThrowsError(try labels.setTransactionLabel(tooLong, forTxid: txidA)) { error in
            XCTAssertEqual(error as? WalletLabelError, .tooLong(maxLength: WalletLabels.maximumLabelLength))
        }

        // Bidi override & control characters stripped cleanly; newlines collapsed to spaces
        try labels.setTransactionLabel("  Paid \u{202E}contractor\nQ1 audit  ", forTxid: txidA)
        XCTAssertEqual(labels.explicitTransactionLabel(forTxid: txidA), "Paid contractor Q1 audit")

        // Empty / whitespace-only clears the note
        try labels.setTransactionLabel("   \n ", forTxid: txidA)
        XCTAssertNil(labels.explicitTransactionLabel(forTxid: txidA))
    }

    func testWalletMetadataScopeIsolatesWalletIDAndNetwork() {
        let wallet1 = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let wallet2 = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

        let w1Main = WalletMetadataScope(walletID: wallet1, network: .mainnet)
        let w1Test4 = WalletMetadataScope(walletID: wallet1, network: .testnet4)
        let w1Signet = WalletMetadataScope(walletID: wallet1, network: .signet)
        let w2Main = WalletMetadataScope(walletID: wallet2, network: .mainnet)

        let scopes = [w1Main, w1Test4, w1Signet, w2Main]
        XCTAssertEqual(Set(scopes).count, 4)
        XCTAssertEqual(Set(scopes.map(\.storageFileName)).count, 4)
    }

    func testWalletLabelsCodableRoundTrip() throws {
        var labels = WalletLabels()
        try labels.setTransactionLabel("Paid contractor", forTxid: txidA)
        try labels.setAddressLabel("Invoice #14", forAddress: mainnetAddr1)
        try labels.setOutputLabel("KYC coin", for: UTXOOutpoint(txid: txidA, vout: 0))
        try labels.setFrozen(true, for: UTXOOutpoint(txid: txidA, vout: 0))
        try labels.setFrozen(true, for: UTXOOutpoint(txid: txidB, vout: 2))

        let data = try JSONEncoder().encode(labels)
        let decoded = try JSONDecoder().decode(WalletLabels.self, from: data)
        XCTAssertEqual(decoded, labels)
        XCTAssertTrue(decoded.isFrozen(UTXOOutpoint(txid: txidB, vout: 2)))
        XCTAssertNil(decoded.explicitOutputLabel(for: UTXOOutpoint(txid: txidB, vout: 2)))
    }

    // MARK: - 5. BIP-329 Codec Round-Trip, Edge Cases & DoS Guards

    func testBIP329RoundTripIncludesFrozenOutputsWithoutTextLabels() throws {
        var labels = WalletLabels()
        try labels.setTransactionLabel("Paid contractor for Q1 audit", forTxid: txidA)
        try labels.setAddressLabel("Freelance invoice #14", forAddress: mainnetAddr1)
        let labeledUnfrozen = UTXOOutpoint(txid: txidA, vout: 0)
        let labeledFrozen = UTXOOutpoint(txid: txidB, vout: 1)
        let unlabeledFrozen = UTXOOutpoint(txid: txidC, vout: 2)
        try labels.setOutputLabel("Savings UTXO", for: labeledUnfrozen)
        try labels.setOutputLabel("Dust attack — DO NOT SPEND", for: labeledFrozen)
        try labels.setFrozen(true, for: labeledFrozen)
        try labels.setFrozen(true, for: unlabeledFrozen)

        let jsonl = BIP329Codec.exportJSONL(labels)
        let lines = jsonl.split(separator: "\n")
        XCTAssertEqual(lines.count, 5)
        // Frozen UTXO with NO text label MUST still export `"spendable":false`
        XCTAssertTrue(
            lines.contains { $0.contains("\"ref\":\"\(unlabeledFrozen.id)\"") && $0.contains("\"spendable\":false") }
        )

        let imported = try BIP329Codec.importJSONL(jsonl, expectedNetwork: .mainnet)
        XCTAssertEqual(imported.importedRecordCount, 5)
        XCTAssertEqual(imported.skippedMalformedCount, 0)
        XCTAssertEqual(imported.skippedWrongNetworkCount, 0)
        XCTAssertEqual(imported.skippedSecretCount, 0)
        XCTAssertEqual(imported.labels, labels)
    }

    func testBIP329ImportToleratesUnknownFieldsRejectsSecretsAndEnforcesNetwork() throws {
        let jsonl = """
        \u{FEFF}{"type":"tx","ref":"\(txidA.uppercased())","label":"Sparrow export","origin":"wpkh([73c5da0a/84h/0h/0h])","height":850000,"time":"2024-06-01T00:00:00Z","fee":420,"value":100000,"rate":{"USD":68000.5}}
        {"type":"addr","ref":"\(mainnetAddr1)","label":"Mainnet receive","keypath":"/0/0","heights":[850000]}
        {"type":"addr","ref":"\(testnetAddr1)","label":"Testnet leak should be skipped"}
        {"type":"output","ref":"\(txidB):0","spendable":false,"value":546}
        {"type":"output","ref":"\(txidC):1","label":"Valid unfrozen","spendable":true}
        {"type":"pubkey","ref":"0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798","label":"Ignored pubkey"}
        {"type":"input","ref":"\(txidA):0","label":"Ignored input"}
        {"type":"tx","ref":"\(txidB)","label":"abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"}
        {"type":"output","ref":"\(txidC):2","spendable":0}
        not valid json at all
        {"type":"tx","ref":"\(txidC)","label":"\(String(repeating: "a", count: 310))"}
        """

        let result = try BIP329Codec.importJSONL(jsonl, expectedNetwork: .mainnet)
        XCTAssertEqual(result.importedRecordCount, 5)
        XCTAssertEqual(result.skippedWrongNetworkCount, 1)
        XCTAssertEqual(result.skippedUnsupportedTypeCount, 2)
        XCTAssertEqual(result.skippedSecretCount, 1)
        XCTAssertEqual(result.skippedMalformedCount, 2) // `"spendable":0` + invalid json
        XCTAssertEqual(result.truncatedLabelCount, 1)

        XCTAssertEqual(result.labels.explicitTransactionLabel(forTxid: txidA), "Sparrow export")
        XCTAssertEqual(result.labels.explicitAddressLabel(forAddress: mainnetAddr1), "Mainnet receive")
        XCTAssertNil(result.labels.explicitAddressLabel(forAddress: testnetAddr1))
        XCTAssertTrue(result.labels.isFrozen(UTXOOutpoint(txid: txidB, vout: 0)))
        XCTAssertFalse(result.labels.isFrozen(UTXOOutpoint(txid: txidC, vout: 1)))
        XCTAssertEqual(result.labels.explicitTransactionLabel(forTxid: txidC)?.count, WalletLabels.maximumLabelLength)
    }

    func testBIP329ImportEnforcesSizeLineAndEmptyBounds() {
        // Empty file
        XCTAssertThrowsError(try BIP329Codec.importJSONL("  \n\n  ")) { error in
            XCTAssertEqual(error as? BIP329Error, .emptyFile)
        }

        // Invalid UTF-8
        let invalidUTF8 = Data([0xFF, 0xFE, 0xFD])
        XCTAssertThrowsError(try BIP329Codec.importJSONL(invalidUTF8)) { error in
            XCTAssertEqual(error as? BIP329Error, .invalidUTF8)
        }

        // Oversized (> 5 MB)
        let oversized = Data(repeating: 0x20, count: BIP329Codec.maxImportFileBytes + 1)
        XCTAssertThrowsError(try BIP329Codec.importJSONL(oversized)) { error in
            XCTAssertEqual(error as? BIP329Error, .fileTooLarge(maxBytes: BIP329Codec.maxImportFileBytes))
        }

        // Too many lines (> 50,000)
        let tooManyLines = String(repeating: "\n", count: BIP329Codec.maxImportLineCount + 1)
        XCTAssertThrowsError(try BIP329Codec.importJSONL(tooManyLines)) { error in
            XCTAssertEqual(error as? BIP329Error, .tooManyLines(maxLines: BIP329Codec.maxImportLineCount))
        }
    }

    func testNonDestructiveMergePreservesExistingLabelsAndLocalFreezes() throws {
        var local = WalletLabels()
        let coin1 = UTXOOutpoint(txid: txidA, vout: 0)
        let coin2 = UTXOOutpoint(txid: txidB, vout: 0)
        try local.setTransactionLabel("Keep local note", forTxid: txidA)
        try local.setOutputLabel("Old output note", for: coin1)
        try local.setFrozen(true, for: coin1)

        var incoming = WalletLabels()
        try incoming.setTransactionLabel("New tx note", forTxid: txidB)
        try incoming.setOutputLabel("Updated output note", for: coin1)
        try incoming.setFrozen(true, for: coin2)

        let summary = try local.merge(from: incoming)
        XCTAssertEqual(summary.labelsAdded, 1)
        XCTAssertEqual(summary.labelsUpdated, 1)
        XCTAssertEqual(summary.newlyFrozenCount, 1)
        // Local unrelated label preserved
        XCTAssertEqual(local.explicitTransactionLabel(forTxid: txidA), "Keep local note")
        // Imported label added & updated
        XCTAssertEqual(local.explicitTransactionLabel(forTxid: txidB), "New tx note")
        XCTAssertEqual(local.explicitOutputLabel(for: coin1), "Updated output note")
        // Local freeze on coin1 preserved AND new freeze on coin2 applied
        XCTAssertTrue(local.isFrozen(coin1))
        XCTAssertTrue(local.isFrozen(coin2))
    }

    func testBIP329RejectsOversizedSingleLineAndRoundTripsMaxExport() throws {
        let oversizedLabel = String(repeating: "x", count: BIP329Codec.maxImportLineBytes + 128)
        let validLine = "{\"type\":\"tx\",\"ref\":\"\(txidA)\",\"label\":\"Good note\"}"
        let badLine = "{\"type\":\"tx\",\"ref\":\"\(txidB)\",\"label\":\"\(oversizedLabel)\"}"
        let imported = try BIP329Codec.importJSONL("\(badLine)\n\(validLine)\n")
        XCTAssertEqual(imported.importedRecordCount, 1)
        XCTAssertEqual(imported.skippedMalformedCount, 1)
        XCTAssertEqual(imported.labels.explicitTransactionLabel(forTxid: txidA), "Good note")

        // Verify trailing newline after exactly maxImportLineCount records is accepted.
        var maxLines: [String] = []
        maxLines.reserveCapacity(BIP329Codec.maxImportLineCount)
        for index in 0..<BIP329Codec.maxImportLineCount {
            let suffix = String(format: "%016x", index)
            let txid = String(repeating: "0", count: 48) + suffix
            maxLines.append("{\"type\":\"tx\",\"ref\":\"\(txid)\",\"label\":\"L\(index)\"}")
        }
        let maxPayload = maxLines.joined(separator: "\n") + "\n"
        XCTAssertLessThanOrEqual(maxPayload.utf8.count, BIP329Codec.maxImportFileBytes)
        let roundTripped = try BIP329Codec.importJSONL(maxPayload)
        XCTAssertEqual(roundTripped.importedRecordCount, BIP329Codec.maxImportLineCount)
        XCTAssertEqual(roundTripped.labels.totalRecordCount, BIP329Codec.maxImportLineCount)
    }

    func testBIP329ImportHandlesCRLFWithoutTruncatingFinalRecordOrCrashingOnEmptyCRLF() throws {
        // Regression test: Swift String treats "\r\n" as a single Character (extended grapheme cluster).
        // Calling `removeLast(2)` on a 2-byte "\r\n" file trapped with SIGTRAP, and on any valid
        // CRLF file silently deleted the closing "}" of the final JSON record.
        XCTAssertThrowsError(try BIP329Codec.importJSONL(Data("\r\n".utf8))) { error in
            XCTAssertEqual(error as? BIP329Error, .emptyFile)
        }
        XCTAssertThrowsError(try BIP329Codec.importJSONL(Data("\r\n\r\n".utf8))) { error in
            XCTAssertEqual(error as? BIP329Error, .emptyFile)
        }

        // Single CRLF-terminated record must import cleanly.
        let singleCRLF = "{\"type\":\"tx\",\"ref\":\"\(txidA)\",\"label\":\"First CRLF\"}\r\n"
        let singleResult = try BIP329Codec.importJSONL(Data(singleCRLF.utf8))
        XCTAssertEqual(singleResult.importedRecordCount, 1)
        XCTAssertEqual(singleResult.skippedMalformedCount, 0)
        XCTAssertEqual(singleResult.labels.explicitTransactionLabel(forTxid: txidA), "First CRLF")

        // Multi-record Windows CRLF export (with UTF-8 BOM and blank CRLF separator) must preserve ALL records including the last.
        let multiCRLF = "\u{FEFF}{\"type\":\"tx\",\"ref\":\"\(txidA)\",\"label\":\"Line 1\"}\r\n\r\n{\"type\":\"tx\",\"ref\":\"\(txidB)\",\"label\":\"Final Line\"}\r\n"
        let multiResult = try BIP329Codec.importJSONL(Data(multiCRLF.utf8))
        XCTAssertEqual(multiResult.importedRecordCount, 2)
        XCTAssertEqual(multiResult.skippedMalformedCount, 0)
        XCTAssertEqual(multiResult.labels.explicitTransactionLabel(forTxid: txidA), "Line 1")
        XCTAssertEqual(multiResult.labels.explicitTransactionLabel(forTxid: txidB), "Final Line")

        // Max-record CRLF payload must round-trip all 50,000 lines without hitting tooManyLines or dropping the last line.
        var maxLines: [String] = []
        maxLines.reserveCapacity(BIP329Codec.maxImportLineCount)
        for index in 0..<BIP329Codec.maxImportLineCount {
            let suffix = String(format: "%016x", index)
            let txid = String(repeating: "0", count: 48) + suffix
            maxLines.append("{\"type\":\"tx\",\"ref\":\"\(txid)\",\"label\":\"C\(index)\"}")
        }
        let maxCRLFPayload = maxLines.joined(separator: "\r\n") + "\r\n"
        XCTAssertLessThanOrEqual(maxCRLFPayload.utf8.count, BIP329Codec.maxImportFileBytes)
        let maxResult = try BIP329Codec.importJSONL(Data(maxCRLFPayload.utf8))
        XCTAssertEqual(maxResult.importedRecordCount, BIP329Codec.maxImportLineCount)
        XCTAssertEqual(maxResult.skippedMalformedCount, 0)
    }

    func testBIP329ImportPreservesUnicodeLineSeparatorsInsideJSONStrings() throws {
        // RFC 8259 permits literal U+2028 (Line Separator) and U+2029 (Paragraph Separator)
        // inside JSON strings; JSONL framing must split only on LF/CRLF/CR, never Character.isNewline.
        let payload = "{\"type\":\"tx\",\"ref\":\"\(txidA)\",\"label\":\"Alpha\u{2028}Beta\u{2029}Gamma\"}\n"
        let imported = try BIP329Codec.importJSONL(Data(payload.utf8))
        XCTAssertEqual(imported.importedRecordCount, 1)
        XCTAssertEqual(imported.skippedMalformedCount, 0)
        let stored = imported.labels.explicitTransactionLabel(forTxid: txidA)
        XCTAssertNotNil(stored)
        XCTAssertTrue(stored?.contains("Alpha") == true)
        XCTAssertTrue(stored?.contains("Gamma") == true)
    }
}
