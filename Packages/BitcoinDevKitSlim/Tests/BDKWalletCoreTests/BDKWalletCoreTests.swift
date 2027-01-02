import BitcoinDevKit
import CryptoKit
import Darwin
import Foundation
import WalletCore
import XCTest

final class BDKWalletCoreTests: XCTestCase {
    /// Official BIP-0084 specification test mnemonic (https://github.com/bitcoin/bips/blob/master/bip-0084.mediawiki).
    private static let bip84VectorMnemonic =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    /// Independent second mnemonic used as an external recipient in spend tests.
    private static let externalRecipientMnemonic =
        "zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong"

    /// Official Bitcoin Mainnet genesis block hash.
    private static let mainnetGenesisHash = AppNetwork.mainnetGenesisBlockHash

    /// Synthetic confirmed block hash for offline UTXO funding tests.
    private static let syntheticConfirmedBlockHash =
        "00000000000000000002a7c4c1e48d76c5a37902165a270156b7a8d72728a054"

    // MARK: - 1. Official BIP84 Test Vectors & Passphrase Derivation

    func testOfficialBIP84MainnetTestVectors() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )

        // Official BIP-0084 mainnet m/84'/0'/0' receive and change vectors:
        let receive0 = try external.deriveAddress(index: 0, network: .bitcoin).description
        let receive1 = try external.deriveAddress(index: 1, network: .bitcoin).description
        let change0 = try internalDesc.deriveAddress(index: 0, network: .bitcoin).description

        XCTAssertEqual(receive0, "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu")
        XCTAssertEqual(receive1, "bc1qnjg0jd8228aq7egyzacy8cys3knf9xvrerkf9g")
        XCTAssertEqual(change0, "bc1q8c6fshw2dlwun7ekn9qwf37cu2rn755upcp6el")

        // Verify WalletCore's AddressValidator agrees on mainnet Bech32 validity.
        XCTAssertEqual(try AddressValidator.validate(receive0, for: .mainnet), receive0)
        XCTAssertEqual(try AddressValidator.validate(receive1, for: .mainnet), receive1)
        XCTAssertEqual(try AddressValidator.validate(change0, for: .mainnet), change0)

        // Verify nil passphrase and empty string passphrase yield identical BIP84 addresses.
        let (externalNil, internalNil) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: nil,
            networkKind: .main
        )
        XCTAssertEqual(try externalNil.deriveAddress(index: 0, network: .bitcoin).description, receive0)
        XCTAssertEqual(try externalNil.deriveAddress(index: 1, network: .bitcoin).description, receive1)
        XCTAssertEqual(try internalNil.deriveAddress(index: 0, network: .bitcoin).description, change0)

        // Verify BIP-0084 official account zpub (m/84'/0'/0') matches BDK + WalletCore watch-only conversion.
        let mnemonic = try Mnemonic.fromString(mnemonic: Self.bip84VectorMnemonic)
        let rootKey = DescriptorSecretKey(networkKind: .main, mnemonic: mnemonic, password: "")
        let accountPath = try DerivationPath(path: AppNetwork.mainnet.bip84DerivationPath)
        let accountPublic = try rootKey.derive(path: accountPath).asPublic().description
        let xpubToken = extractExtendedPublicKeyToken(from: accountPublic)
        let watchOnly = try ExtendedPublicKey.watchOnlyPair(fromAccountPublicKey: xpubToken)

        XCTAssertEqual(
            watchOnly.zpub,
            "zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs"
        )

        // Cross-check BIP-0084 official pubkey & WIF private key for m/84'/0'/0'/0/0.
        let officialReceive0Pubkey = "0330d54fd0dd420a6e5f8d3624f5f3482cae350f79d5f0753bf5beef9c2d91af3c"
        let pubkeyDescriptor = try Descriptor.newWpkh(pk: officialReceive0Pubkey)
        XCTAssertEqual(
            try pubkeyDescriptor.deriveAddress(index: 0, network: .bitcoin).description,
            receive0
        )

        let officialReceive0WIF = "KyZpNDKnfs94vbrwhJneDi77V6jF64PWPF8x5cdJb8ifgg2DUc9d"
        _ = try WIFKey.validate(officialReceive0WIF, for: .mainnet)
        let wifDescriptor = try Descriptor(descriptor: "wpkh(\(officialReceive0WIF))", networkKind: .main)
        XCTAssertEqual(
            try wifDescriptor.deriveAddress(index: 0, network: .bitcoin).description,
            receive0
        )
    }

    func testBIP39PassphraseChangesDerivedAddressesDeterministically() throws {
        let (emptyExt, emptyInt) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (passExtA, passIntA) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "TREZOR",
            networkKind: .main
        )
        let (passExtB, passIntB) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "TREZOR",
            networkKind: .main
        )
        let (otherPassExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "breaker-passphrase",
            networkKind: .main
        )

        let emptyReceive0 = try emptyExt.deriveAddress(index: 0, network: .bitcoin).description
        let emptyChange0 = try emptyInt.deriveAddress(index: 0, network: .bitcoin).description
        let passReceive0A = try passExtA.deriveAddress(index: 0, network: .bitcoin).description
        let passReceive0B = try passExtB.deriveAddress(index: 0, network: .bitcoin).description
        let passChange0A = try passIntA.deriveAddress(index: 0, network: .bitcoin).description
        let passChange0B = try passIntB.deriveAddress(index: 0, network: .bitcoin).description
        let otherPassReceive0 = try otherPassExt.deriveAddress(index: 0, network: .bitcoin).description

        // Deterministic across repeated derivations.
        XCTAssertEqual(passReceive0A, passReceive0B)
        XCTAssertEqual(passChange0A, passChange0B)

        // Passphrase materially changes both external and internal derivation trees.
        XCTAssertNotEqual(passReceive0A, emptyReceive0)
        XCTAssertNotEqual(passChange0A, emptyChange0)
        XCTAssertNotEqual(passReceive0A, otherPassReceive0)

        // All derived addresses remain valid mainnet Native SegWit addresses.
        XCTAssertTrue(passReceive0A.hasPrefix("bc1q"))
        XCTAssertTrue(passChange0A.hasPrefix("bc1q"))
        XCTAssertEqual(try AddressValidator.validate(passReceive0A, for: .mainnet), passReceive0A)
        XCTAssertEqual(try AddressValidator.validate(otherPassReceive0, for: .mainnet), otherPassReceive0)
    }

    // MARK: - 2. Offline PSBT Construction, SendOutputVerifier, and Local Signing

    func testOfflinePSBTNormalSendVerificationAndLocalSigning() throws {
        let fundingSats: UInt64 = 100_000
        let spendSats: UInt64 = 30_000
        let targetFeeRateSatPerVb: UInt64 = 5

        let (wallet, _) = try makeFundedMainnetWallet(
            mnemonic: Self.bip84VectorMnemonic,
            fundingSatoshis: fundingSats
        )

        XCTAssertEqual(wallet.balance().confirmed.toSat(), fundingSats)
        XCTAssertEqual(wallet.balance().untrustedPending.toSat(), 0)
        XCTAssertEqual(wallet.listUnspent().count, 1)

        // Recipient belongs to a completely independent wallet.
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientAddress = try recipientExt.deriveAddress(index: 0, network: .bitcoin)
        let recipientScript = recipientAddress.scriptPubkey()
        let recipientBytes = Array(recipientScript.toBytes())
        XCTAssertFalse(wallet.isMine(script: recipientScript))

        // Build PSBT using the same TxBuilder flow as BDKWalletEngine.prepareSend (excluding unconfirmed).
        let feeRate = try FeeRate.fromSatPerVb(satVb: targetFeeRateSatPerVb)
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: spendSats))
            .feeRate(feeRate: feeRate)
            .excludeUnconfirmed()
            .finish(wallet: wallet)

        let feeSats = try psbt.fee()
        XCTAssertGreaterThan(feeSats, 0)
        XCTAssertLessThan(feeSats, fundingSats - spendSats)

        // Round-trip PSBT via Base64 (matching PreparedSendPreview -> signAndBroadcast).
        let reloadedPsbt = try Psbt(psbtBase64: psbt.serialize())
        XCTAssertEqual(try reloadedPsbt.fee(), feeSats)

        // Pre-signing output verification via SendOutputVerifier + wallet.isMine(script:).
        let unsignedTx = reloadedPsbt.extractTxUncheckedFeeRate()
        let verifierOutputs = unsignedTx.output().map {
            SendOutputVerifier.Output(
                script: Array($0.scriptPubkey.toBytes()),
                valueSatoshis: $0.value.toSat()
            )
        }
        XCTAssertEqual(verifierOutputs.count, 2, "Normal spend with excess funds must produce recipient + change outputs")

        let reviewedAmount = SendOutputVerifier.reviewedRecipientAmount(
            outputs: verifierOutputs,
            recipientScript: recipientBytes,
            expectedAmount: spendSats,
            isDrain: false
        )
        XCTAssertEqual(reviewedAmount, spendSats)

        // Negative verification: mismatched expected amount or unexpected recipient script is rejected.
        XCTAssertNil(
            SendOutputVerifier.reviewedRecipientAmount(
                outputs: verifierOutputs,
                recipientScript: recipientBytes,
                expectedAmount: spendSats + 1,
                isDrain: false
            )
        )

        var sawRecipient = false
        var changeOutputSats: UInt64 = 0
        for output in unsignedTx.output() {
            if Array(output.scriptPubkey.toBytes()) == recipientBytes {
                XCTAssertEqual(output.value.toSat(), spendSats)
                sawRecipient = true
            } else {
                XCTAssertTrue(
                    wallet.isMine(script: output.scriptPubkey),
                    "Every non-recipient output must belong to this wallet"
                )
                changeOutputSats += output.value.toSat()
            }
        }
        XCTAssertTrue(sawRecipient)
        XCTAssertEqual(spendSats + changeOutputSats + feeSats, fundingSats)

        // Local signing via wallet.sign(psbt:signOptions:).
        let finalized = try wallet.sign(psbt: reloadedPsbt, signOptions: nil)
        XCTAssertTrue(finalized, "Wallet must finalize its own BIP84 P2WPKH input")

        // Verify absurd-fee extraction guard rejects a too-low max fee rate.
        let overlyStrictLimit = try FeeRate.fromSatPerVb(satVb: 1)
        XCTAssertThrowsError(try reloadedPsbt.extractTxWithFeeRateLimit(maxFeeRate: overlyStrictLimit))

        // Extract finalized transaction without an arbitrary wallet-imposed fee ceiling.
        let signedTx = reloadedPsbt.extractTxUncheckedFeeRate()

        try assertValidSignedP2WPKHTransaction(
            signedTx,
            expectedInputCount: 1,
            expectedOutputCount: 2,
            recipientScriptBytes: recipientBytes,
            expectedRecipientSats: spendSats,
            expectedFeeSats: feeSats,
            fundingSats: fundingSats,
            minFeeRateSatPerVb: targetFeeRateSatPerVb,
            maxFeeRateSatPerVb: 2_000,
            wallet: wallet
        )
    }

    func testOfflinePSBTDrainMaxVerificationAndLocalSigning() throws {
        let fundingSats: UInt64 = 100_000
        let targetFeeRateSatPerVb: UInt64 = 5

        let (wallet, _) = try makeFundedMainnetWallet(
            mnemonic: Self.bip84VectorMnemonic,
            fundingSatoshis: fundingSats
        )

        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientAddress = try recipientExt.deriveAddress(index: 1, network: .bitcoin)
        let recipientScript = recipientAddress.scriptPubkey()
        let recipientBytes = Array(recipientScript.toBytes())
        XCTAssertFalse(wallet.isMine(script: recipientScript))

        // Drain-max PSBT construction matching BDKWalletEngine.prepareSend(isDrainMax: true).
        let feeRate = try FeeRate.fromSatPerVb(satVb: targetFeeRateSatPerVb)
        let psbt = try TxBuilder()
            .drainWallet()
            .drainTo(script: recipientScript)
            .feeRate(feeRate: feeRate)
            .excludeUnconfirmed()
            .finish(wallet: wallet)

        let feeSats = try psbt.fee()
        let expectedDrainAmount = fundingSats - feeSats
        XCTAssertGreaterThan(expectedDrainAmount, BitcoinAmount.minimumRelayableSatoshis)

        let reloadedPsbt = try Psbt(psbtBase64: psbt.serialize())
        let unsignedTx = reloadedPsbt.extractTxUncheckedFeeRate()
        let verifierOutputs = unsignedTx.output().map {
            SendOutputVerifier.Output(
                script: Array($0.scriptPubkey.toBytes()),
                valueSatoshis: $0.value.toSat()
            )
        }
        XCTAssertEqual(verifierOutputs.count, 1, "Drain-max must emit a single recipient output with no change")

        let reviewedAmount = SendOutputVerifier.reviewedRecipientAmount(
            outputs: verifierOutputs,
            recipientScript: recipientBytes,
            expectedAmount: nil,
            isDrain: true
        )
        XCTAssertEqual(reviewedAmount, expectedDrainAmount)

        for output in unsignedTx.output() where Array(output.scriptPubkey.toBytes()) != recipientBytes {
            XCTAssertTrue(wallet.isMine(script: output.scriptPubkey))
        }

        // Local signing and extraction without an arbitrary wallet-imposed fee ceiling.
        let finalized = try wallet.sign(psbt: reloadedPsbt, signOptions: nil)
        XCTAssertTrue(finalized)

        let signedTx = reloadedPsbt.extractTxUncheckedFeeRate()

        try assertValidSignedP2WPKHTransaction(
            signedTx,
            expectedInputCount: 1,
            expectedOutputCount: 1,
            recipientScriptBytes: recipientBytes,
            expectedRecipientSats: expectedDrainAmount,
            expectedFeeSats: feeSats,
            fundingSats: fundingSats,
            minFeeRateSatPerVb: targetFeeRateSatPerVb,
            maxFeeRateSatPerVb: 2_000,
            wallet: wallet
        )
    }

    // MARK: - 2B. Coin Control & Confirmed-First Unconfirmed Cascade (Real bdk-swift TxBuilder)

    /// Helper creating a mainnet BIP84 wallet seeded with multiple explicit confirmed and unconfirmed UTXOs.
    private func makeMultiUTXOMainnetWallet(
        confirmedAmounts: [UInt64],
        unconfirmedIncomingAmounts: [UInt64] = [],
        unconfirmedChangeAmounts: [UInt64] = []
    ) throws -> (
        wallet: Wallet,
        confirmedUTXOs: [LocalOutput],
        unconfirmedIncomingUTXOs: [LocalOutput],
        unconfirmedChangeUTXOs: [LocalOutput]
    ) {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)
        let confirmedHeight: UInt32 = 850_000
        let confirmedHash = try BlockHash.fromString(hex: Self.syntheticConfirmedBlockHash)

        var txs: [Transaction] = []
        var anchors: [Anchor] = []
        var lastSeen: [Txid: UInt64] = [:]
        var nextVoutCounter: UInt32 = 0
        var externalIndex: UInt32 = 0
        var internalIndex: UInt32 = 0

        for amount in confirmedAmounts {
            let script = try external.deriveAddress(index: externalIndex, network: .bitcoin).scriptPubkey()
            let tx = try makeSyntheticFundingTransaction(
                recipientScript: script,
                valueSatoshis: amount,
                prevoutVout: nextVoutCounter
            )
            txs.append(tx)
            anchors.append(
                Anchor(
                    confirmationBlockTime: ConfirmationBlockTime(
                        blockId: BlockId(height: confirmedHeight, hash: confirmedHash),
                        confirmationTime: 1_720_000_000
                    ),
                    txid: tx.computeTxid()
                )
            )
            externalIndex += 1
            nextVoutCounter += 1
        }

        for amount in unconfirmedIncomingAmounts {
            let script = try external.deriveAddress(index: externalIndex, network: .bitcoin).scriptPubkey()
            let tx = try makeSyntheticFundingTransaction(
                recipientScript: script,
                valueSatoshis: amount,
                prevoutVout: nextVoutCounter
            )
            txs.append(tx)
            lastSeen[tx.computeTxid()] = 1_720_001_000
            externalIndex += 1
            nextVoutCounter += 1
        }

        for amount in unconfirmedChangeAmounts {
            let script = try internalDesc.deriveAddress(index: internalIndex, network: .bitcoin).scriptPubkey()
            let tx = try makeSyntheticFundingTransaction(
                recipientScript: script,
                valueSatoshis: amount,
                prevoutVout: nextVoutCounter
            )
            txs.append(tx)
            lastSeen[tx.computeTxid()] = 1_720_001_100
            internalIndex += 1
            nextVoutCounter += 1
        }

        var lastRevealed: [DescriptorId: UInt32] = [:]
        if externalIndex > 0 {
            lastRevealed[external.descriptorId()] = externalIndex - 1
        }
        if internalIndex > 0 {
            lastRevealed[internalDesc.descriptorId()] = internalIndex - 1
        }

        let initialChangeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: confirmedHeight, hash: confirmedHash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: txs,
                txouts: [:],
                anchors: anchors,
                lastSeen: lastSeen,
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: lastRevealed)
        )

        let persister = Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: initialChangeSet))
        let wallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: persister
        )

        let unspent = wallet.listUnspent()
        let confirmed = unspent.filter {
            if case .confirmed = $0.chainPosition { return true }
            return false
        }
        let unconfirmedIncoming = unspent.filter {
            if case .unconfirmed = $0.chainPosition, $0.keychain == .external { return true }
            return false
        }
        let unconfirmedChange = unspent.filter {
            if case .unconfirmed = $0.chainPosition, $0.keychain == .internal { return true }
            return false
        }
        return (wallet, confirmed, unconfirmedIncoming, unconfirmedChange)
    }

    func testManualCoinControlFixedAmountSpendsOnlySelectedUTXOAndRejectsInsufficientSelection() throws {
        let (wallet, confirmed, _, _) = try makeMultiUTXOMainnetWallet(
            confirmedAmounts: [50_000, 200_000]
        )
        XCTAssertEqual(confirmed.count, 2)
        let smallCoin = try XCTUnwrap(confirmed.first { $0.txout.value.toSat() == 50_000 })
        let largeCoin = try XCTUnwrap(confirmed.first { $0.txout.value.toSat() == 200_000 })

        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 2, network: .bitcoin).scriptPubkey()
        let feeRate = try FeeRate.fromSatPerVb(satVb: 5)

        // 1. Spend 30,000 sats explicitly from the 50,000 sat UTXO -> must NOT touch the 200,000 sat UTXO!
        let psbt = try TxBuilder()
            .addUtxos(outpoints: [smallCoin.outpoint])
            .manuallySelectedOnly()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 30_000))
            .feeRate(feeRate: feeRate)
            .finish(wallet: wallet)

        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        let spentOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        XCTAssertEqual(
            spentOutpoints,
            [UTXOOutpoint(txid: smallCoin.outpoint.txid.description, vout: smallCoin.outpoint.vout)]
        )
        XCTAssertFalse(
            spentOutpoints.contains(UTXOOutpoint(txid: largeCoin.outpoint.txid.description, vout: largeCoin.outpoint.vout))
        )

        // 2. Trying to spend 60,000 sats using only the 50,000 sat UTXO MUST fail (never pull largeCoin!)
        XCTAssertThrowsError(
            try TxBuilder()
                .addUtxos(outpoints: [smallCoin.outpoint])
                .manuallySelectedOnly()
                .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 60_000))
                .feeRate(feeRate: feeRate)
                .finish(wallet: wallet)
        ) { error in
            switch error {
            case CreateTxError.InsufficientFunds(_, let available):
                XCTAssertEqual(available, 50_000)
            case CreateTxError.CoinSelection(let message):
                let parsed = CoinSelectionErrorParser.parseInsufficientFunds(message)
                XCTAssertNotNil(parsed, "Expected insufficient funds coin selection error, got: \(message)")
                XCTAssertEqual(parsed?.availableSatoshis, 50_000)
                XCTAssertGreaterThan(parsed?.neededSatoshis ?? 0, 60_000)
            default:
                XCTFail("Expected insufficient funds error, got \(error)")
            }
        }
    }

    func testManualCoinControlSendMaxUsesDrainToWithoutDrainWalletAndLeavesOtherUTXOsUntouched() throws {
        let (wallet, confirmed, _, _) = try makeMultiUTXOMainnetWallet(
            confirmedAmounts: [60_000, 300_000]
        )
        let selectedCoin = try XCTUnwrap(confirmed.first { $0.txout.value.toSat() == 60_000 })
        let untouchedCoin = try XCTUnwrap(confirmed.first { $0.txout.value.toSat() == 300_000 })

        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 3, network: .bitcoin).scriptPubkey()
        let feeRate = try FeeRate.fromSatPerVb(satVb: 4)

        // Manual Send Max: `addUtxos + manuallySelectedOnly + drainTo` (NEVER `drainWallet`!)
        let psbt = try TxBuilder()
            .addUtxos(outpoints: [selectedCoin.outpoint])
            .manuallySelectedOnly()
            .drainTo(script: recipientScript)
            .feeRate(feeRate: feeRate)
            .finish(wallet: wallet)

        let feeSats = try psbt.fee()
        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        XCTAssertEqual(unsignedTx.input().count, 1)
        XCTAssertEqual(unsignedTx.input()[0].previousOutput.txid.description, selectedCoin.outpoint.txid.description)
        XCTAssertNotEqual(unsignedTx.input()[0].previousOutput.txid.description, untouchedCoin.outpoint.txid.description)
        XCTAssertEqual(unsignedTx.output().count, 1)
        XCTAssertEqual(unsignedTx.output()[0].value.toSat(), 60_000 - feeSats)

        // Local signing with strict `SignOptions(trustWitnessUtxo: false)` succeeds
        let signOptions = SignOptions(
            trustWitnessUtxo: false,
            assumeHeight: nil,
            allowAllSighashes: false,
            tryFinalize: true,
            signWithTapInternalKey: true,
            allowGrinding: true
        )
        XCTAssertTrue(try wallet.sign(psbt: psbt, signOptions: signOptions))
        let signedTx = psbt.extractTxUncheckedFeeRate()
        XCTAssertEqual(signedTx.input().count, 1)
        XCTAssertEqual(signedTx.output()[0].value.toSat(), 60_000 - feeSats)
    }

    func testConfirmedFirstCascadePrioritizesConfirmedAndDoesNotLeakChangeIndexOnFailedTier1() throws {
        // Exact 0.001 confirmed + 0.001 unconfirmed incoming + 0.0005 unconfirmed change setup
        let (wallet, confirmed, unconfirmedIncoming, unconfirmedChange) = try makeMultiUTXOMainnetWallet(
            confirmedAmounts: [100_000],
            unconfirmedIncomingAmounts: [100_000],
            unconfirmedChangeAmounts: [50_000]
        )
        XCTAssertEqual(confirmed.count, 1)
        XCTAssertEqual(unconfirmedIncoming.count, 1)
        XCTAssertEqual(unconfirmedChange.count, 1)

        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 4, network: .bitcoin).scriptPubkey()
        let feeRate = try FeeRate.fromSatPerVb(satVb: 5)

        // 1. Confirmed-only send of 50,000 sats succeeds and spends ONLY the confirmed UTXO
        let confirmedOnlyPsbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 50_000))
            .feeRate(feeRate: feeRate)
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        let confirmedInputs = confirmedOnlyPsbt.extractTxUncheckedFeeRate().input()
        XCTAssertEqual(confirmedInputs.count, 1)
        XCTAssertEqual(confirmedInputs[0].previousOutput.txid.description, confirmed[0].outpoint.txid.description)

        // 2. Sending exact 100,000 sats (0.001 BTC) in Tier 1 (confirmed-only) throws insufficient funds (available: 100_000)
        // AND must NOT advance `nextDerivationIndex(keychain: .internal)`!
        let internalIndexBeforeFailedTier1 = wallet.nextDerivationIndex(keychain: .internal)
        XCTAssertThrowsError(
            try TxBuilder()
                .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 100_000))
                .feeRate(feeRate: feeRate)
                .excludeUnconfirmed()
                .finish(wallet: wallet)
        ) { error in
            switch error {
            case CreateTxError.InsufficientFunds(let needed, let available):
                XCTAssertGreaterThan(needed, 100_000)
                XCTAssertEqual(available, 100_000)
            case CreateTxError.CoinSelection(let message):
                let parsed = CoinSelectionErrorParser.parseInsufficientFunds(message)
                XCTAssertNotNil(parsed, "Expected insufficient funds coin selection error, got: \(message)")
                XCTAssertEqual(parsed?.availableSatoshis, 100_000)
                XCTAssertGreaterThan(parsed?.neededSatoshis ?? 0, 100_000)
            default:
                XCTFail("Expected insufficient funds error, got \(error)")
            }
        }
        XCTAssertEqual(
            wallet.nextDerivationIndex(keychain: .internal),
            internalIndexBeforeFailedTier1,
            "Failed Tier-1 TxBuilder.finish() must not leak or advance internal change derivation index"
        )

        // 3. Tier 2 cascade (confirmed + trusted change, marking untrusted incoming as unspendable)
        // covers 100,000 + fee without touching the untrusted incoming UTXO!
        let tier2Psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 100_000))
            .feeRate(feeRate: feeRate)
            .unspendable(unspendable: unconfirmedIncoming.map(\.outpoint))
            .finish(wallet: wallet)
        let tier2Outpoints = Set(
            tier2Psbt.extractTxUncheckedFeeRate().input().map {
                UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
            }
        )
        let untrustedKey = UTXOOutpoint(
            txid: unconfirmedIncoming[0].outpoint.txid.description,
            vout: unconfirmedIncoming[0].outpoint.vout
        )
        XCTAssertFalse(tier2Outpoints.contains(untrustedKey), "Tier 2 must exclude untrusted incoming UTXO")
        XCTAssertEqual(tier2Outpoints.count, 2)
    }

    func testManualCoinControlDustBurnSurplusToFeeDetectionAndUnconfirmedSigning() throws {
        let (wallet, _, unconfirmedIncoming, _) = try makeMultiUTXOMainnetWallet(
            confirmedAmounts: [],
            unconfirmedIncomingAmounts: [100_000]
        )
        let pendingCoin = try XCTUnwrap(unconfirmedIncoming.first)

        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 5, network: .bitcoin).scriptPubkey()
        let requestedRate: UInt64 = 1
        let feeRate = try FeeRate.fromSatPerVb(satVb: requestedRate)

        // 100,000 input - 99,700 recipient = 300 sats total fee; 1-in/1-out at 1 sat/vB is ~110 sats,
        // leaving ~190 sats (< 294 P2WPKH dust) so BDK drops change and burns the surplus into miner fee.
        let psbt = try TxBuilder()
            .addUtxos(outpoints: [pendingCoin.outpoint])
            .manuallySelectedOnly()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 99_700))
            .feeRate(feeRate: feeRate)
            .finish(wallet: wallet)

        let feeSats = try psbt.fee()
        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        XCTAssertEqual(unsignedTx.output().count, 1, "Leftover below dust must omit change output")
        XCTAssertEqual(feeSats, 300)

        let signedWeight = unsignedTx.weight() + 2 + UInt64(unsignedTx.input().count) * 108
        let estimatedVsize = max(1, (signedWeight + 3) / 4)
        let targetFee = estimatedVsize * requestedRate
        let surplusToFee = feeSats > targetFee ? feeSats - targetFee : 0
        XCTAssertGreaterThan(surplusToFee, 100, "Must accurately detect dropped-change surplus burned into fee")

        // Verify unconfirmed UTXO still signs cleanly with `trustWitnessUtxo: false`
        let signOptions = SignOptions(
            trustWitnessUtxo: false,
            assumeHeight: nil,
            allowAllSighashes: false,
            tryFinalize: true,
            signWithTapInternalKey: true,
            allowGrinding: true
        )
        XCTAssertTrue(try wallet.sign(psbt: psbt, signOptions: signOptions))
    }

    // MARK: - 3. Revealed-Address & Sync-Set Invariants

    func testPeekAddressDoesNotAdvanceDerivationAndRevealEnablesSync() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let persister = try Persister.newInMemory()
        let wallet = try Wallet(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            persister: persister
        )

        // Fresh wallet starts with zero revealed addresses.
        XCTAssertEqual(wallet.nextDerivationIndex(keychain: .external), 0)
        XCTAssertNil(wallet.derivationIndex(keychain: .external))
        XCTAssertTrue(wallet.listUnusedAddresses(keychain: .external).isEmpty)

        // Peeking addresses across indices must NOT advance nextDerivationIndex or reveal them.
        let peeked0 = wallet.peekAddress(keychain: .external, index: 0)
        let peeked1 = wallet.peekAddress(keychain: .external, index: 1)
        let peeked2 = wallet.peekAddress(keychain: .external, index: 2)
        let peeked3 = wallet.peekAddress(keychain: .external, index: 3)
        let peeked5 = wallet.peekAddress(keychain: .external, index: 5)

        XCTAssertEqual(peeked0.address.description, "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu")
        XCTAssertEqual(peeked1.address.description, "bc1qnjg0jd8228aq7egyzacy8cys3knf9xvrerkf9g")
        XCTAssertEqual(wallet.nextDerivationIndex(keychain: .external), 0)
        XCTAssertNil(wallet.derivationIndex(keychain: .external))
        XCTAssertTrue(wallet.listUnusedAddresses(keychain: .external).isEmpty)

        // Unrevealed indices cannot be requested via startSyncWithSpkIndices.
        XCTAssertThrowsError(
            try wallet.startSyncWithSpkIndices(externalIndices: [0], internalIndices: [])
        )

        // Confirm startSyncWithRevealedSpks() emits zero scripts before reveal.
        let scriptsBeforeReveal = try collectSyncScriptsFromRevealedSpks(wallet: wallet)
        XCTAssertTrue(scriptsBeforeReveal.isEmpty, "Peeked-only scripts must not appear in startSyncWithRevealedSpks()")

        // Revealing up to index 2 advances nextDerivationIndex to 3 and includes scripts 0..2 in sync.
        let revealed = wallet.revealAddressesTo(keychain: .external, index: 2)
        XCTAssertEqual(revealed.map(\.index), [0, 1, 2])
        XCTAssertEqual(wallet.nextDerivationIndex(keychain: .external), 3)
        XCTAssertEqual(wallet.derivationIndex(keychain: .external), 2)
        XCTAssertEqual(wallet.listUnusedAddresses(keychain: .external).map(\.index), [0, 1, 2])

        // Peeking again after reveal still must not advance nextDerivationIndex.
        _ = wallet.peekAddress(keychain: .external, index: 10)
        XCTAssertEqual(wallet.nextDerivationIndex(keychain: .external), 3)

        // Revealed indices succeed in startSyncWithSpkIndices; unrevealed index 3 still throws.
        XCTAssertNoThrow(try wallet.startSyncWithSpkIndices(externalIndices: [0, 1, 2], internalIndices: []).build())
        XCTAssertThrowsError(try wallet.startSyncWithSpkIndices(externalIndices: [3], internalIndices: []))

        // Confirm startSyncWithRevealedSpks() now includes scripts 0, 1, 2 and excludes peeked 3 and 5.
        let scriptsAfterReveal = try collectSyncScriptsFromRevealedSpks(wallet: wallet)
        let scriptSet = Set(scriptsAfterReveal)
        XCTAssertEqual(scriptsAfterReveal.count, 3)
        XCTAssertTrue(scriptSet.contains(Data(peeked0.address.scriptPubkey().toBytes())))
        XCTAssertTrue(scriptSet.contains(Data(peeked1.address.scriptPubkey().toBytes())))
        XCTAssertTrue(scriptSet.contains(Data(peeked2.address.scriptPubkey().toBytes())))
        XCTAssertFalse(scriptSet.contains(Data(peeked3.address.scriptPubkey().toBytes())))
        XCTAssertFalse(scriptSet.contains(Data(peeked5.address.scriptPubkey().toBytes())))
    }

    // MARK: - 4. Sync Optimizations (No External Prevouts, Anchor/Tx Cache, Batch Sizing)

    func testOutgoingTransactionFeeAndBalanceRemainExactWithoutExternalPrevTxouts() throws {
        let fundingSats: UInt64 = 120_000
        let spendSats: UInt64 = 45_000
        let feeRateSatPerVb: UInt64 = 7

        // `makeFundedMainnetWallet` intentionally does NOT insert the funding tx's external parent tx
        // into `tx_graph` (matching `fetchPrevTxouts: false` for incoming receives).
        let (wallet, fundingTx) = try makeFundedMainnetWallet(
            mnemonic: Self.bip84VectorMnemonic,
            fundingSatoshis: fundingSats
        )

        let fundingDetails = try XCTUnwrap(wallet.txDetails(txid: fundingTx.computeTxid()))
        XCTAssertEqual(fundingDetails.received.toSat(), fundingSats)
        XCTAssertEqual(fundingDetails.sent.toSat(), 0)
        XCTAssertEqual(fundingDetails.balanceDelta, Int64(fundingSats))
        XCTAssertNil(fundingDetails.fee, "Incoming tx without external parent txout has nil sender fee")

        // Construct and sign an outgoing spend using our own UTXO.
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: spendSats))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: feeRateSatPerVb))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        let expectedFeeSats = try psbt.fee()
        XCTAssertTrue(try wallet.sign(psbt: psbt, signOptions: nil))
        let signedSpend = try psbt.extractTx()

        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: signedSpend, lastSeen: 1_750_000_000)])

        // Outgoing spend MUST compute exact fee, feeRate, balanceDelta, and change balance locally.
        let spendDetails = try XCTUnwrap(wallet.txDetails(txid: signedSpend.computeTxid()))
        XCTAssertEqual(spendDetails.fee?.toSat(), expectedFeeSats)
        XCTAssertNotNil(spendDetails.feeRate)
        XCTAssertEqual(spendDetails.balanceDelta, -Int64(spendSats + expectedFeeSats))
        XCTAssertEqual(wallet.balance().total.toSat(), fundingSats - spendSats - expectedFeeSats)
    }

    func testElectrumPopulateCachesAndBatchSizesEliminateRedundantRPCs() throws {
        // Build a synthetic block header at height 1 whose merkle root equals the funding txid
        // (1-tx block) so `validate_merkle_proof` passes deterministically offline.
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: 75_000
        )
        let fundingTxid = fundingTx.computeTxid()
        let fundingTxHex = fundingTx.serialize().map { String(format: "%02x", $0) }.joined()
        let receive0Scripthash = electrumScriptHashHex(for: receive0Script)

        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        let localChain = LocalChainChangeSet(changes: [
            ChainChange(height: 0, hash: genesisHash),
            ChainChange(height: 1, hash: block1Hash),
        ])
        let anchor = Anchor(
            confirmationBlockTime: ConfirmationBlockTime(
                blockId: BlockId(height: 1, hash: block1Hash),
                confirmationTime: 1_720_000_000
            ),
            txid: fundingTxid
        )
        let txGraph = TxGraphChangeSet(
            txs: [fundingTx],
            txouts: [:],
            anchors: [anchor],
            lastSeen: [:],
            firstSeen: [:],
            lastEvicted: [:]
        )
        let indexer = IndexerChangeSet(lastRevealed: [external.descriptorId(): 0])
        let changeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: localChain,
            txGraph: txGraph,
            indexer: indexer
        )

        let persister = Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: changeSet))
        let wallet = try Wallet.load(descriptor: external, changeDescriptor: internalDesc, persister: persister)

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                receive0Scripthash: [(txHash: fundingTxid.description, height: 1)],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTxHex,
            ]
        )
        defer { stub.stop() }

        // 1. Cold Electrum client WITHOUT caches: must fetch tx AND Merkle proof.
        let uncachedClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let req1 = try wallet.startSyncWithRevealedSpks().build()
        _ = try uncachedClient.sync(request: req1, batchSize: 10, fetchPrevTxouts: false)
        let uncachedCounts = stub.resetCounts()
        XCTAssertEqual(uncachedCounts["blockchain.transaction.get"], 1)
        XCTAssertEqual(uncachedCounts["blockchain.transaction.get_merkle"], 1)

        // 2. Electrum client WITH populateTxCache + populateAnchorCache (and fetchPrevTxouts: false):
        // ZERO transaction downloads and ZERO Merkle proof RPCs!
        let cachedClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let canonicalTxs = wallet.transactions()
        cachedClient.populateTxCache(txs: canonicalTxs.map(\.transaction))
        let directAnchors: [TxAnchor] = canonicalTxs.compactMap { canonical in
            guard case .confirmed(let blockTime, let transitively) = canonical.chainPosition,
                  transitively == nil
            else { return nil }
            return TxAnchor(txid: canonical.transaction.computeTxid(), anchor: blockTime)
        }
        cachedClient.populateAnchorCache(anchors: directAnchors)

        let req2 = try wallet.startSyncWithRevealedSpks().build()
        let update = try cachedClient.sync(request: req2, batchSize: 10, fetchPrevTxouts: false)
        try wallet.applyUpdate(update: update)
        let cachedCounts = stub.resetCounts()
        XCTAssertEqual(cachedCounts["blockchain.transaction.get"] ?? 0, 0, "Cached tx must not be re-downloaded")
        XCTAssertEqual(cachedCounts["blockchain.transaction.get_merkle"] ?? 0, 0, "Cached direct anchor must not re-request Merkle proof")
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 75_000)

        // 3. Verify Phase-1 quick scan stays conservative (batchSize=10 -> 20 scripthashes) on
        // rate-limited servers, uses batchSize=25 (50 scripthashes) on high-throughput servers,
        // and Phase-2 batchSize=105 completes stopGap=101 in 2 batch waves.
        let emptyPersister = try Persister.newInMemory()
        let emptyWallet = try Wallet(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            persister: emptyPersister
        )
        let emptyStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [:],
            txHexByTxid: [:]
        )
        defer { emptyStub.stop() }

        let scanClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(emptyStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let phase1RateLimitedReq = try emptyWallet.startFullScan().build()
        _ = try scanClient.fullScan(
            request: phase1RateLimitedReq,
            stopGap: SyncOptimizationPolicy.quickFullScanStopGap,
            batchSize: SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: SyncOptimizationPolicy.quickFullScanStopGap,
                revealedScriptCount: 0,
                capability: .rateLimited
            ),
            fetchPrevTxouts: false
        )
        let phase1RateLimitedCounts = emptyStub.resetCounts()
        XCTAssertEqual(
            phase1RateLimitedCounts["blockchain.scripthash.get_history"],
            20,
            "Phase 1 on rate-limited servers must query 10 ext + 10 int"
        )

        let phase1HighThroughputReq = try emptyWallet.startFullScan().build()
        _ = try scanClient.fullScan(
            request: phase1HighThroughputReq,
            stopGap: SyncOptimizationPolicy.quickFullScanStopGap,
            batchSize: SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: SyncOptimizationPolicy.quickFullScanStopGap,
                revealedScriptCount: 0,
                capability: .highThroughput
            ),
            fetchPrevTxouts: false
        )
        let phase1HighThroughputCounts = emptyStub.resetCounts()
        XCTAssertEqual(
            phase1HighThroughputCounts["blockchain.scripthash.get_history"],
            50,
            "Phase 1 on high-throughput servers uses batchSize=25 (25 ext + 25 int)"
        )

        let phase2Req = try emptyWallet.startFullScan().build()
        _ = try scanClient.fullScan(
            request: phase2Req,
            stopGap: UInt64(WalletAddressBook.fullScanStopGap),
            batchSize: SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: UInt64(WalletAddressBook.fullScanStopGap),
                revealedScriptCount: 0,
                capability: .highThroughput
            ),
            fetchPrevTxouts: false
        )
        let phase2Counts = emptyStub.resetCounts()
        XCTAssertEqual(phase2Counts["blockchain.scripthash.get_history"], 210, "Phase 2 with batchSize=105 completes stopGap=101 in 1 batch per keychain (210 total vs 300 with batchSize=50)")
    }

    func testPhase1ToPhase2FullScanCorrectsWalletRelativeTxDetailsWhenParentOutputIsPastQuickStopGap() throws {
        // Reproduces the Phase 1 -> Phase 2 stale confirmedTxCache scenario:
        // - Funding tx T1 pays external index 15 (past Phase-1 stopGap = 10, inside Phase-2 stopGap = 101).
        // - Spend tx T2 spends T1 and sends change to internal index 0 (discovered in Phase 1).
        // Phase 1 sees T2 without T1 (sent = 0, positive balanceDelta = +change, fee = nil).
        // Phase 2 discovers T1 and MUST recompute T2's true outgoing sent, negative balanceDelta, and fee.
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )

        // Build a builder wallet to legitimately sign T2 spending T1 on external index 15.
        let fundingSats: UInt64 = 150_000
        let spendSats: UInt64 = 50_000
        let receive15Script = try external.deriveAddress(index: 15, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive15Script,
            valueSatoshis: fundingSats
        )
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        let builderChangeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: 1, hash: block1Hash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [Anchor(
                    confirmationBlockTime: ConfirmationBlockTime(
                        blockId: BlockId(height: 1, hash: block1Hash),
                        confirmationTime: 1_720_000_000
                    ),
                    txid: fundingTxid
                )],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 15])
        )
        let builderWallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: builderChangeSet))
        )

        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: spendSats))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: builderWallet)
        let expectedFee = try psbt.fee()
        XCTAssertTrue(try builderWallet.sign(psbt: psbt, signOptions: nil))
        let spendTx = try psbt.extractTx()
        let spendTxid = spendTx.computeTxid()
        let change0Script = try internalDesc.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()

        let block2Header = makeSyntheticHeader(
            merkleRootTxidHex: spendTxid.description,
            timestamp: 1_720_000_600,
            prevBlockHashHex: block1HashHex
        )

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 2,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
                2: block2Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive15Script): [
                    (txHash: fundingTxid.description, height: 1),
                    (txHash: spendTxid.description, height: 2),
                ],
                electrumScriptHashHex(for: change0Script): [
                    (txHash: spendTxid.description, height: 2),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
                spendTxid.description: spendTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { stub.stop() }

        // Restore into a fresh empty wallet using two-phase full scan (Phase 1 stopGap=10, Phase 2 stopGap=101).
        let restoredWallet = try Wallet(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            persister: try Persister.newInMemory()
        )
        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )

        let phase1Update = try client.fullScan(
            request: try restoredWallet.startFullScan().build(),
            stopGap: SyncOptimizationPolicy.quickFullScanStopGap,
            batchSize: SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: SyncOptimizationPolicy.quickFullScanStopGap,
                revealedScriptCount: 0,
                capability: .highThroughput
            ),
            fetchPrevTxouts: false
        )
        try restoredWallet.applyUpdate(update: phase1Update)

        // After Phase 1, T2 is confirmed at height 2, but T1 (index 15) has NOT been discovered yet!
        let phase1SpendDetails = try XCTUnwrap(restoredWallet.txDetails(txid: spendTxid))
        XCTAssertEqual(phase1SpendDetails.sent.toSat(), 0, "Phase 1 does not yet know about parent output on external index 15")
        XCTAssertGreaterThan(phase1SpendDetails.balanceDelta, 0, "Phase 1 transiently sees only the change output")
        XCTAssertNil(phase1SpendDetails.fee)

        // Now run Phase 2 (stopGap = 101) with caches populated from Phase 1.
        let p1Txs = restoredWallet.transactions()
        client.populateTxCache(txs: p1Txs.map(\.transaction))
        let p1Anchors: [TxAnchor] = p1Txs.compactMap { canonical in
            guard case .confirmed(let bt, let tr) = canonical.chainPosition, tr == nil else { return nil }
            return TxAnchor(txid: canonical.transaction.computeTxid(), anchor: bt)
        }
        client.populateAnchorCache(anchors: p1Anchors)

        let phase2Update = try client.fullScan(
            request: try restoredWallet.startFullScan().build(),
            stopGap: UInt64(WalletAddressBook.fullScanStopGap),
            batchSize: SyncOptimizationPolicy.electrumBatchSize(
                fullScan: true,
                stopGap: UInt64(WalletAddressBook.fullScanStopGap),
                revealedScriptCount: 0,
                capability: .highThroughput
            ),
            fetchPrevTxouts: false
        )
        try restoredWallet.applyUpdate(update: phase2Update)

        // After Phase 2, T2's txid/height/blockHash are IDENTICAL, yet wallet-relative txDetails CHANGED!
        let phase2SpendDetails = try XCTUnwrap(restoredWallet.txDetails(txid: spendTxid))
        XCTAssertEqual(phase2SpendDetails.sent.toSat(), fundingSats)
        XCTAssertEqual(phase2SpendDetails.balanceDelta, -Int64(spendSats + expectedFee))
        XCTAssertEqual(phase2SpendDetails.fee?.toSat(), expectedFee)
        XCTAssertEqual(restoredWallet.balance().confirmed.toSat(), fundingSats - spendSats - expectedFee)
    }

    func testFastActiveSyncIncludesSpentInputIndexForUnconfirmedDrainMaxSpend() throws {
        // Wallet has 25 revealed receive addresses (0..<25) and a single UTXO at index 2.
        // User broadcasts a drain-max (no-change) spend from index 2.
        // Fast active sync MUST include index 2 via spent-input lookup from `listOutput()`;
        // omitting it leaves the drain-max tx stuck unconfirmed.
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let fundingSats: UInt64 = 100_000
        let receive2Script = try external.deriveAddress(index: 2, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive2Script,
            valueSatoshis: fundingSats
        )
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        let changeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: 1, hash: block1Hash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [Anchor(
                    confirmationBlockTime: ConfirmationBlockTime(
                        blockId: BlockId(height: 1, hash: block1Hash),
                        confirmationTime: 1_720_000_000
                    ),
                    txid: fundingTxid
                )],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 24])
        )
        let wallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: changeSet))
        )

        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .drainWallet()
            .drainTo(script: recipientScript)
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        XCTAssertTrue(try wallet.sign(psbt: psbt, signOptions: nil))
        let drainTx = try psbt.extractTx()
        let drainTxid = drainTx.computeTxid()
        XCTAssertEqual(drainTx.output().count, 1, "Drain-max spend has no change output")

        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: drainTx, lastSeen: 1_720_000_300)])

        // Verify index 2 is NOT in unused addresses, NOT in listUnspent, and NOT in drainTx.output().
        let unusedExternal = Set(wallet.listUnusedAddresses(keychain: .external).map(\.index))
        XCTAssertFalse(unusedExternal.contains(2))
        XCTAssertTrue(wallet.listUnspent().isEmpty)
        XCTAssertTrue(drainTx.output().allSatisfy { wallet.derivationOfSpk(spk: $0.scriptPubkey) == nil })

        let block2Header = makeSyntheticHeader(
            merkleRootTxidHex: drainTxid.description,
            timestamp: 1_720_000_600,
            prevBlockHashHex: block1HashHex
        )
        let stub = try LoopbackElectrumStubServer(
            tipHeight: 2,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
                2: block2Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive2Script): [
                    (txHash: fundingTxid.description, height: 1),
                    (txHash: drainTxid.description, height: 2),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
                drainTxid.description: drainTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { stub.stop() }

        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )

        // 1. Without spent-input extraction (indices 0 and 20..24 only), drainTx stays unconfirmed!
        let staleRequest = try wallet.startSyncWithSpkIndices(
            externalIndices: [0, 20, 21, 22, 23, 24],
            internalIndices: []
        ).build()
        let staleUpdate = try client.sync(request: staleRequest, batchSize: 10, fetchPrevTxouts: false)
        try wallet.applyUpdate(update: staleUpdate)
        let stillUnconfirmed = try XCTUnwrap(wallet.txDetails(txid: drainTxid))
        if case .confirmed = stillUnconfirmed.chainPosition {
            XCTFail("Expected drainTx to remain unconfirmed when spent input index 2 is omitted")
        }

        // 2. With spent-input extraction via `wallet.listOutput()` (matching BDKWalletEngine fix),
        // index 2 IS included and drainTx immediately confirms at height 2!
        var outpointToExternalIndex: [String: UInt32] = [:]
        for output in wallet.listOutput() where output.keychain == .external {
            outpointToExternalIndex["\(output.outpoint.txid.description):\(output.outpoint.vout)"] = output.derivationIndex
        }
        var activeExternal: Set<UInt32> = [0, 20, 21, 22, 23, 24]
        for txin in drainTx.input() {
            let key = "\(txin.previousOutput.txid.description):\(txin.previousOutput.vout)"
            if let idx = outpointToExternalIndex[key] {
                activeExternal.insert(idx)
            }
        }
        XCTAssertTrue(activeExternal.contains(2))

        let fixedRequest = try wallet.startSyncWithSpkIndices(
            externalIndices: activeExternal.sorted(),
            internalIndices: []
        ).build()
        let fixedUpdate = try client.sync(request: fixedRequest, batchSize: 10, fetchPrevTxouts: false)
        try wallet.applyUpdate(update: fixedUpdate)

        let confirmedDetails = try XCTUnwrap(wallet.txDetails(txid: drainTxid))
        guard case .confirmed(let blockTime, _) = confirmedDetails.chainPosition else {
            XCTFail("Drain-max spend MUST confirm once spent input index 2 is included in fast active sync")
            return
        }
        XCTAssertEqual(blockTime.blockId.height, 2)
    }

    func testPostBroadcastLaggingElectrumSyncPreservesLocalBalanceUntilServerIndexesAndConfirms() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let change0Script = try internalDesc.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingSats: UInt64 = 100_000
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: fundingSats
        )
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        let changeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: 1, hash: block1Hash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [Anchor(
                    confirmationBlockTime: ConfirmationBlockTime(
                        blockId: BlockId(height: 1, hash: block1Hash),
                        confirmationTime: 1_720_000_000
                    ),
                    txid: fundingTxid
                )],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 0])
        )
        let wallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: changeSet))
        )

        let spendSats: UInt64 = 30_000
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: spendSats))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        let fee = try psbt.fee()
        let expectedChange = fundingSats - spendSats - fee
        XCTAssertTrue(try wallet.sign(psbt: psbt, signOptions: nil))
        let spendTx = try psbt.extractTx()
        let spendTxid = spendTx.computeTxid()
        let spendTxidLower = spendTxid.description.lowercased()
        let spentOutpoints = Set(spendTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        })

        // 0. Local persist immediately updates balance & marks input spent.
        var lastAppliedSeen = UInt64(Date().timeIntervalSince1970)
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: spendTx, lastSeen: lastAppliedSeen)])
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)
        XCTAssertEqual(wallet.balance().total.toSat(), expectedChange)

        // 1. Lagging Electrum server does NOT yet have spendTx in mempool.
        let laggingStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { laggingStub.stop() }

        let laggingClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(laggingStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let req1 = try wallet.startSyncWithRevealedSpks().build()
        let update1 = try laggingClient.sync(request: req1, batchSize: 10, fetchPrevTxouts: false)
        try wallet.applyUpdate(update: update1)

        // Confirm raw BDK update evicted spendTx before reconciliation:
        XCTAssertNil(wallet.txDetails(txid: spendTxid))
        XCTAssertEqual(wallet.balance().confirmed.toSat(), fundingSats)

        // Reconcile using PostBroadcastReconciliationPolicy (matching BDKWalletEngine):
        let canonicalAfterSync1 = wallet.transactions()
        let canonicalTxids1 = Set(canonicalAfterSync1.map { $0.transaction.computeTxid().description.lowercased() })
        let otherSpent1 = Set(canonicalAfterSync1.flatMap { canonical -> [UTXOOutpoint] in
            let id = canonical.transaction.computeTxid().description.lowercased()
            guard id != spendTxidLower else { return [] }
            return canonical.transaction.input().map {
                UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
            }
        })
        let action1 = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTxidLower,
            spentOutpoints: spentOutpoints,
            elapsedSinceBroadcastSeconds: 1.0,
            lastAppliedSeenTimestamp: lastAppliedSeen,
            canonicalTxidsAfterSync: canonicalTxids1,
            spentOutpointsByOtherCanonicalTxs: otherSpent1,
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970)
        )
        guard case .preserveLocal(let reapplySeen) = action1 else {
            XCTFail("Expected .preserveLocal for lagging server inside grace window, got \(action1)")
            return
        }
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: spendTx, lastSeen: reapplySeen)])
        lastAppliedSeen = reapplySeen

        // Local balance, change UTXO, and outgoing tx are preserved!
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)
        XCTAssertEqual(wallet.balance().total.toSat(), expectedChange)
        XCTAssertNotNil(wallet.txDetails(txid: spendTxid))

        // 2. Server now indexes spendTx in its mempool (height: 0).
        let mempoolStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                    (txHash: spendTxid.description, height: 0),
                ],
                electrumScriptHashHex(for: change0Script): [
                    (txHash: spendTxid.description, height: 0),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
                spendTxid.description: spendTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { mempoolStub.stop() }

        let mempoolClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(mempoolStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        // Wait for the real wall clock to reach `lastAppliedSeen` so Rust's `SyncRequest.start_time`
        // is genuinely eligible to evict `spendTx` unless `mempoolStub` actually returns it.
        while UInt64(Date().timeIntervalSince1970) < lastAppliedSeen {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let syncStart2 = UInt64(Date().timeIntervalSince1970)
        let req2 = try wallet.startSyncWithRevealedSpks().build()
        let update2 = try mempoolClient.sync(request: req2, batchSize: 10, fetchPrevTxouts: false)
        try wallet.applyUpdate(update: update2)

        let canonical2 = wallet.transactions()
        let canonicalTxids2 = Set(canonical2.map { $0.transaction.computeTxid().description.lowercased() })
        let observedSeen2: UInt64? = canonical2.first(where: {
            $0.transaction.computeTxid().description.lowercased() == spendTxidLower
        }).flatMap { tx in
            if case .unconfirmed(let ts) = tx.chainPosition { return ts }
            return nil
        }
        let action2 = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTxidLower,
            spentOutpoints: spentOutpoints,
            elapsedSinceBroadcastSeconds: 4.0,
            lastAppliedSeenTimestamp: lastAppliedSeen,
            canonicalTxidsAfterSync: canonicalTxids2,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            isConfirmedOnServer: false,
            observedUnconfirmedLastSeen: observedSeen2,
            syncStartUnixSeconds: syncStart2,
            evictionCheckedBySync: true
        )
        XCTAssertEqual(action2, .confirmedByServer)
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)
        XCTAssertNotNil(wallet.txDetails(txid: spendTxid))

        // 3. Server mines spendTx in block 2.
        let block2Header = makeSyntheticHeader(
            merkleRootTxidHex: spendTxid.description,
            timestamp: 1_720_000_600,
            prevBlockHashHex: block1HashHex
        )
        let confirmedStub = try LoopbackElectrumStubServer(
            tipHeight: 2,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
                2: block2Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                    (txHash: spendTxid.description, height: 2),
                ],
                electrumScriptHashHex(for: change0Script): [
                    (txHash: spendTxid.description, height: 2),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
                spendTxid.description: spendTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { confirmedStub.stop() }

        let confirmedClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(confirmedStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let req3 = try wallet.startSyncWithRevealedSpks().build()
        let update3 = try confirmedClient.sync(request: req3, batchSize: 10, fetchPrevTxouts: false)
        try wallet.applyUpdate(update: update3)

        XCTAssertEqual(wallet.balance().confirmed.toSat(), expectedChange)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), 0)
        XCTAssertEqual(wallet.balance().total.toSat(), expectedChange)
    }

    func testPostBroadcastConflictingReplacementRespectsEvictionAndReconcilesBalance() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let change0Script = try internalDesc.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingSats: UInt64 = 100_000
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: fundingSats
        )
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        func makeWallet() throws -> Wallet {
            let changeSet = ChangeSet.fromAggregate(
                descriptor: external,
                changeDescriptor: internalDesc,
                network: .bitcoin,
                localChain: LocalChainChangeSet(changes: [
                    ChainChange(height: 0, hash: genesisHash),
                    ChainChange(height: 1, hash: block1Hash),
                ]),
                txGraph: TxGraphChangeSet(
                    txs: [fundingTx],
                    txouts: [:],
                    anchors: [Anchor(
                        confirmationBlockTime: ConfirmationBlockTime(
                            blockId: BlockId(height: 1, hash: block1Hash),
                            confirmationTime: 1_720_000_000
                        ),
                        txid: fundingTxid
                    )],
                    lastSeen: [:],
                    firstSeen: [:],
                    lastEvicted: [:]
                ),
                indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 0])
            )
            return try Wallet.load(
                descriptor: external,
                changeDescriptor: internalDesc,
                persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: changeSet))
            )
        }

        let wallet = try makeWallet()
        let otherDeviceWallet = try makeWallet()
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()

        // Local device builds spendTx1 (30,000 sats)
        let psbt1 = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 30_000))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        XCTAssertTrue(try wallet.sign(psbt: psbt1, signOptions: nil))
        let spendTx1 = try psbt1.extractTx()
        let spendTx1Id = spendTx1.computeTxid()
        let spentOutpoints1 = Set(spendTx1.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        })

        // Another device broadcasts conflicting replacement spendTx2 (50,000 sats, higher fee)
        let psbt2 = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 50_000))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 15))
            .excludeUnconfirmed()
            .finish(wallet: otherDeviceWallet)
        let fee2 = try psbt2.fee()
        XCTAssertTrue(try otherDeviceWallet.sign(psbt: psbt2, signOptions: nil))
        let spendTx2 = try psbt2.extractTx()
        let spendTx2Id = spendTx2.computeTxid()
        XCTAssertNotEqual(spendTx1Id.description, spendTx2Id.description)

        let now = UInt64(Date().timeIntervalSince1970)
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: spendTx1, lastSeen: now)])

        let block2Header = makeSyntheticHeader(
            merkleRootTxidHex: spendTx2Id.description,
            timestamp: 1_720_000_600,
            prevBlockHashHex: block1HashHex
        )
        let conflictStub = try LoopbackElectrumStubServer(
            tipHeight: 2,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
                2: block2Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                    (txHash: spendTx2Id.description, height: 2),
                ],
                electrumScriptHashHex(for: change0Script): [
                    (txHash: spendTx2Id.description, height: 2),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
                spendTx2Id.description: spendTx2.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { conflictStub.stop() }

        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(conflictStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let req = try wallet.startSyncWithRevealedSpks().build()
        let update = try client.sync(request: req, batchSize: 10, fetchPrevTxouts: false)
        try wallet.applyUpdate(update: update)

        let canonicalTxs = wallet.transactions()
        let canonicalTxids = Set(canonicalTxs.map { $0.transaction.computeTxid().description.lowercased() })
        let otherSpent = Set(canonicalTxs.flatMap { canonical -> [UTXOOutpoint] in
            let id = canonical.transaction.computeTxid().description.lowercased()
            guard id != spendTx1Id.description.lowercased() else { return [] }
            return canonical.transaction.input().map {
                UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
            }
        })
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTx1Id.description.lowercased(),
            spentOutpoints: spentOutpoints1,
            elapsedSinceBroadcastSeconds: 1.0,
            lastAppliedSeenTimestamp: now,
            canonicalTxidsAfterSync: canonicalTxids,
            spentOutpointsByOtherCanonicalTxs: otherSpent,
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970)
        )
        XCTAssertEqual(action, .supersededByConflict)
        XCTAssertNil(wallet.txDetails(txid: spendTx1Id))
        XCTAssertNotNil(wallet.txDetails(txid: spendTx2Id))
        XCTAssertEqual(wallet.balance().confirmed.toSat(), fundingSats - 50_000 - fee2)
    }

    func testPostBroadcastRapidSameSecondResyncAgainstLaggingServerKeepsTrackingInsteadOfFalseConfirmation() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingSats: UInt64 = 100_000
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: fundingSats
        )
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        let changeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: 1, hash: block1Hash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [Anchor(
                    confirmationBlockTime: ConfirmationBlockTime(
                        blockId: BlockId(height: 1, hash: block1Hash),
                        confirmationTime: 1_720_000_000
                    ),
                    txid: fundingTxid
                )],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 0])
        )
        let wallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: changeSet))
        )

        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 25_000))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        let fee = try psbt.fee()
        let expectedChange = fundingSats - 25_000 - fee
        XCTAssertTrue(try wallet.sign(psbt: psbt, signOptions: nil))
        let spendTx = try psbt.extractTx()
        let spendTxid = spendTx.computeTxid()
        let spendTxidLower = spendTxid.description.lowercased()
        let spentOutpoints = Set(spendTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        })

        // Simulate broadcast + immediate lagging sync that pushed `last_seen` ahead of wall clock (`+ 60s` to make same-second race 100% deterministic in CI).
        let nowUnix = UInt64(Date().timeIntervalSince1970)
        let bumpedSeen = nowUnix + 60
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: spendTx, lastSeen: bumpedSeen)])

        let laggingStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { laggingStub.stop() }

        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(laggingStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let syncStart = UInt64(Date().timeIntervalSince1970)
        let req = try wallet.startSyncWithRevealedSpks().build()
        let update = try client.sync(request: req, batchSize: 10, fetchPrevTxouts: false)
        try wallet.applyUpdate(update: update)

        // Because `start_time < bumpedSeen`, BDK does NOT evict `spendTx` even though server lagged!
        let canonical = wallet.transactions()
        let canonicalTxids = Set(canonical.map { $0.transaction.computeTxid().description.lowercased() })
        XCTAssertTrue(canonicalTxids.contains(spendTxidLower))

        let observedSeen: UInt64? = canonical.first(where: {
            $0.transaction.computeTxid().description.lowercased() == spendTxidLower
        }).flatMap { tx in
            if case .unconfirmed(let ts) = tx.chainPosition { return ts }
            return nil
        }

        // Policy MUST return `.keepTracking` (NOT `.confirmedByServer`) so protection is not prematurely dropped!
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTxidLower,
            spentOutpoints: spentOutpoints,
            elapsedSinceBroadcastSeconds: 0.5,
            lastAppliedSeenTimestamp: bumpedSeen,
            canonicalTxidsAfterSync: canonicalTxids,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            isConfirmedOnServer: false,
            observedUnconfirmedLastSeen: observedSeen,
            syncStartUnixSeconds: syncStart,
            evictionCheckedBySync: true
        )
        XCTAssertEqual(action, .keepTracking)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)
    }

    func testPostBroadcastChainedSpendPreservesParentAndChildOnLaggingServerAndDropsBothOnParentConflict() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let change0Script = try internalDesc.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingSats: UInt64 = 100_000
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: fundingSats
        )
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        func makeWallet() throws -> Wallet {
            let changeSet = ChangeSet.fromAggregate(
                descriptor: external,
                changeDescriptor: internalDesc,
                network: .bitcoin,
                localChain: LocalChainChangeSet(changes: [
                    ChainChange(height: 0, hash: genesisHash),
                    ChainChange(height: 1, hash: block1Hash),
                ]),
                txGraph: TxGraphChangeSet(
                    txs: [fundingTx],
                    txouts: [:],
                    anchors: [Anchor(
                        confirmationBlockTime: ConfirmationBlockTime(
                            blockId: BlockId(height: 1, hash: block1Hash),
                            confirmationTime: 1_720_000_000
                        ),
                        txid: fundingTxid
                    )],
                    lastSeen: [:],
                    firstSeen: [:],
                    lastEvicted: [:]
                ),
                indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 0])
            )
            return try Wallet.load(
                descriptor: external,
                changeDescriptor: internalDesc,
                persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: changeSet))
            )
        }

        let wallet = try makeWallet()
        let otherDeviceWallet = try makeWallet()
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()

        // 1. Broadcast tx1 (30,000 sats) -> unconfirmed change on change0
        let psbt1 = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 30_000))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        let fee1 = try psbt1.fee()
        XCTAssertTrue(try wallet.sign(psbt: psbt1, signOptions: nil))
        let tx1 = try psbt1.extractTx()
        let tx1Id = tx1.computeTxid()
        let tx1Lower = tx1Id.description.lowercased()
        let tx1Spent = Set(tx1.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        })
        let seen1 = UInt64(Date().timeIntervalSince1970)
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: tx1, lastSeen: seen1)])

        // 2. Chain tx2 spending tx1's unconfirmed change (20,000 sats) -> unconfirmed change on change1
        let unconfirmedChangeOutpoint = try XCTUnwrap(wallet.listUnspent().first {
            $0.outpoint.txid.description == tx1Id.description
        }).outpoint
        let psbt2 = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 20_000))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .addUtxos(outpoints: [unconfirmedChangeOutpoint])
            .manuallySelectedOnly()
            .finish(wallet: wallet)
        let fee2 = try psbt2.fee()
        let expectedFinalChange = fundingSats - 30_000 - fee1 - 20_000 - fee2
        XCTAssertTrue(try wallet.sign(psbt: psbt2, signOptions: nil))
        let tx2 = try psbt2.extractTx()
        let tx2Id = tx2.computeTxid()
        let tx2Lower = tx2Id.description.lowercased()
        let tx2Spent = Set(tx2.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        })
        let seen2 = UInt64(Date().timeIntervalSince1970)
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: tx2, lastSeen: seen2)])
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedFinalChange)

        // 3. Lagging Electrum sync has NEITHER tx1 nor tx2 -> BDK evicts both; policy re-applies [tx1, tx2] in order!
        let laggingStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { laggingStub.stop() }
        let laggingClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(laggingStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let syncStart1 = UInt64(Date().timeIntervalSince1970)
        let update1 = try laggingClient.sync(
            request: try wallet.startSyncWithRevealedSpks().build(),
            batchSize: 10,
            fetchPrevTxouts: false
        )
        try wallet.applyUpdate(update: update1)
        XCTAssertNil(wallet.txDetails(txid: tx1Id))
        XCTAssertNil(wallet.txDetails(txid: tx2Id))

        let canonical1 = wallet.transactions()
        let canonicalIds1 = Set(canonical1.map { $0.transaction.computeTxid().description.lowercased() })
        let a1 = PostBroadcastReconciliationPolicy.evaluate(
            txid: tx1Lower,
            spentOutpoints: tx1Spent,
            elapsedSinceBroadcastSeconds: 1.0,
            lastAppliedSeenTimestamp: seen1,
            canonicalTxidsAfterSync: canonicalIds1,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            syncStartUnixSeconds: syncStart1
        )
        let a2 = PostBroadcastReconciliationPolicy.evaluate(
            txid: tx2Lower,
            spentOutpoints: tx2Spent,
            elapsedSinceBroadcastSeconds: 0.5,
            lastAppliedSeenTimestamp: seen2,
            canonicalTxidsAfterSync: canonicalIds1,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            syncStartUnixSeconds: syncStart1
        )
        guard case .preserveLocal(let reapply1) = a1,
              case .preserveLocal(let reapply2) = a2
        else {
            XCTFail("Expected both tx1 and tx2 to preserveLocal on lagging server, got \(a1), \(a2)")
            return
        }
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [
            UnconfirmedTx(tx: tx1, lastSeen: reapply1),
            UnconfirmedTx(tx: tx2, lastSeen: reapply2),
        ])
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedFinalChange)
        XCTAssertNotNil(wallet.txDetails(txid: tx1Id))
        XCTAssertNotNil(wallet.txDetails(txid: tx2Id))

        // 4. Conflicting RBF replacement of tx1 confirms on server -> BOTH tx1 AND child tx2 MUST be superseded!
        let rbfPsbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 55_000))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 20))
            .excludeUnconfirmed()
            .finish(wallet: otherDeviceWallet)
        let rbfFee = try rbfPsbt.fee()
        XCTAssertTrue(try otherDeviceWallet.sign(psbt: rbfPsbt, signOptions: nil))
        let rbfTx = try rbfPsbt.extractTx()
        let rbfTxid = rbfTx.computeTxid()
        let block2Header = makeSyntheticHeader(
            merkleRootTxidHex: rbfTxid.description,
            timestamp: 1_720_000_600,
            prevBlockHashHex: block1HashHex
        )
        let rbfStub = try LoopbackElectrumStubServer(
            tipHeight: 2,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
                2: block2Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                    (txHash: rbfTxid.description, height: 2),
                ],
                electrumScriptHashHex(for: change0Script): [
                    (txHash: rbfTxid.description, height: 2),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
                rbfTxid.description: rbfTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { rbfStub.stop() }
        let rbfClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(rbfStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let syncStart2 = UInt64(Date().timeIntervalSince1970)
        let update2 = try rbfClient.sync(
            request: try wallet.startSyncWithRevealedSpks().build(),
            batchSize: 10,
            fetchPrevTxouts: false
        )
        try wallet.applyUpdate(update: update2)

        let canonical2 = wallet.transactions()
        let canonicalIds2 = Set(canonical2.map { $0.transaction.computeTxid().description.lowercased() })
        let otherSpent2 = Set(canonical2.flatMap { canonical -> [UTXOOutpoint] in
            let id = canonical.transaction.computeTxid().description.lowercased()
            guard id != tx1Lower && id != tx2Lower else { return [] }
            return canonical.transaction.input().map {
                UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
            }
        })
        let conflict1 = PostBroadcastReconciliationPolicy.evaluate(
            txid: tx1Lower,
            spentOutpoints: tx1Spent,
            elapsedSinceBroadcastSeconds: 2.0,
            lastAppliedSeenTimestamp: reapply1,
            canonicalTxidsAfterSync: canonicalIds2,
            spentOutpointsByOtherCanonicalTxs: otherSpent2,
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            syncStartUnixSeconds: syncStart2
        )
        XCTAssertEqual(conflict1, .supersededByConflict)

        let conflict2 = PostBroadcastReconciliationPolicy.evaluate(
            txid: tx2Lower,
            spentOutpoints: tx2Spent,
            elapsedSinceBroadcastSeconds: 1.5,
            lastAppliedSeenTimestamp: reapply2,
            canonicalTxidsAfterSync: canonicalIds2,
            spentOutpointsByOtherCanonicalTxs: otherSpent2,
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            syncStartUnixSeconds: syncStart2,
            supersededParentTxids: [tx1Lower]
        )
        XCTAssertEqual(conflict2, .supersededByConflict)
        XCTAssertNil(wallet.txDetails(txid: tx1Id))
        XCTAssertNil(wallet.txDetails(txid: tx2Id))
        XCTAssertNotNil(wallet.txDetails(txid: rbfTxid))
        XCTAssertEqual(wallet.balance().confirmed.toSat(), fundingSats - 55_000 - rbfFee)
    }

    func testPostBroadcastNonProgressiveFullScanAgainstLaggingServerKeepsTrackingUntilServerIndexes() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let change0Script = try internalDesc.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingSats: UInt64 = 100_000
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: fundingSats
        )
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        let changeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: 1, hash: block1Hash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [Anchor(
                    confirmationBlockTime: ConfirmationBlockTime(
                        blockId: BlockId(height: 1, hash: block1Hash),
                        confirmationTime: 1_720_000_000
                    ),
                    txid: fundingTxid
                )],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 0])
        )
        let wallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: changeSet))
        )

        let spendSats: UInt64 = 28_000
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: spendSats))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        let fee = try psbt.fee()
        let expectedChange = fundingSats - spendSats - fee
        XCTAssertTrue(try wallet.sign(psbt: psbt, signOptions: nil))
        let spendTx = try psbt.extractTx()
        let spendTxid = spendTx.computeTxid()
        let spendTxidLower = spendTxid.description.lowercased()
        let spentOutpoints = Set(spendTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        })

        // Persist local spend with a timestamp strictly in the past so `syncStartUnixSeconds >= lastAppliedSeen`.
        var lastAppliedSeen = UInt64(max(0, Date().timeIntervalSince1970)) - 10
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: spendTx, lastSeen: lastAppliedSeen)])
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)

        // 1. Run a non-progressive `fullScan` against a lagging Electrum server (does NOT have spendTx).
        let laggingStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { laggingStub.stop() }

        let laggingClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(laggingStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let fullScanStart = UInt64(Date().timeIntervalSince1970)
        let fullScanRequest = try wallet.startFullScan().build()
        let fullScanUpdate = try laggingClient.fullScan(
            request: fullScanRequest,
            stopGap: 5,
            batchSize: 10,
            fetchPrevTxouts: false
        )
        try wallet.applyUpdate(update: fullScanUpdate)

        // BDK's `FullScanRequest` does not populate `evicted_ats`, so `spendTx` remains canonical locally
        // with its original `lastAppliedSeen` timestamp even though the server lagged.
        let canonicalAfterFullScan = wallet.transactions()
        let canonicalIdsAfterFullScan = Set(
            canonicalAfterFullScan.map { $0.transaction.computeTxid().description.lowercased() }
        )
        XCTAssertTrue(canonicalIdsAfterFullScan.contains(spendTxidLower))
        let observedSeenAfterFullScan: UInt64? = canonicalAfterFullScan.first(where: {
            $0.transaction.computeTxid().description.lowercased() == spendTxidLower
        }).flatMap { tx in
            if case .unconfirmed(let ts) = tx.chainPosition { return ts }
            return nil
        }
        XCTAssertEqual(observedSeenAfterFullScan, lastAppliedSeen)

        // With `evictionCheckedBySync: false` (matching `!fullScan`), reconciliation MUST keep tracking
        // rather than falsely treating the unindexed local broadcast as `.confirmedByServer`.
        let fullScanAction = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTxidLower,
            spentOutpoints: spentOutpoints,
            elapsedSinceBroadcastSeconds: 2.0,
            lastAppliedSeenTimestamp: lastAppliedSeen,
            canonicalTxidsAfterSync: canonicalIdsAfterFullScan,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            isConfirmedOnServer: false,
            observedUnconfirmedLastSeen: observedSeenAfterFullScan,
            syncStartUnixSeconds: fullScanStart,
            evictionCheckedBySync: false
        )
        XCTAssertEqual(fullScanAction, .keepTracking)

        // 2. Subsequent incremental sync against the still-lagging server evicts `spendTx`, and because
        //    we kept tracking it across the full scan, policy restores it locally via `.preserveLocal`.
        let incStart = UInt64(Date().timeIntervalSince1970)
        let incUpdate = try laggingClient.sync(
            request: try wallet.startSyncWithRevealedSpks().build(),
            batchSize: 10,
            fetchPrevTxouts: false
        )
        try wallet.applyUpdate(update: incUpdate)
        XCTAssertNil(wallet.txDetails(txid: spendTxid))

        let canonicalAfterInc = wallet.transactions()
        let canonicalIdsAfterInc = Set(
            canonicalAfterInc.map { $0.transaction.computeTxid().description.lowercased() }
        )
        let incAction = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTxidLower,
            spentOutpoints: spentOutpoints,
            elapsedSinceBroadcastSeconds: 3.0,
            lastAppliedSeenTimestamp: lastAppliedSeen,
            canonicalTxidsAfterSync: canonicalIdsAfterInc,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            syncStartUnixSeconds: incStart,
            evictionCheckedBySync: true
        )
        guard case .preserveLocal(let reapplySeen) = incAction else {
            XCTFail("Expected .preserveLocal on lagging incremental sync after full scan, got \(incAction)")
            return
        }
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: spendTx, lastSeen: reapplySeen)])
        lastAppliedSeen = reapplySeen
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)

        // 3. Once the server indexes `spendTx` in its mempool, a non-progressive `fullScan` updates
        //    `last_seen` past `lastAppliedSeen` and policy settles to `.confirmedByServer`.
        let mempoolStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                    (txHash: spendTxid.description, height: 0),
                ],
                electrumScriptHashHex(for: change0Script): [
                    (txHash: spendTxid.description, height: 0),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
                spendTxid.description: spendTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { mempoolStub.stop() }

        let mempoolClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(mempoolStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        while UInt64(Date().timeIntervalSince1970) <= lastAppliedSeen {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let mempoolFullScanStart = UInt64(Date().timeIntervalSince1970)
        let mempoolFullScanUpdate = try mempoolClient.fullScan(
            request: try wallet.startFullScan().build(),
            stopGap: 5,
            batchSize: 10,
            fetchPrevTxouts: false
        )
        try wallet.applyUpdate(update: mempoolFullScanUpdate)

        let canonicalAfterMempool = wallet.transactions()
        let canonicalIdsAfterMempool = Set(
            canonicalAfterMempool.map { $0.transaction.computeTxid().description.lowercased() }
        )
        let observedSeenAfterMempool: UInt64? = canonicalAfterMempool.first(where: {
            $0.transaction.computeTxid().description.lowercased() == spendTxidLower
        }).flatMap { tx in
            if case .unconfirmed(let ts) = tx.chainPosition { return ts }
            return nil
        }
        XCTAssertNotNil(observedSeenAfterMempool)
        XCTAssertGreaterThan(observedSeenAfterMempool ?? 0, lastAppliedSeen)

        let settledAction = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTxidLower,
            spentOutpoints: spentOutpoints,
            elapsedSinceBroadcastSeconds: 5.0,
            lastAppliedSeenTimestamp: lastAppliedSeen,
            canonicalTxidsAfterSync: canonicalIdsAfterMempool,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            isConfirmedOnServer: false,
            observedUnconfirmedLastSeen: observedSeenAfterMempool,
            syncStartUnixSeconds: mempoolFullScanStart,
            evictionCheckedBySync: false
        )
        XCTAssertEqual(settledAction, .confirmedByServer)
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)
    }

    func testPostBroadcastProgressiveIncrementalChunksPreserveLocalBalanceAcrossIntermediateChunksWithoutEvictionFlash() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let change0Script = try internalDesc.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingSats: UInt64 = 100_000
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: fundingSats
        )
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        // Reveal 30 external and 10 internal indices so we can simulate multi-chunk progressive incremental sync.
        let changeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: 1, hash: block1Hash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [Anchor(
                    confirmationBlockTime: ConfirmationBlockTime(
                        blockId: BlockId(height: 1, hash: block1Hash),
                        confirmationTime: 1_720_000_000
                    ),
                    txid: fundingTxid
                )],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [
                external.descriptorId(): 29,
                internalDesc.descriptorId(): 9,
            ])
        )
        let wallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: changeSet))
        )

        let spendSats: UInt64 = 25_000
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: spendSats))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        let fee = try psbt.fee()
        let expectedChange = fundingSats - spendSats - fee
        XCTAssertTrue(try wallet.sign(psbt: psbt, signOptions: nil))
        let spendTx = try psbt.extractTx()
        let spendTxid = spendTx.computeTxid()
        let spendTxidLower = spendTxid.description.lowercased()
        let spentOutpoints = Set(spendTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        })

        var lastAppliedSeen = UInt64(max(0, Date().timeIntervalSince1970)) - 5
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: spendTx, lastSeen: lastAppliedSeen)])
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)

        // Lagging Electrum server does NOT have spendTx yet.
        let laggingStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { laggingStub.stop() }

        let laggingClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(laggingStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )

        // Chunk 0 (priority scripts: external 0..<10, internal 0..<5) evicts spendTx on lagging server.
        let chunk0Start = UInt64(Date().timeIntervalSince1970)
        let chunk0Update = try laggingClient.sync(
            request: try wallet.startSyncWithSpkIndices(
                externalIndices: Array(0..<10),
                internalIndices: Array(0..<5)
            ).build(),
            batchSize: 10,
            fetchPrevTxouts: false
        )
        let chunk0Events = try wallet.applyUpdateEvents(update: chunk0Update)

        // Without per-chunk reconciliation, Chunk 0 leaves spendTx evicted and reverts balance to 100_000!
        XCTAssertTrue(chunk0Events.contains { event in
            if case .txDropped(let txid, _) = event {
                return txid.description.lowercased() == spendTxidLower
            }
            return false
        })
        XCTAssertNil(wallet.txDetails(txid: spendTxid))
        XCTAssertEqual(wallet.balance().confirmed.toSat(), fundingSats)

        // Per-chunk reconciliation restores spendTx immediately BEFORE partial emission (and filters false drop event).
        let canonicalAfterChunk0 = Set(wallet.transactions().map { $0.transaction.computeTxid().description.lowercased() })
        let chunk0Action = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTxidLower,
            spentOutpoints: spentOutpoints,
            elapsedSinceBroadcastSeconds: 1.0,
            lastAppliedSeenTimestamp: lastAppliedSeen,
            canonicalTxidsAfterSync: canonicalAfterChunk0,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            syncStartUnixSeconds: chunk0Start,
            evictionCheckedBySync: true
        )
        guard case .preserveLocal(let reapplySeen) = chunk0Action else {
            XCTFail("Expected .preserveLocal on lagging progressive Chunk 0, got \(chunk0Action)")
            return
        }
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: spendTx, lastSeen: reapplySeen)])
        lastAppliedSeen = reapplySeen
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)

        // Chunk 1 (remaining tail scripts: external 10..<30, internal 5..<10) runs immediately afterward.
        let chunk1Start = UInt64(Date().timeIntervalSince1970)
        let chunk1Update = try laggingClient.sync(
            request: try wallet.startSyncWithSpkIndices(
                externalIndices: Array(10..<30),
                internalIndices: Array(5..<10)
            ).build(),
            batchSize: 10,
            fetchPrevTxouts: false
        )
        _ = try wallet.applyUpdateEvents(update: chunk1Update)
        let canonicalAfterChunk1 = wallet.transactions()
        let canonicalIdsAfterChunk1 = Set(canonicalAfterChunk1.map { $0.transaction.computeTxid().description.lowercased() })
        let observedSeenChunk1: UInt64? = canonicalAfterChunk1.first(where: {
            $0.transaction.computeTxid().description.lowercased() == spendTxidLower
        }).flatMap { tx in
            if case .unconfirmed(let ts) = tx.chainPosition { return ts }
            return nil
        }
        let chunk1Action = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTxidLower,
            spentOutpoints: spentOutpoints,
            elapsedSinceBroadcastSeconds: 1.5,
            lastAppliedSeenTimestamp: lastAppliedSeen,
            canonicalTxidsAfterSync: canonicalIdsAfterChunk1,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            observedUnconfirmedLastSeen: observedSeenChunk1,
            syncStartUnixSeconds: chunk1Start,
            evictionCheckedBySync: true
        )
        // Whether Chunk 1 ran in the same second (.keepTracking) or crossed into the next second (.preserveLocal),
        // it MUST NOT falsely settle to .confirmedByServer while the server is still lagging.
        switch chunk1Action {
        case .keepTracking:
            break
        case .preserveLocal(let nextSeen):
            wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: spendTx, lastSeen: nextSeen)])
            lastAppliedSeen = nextSeen
        default:
            XCTFail("Lagging Chunk 1 must keep tracking or preserveLocal, got \(chunk1Action)")
        }
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)

        // Once the server indexes spendTx in mempool, the next priority chunk settles to .confirmedByServer.
        let mempoolStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [
                    (txHash: fundingTxid.description, height: 1),
                    (txHash: spendTxid.description, height: 0),
                ],
                electrumScriptHashHex(for: change0Script): [
                    (txHash: spendTxid.description, height: 0),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
                spendTxid.description: spendTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { mempoolStub.stop() }

        let mempoolClient = try ElectrumClient(
            url: "tcp://127.0.0.1:\(mempoolStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        while UInt64(Date().timeIntervalSince1970) <= lastAppliedSeen {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let settledStart = UInt64(Date().timeIntervalSince1970)
        let settledUpdate = try mempoolClient.sync(
            request: try wallet.startSyncWithSpkIndices(
                externalIndices: Array(0..<10),
                internalIndices: Array(0..<5)
            ).build(),
            batchSize: 10,
            fetchPrevTxouts: false
        )
        _ = try wallet.applyUpdateEvents(update: settledUpdate)
        let canonicalSettled = wallet.transactions()
        let canonicalIdsSettled = Set(canonicalSettled.map { $0.transaction.computeTxid().description.lowercased() })
        let observedSeenSettled: UInt64? = canonicalSettled.first(where: {
            $0.transaction.computeTxid().description.lowercased() == spendTxidLower
        }).flatMap { tx in
            if case .unconfirmed(let ts) = tx.chainPosition { return ts }
            return nil
        }
        let settledAction = PostBroadcastReconciliationPolicy.evaluate(
            txid: spendTxidLower,
            spentOutpoints: spentOutpoints,
            elapsedSinceBroadcastSeconds: 4.0,
            lastAppliedSeenTimestamp: lastAppliedSeen,
            canonicalTxidsAfterSync: canonicalIdsSettled,
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64(Date().timeIntervalSince1970),
            observedUnconfirmedLastSeen: observedSeenSettled,
            syncStartUnixSeconds: settledStart,
            evictionCheckedBySync: true
        )
        XCTAssertEqual(settledAction, .confirmedByServer)
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 0)
        XCTAssertEqual(wallet.balance().trustedPending.toSat(), expectedChange)
    }

    func testStrictCustomElectrumServerRejectingLargeBatchRecoversWithFallbackSafeBatchSize() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: 42_000
        )
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)

        let strictStub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive0Script): [(txHash: fundingTxid.description, height: 1)],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ],
            maxBatchSize: 20
        )
        defer { strictStub.stop() }

        let wallet = try Wallet(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            persister: try Persister.newInMemory()
        )

        // Initial attempt with default full-scan batchSize (101) fails against strict 20-script cap.
        let initialBatch = SyncOptimizationPolicy.electrumBatchSize(
            fullScan: true,
            stopGap: UInt64(WalletAddressBook.fullScanStopGap),
            revealedScriptCount: 0,
            capability: .unknown,
            isRetryAttempt: false
        )
        XCTAssertGreaterThan(initialBatch, SyncOptimizationPolicy.fallbackSafeBatchSize)

        let client1 = try ElectrumClient(
            url: "tcp://127.0.0.1:\(strictStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        XCTAssertThrowsError(
            try client1.fullScan(
                request: try wallet.startFullScan().build(),
                stopGap: UInt64(WalletAddressBook.fullScanStopGap),
                batchSize: initialBatch,
                fetchPrevTxouts: false
            )
        )

        // Retry with conservative fallback batchSize (20) succeeds cleanly on a fresh connection.
        let retryBatch = SyncOptimizationPolicy.electrumBatchSize(
            fullScan: true,
            stopGap: UInt64(WalletAddressBook.fullScanStopGap),
            revealedScriptCount: 0,
            capability: .unknown,
            isRetryAttempt: true
        )
        XCTAssertEqual(retryBatch, 20)

        let client2 = try ElectrumClient(
            url: "tcp://127.0.0.1:\(strictStub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let update = try client2.fullScan(
            request: try wallet.startFullScan().build(),
            stopGap: UInt64(WalletAddressBook.fullScanStopGap),
            batchSize: retryBatch,
            fetchPrevTxouts: false
        )
        try wallet.applyUpdate(update: update)
        XCTAssertEqual(wallet.balance().confirmed.toSat(), 42_000)
    }

    func testHighThroughputPhase1BatchSizeDiscoversActiveRestoredWalletInTwoExternalWaves() throws {
        // Active restored wallet with 35 contiguous used external addresses (indices 0..<35).
        // With batchSize=25 and stopGap=10:
        // - External wave 1: indices 0..24 (all used)
        // - External wave 2: indices 25..49 (25..34 used, 35..44 = 10 consecutive empty -> stops!)
        // - Internal wave 1: indices 0..24 (empty -> stops!)
        // Total = 75 scripthashes across 3 pipelined batch waves (vs 6 waves with batchSize=10).
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        var history: [String: [(txHash: String, height: Int)]] = [:]
        var txHexByTxid: [String: String] = [:]
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let anchorTx = try makeSyntheticFundingTransaction(recipientScript: receive0Script, valueSatoshis: 10_000)
        let anchorTxid = anchorTx.computeTxid().description
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: anchorTxid, timestamp: 1_720_000_000)
        txHexByTxid[anchorTxid] = anchorTx.serialize().map { String(format: "%02x", $0) }.joined()

        for idx in UInt32(0)..<UInt32(35) {
            let script = try external.deriveAddress(index: idx, network: .bitcoin).scriptPubkey()
            let tx = try makeSyntheticFundingTransaction(
                recipientScript: script,
                valueSatoshis: 1_000 + UInt64(idx),
                prevoutVout: idx
            )
            let txid = tx.computeTxid().description
            txHexByTxid[txid] = tx.serialize().map { String(format: "%02x", $0) }.joined()
            // Height 0 (mempool) avoids needing 35 separate block headers while still verifying full discovery.
            history[electrumScriptHashHex(for: script)] = [(txHash: txid, height: 0)]
        }

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: history,
            txHexByTxid: txHexByTxid
        )
        defer { stub.stop() }

        let wallet = try Wallet(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            persister: try Persister.newInMemory()
        )
        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )

        let batchSize = SyncOptimizationPolicy.electrumBatchSize(
            fullScan: true,
            stopGap: SyncOptimizationPolicy.quickFullScanStopGap,
            revealedScriptCount: 0,
            capability: .highThroughput
        )
        XCTAssertEqual(batchSize, 25)

        let update = try client.fullScan(
            request: try wallet.startFullScan().build(),
            stopGap: SyncOptimizationPolicy.quickFullScanStopGap,
            batchSize: batchSize,
            fetchPrevTxouts: false
        )
        try wallet.applyUpdate(update: update)

        let counts = stub.resetCounts()
        XCTAssertEqual(counts["blockchain.scripthash.get_history"], 75, "2 external waves (50) + 1 internal wave (25) = 75")
        XCTAssertEqual(wallet.nextDerivationIndex(keychain: .external), 35)
        XCTAssertEqual(wallet.transactions().count, 35)
    }

    // MARK: - 5. Progressive Windowed Scanning Invariants

    func testScannerWalletUpdateReusabilityAndRevealedIndexInvariant() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        // Put a funded tx at external index 40 (well past default lookahead=25).
        let script40 = try external.deriveAddress(index: 40, network: .bitcoin).scriptPubkey()
        let tx40 = try makeSyntheticFundingTransaction(recipientScript: script40, valueSatoshis: 55_000, prevoutVout: 40)
        let tx40id = tx40.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: tx40id.description, timestamp: 1_720_000_000)

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: script40): [(txHash: tx40id.description, height: 1)],
            ],
            txHexByTxid: [
                tx40id.description: tx40.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { stub.stop() }

        // 1. Active wallet starts with default lookahead=25 and only external index 0 revealed.
        let activeWallet = try Wallet(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            persister: try Persister.newInMemory()
        )
        _ = activeWallet.revealAddressesTo(keychain: .external, index: 0)
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .external), 1)
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .internal), 0)

        // 2. Build watch-only in-memory scanner wallet from activeWallet's public descriptors.
        let pubExt = try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .external), networkKind: .main)
        let pubInt = try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .internal), networkKind: .main)
        let scannerWallet = try Wallet(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 0
        )

        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )

        // Scan an empty window 0..<10 on scannerWallet -> activeWallet MUST NOT reveal 1..9!
        _ = scannerWallet.revealAddressesTo(keychain: .external, index: 9)
        _ = scannerWallet.revealAddressesTo(keychain: .internal, index: 9)
        let emptyReq = try scannerWallet.startSyncWithSpkIndices(
            externalIndices: Array(0..<10),
            internalIndices: Array(0..<10)
        ).build()
        let emptyUpdate = try client.sync(request: emptyReq, batchSize: 20, fetchPrevTxouts: false)
        try scannerWallet.applyUpdate(update: emptyUpdate)
        try activeWallet.applyUpdate(update: emptyUpdate)
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .external), 1, "Empty speculative scan must NOT reveal unused external scripts")
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .internal), 0, "Empty speculative scan must NOT reveal unused internal scripts")

        // Now scan window 35..<50 (contains tx at index 40, past default lookahead=25).
        _ = scannerWallet.revealAddressesTo(keychain: .external, index: 49)
        let deepReq = try scannerWallet.startSyncWithSpkIndices(
            externalIndices: Array(35..<50),
            internalIndices: []
        ).build()
        let deepUpdate = try client.sync(request: deepReq, batchSize: 20, fetchPrevTxouts: false)
        try scannerWallet.applyUpdate(update: deepUpdate)

        // Discover highest used index in scannerWallet from outputs!
        let highestUsedExt = scannerWallet.listOutput()
            .filter { $0.keychain == .external }
            .map(\.derivationIndex)
            .max()
        XCTAssertEqual(highestUsedExt, 40)

        // Reveal ONLY up to highestUsedExt (40) on activeWallet, then apply the SAME Update!
        if let highestUsedExt {
            _ = activeWallet.revealAddressesTo(keychain: .external, index: highestUsedExt)
        }
        try activeWallet.applyUpdate(update: deepUpdate)

        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .external), 41, "Active wallet must reveal ONLY up to used index 40, never 49")
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .internal), 0)
        XCTAssertEqual(activeWallet.balance().confirmed.toSat(), 55_000)
        XCTAssertEqual(activeWallet.transactions().count, 1)
    }

    func testProgressiveWindowedFullScanEmitsMultipleWavesDeduplicatesAndPreservesRevealedIndices() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )

        // Spread transactions across 3 distinct high-throughput waves:
        // - Wave 0 (0..<10): ext 0 (+10_000), ext 3 (+20_000), int 1 (+5_000)
        // - Wave 1 (10..<40): ext 12 (+30_000)
        // - Wave 2 (40..<75): ext 42 (+40_000)
        // Followed by empty stop-gap tail (stopGap = 35 -> must stop after 35 consecutive empty indices).
        let fundedSpecs: [(isExternal: Bool, index: UInt32, sats: UInt64)] = [
            (true, 0, 10_000),
            (true, 3, 20_000),
            (false, 1, 5_000),
            (true, 12, 30_000),
            (true, 42, 40_000),
        ]

        var history: [String: [(txHash: String, height: Int)]] = [:]
        var txHexByTxid: [String: String] = [:]
        var voutCounter: UInt32 = 10
        for spec in fundedSpecs {
            let desc = spec.isExternal ? external : internalDesc
            let script = try desc.deriveAddress(index: spec.index, network: .bitcoin).scriptPubkey()
            let tx = try makeSyntheticFundingTransaction(
                recipientScript: script,
                valueSatoshis: spec.sats,
                prevoutVout: voutCounter
            )
            voutCounter += 1
            let txid = tx.computeTxid().description
            txHexByTxid[txid] = tx.serialize().map { String(format: "%02x", $0) }.joined()
            history[electrumScriptHashHex(for: script)] = [(txHash: txid, height: 0)]
        }

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 0,
            headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex],
            historyByScripthash: history,
            txHexByTxid: txHexByTxid
        )
        defer { stub.stop() }

        let initialChangeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: try BlockHash.fromString(hex: Self.mainnetGenesisHash)),
            ]),
            txGraph: TxGraphChangeSet(txs: [], txouts: [:], anchors: [], lastSeen: [:], firstSeen: [:], lastEvicted: [:]),
            indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 0])
        )
        let persistence = CountingTestPersistence(initialChangeSet: initialChangeSet)
        let activeWallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: Persister.custom(persistence: persistence)
        )
        let pubExt = try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .external), networkKind: .main)
        let pubInt = try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .internal), networkKind: .main)
        let scannerWallet = try Wallet(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 0
        )

        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )

        var planner = ProgressiveFullScanPlanner(stopGap: 35, minExternalCoverage: 1, minInternalCoverage: 0)
        var emittedCounts: [Int] = []
        var emittedBalances: [UInt64] = []

        while let wave = planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false) {
            if let lastExt = wave.externalIndices.last {
                _ = scannerWallet.revealAddressesTo(keychain: .external, index: lastExt)
            }
            if let lastInt = wave.internalIndices.last {
                _ = scannerWallet.revealAddressesTo(keychain: .internal, index: lastInt)
            }
            let req = try scannerWallet.startSyncWithSpkIndices(
                externalIndices: wave.externalIndices,
                internalIndices: wave.internalIndices
            ).build()
            let update = try client.sync(request: req, batchSize: UInt64(max(1, wave.scriptCount)), fetchPrevTxouts: false)
            _ = try scannerWallet.applyUpdateEvents(update: update)

            let extRange = wave.externalIndices.first.flatMap { first in wave.externalIndices.last.map { first...$0 } }
            let intRange = wave.internalIndices.first.flatMap { first in wave.internalIndices.last.map { first...$0 } }
            let maxExt = scannerWallet.listOutput()
                .filter { $0.keychain == .external && (extRange?.contains($0.derivationIndex) ?? false) }
                .map(\.derivationIndex)
                .max()
            let maxInt = scannerWallet.listOutput()
                .filter { $0.keychain == .internal && (intRange?.contains($0.derivationIndex) ?? false) }
                .map(\.derivationIndex)
                .max()

            if let maxExt { _ = activeWallet.revealAddressesTo(keychain: .external, index: maxExt) }
            if let maxInt { _ = activeWallet.revealAddressesTo(keychain: .internal, index: maxInt) }

            let activeEvents = try activeWallet.applyUpdateEvents(update: update)
            planner.recordCompletedWave(wave, highestUsedExternalIndex: maxExt, highestUsedInternalIndex: maxInt)

            let hasTxEvent = activeEvents.contains { event in
                switch event {
                case .txConfirmed, .txUnconfirmed, .txReplaced, .txDropped: return true
                default: return false
                }
            }
            if hasTxEvent {
                let txids = activeWallet.transactions().map { $0.transaction.computeTxid().description }
                XCTAssertEqual(txids.count, Set(txids).count, "No duplicate txids across waves")
                emittedCounts.append(txids.count)
                emittedBalances.append(activeWallet.balance().total.toSat())
            }
            // Atomic persistence invariant: never persist mid-scan!
            XCTAssertEqual(persistence.persistCallCount, 0)
        }

        // Transactions arrived progressively across 3 separate waves (3 -> 4 -> 5), with empty deep waves suppressed!
        XCTAssertEqual(emittedCounts, [3, 4, 5])
        XCTAssertEqual(emittedBalances, [35_000, 65_000, 105_000])

        // Exact revealed indices: external up to 42 (next=43), internal up to 1 (next=2) — NEVER speculative tail!
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .external), 43)
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .internal), 2)

        // Single atomic persist only at scan completion.
        _ = try activeWallet.persist(persister: Persister.custom(persistence: persistence))
        XCTAssertEqual(persistence.persistCallCount, 1)
    }

    func testProgressiveWindowedFullScanReconcilesParentOutputAcrossWaves() throws {
        // Wave 0 (0..<5) discovers spend tx T2 via change on internal index 0 (transiently sees +change, fee=nil).
        // Wave 1 (5..<20) discovers parent funding tx T1 on external index 15 -> T2 MUST reconcile to exact negative delta & fee!
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )

        let fundingSats: UInt64 = 150_000
        let spendSats: UInt64 = 50_000
        let receive15Script = try external.deriveAddress(index: 15, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(recipientScript: receive15Script, valueSatoshis: fundingSats)
        let fundingTxid = fundingTx.computeTxid()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid.description, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block1Hash = try BlockHash.fromString(hex: block1HashHex)
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)

        let builderChangeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: 1, hash: block1Hash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [Anchor(
                    confirmationBlockTime: ConfirmationBlockTime(
                        blockId: BlockId(height: 1, hash: block1Hash),
                        confirmationTime: 1_720_000_000
                    ),
                    txid: fundingTxid
                )],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 15])
        )
        let builderWallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: builderChangeSet))
        )

        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: spendSats))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: builderWallet)
        let expectedFee = try psbt.fee()
        XCTAssertTrue(try builderWallet.sign(psbt: psbt, signOptions: nil))
        let spendTx = try psbt.extractTx()
        let spendTxid = spendTx.computeTxid()
        let change0Script = try internalDesc.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let block2Header = makeSyntheticHeader(
            merkleRootTxidHex: spendTxid.description,
            timestamp: 1_720_000_600,
            prevBlockHashHex: block1HashHex
        )

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 2,
            headerByHeight: [
                0: LoopbackElectrumStubServer.genesisHeaderHex,
                1: block1Header.map { String(format: "%02x", $0) }.joined(),
                2: block2Header.map { String(format: "%02x", $0) }.joined(),
            ],
            historyByScripthash: [
                electrumScriptHashHex(for: receive15Script): [
                    (txHash: fundingTxid.description, height: 1),
                    (txHash: spendTxid.description, height: 2),
                ],
                electrumScriptHashHex(for: change0Script): [
                    (txHash: spendTxid.description, height: 2),
                ],
            ],
            txHexByTxid: [
                fundingTxid.description: fundingTx.serialize().map { String(format: "%02x", $0) }.joined(),
                spendTxid.description: spendTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { stub.stop() }

        let activeWallet = try Wallet(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            persister: try Persister.newInMemory()
        )
        let scannerWallet = try Wallet(
            descriptor: try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .external), networkKind: .main),
            changeDescriptor: try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .internal), networkKind: .main),
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 0
        )
        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )

        var planner = ProgressiveFullScanPlanner(stopGap: 20)

        // Wave 0 (0..<5): discovers T2 on internal 0 (provisional delta > 0, fee = nil).
        let w0 = try XCTUnwrap(planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false))
        _ = scannerWallet.revealAddressesTo(keychain: .external, index: w0.externalIndices.last!)
        _ = scannerWallet.revealAddressesTo(keychain: .internal, index: w0.internalIndices.last!)
        let u0 = try client.sync(
            request: try scannerWallet.startSyncWithSpkIndices(externalIndices: w0.externalIndices, internalIndices: w0.internalIndices).build(),
            batchSize: 10,
            fetchPrevTxouts: false
        )
        _ = try scannerWallet.applyUpdateEvents(update: u0)
        let w0MaxInt = scannerWallet.listOutput().filter { $0.keychain == .internal }.map(\.derivationIndex).max()
        XCTAssertEqual(w0MaxInt, 0)
        _ = activeWallet.revealAddressesTo(keychain: .internal, index: 0)
        _ = try activeWallet.applyUpdateEvents(update: u0)
        planner.recordCompletedWave(w0, highestUsedExternalIndex: nil, highestUsedInternalIndex: w0MaxInt)

        let provisionalSpend = try XCTUnwrap(activeWallet.txDetails(txid: spendTxid))
        XCTAssertGreaterThan(provisionalSpend.balanceDelta, 0)
        XCTAssertNil(provisionalSpend.fee)

        // Populate Electrum caches from Wave 0 so Wave 1 does not re-download T2 or its Merkle proof!
        client.populateTxCache(txs: [spendTx])
        if let canonical = try? activeWallet.getTx(txid: spendTxid),
           case .confirmed(let bt, let tr) = canonical.chainPosition, tr == nil {
            client.populateAnchorCache(anchors: [TxAnchor(txid: spendTxid, anchor: bt)])
        }
        _ = stub.resetCounts()

        // Wave 1 (5..<20): discovers T1 on external 15 -> T2 reconciles immediately!
        let w1 = try XCTUnwrap(planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false))
        _ = scannerWallet.revealAddressesTo(keychain: .external, index: w1.externalIndices.last!)
        _ = scannerWallet.revealAddressesTo(keychain: .internal, index: w1.internalIndices.last!)
        let u1 = try client.sync(
            request: try scannerWallet.startSyncWithSpkIndices(externalIndices: w1.externalIndices, internalIndices: w1.internalIndices).build(),
            batchSize: 30,
            fetchPrevTxouts: false
        )
        _ = try scannerWallet.applyUpdateEvents(update: u1)
        let w1MaxExt = scannerWallet.listOutput().filter { $0.keychain == .external }.map(\.derivationIndex).max()
        XCTAssertEqual(w1MaxExt, 15)
        _ = activeWallet.revealAddressesTo(keychain: .external, index: 15)
        _ = try activeWallet.applyUpdateEvents(update: u1)

        // Verify Wave 1 only fetched T1 (1 tx + 1 merkle), NOT T2 again!
        let w1Counts = stub.resetCounts()
        XCTAssertEqual(w1Counts["blockchain.transaction.get"], 1, "Wave 1 must reuse cached T2 from Wave 0")
        XCTAssertEqual(w1Counts["blockchain.transaction.get_merkle"], 1, "Wave 1 must reuse cached Merkle proof for T2")

        let reconciledSpend = try XCTUnwrap(activeWallet.txDetails(txid: spendTxid))
        XCTAssertEqual(reconciledSpend.sent.toSat(), fundingSats)
        XCTAssertEqual(reconciledSpend.balanceDelta, -Int64(spendSats + expectedFee))
        XCTAssertEqual(reconciledSpend.fee?.toSat(), expectedFee)
        XCTAssertEqual(activeWallet.balance().confirmed.toSat(), fundingSats - spendSats - expectedFee)
    }

    func testCrossWaveSingleTransactionTouchingTwoIndicesIndexesBothAndPreservesExactBalance() throws {
        // Single transaction paying BOTH external index 0 (Wave 0) AND external index 40 (past default lookahead=25).
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let script0 = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let script40 = try external.deriveAddress(index: 40, network: .bitcoin).scriptPubkey()
        let twoOutTx = try makeSyntheticTwoOutputTransaction(
            output0Script: script0,
            output0Sats: 25_000,
            output1Script: script40,
            output1Sats: 35_000
        )
        let txid = twoOutTx.computeTxid().description
        let txHex = twoOutTx.serialize().map { String(format: "%02x", $0) }.joined()

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 0,
            headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex],
            historyByScripthash: [
                electrumScriptHashHex(for: script0): [(txHash: txid, height: 0)],
                electrumScriptHashHex(for: script40): [(txHash: txid, height: 0)],
            ],
            txHexByTxid: [txid: txHex]
        )
        defer { stub.stop() }

        let activeWallet = try Wallet(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: UInt32(WalletAddressBook.fullScanStopGap)
        )
        _ = activeWallet.revealAddressesTo(keychain: .external, index: 0)
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .external), 1)
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .internal), 0)

        let scannerWallet = try Wallet(
            descriptor: try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .external), networkKind: .main),
            changeDescriptor: try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .internal), networkKind: .main),
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 0
        )
        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )

        // Wave 0: 0..<5 -> discovers twoOutTx via script0. With lookahead=101, activeWallet IMMEDIATELY
        // indexes BOTH output 0 (index 0) and output 1 (index 40), advancing nextDerivationIndex to 41!
        _ = scannerWallet.revealAddressesTo(keychain: .external, index: 4)
        let u0 = try client.sync(
            request: try scannerWallet.startSyncWithSpkIndices(externalIndices: Array(0..<5), internalIndices: []).build(),
            batchSize: 10,
            fetchPrevTxouts: false
        )
        _ = try scannerWallet.applyUpdateEvents(update: u0)
        _ = try activeWallet.applyUpdateEvents(update: u0)

        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .external), 41)
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .internal), 0)
        XCTAssertEqual(activeWallet.balance().total.toSat(), 60_000)
        XCTAssertEqual(activeWallet.transactions().count, 1)

        // Wave covering 35..<50: activeWallet.listOutput() reports index 40 as used so stop-gap resets!
        let usedIn35to49 = activeWallet.listOutput()
            .filter { $0.keychain == .external && (35...49).contains($0.derivationIndex) }
            .map(\.derivationIndex)
            .max()
        XCTAssertEqual(usedIn35to49, 40)
    }

    func testProgressiveChunkedIncrementalSyncPrioritizesActiveIndicesAndMidScanCancelLeavesPersistenceClean() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let script44 = try external.deriveAddress(index: 44, network: .bitcoin).scriptPubkey()
        let script3 = try external.deriveAddress(index: 3, network: .bitcoin).scriptPubkey()
        let recentTx = try makeSyntheticFundingTransaction(recipientScript: script44, valueSatoshis: 80_000, prevoutVout: 44)
        let reusedOldTx = try makeSyntheticFundingTransaction(recipientScript: script3, valueSatoshis: 12_000, prevoutVout: 3)

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 0,
            headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex],
            historyByScripthash: [
                electrumScriptHashHex(for: script44): [(txHash: recentTx.computeTxid().description, height: 0)],
                electrumScriptHashHex(for: script3): [(txHash: reusedOldTx.computeTxid().description, height: 0)],
            ],
            txHexByTxid: [
                recentTx.computeTxid().description: recentTx.serialize().map { String(format: "%02x", $0) }.joined(),
                reusedOldTx.computeTxid().description: reusedOldTx.serialize().map { String(format: "%02x", $0) }.joined(),
            ]
        )
        defer { stub.stop() }

        let initialChangeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: try BlockHash.fromString(hex: Self.mainnetGenesisHash)),
            ]),
            txGraph: TxGraphChangeSet(txs: [], txouts: [:], anchors: [], lastSeen: [:], firstSeen: [:], lastEvicted: [:]),
            indexer: IndexerChangeSet(lastRevealed: [external.descriptorId(): 44])
        )
        let persistence = CountingTestPersistence(initialChangeSet: initialChangeSet)
        let wallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: Persister.custom(persistence: persistence)
        )
        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )

        let chunks = try XCTUnwrap(
            ProgressiveIncrementalSyncPlanner.planChunks(
                nextExternalIndex: 45,
                nextInternalIndex: 0,
                priorityExternalIndices: [0, 44],
                priorityInternalIndices: [],
                transport: .electrum,
                capability: .rateLimited,
                torEnabled: false,
                hasUnconfirmedTransactions: false
            )
        )
        XCTAssertGreaterThanOrEqual(chunks.count, 3)

        // Chunk 0 (priority active indices) discovers the newest tx at index 44 immediately!
        let u0 = try client.sync(
            request: try wallet.startSyncWithSpkIndices(
                externalIndices: chunks[0].externalIndices,
                internalIndices: chunks[0].internalIndices
            ).build(),
            batchSize: 20,
            fetchPrevTxouts: false
        )
        _ = try wallet.applyUpdateEvents(update: u0)
        XCTAssertEqual(wallet.balance().total.toSat(), 80_000)
        XCTAssertEqual(persistence.persistCallCount, 0, "Mid-scan cancel before completion must leave persistence untouched")

        // Simulate completing the remaining chunks -> older reused address at index 3 arrives in later wave.
        for chunk in chunks.dropFirst() {
            let u = try client.sync(
                request: try wallet.startSyncWithSpkIndices(
                    externalIndices: chunk.externalIndices,
                    internalIndices: chunk.internalIndices
                ).build(),
                batchSize: 20,
                fetchPrevTxouts: false
            )
            _ = try wallet.applyUpdateEvents(update: u)
        }
        XCTAssertEqual(wallet.balance().total.toSat(), 92_000)
        XCTAssertEqual(wallet.transactions().count, 2)
    }

    func testParallelSpeculativeWave0AndTailMergeCleanlyWithCrossWaveTxAndExactRevealedIndices() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )

        let spkExt2 = try external.deriveAddress(index: 2, network: .bitcoin).scriptPubkey()
        let spkExt7 = try external.deriveAddress(index: 7, network: .bitcoin).scriptPubkey()
        let spkInt18 = try internalDesc.deriveAddress(index: 18, network: .bitcoin).scriptPubkey()
        let spkExt45 = try external.deriveAddress(index: 45, network: .bitcoin).scriptPubkey()

        let txA = try makeSyntheticFundingTransaction(recipientScript: spkExt2, valueSatoshis: 40_000, prevoutVout: 1)
        let txCross = try makeSyntheticTwoOutputTransaction(
            output0Script: spkExt7,
            output0Sats: 15_000,
            output1Script: spkInt18,
            output1Sats: 25_000
        )
        let txB = try makeSyntheticFundingTransaction(recipientScript: spkExt45, valueSatoshis: 60_000, prevoutVout: 2)

        let txAHex = txA.serialize().map { String(format: "%02x", $0) }.joined()
        let txCrossHex = txCross.serialize().map { String(format: "%02x", $0) }.joined()
        let txBHex = txB.serialize().map { String(format: "%02x", $0) }.joined()

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 0,
            headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex],
            historyByScripthash: [
                electrumScriptHashHex(for: spkExt2): [(txHash: txA.computeTxid().description, height: 0)],
                electrumScriptHashHex(for: spkExt7): [(txHash: txCross.computeTxid().description, height: 0)],
                electrumScriptHashHex(for: spkInt18): [(txHash: txCross.computeTxid().description, height: 0)],
                electrumScriptHashHex(for: spkExt45): [(txHash: txB.computeTxid().description, height: 0)],
            ],
            txHexByTxid: [
                txA.computeTxid().description: txAHex,
                txCross.computeTxid().description: txCrossHex,
                txB.computeTxid().description: txBHex,
            ]
        )
        defer { stub.stop() }

        let activeWallet = try Wallet(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 101
        )
        _ = activeWallet.revealAddressesTo(keychain: .external, index: 0)

        let extPub = try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .external), networkKind: .main)
        let intPub = try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .internal), networkKind: .main)
        let scannerWallet = try Wallet(
            descriptor: extPub,
            changeDescriptor: intPub,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 0
        )

        var planner = ProgressiveFullScanPlanner(stopGap: 101, minExternalCoverage: 1, minInternalCoverage: 0)
        let wave0 = try XCTUnwrap(planner.nextWave(transport: .electrum, capability: .highThroughput, torEnabled: false))
        let tailWave = try XCTUnwrap(planner.speculativeInitialTailWave(transport: .electrum, capability: .highThroughput, torEnabled: false))

        // Reveal full speculative range ONLY on scannerWallet before building both parallel SyncRequests.
        _ = scannerWallet.revealAddressesTo(keychain: .external, index: tailWave.externalIndices.last!)
        _ = scannerWallet.revealAddressesTo(keychain: .internal, index: tailWave.internalIndices.last!)

        let req0 = try scannerWallet.startSyncWithSpkIndices(
            externalIndices: wave0.externalIndices,
            internalIndices: wave0.internalIndices
        ).build()
        let reqTail = try scannerWallet.startSyncWithSpkIndices(
            externalIndices: tailWave.externalIndices,
            internalIndices: tailWave.internalIndices
        ).build()

        let batchSize = SyncOptimizationPolicy.electrumSyncBatchSize(capability: .highThroughput)
        XCTAssertEqual(batchSize, 150)

        // Execute Wave 0 and speculative Wave-1 tail concurrently over two separate connections to the same server.
        let group = DispatchGroup()
        let resultLock = NSLock()
        var update0Result: Result<Update, Error>?
        var updateTailResult: Result<Update, Error>?

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            do {
                let c0 = try ElectrumClient(url: "tcp://127.0.0.1:\(stub.port)", socks5: nil, timeout: 5, retry: 0, validateDomain: false)
                let u = try c0.sync(request: req0, batchSize: batchSize, fetchPrevTxouts: false)
                resultLock.lock(); update0Result = .success(u); resultLock.unlock()
            } catch {
                resultLock.lock(); update0Result = .failure(error); resultLock.unlock()
            }
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            do {
                let c1 = try ElectrumClient(url: "tcp://127.0.0.1:\(stub.port)", socks5: nil, timeout: 5, retry: 0, validateDomain: false)
                let u = try c1.sync(request: reqTail, batchSize: batchSize, fetchPrevTxouts: false)
                resultLock.lock(); updateTailResult = .success(u); resultLock.unlock()
            } catch {
                resultLock.lock(); updateTailResult = .failure(error); resultLock.unlock()
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        let u0 = try XCTUnwrap(update0Result).get()
        let uTail = try XCTUnwrap(updateTailResult).get()

        // Apply Wave 0 first (instant first paint) — reveal ONLY actually-used indices in 0..<10 on activeWallet.
        _ = try scannerWallet.applyUpdateEvents(update: u0)
        _ = activeWallet.revealAddressesTo(keychain: .external, index: 7)
        _ = try activeWallet.applyUpdateEvents(update: u0)
        planner.recordCompletedWave(wave0, highestUsedExternalIndex: 7, highestUsedInternalIndex: nil)
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .external), 8, "Unused indices 8..9 must not be revealed")
        XCTAssertEqual(activeWallet.transactions().count, 2)

        // Apply concurrently prefetched tail update (10..<101) — deduplicates txCross and indexes txB + change index 18.
        _ = try scannerWallet.applyUpdateEvents(update: uTail)
        _ = activeWallet.revealAddressesTo(keychain: .external, index: 45)
        _ = activeWallet.revealAddressesTo(keychain: .internal, index: 18)
        _ = try activeWallet.applyUpdateEvents(update: uTail)
        planner.recordCompletedWave(tailWave, highestUsedExternalIndex: 45, highestUsedInternalIndex: 18)

        XCTAssertEqual(activeWallet.balance().total.toSat(), 140_000)
        XCTAssertEqual(activeWallet.transactions().count, 3)
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .external), 46, "Speculative empty tail 46..100 must NEVER be revealed")
        XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .internal), 19, "Speculative empty tail 19..100 must NEVER be revealed")
        XCTAssertEqual(planner.externalCursor, 101)
        XCTAssertEqual(planner.internalCursor, 101)
        XCTAssertEqual(planner.consecutiveEmptyExternal, 55)
        XCTAssertEqual(planner.consecutiveEmptyInternal, 82)
    }

    func testSingleKeyWIFWalletWithManyTransactionsSyncsWithFullBatchSizeNotBatchSize1() throws {
        let wif = "KyZpNDKnfs94vbrwhJneDi77V6jF64PWPF8x5cdJb8ifgg2DUc9d"
        let desc = try Descriptor(descriptor: "wpkh(\(wif))", networkKind: .main)
        let spk = try desc.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let sh = electrumScriptHashHex(for: spk)

        var history: [(txHash: String, height: Int)] = []
        var txHexByTxid: [String: String] = [:]
        var expectedTotal: UInt64 = 0
        for i in 0..<25 {
            let sats = UInt64(1_000 + i * 100)
            let tx = try makeSyntheticFundingTransaction(
                recipientScript: spk,
                valueSatoshis: sats,
                prevoutVout: UInt32(i + 1)
            )
            let txid = tx.computeTxid().description
            history.append((txHash: txid, height: 0))
            txHexByTxid[txid] = tx.serialize().map { String(format: "%02x", $0) }.joined()
            expectedTotal += sats
        }

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 0,
            headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex],
            historyByScripthash: [sh: history],
            txHexByTxid: txHexByTxid
        )
        defer { stub.stop() }

        let wallet = try Wallet.createSingle(
            descriptor: desc,
            network: .bitcoin,
            persister: try Persister.newInMemory()
        )
        _ = wallet.revealAddressesTo(keychain: .external, index: 0)

        let client = try ElectrumClient(
            url: "tcp://127.0.0.1:\(stub.port)",
            socks5: nil,
            timeout: 5,
            retry: 0,
            validateDomain: false
        )
        let batchSize = SyncOptimizationPolicy.electrumSyncBatchSize(capability: .highThroughput)
        XCTAssertEqual(batchSize, 150)

        let update = try client.sync(
            request: try wallet.startSyncWithRevealedSpks().build(),
            batchSize: batchSize,
            fetchPrevTxouts: false
        )
        try wallet.applyUpdate(update: update)

        XCTAssertEqual(wallet.balance().total.toSat(), expectedTotal)
        XCTAssertEqual(wallet.transactions().count, 25)
    }

    func testParallelSpeculativeWave0AndTailHandleConcurrentBlockAdvanceTipLagAndReorg() throws {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let spkExt1 = try external.deriveAddress(index: 1, network: .bitcoin).scriptPubkey()
        let spkExt25 = try external.deriveAddress(index: 25, network: .bitcoin).scriptPubkey()

        let tx1 = try makeSyntheticFundingTransaction(recipientScript: spkExt1, valueSatoshis: 30_000, prevoutVout: 11)
        let tx2 = try makeSyntheticFundingTransaction(recipientScript: spkExt25, valueSatoshis: 70_000, prevoutVout: 22)
        let tx1id = tx1.computeTxid().description
        let tx2id = tx2.computeTxid().description
        let tx1Hex = tx1.serialize().map { String(format: "%02x", $0) }.joined()
        let tx2Hex = tx2.serialize().map { String(format: "%02x", $0) }.joined()

        let block1Header = makeSyntheticHeader(merkleRootTxidHex: tx2id, timestamp: 1_720_000_000)
        let block1HashHex = doubleSHA256DisplayHex(block1Header)
        let block2AHeader = makeSyntheticHeader(merkleRootTxidHex: tx1id, timestamp: 1_720_000_600, prevBlockHashHex: block1HashHex)
        let block1Hex = block1Header.map { String(format: "%02x", $0) }.joined()
        let block2AHex = block2AHeader.map { String(format: "%02x", $0) }.joined()

        // Case A: Wave 0 sees tip height 2 (tx1 confirmed in block 2A, no tx in block 1 -> wallet checkpoints = [0, 2]),
        // while concurrent Tail saw tip height 1 (lagging 1 block behind, tx2 confirmed in block 1 -> checkpoints = [0, 1]).
        do {
            let stubTip2 = try LoopbackElectrumStubServer(
                tipHeight: 2,
                headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex, 1: block1Hex, 2: block2AHex],
                historyByScripthash: [
                    electrumScriptHashHex(for: spkExt1): [(txHash: tx1id, height: 2)],
                    electrumScriptHashHex(for: spkExt25): [(txHash: tx2id, height: 1)],
                ],
                txHexByTxid: [tx1id: tx1Hex, tx2id: tx2Hex]
            )
            defer { stubTip2.stop() }

            let stubTip1 = try LoopbackElectrumStubServer(
                tipHeight: 1,
                headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex, 1: block1Hex],
                historyByScripthash: [
                    electrumScriptHashHex(for: spkExt25): [(txHash: tx2id, height: 1)],
                ],
                txHexByTxid: [tx1id: tx1Hex, tx2id: tx2Hex]
            )
            defer { stubTip1.stop() }

            let activeWallet = try Wallet(descriptor: external, changeDescriptor: internalDesc, network: .bitcoin, persister: try Persister.newInMemory(), lookahead: 101)
            let scannerWallet = try Wallet(
                descriptor: try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .external), networkKind: .main),
                changeDescriptor: try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .internal), networkKind: .main),
                network: .bitcoin,
                persister: try Persister.newInMemory(),
                lookahead: 0
            )
            _ = scannerWallet.revealAddressesTo(keychain: .external, index: 100)
            _ = scannerWallet.revealAddressesTo(keychain: .internal, index: 100)

            let req0 = try scannerWallet.startSyncWithSpkIndices(externalIndices: Array(0..<10), internalIndices: Array(0..<10)).build()
            let reqTail = try scannerWallet.startSyncWithSpkIndices(externalIndices: Array(10..<101), internalIndices: Array(10..<101)).build()

            let c0 = try ElectrumClient(url: "tcp://127.0.0.1:\(stubTip2.port)", socks5: nil, timeout: 5, retry: 0, validateDomain: false)
            let cTail = try ElectrumClient(url: "tcp://127.0.0.1:\(stubTip1.port)", socks5: nil, timeout: 5, retry: 0, validateDomain: false)

            let u0 = try c0.sync(request: req0, batchSize: 150, fetchPrevTxouts: false)
            let uTail = try cTail.sync(request: reqTail, batchSize: 150, fetchPrevTxouts: false)

            _ = try scannerWallet.applyUpdateEvents(update: u0)
            _ = activeWallet.revealAddressesTo(keychain: .external, index: 1)
            _ = try activeWallet.applyUpdateEvents(update: u0)
            XCTAssertEqual(activeWallet.latestCheckpoint().height, 2)
            // Applying lagging tip-1 uTail after tip-2 u0 must NOT regress chain tip below height 2
            // and must retain both confirmed transactions.
            _ = try scannerWallet.applyUpdateEvents(update: uTail)
            _ = activeWallet.revealAddressesTo(keychain: .external, index: 25)
            _ = try activeWallet.applyUpdateEvents(update: uTail)

            XCTAssertEqual(activeWallet.latestCheckpoint().height, 2, "Lagging tail update must NOT regress chain tip below height 2")
            XCTAssertEqual(activeWallet.balance().confirmed.toSat(), 100_000)
            XCTAssertEqual(activeWallet.transactions().count, 2)
        }

        // Case B: 1-block competing reorg where Wave 0 confirmed tx1 in block 2A, and concurrent Tail sees competing block 2B (tx2 in 2B)!
        do {
            let block1ForReorg = makeSyntheticHeader(merkleRootTxidHex: tx1id, timestamp: 1_720_000_000)
            let block1ForReorgHashHex = doubleSHA256DisplayHex(block1ForReorg)
            let block2AReorg = makeSyntheticHeader(merkleRootTxidHex: tx1id, timestamp: 1_720_000_600, prevBlockHashHex: block1ForReorgHashHex)
            let block2BReorg = makeSyntheticHeader(merkleRootTxidHex: tx2id, timestamp: 1_720_000_900, prevBlockHashHex: block1ForReorgHashHex)
            let block1ReorgHex = block1ForReorg.map { String(format: "%02x", $0) }.joined()
            let block2AReorgHex = block2AReorg.map { String(format: "%02x", $0) }.joined()
            let block2BReorgHex = block2BReorg.map { String(format: "%02x", $0) }.joined()

            let stub2A = try LoopbackElectrumStubServer(
                tipHeight: 2,
                headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex, 1: block1ReorgHex, 2: block2AReorgHex],
                historyByScripthash: [
                    electrumScriptHashHex(for: spkExt1): [(txHash: tx1id, height: 2)],
                    electrumScriptHashHex(for: spkExt25): [(txHash: tx2id, height: 2)],
                ],
                txHexByTxid: [tx1id: tx1Hex, tx2id: tx2Hex]
            )
            defer { stub2A.stop() }

            let stub2B = try LoopbackElectrumStubServer(
                tipHeight: 2,
                headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex, 1: block1ReorgHex, 2: block2BReorgHex],
                historyByScripthash: [
                    electrumScriptHashHex(for: spkExt1): [(txHash: tx1id, height: 0)],
                    electrumScriptHashHex(for: spkExt25): [(txHash: tx2id, height: 2)],
                ],
                txHexByTxid: [tx1id: tx1Hex, tx2id: tx2Hex]
            )
            defer { stub2B.stop() }

            let activeWallet = try Wallet(descriptor: external, changeDescriptor: internalDesc, network: .bitcoin, persister: try Persister.newInMemory(), lookahead: 101)
            let scannerWallet = try Wallet(
                descriptor: try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .external), networkKind: .main),
                changeDescriptor: try Descriptor(descriptor: activeWallet.publicDescriptor(keychain: .internal), networkKind: .main),
                network: .bitcoin,
                persister: try Persister.newInMemory(),
                lookahead: 0
            )
            _ = scannerWallet.revealAddressesTo(keychain: .external, index: 100)
            _ = scannerWallet.revealAddressesTo(keychain: .internal, index: 100)

            let req0 = try scannerWallet.startSyncWithSpkIndices(externalIndices: Array(0..<10), internalIndices: Array(0..<10)).build()
            let reqTail = try scannerWallet.startSyncWithSpkIndices(externalIndices: Array(10..<101), internalIndices: Array(10..<101)).build()

            let c0 = try ElectrumClient(url: "tcp://127.0.0.1:\(stub2A.port)", socks5: nil, timeout: 5, retry: 0, validateDomain: false)
            let cTail = try ElectrumClient(url: "tcp://127.0.0.1:\(stub2B.port)", socks5: nil, timeout: 5, retry: 0, validateDomain: false)

            let u0 = try c0.sync(request: req0, batchSize: 150, fetchPrevTxouts: false)
            let uTail = try cTail.sync(request: reqTail, batchSize: 150, fetchPrevTxouts: false)

            _ = try scannerWallet.applyUpdateEvents(update: u0)
            _ = activeWallet.revealAddressesTo(keychain: .external, index: 1)
            _ = try activeWallet.applyUpdateEvents(update: u0)
            XCTAssertEqual(activeWallet.balance().confirmed.toSat(), 30_000)

            _ = try scannerWallet.applyUpdateEvents(update: uTail)
            _ = activeWallet.revealAddressesTo(keychain: .external, index: 25)
            _ = try activeWallet.applyUpdateEvents(update: uTail)

            // BDK reorgs LocalChain cleanly onto block 2B: tx2 (70k) is confirmed in 2B while
            // orphaned tx1 (30k) stays tracked as unconfirmed (total = 100k, zero lost transactions,
            // and unused tail indices 26..100 remain unrevealed).
            XCTAssertEqual(activeWallet.latestCheckpoint().height, 2)
            XCTAssertEqual(activeWallet.latestCheckpoint().hash.description, doubleSHA256DisplayHex(block2BReorg))
            XCTAssertEqual(activeWallet.balance().confirmed.toSat(), 70_000)
            XCTAssertEqual(activeWallet.balance().total.toSat(), 100_000)
            XCTAssertEqual(activeWallet.transactions().count, 2)
            XCTAssertEqual(activeWallet.nextDerivationIndex(keychain: .external), 26)
        }
    }

    // MARK: - Ephemeral Signing & Public-Descriptor SQLite Reopen Regressions

    func testHDBIP84PublicDescriptorReopensLegacySecretDBAndSignsViaEphemeralWallet() throws {
        let (externalSecret, internalSecret) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let externalPublic = externalSecret.asPublic()
        let internalPublic = internalSecret.asPublic()

        // Public descriptors must preserve descriptorId() and strip private key material.
        XCTAssertEqual(externalPublic.descriptorId().description, externalSecret.descriptorId().description)
        XCTAssertEqual(internalPublic.descriptorId().description, internalSecret.descriptorId().description)
        XCTAssertFalse(externalPublic.description.lowercased().contains("xprv"))
        XCTAssertFalse(internalPublic.description.lowercased().contains("xprv"))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("breaker-hd-public-reopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbPath = tempDir.appendingPathComponent("hd-wallet.sqlite").path

        // Seed a legacy secret-descriptor SQLite wallet with a confirmed 100,000 sat UTXO.
        let spk0 = try externalSecret.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: spk0,
            valueSatoshis: 100_000,
            prevoutVout: 0
        )
        let fundingTxid = fundingTx.computeTxid().description
        let fundingTxHex = fundingTx.serialize().map { String(format: "%02x", $0) }.joined()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid, timestamp: 1_720_000_000)
        let block1Hex = block1Header.map { String(format: "%02x", $0) }.joined()

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex, 1: block1Hex],
            historyByScripthash: [electrumScriptHashHex(for: spk0): [(txHash: fundingTxid, height: 1)]],
            txHexByTxid: [fundingTxid: fundingTxHex]
        )
        defer { stub.stop() }

        do {
            let legacyPersister = try Persister.newSqlite(path: dbPath)
            let legacyWallet = try Wallet(
                descriptor: externalSecret,
                changeDescriptor: internalSecret,
                network: .bitcoin,
                persister: legacyPersister,
                lookahead: 101
            )
            _ = legacyWallet.revealAddressesTo(keychain: .external, index: 0)
            let client = try ElectrumClient(
                url: "tcp://127.0.0.1:\(stub.port)",
                socks5: nil,
                timeout: 5,
                retry: 0,
                validateDomain: false
            )
            let update = try client.sync(
                request: try legacyWallet.startSyncWithRevealedSpks().build(),
                batchSize: 20,
                fetchPrevTxouts: false
            )
            try legacyWallet.applyUpdate(update: update)
            _ = try legacyWallet.persist(persister: legacyPersister)
            XCTAssertEqual(legacyWallet.balance().confirmed.toSat(), 100_000)
        }

        // Reopen the exact same SQLite DB using public descriptors only.
        let reopenedPersister = try Persister.newSqlite(path: dbPath)
        let publicWallet = try Wallet.load(
            descriptor: externalPublic,
            changeDescriptor: internalPublic,
            persister: reopenedPersister,
            lookahead: 101
        )
        XCTAssertEqual(publicWallet.balance().confirmed.toSat(), 100_000)
        XCTAssertEqual(publicWallet.listUnspent().count, 1)

        // Build PSBT on the public-descriptor wallet.
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 25_000))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: publicWallet)

        // Sign & finalize via a transient in-memory signing wallet with strict SignOptions (trustWitnessUtxo: false).
        let signingWallet = try Wallet(
            descriptor: externalSecret,
            changeDescriptor: internalSecret,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 0
        )
        let signOptions = SignOptions(
            trustWitnessUtxo: false,
            assumeHeight: nil,
            allowAllSighashes: false,
            tryFinalize: true,
            signWithTapInternalKey: true,
            allowGrinding: true
        )
        let finalized = try signingWallet.sign(psbt: psbt, signOptions: signOptions)
        XCTAssertTrue(finalized, "Transient HD signing wallet must finalize PSBT with trustWitnessUtxo == false")

        let maxRate = try FeeRate.fromSatPerVb(satVb: 2_000)
        let signedTx = try psbt.extractTxWithFeeRateLimit(maxFeeRate: maxRate)
        XCTAssertEqual(signedTx.input().count, 1)
        XCTAssertFalse(signedTx.input()[0].witness.isEmpty)
        XCTAssertEqual(signedTx.output().count, 2)
    }

    func testSingleKeyWIFDescriptorReopensLegacySecretDBAndSignsViaEphemeralWallet() throws {
        // Verify BOTH mainnet and testnet compressed WIFs construct via `wpkh(<wif>)` and support `.asPublic()`.
        let mainnetWIF = "KyZpNDKnfs94vbrwhJneDi77V6jF64PWPF8x5cdJb8ifgg2DUc9d"
        let testnetWIF = "cMahea7zqjxrtgAbB7LSGbcQUr1uX1ojuat9jZodMN87JcbXMTcA"
        _ = try WIFKey.validate(mainnetWIF, for: .mainnet)
        _ = try WIFKey.validate(testnetWIF, for: .testnet4)

        let testnetSecretDesc = try Descriptor(descriptor: "wpkh(\(testnetWIF))", networkKind: .test)
        let testnetPublicDesc = testnetSecretDesc.asPublic()
        XCTAssertEqual(testnetPublicDesc.descriptorId().description, testnetSecretDesc.descriptorId().description)
        XCTAssertFalse(testnetPublicDesc.description.contains(testnetWIF))
        let testnetAddr = try testnetPublicDesc.deriveAddress(index: 0, network: .testnet4).description
        XCTAssertEqual(try AddressValidator.validate(testnetAddr, for: .testnet4), testnetAddr)

        let mainnetSecretDesc = try Descriptor(descriptor: "wpkh(\(mainnetWIF))", networkKind: .main)
        let mainnetPublicDesc = mainnetSecretDesc.asPublic()
        XCTAssertEqual(mainnetPublicDesc.descriptorId().description, mainnetSecretDesc.descriptorId().description)
        XCTAssertFalse(mainnetPublicDesc.description.contains(mainnetWIF))
        let mainnetAddr = try mainnetPublicDesc.deriveAddress(index: 0, network: .bitcoin).description
        XCTAssertEqual(mainnetAddr, "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("breaker-wif-public-reopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbPath = tempDir.appendingPathComponent("wif-wallet.sqlite").path

        let spk = try mainnetSecretDesc.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: spk,
            valueSatoshis: 100_000,
            prevoutVout: 1
        )
        let fundingTxid = fundingTx.computeTxid().description
        let fundingTxHex = fundingTx.serialize().map { String(format: "%02x", $0) }.joined()
        let block1Header = makeSyntheticHeader(merkleRootTxidHex: fundingTxid, timestamp: 1_720_000_000)
        let block1Hex = block1Header.map { String(format: "%02x", $0) }.joined()

        let stub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex, 1: block1Hex],
            historyByScripthash: [electrumScriptHashHex(for: spk): [(txHash: fundingTxid, height: 1)]],
            txHexByTxid: [fundingTxid: fundingTxHex]
        )
        defer { stub.stop() }

        // Seed a legacy secret-descriptor single-key SQLite DB.
        do {
            let legacyPersister = try Persister.newSqlite(path: dbPath)
            let legacyWallet = try Wallet.createSingle(
                descriptor: mainnetSecretDesc,
                network: .bitcoin,
                persister: legacyPersister
            )
            _ = legacyWallet.revealAddressesTo(keychain: .external, index: 0)
            let client = try ElectrumClient(
                url: "tcp://127.0.0.1:\(stub.port)",
                socks5: nil,
                timeout: 5,
                retry: 0,
                validateDomain: false
            )
            let update = try client.sync(
                request: try legacyWallet.startSyncWithRevealedSpks().build(),
                batchSize: 20,
                fetchPrevTxouts: false
            )
            try legacyWallet.applyUpdate(update: update)
            _ = try legacyWallet.persist(persister: legacyPersister)
            XCTAssertEqual(legacyWallet.balance().confirmed.toSat(), 100_000)
        }

        // Reopen the legacy single-key SQLite DB using the public descriptor via `Wallet.loadSingle`.
        let reopenedPersister = try Persister.newSqlite(path: dbPath)
        let publicWallet = try Wallet.loadSingle(
            descriptor: mainnetPublicDesc,
            persister: reopenedPersister
        )
        XCTAssertEqual(publicWallet.balance().confirmed.toSat(), 100_000)
        XCTAssertEqual(publicWallet.listUnspent().count, 1)

        // Build PSBT on the public single-key wallet.
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let psbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: 30_000))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 5))
            .excludeUnconfirmed()
            .finish(wallet: publicWallet)

        // Sign & finalize via a transient in-memory single-key signing wallet with trustWitnessUtxo: false.
        let signingWallet = try Wallet.createSingle(
            descriptor: mainnetSecretDesc,
            network: .bitcoin,
            persister: try Persister.newInMemory()
        )
        let signOptions = SignOptions(
            trustWitnessUtxo: false,
            assumeHeight: nil,
            allowAllSighashes: false,
            tryFinalize: true,
            signWithTapInternalKey: true,
            allowGrinding: true
        )
        let finalized = try signingWallet.sign(psbt: psbt, signOptions: signOptions)
        XCTAssertTrue(finalized, "Transient single-key WIF signing wallet must finalize PSBT with trustWitnessUtxo == false")

        let maxRate = try FeeRate.fromSatPerVb(satVb: 2_000)
        let signedTx = try psbt.extractTxWithFeeRateLimit(maxFeeRate: maxRate)
        XCTAssertEqual(signedTx.input().count, 1)
        XCTAssertFalse(signedTx.input()[0].witness.isEmpty)
        XCTAssertEqual(signedTx.output().count, 2)
    }

    // MARK: - 6. RBF (Bump Fee & Attempt to Cancel) and CPFP Integration

    func testRBFBumpFeePreservesRecipientSignsWithTrustWitnessUtxoFalseAndEvictsOriginal() throws {
        let fundingSats: UInt64 = 100_000
        let spendSats: UInt64 = 30_000

        let (secretExt, secretInt) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let pubExt = secretExt.asPublic()
        let pubInt = secretInt.asPublic()

        // Fund a public-descriptor wallet (matching Breaker's zero-resident-key session).
        let receive0Script = try pubExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: fundingSats
        )
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)
        let confirmedHeight: UInt32 = 850_000
        let confirmedHash = try BlockHash.fromString(hex: Self.syntheticConfirmedBlockHash)
        let initialChangeSet = ChangeSet.fromAggregate(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: confirmedHeight, hash: confirmedHash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [
                    Anchor(
                        confirmationBlockTime: ConfirmationBlockTime(
                            blockId: BlockId(height: confirmedHeight, hash: confirmedHash),
                            confirmationTime: 1_720_000_000
                        ),
                        txid: fundingTx.computeTxid()
                    ),
                ],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [pubExt.descriptorId(): 0])
        )
        let wallet = try Wallet.load(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: initialChangeSet))
        )

        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let recipientBytes = Array(recipientScript.toBytes())

        // 1. Build and sign initial 2 sat/vB unconfirmed outgoing transaction.
        let origPsbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: spendSats))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 2))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        let origFeeSats = try origPsbt.fee()

        let transientSigner1 = try Wallet(
            descriptor: secretExt,
            changeDescriptor: secretInt,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 1
        )
        let signOptions = SignOptions(
            trustWitnessUtxo: false,
            assumeHeight: nil,
            allowAllSighashes: false,
            tryFinalize: true,
            signWithTapInternalKey: true,
            allowGrinding: true
        )
        XCTAssertTrue(try transientSigner1.sign(psbt: origPsbt, signOptions: signOptions))
        let origTx = origPsbt.extractTxUncheckedFeeRate()
        let origTxid = origTx.computeTxid()
        let origVsize = origTx.vsize()

        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: origTx, lastSeen: 1_750_000_000)])
        XCTAssertEqual(wallet.balance().total.toSat(), fundingSats - spendSats - origFeeSats)

        // 2. Build RBF Bump Fee replacement at 12 sat/vB via BumpFeeTxBuilder.
        let bumpPsbt = try BumpFeeTxBuilder(
            txid: origTxid,
            feeRate: try FeeRate.fromSatPerVb(satVb: 12)
        )
        .currentHeight(height: confirmedHeight)
        .setExactSequence(nsequence: RBFFeePolicy.rbfSequenceNumber)
        .finish(wallet: wallet)

        let bumpFeeSats = try bumpPsbt.fee()
        let unsignedBump = bumpPsbt.extractTxUncheckedFeeRate()
        let signedWeight = unsignedBump.weight() + 2 + UInt64(unsignedBump.input().count) * 108
        let estimatedVsize = max(1, (signedWeight + 3) / 4)

        try RBFFeePolicy.validateReplacement(
            originalFeeSatoshis: origFeeSats,
            originalVsize: origVsize,
            newFeeSatoshis: bumpFeeSats,
            newVsize: estimatedVsize
        )

        // Verify recipient output preserved and all remaining outputs are wallet-owned.
        let origExternalOutputs = [SendOutputVerifier.Output(script: recipientBytes, valueSatoshis: spendSats)]
        let bumpOutputs = unsignedBump.output().map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        let verifiedOutputs = try XCTUnwrap(
            SendOutputVerifier.verifyReplacementOutputsPreserved(
                originalExternalOutputs: origExternalOutputs,
                replacementOutputs: bumpOutputs,
                isOwnedByWallet: { bytes in
                    wallet.isMine(script: Script(rawOutputScript: Data(bytes)))
                }
            )
        )
        XCTAssertEqual(verifiedOutputs.externalTotalSatoshis, spendSats)
        XCTAssertGreaterThan(verifiedOutputs.changeTotalSatoshis, 0)

        // Sign via transient signer with strict trustWitnessUtxo: false.
        let transientSigner2 = try Wallet(
            descriptor: secretExt,
            changeDescriptor: secretInt,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 1
        )
        XCTAssertTrue(try transientSigner2.sign(psbt: bumpPsbt, signOptions: signOptions))
        let signedBumpTx = bumpPsbt.extractTxUncheckedFeeRate()
        let bumpTxid = signedBumpTx.computeTxid()
        XCTAssertNotEqual(bumpTxid.description, origTxid.description)

        // 3. Persist replacement locally -> BDK immediately evicts original tx with zero double-counting.
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: signedBumpTx, lastSeen: 1_750_000_010)])
        let canonicalTxids = Set(wallet.transactions().map { $0.transaction.computeTxid().description })
        XCTAssertTrue(canonicalTxids.contains(bumpTxid.description))
        XCTAssertFalse(canonicalTxids.contains(origTxid.description))
        XCTAssertEqual(wallet.balance().total.toSat(), fundingSats - spendSats - bumpFeeSats)
    }

    func testRBFBumpFeeSendMaxWithNoSpareUTXOFailsCleanlyWithoutShrinkingRecipient() throws {
        let fundingSats: UInt64 = 50_000
        let (wallet, _) = try makeFundedMainnetWallet(
            mnemonic: Self.bip84VectorMnemonic,
            fundingSatoshis: fundingSats
        )
        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()

        // Send Max leaves zero change and zero spare UTXOs.
        let drainPsbt = try TxBuilder()
            .drainWallet()
            .drainTo(script: recipientScript)
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 2))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        XCTAssertTrue(try wallet.sign(psbt: drainPsbt, signOptions: nil))
        let drainTx = drainPsbt.extractTxUncheckedFeeRate()
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: drainTx, lastSeen: 1_750_000_000)])

        XCTAssertThrowsError(
            try BumpFeeTxBuilder(
                txid: drainTx.computeTxid(),
                feeRate: try FeeRate.fromSatPerVb(satVb: 10)
            )
            .finish(wallet: wallet)
        ) { error in
            XCTAssertTrue(error is CreateTxError, "Expected CreateTxError when Send-Max has no change/spare UTXO, got \(error)")
        }
    }

    func testRBFAttemptToCancelSpendsOriginalInputsToOwnAddressAndEvictsOriginal() throws {
        let fundingSats: UInt64 = 100_000
        let spendSats: UInt64 = 30_000

        let (secretExt, secretInt) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let pubExt = secretExt.asPublic()
        let pubInt = secretInt.asPublic()

        let receive0Script = try pubExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: fundingSats
        )
        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)
        let confirmedHeight: UInt32 = 850_000
        let confirmedHash = try BlockHash.fromString(hex: Self.syntheticConfirmedBlockHash)
        let fundingAnchor = Anchor(
            confirmationBlockTime: ConfirmationBlockTime(
                blockId: BlockId(height: confirmedHeight, hash: confirmedHash),
                confirmationTime: 1_720_000_000
            ),
            txid: fundingTx.computeTxid()
        )
        let initialChangeSet = ChangeSet.fromAggregate(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: confirmedHeight, hash: confirmedHash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [fundingAnchor],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [pubExt.descriptorId(): 0])
        )
        let wallet = try Wallet.load(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: initialChangeSet))
        )

        let (recipientExt, _) = try makeBIP84Descriptors(
            mnemonic: Self.externalRecipientMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let recipientScript = try recipientExt.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()

        // 1. Broadcast an unconfirmed outgoing payment at 2 sat/vB.
        let origPsbt = try TxBuilder()
            .addRecipient(script: recipientScript, amount: Amount.fromSat(satoshi: spendSats))
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 2))
            .excludeUnconfirmed()
            .finish(wallet: wallet)
        let origFeeSats = try origPsbt.fee()

        let signer = try Wallet(
            descriptor: secretExt,
            changeDescriptor: secretInt,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 1
        )
        let signOptions = SignOptions(
            trustWitnessUtxo: false,
            assumeHeight: nil,
            allowAllSighashes: false,
            tryFinalize: true,
            signWithTapInternalKey: true,
            allowGrinding: true
        )
        XCTAssertTrue(try signer.sign(psbt: origPsbt, signOptions: signOptions))
        let origTx = origPsbt.extractTxUncheckedFeeRate()
        let origTxid = origTx.computeTxid()
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: origTx, lastSeen: 1_750_000_000)])

        // 2. Build Cancel PSBT via ephemeral in-memory public wallet seeded with original prevout txs
        // (WITHOUT origTx) so `TxBuilder.addUtxos + manuallySelectedOnly + drainTo` spends the exact
        // original inputs with full `non_witness_utxo` and `bip32_derivation`!
        let freshOwnAddress = wallet.nextUnusedAddress(keychain: .external)
        let freshOwnScript = freshOwnAddress.address.scriptPubkey()
        let origOutpoints = origTx.input().map(\.previousOutput)

        let cancelBuilderChangeSet = ChangeSet.fromAggregate(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            network: .bitcoin,
            localChain: LocalChainChangeSet(changes: [
                ChainChange(height: 0, hash: genesisHash),
                ChainChange(height: confirmedHeight, hash: confirmedHash),
            ]),
            txGraph: TxGraphChangeSet(
                txs: [fundingTx],
                txouts: [:],
                anchors: [fundingAnchor],
                lastSeen: [:],
                firstSeen: [:],
                lastEvicted: [:]
            ),
            indexer: IndexerChangeSet(lastRevealed: [pubExt.descriptorId(): freshOwnAddress.index])
        )
        let cancelBuilderWallet = try Wallet.load(
            descriptor: pubExt,
            changeDescriptor: pubInt,
            persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: cancelBuilderChangeSet))
        )

        let cancelPsbt = try TxBuilder()
            .addUtxos(outpoints: origOutpoints)
            .manuallySelectedOnly()
            .drainTo(script: freshOwnScript)
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 12))
            .setExactSequence(nsequence: RBFFeePolicy.rbfSequenceNumber)
            .finish(wallet: cancelBuilderWallet)

        let cancelFeeSats = try cancelPsbt.fee()
        let unsignedCancel = cancelPsbt.extractTxUncheckedFeeRate()
        let cancelOutputs = unsignedCancel.output().map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        XCTAssertEqual(cancelOutputs.count, 1)
        XCTAssertEqual(
            SendOutputVerifier.verifySelfOnlyOutputs(
                outputs: cancelOutputs,
                expectedTotalOutputSatoshis: fundingSats - cancelFeeSats,
                isOwnedByWallet: { bytes in
                    wallet.isMine(script: Script(rawOutputScript: Data(bytes)))
                }
            ),
            fundingSats - cancelFeeSats
        )
        try RBFFeePolicy.validateReplacement(
            originalFeeSatoshis: origFeeSats,
            originalVsize: origTx.vsize(),
            newFeeSatoshis: cancelFeeSats,
            newVsize: max(1, (unsignedCancel.weight() + 2 + UInt64(unsignedCancel.input().count) * 108 + 3) / 4)
        )

        // Sign via ephemeral signer with strict trustWitnessUtxo: false!
        let signer2 = try Wallet(
            descriptor: secretExt,
            changeDescriptor: secretInt,
            network: .bitcoin,
            persister: try Persister.newInMemory(),
            lookahead: 1
        )
        XCTAssertTrue(try signer2.sign(psbt: cancelPsbt, signOptions: signOptions))
        let signedCancelTx = cancelPsbt.extractTxUncheckedFeeRate()
        let cancelTxid = signedCancelTx.computeTxid()

        // Apply cancel tx -> original outgoing tx evicted immediately, balance equals funding - cancelFee!
        wallet.applyUnconfirmedTxs(unconfirmedTxs: [UnconfirmedTx(tx: signedCancelTx, lastSeen: 1_750_000_010)])
        let canonicalTxids = Set(wallet.transactions().map { $0.transaction.computeTxid().description })
        XCTAssertTrue(canonicalTxids.contains(cancelTxid.description))
        XCTAssertFalse(canonicalTxids.contains(origTxid.description))
        XCTAssertEqual(wallet.balance().total.toSat(), fundingSats - cancelFeeSats)
    }

    func testCPFPAccelerateIncomingComputesPackageFeeSignsAndSweepsToOwnAddress() throws {
        let incomingSats: UInt64 = 50_000
        let (wallet, _, unconfirmedIncoming, _) = try makeMultiUTXOMainnetWallet(
            confirmedAmounts: [],
            unconfirmedIncomingAmounts: [incomingSats]
        )
        let incomingUTXO = try XCTUnwrap(unconfirmedIncoming.first)
        let parentTx = try XCTUnwrap(wallet.getTx(txid: incomingUTXO.outpoint.txid)?.transaction)
        let parentVsize = parentTx.vsize()
        let parentFeeSats: UInt64 = parentVsize // 1 sat/vB

        let childVsize = CPFPFeeCalculator.estimatedChildVsize(inputCount: 1)
        let quote = try CPFPFeeCalculator.calculate(
            parentFeeSatoshis: parentFeeSats,
            parentVsize: parentVsize,
            childVsize: childVsize,
            totalInputSatoshis: incomingSats,
            targetPackageFeeRateSatPerVb: 15
        )

        let freshOwnAddress = wallet.nextUnusedAddress(keychain: .external)
        let freshOwnScript = freshOwnAddress.address.scriptPubkey()

        let cpfpPsbt = try TxBuilder()
            .addUtxos(outpoints: [incomingUTXO.outpoint])
            .manuallySelectedOnly()
            .drainTo(script: freshOwnScript)
            .feeAbsolute(feeAmount: Amount.fromSat(satoshi: quote.childFeeSatoshis))
            .setExactSequence(nsequence: RBFFeePolicy.rbfSequenceNumber)
            .finish(wallet: wallet)

        let actualChildFee = try cpfpPsbt.fee()
        XCTAssertGreaterThanOrEqual(actualChildFee, quote.childFeeSatoshis)
        let unsignedChild = cpfpPsbt.extractTxUncheckedFeeRate()
        let childOutputs = unsignedChild.output().map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        XCTAssertEqual(childOutputs.count, 1)
        XCTAssertEqual(
            SendOutputVerifier.verifySelfOnlyOutputs(
                outputs: childOutputs,
                expectedTotalOutputSatoshis: incomingSats - actualChildFee,
                isOwnedByWallet: { bytes in
                    wallet.isMine(script: Script(rawOutputScript: Data(bytes)))
                }
            ),
            incomingSats - actualChildFee
        )

        let signOptions = SignOptions(
            trustWitnessUtxo: false,
            assumeHeight: nil,
            allowAllSighashes: false,
            tryFinalize: true,
            signWithTapInternalKey: true,
            allowGrinding: true
        )
        XCTAssertTrue(try wallet.sign(psbt: cpfpPsbt, signOptions: signOptions))
        let signedChild = cpfpPsbt.extractTxUncheckedFeeRate()
        XCTAssertEqual(signedChild.input().count, 1)
        XCTAssertEqual(signedChild.input()[0].previousOutput.txid.description, incomingUTXO.outpoint.txid.description)
        XCTAssertEqual(signedChild.output().count, 1)
        XCTAssertEqual(signedChild.output()[0].value.toSat(), incomingSats - actualChildFee)
    }

    func testConsolidateMultipleUTXOsToFreshReceiveAddressVerifiesSelfOnlyOutputsAndSigns() throws {
        // Seed 3 confirmed UTXOs (including 1 uneconomical at 10 sat/vB) + 1 unconfirmed UTXO.
        let (wallet, confirmedUTXOs, _, _) = try makeMultiUTXOMainnetWallet(
            confirmedAmounts: [40_000, 25_000, 500],
            unconfirmedIncomingAmounts: []
        )
        XCTAssertEqual(confirmedUTXOs.count, 3)

        let walletUTXOs: [WalletUTXO] = try confirmedUTXOs.map { local in
            let addr = try Address.fromScript(script: local.txout.scriptPubkey, network: .bitcoin).description
            return WalletUTXO(
                outpoint: UTXOOutpoint(txid: local.outpoint.txid.description, vout: local.outpoint.vout),
                amount: BitcoinAmount(satoshis: local.txout.value.toSat()),
                chain: local.keychain == .internal ? .change : .receive,
                derivationIndex: local.derivationIndex,
                address: addr,
                derivationPath: nil,
                confirmationStatus: .confirmed(confirmations: 6, blockHeight: 850_000),
                confirmations: 6,
                blockHeight: 850_000,
                timestamp: nil
            )
        }

        // Recommended selection at 10 sat/vB skips the 500-sat uneconomical UTXO (680-sat marginal cost).
        let recommendation = ConsolidationPlanner.recommendedConfirmedOutpoints(
            from: walletUTXOs,
            frozenOutpoints: [],
            feeRateSatPerVb: 10,
            scriptType: .bip84NativeSegwit
        )
        XCTAssertEqual(recommendation.selectedOutpoints.count, 2)
        XCTAssertEqual(recommendation.skippedUneconomicalCount, 1)

        let selectedSet = Set(recommendation.selectedOutpoints)
        let selectedLocal = confirmedUTXOs.filter {
            selectedSet.contains(UTXOOutpoint(txid: $0.outpoint.txid.description, vout: $0.outpoint.vout))
        }
        let selectedTotalSats = selectedLocal.reduce(UInt64(0)) { $0 + $1.txout.value.toSat() }
        XCTAssertEqual(selectedTotalSats, 65_000)

        let selectedInputAddresses = Set(
            walletUTXOs.filter { selectedSet.contains($0.outpoint) }.map(\.address)
        )
        let freshOwnAddress = wallet.nextUnusedAddress(keychain: .external)
        let freshOwnScript = freshOwnAddress.address.scriptPubkey()
        let freshOwnScriptBytes = Array(freshOwnScript.toBytes())
        XCTAssertTrue(wallet.isMine(script: freshOwnScript))
        XCTAssertFalse(selectedInputAddresses.contains(freshOwnAddress.address.description))

        let psbt = try TxBuilder()
            .addUtxos(outpoints: selectedLocal.map(\.outpoint))
            .manuallySelectedOnly()
            .drainTo(script: freshOwnScript)
            .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: 10))
            .finish(wallet: wallet)

        let feeSats = try psbt.fee()
        let unsignedTx = psbt.extractTxUncheckedFeeRate()
        let unsignedOutputs = unsignedTx.output().map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        XCTAssertEqual(unsignedOutputs.count, 1)
        XCTAssertEqual(unsignedOutputs[0].script, freshOwnScriptBytes)
        XCTAssertEqual(unsignedOutputs[0].valueSatoshis, selectedTotalSats - feeSats)
        XCTAssertEqual(
            SendOutputVerifier.verifySelfOnlyOutputs(
                outputs: unsignedOutputs,
                expectedTotalOutputSatoshis: selectedTotalSats - feeSats,
                isOwnedByWallet: { bytes in
                    wallet.isMine(script: Script(rawOutputScript: Data(bytes)))
                }
            ),
            selectedTotalSats - feeSats
        )

        var liveByOutpoint: [UTXOOutpoint: SendInputVerifier.LiveUTXOState] = [:]
        for utxo in walletUTXOs {
            liveByOutpoint[utxo.outpoint] = SendInputVerifier.LiveUTXOState(
                utxo: utxo,
                hasPreviousTransaction: true
            )
        }
        let psbtInputOutpoints = unsignedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        let prepared = try SendInputVerifier.verifyPreparedInputs(
            psbtInputOutpoints: psbtInputOutpoints,
            liveUTXOsByOutpoint: liveByOutpoint,
            coinSelection: .manual(outpoints: recommendation.selectedOutpoints),
            totalOutputSatoshis: selectedTotalSats - feeSats,
            feeSatoshis: feeSats,
            frozenOutpoints: []
        )
        XCTAssertEqual(prepared.inputs.count, 2)
        XCTAssertEqual(prepared.totalInputSatoshis, selectedTotalSats)

        try SendInputVerifier.verifyBeforeSigning(
            psbtInputOutpoints: psbtInputOutpoints,
            reviewedInputs: prepared.inputs,
            liveUTXOsByOutpoint: liveByOutpoint,
            totalOutputSatoshis: selectedTotalSats - feeSats,
            feeSatoshis: feeSats,
            frozenOutpoints: []
        )

        let signOptions = SignOptions(
            trustWitnessUtxo: false,
            assumeHeight: nil,
            allowAllSighashes: false,
            tryFinalize: true,
            signWithTapInternalKey: true,
            allowGrinding: true
        )
        XCTAssertTrue(try wallet.sign(psbt: psbt, signOptions: signOptions))
        let signedTx = psbt.extractTxUncheckedFeeRate()
        let signedOutputs = signedTx.output().map {
            SendOutputVerifier.Output(script: Array($0.scriptPubkey.toBytes()), valueSatoshis: $0.value.toSat())
        }
        XCTAssertEqual(signedOutputs.count, 1)
        XCTAssertEqual(signedOutputs[0].script, freshOwnScriptBytes)
        XCTAssertEqual(
            SendOutputVerifier.verifySelfOnlyOutputs(
                outputs: signedOutputs,
                expectedTotalOutputSatoshis: selectedTotalSats - feeSats,
                isOwnedByWallet: { bytes in
                    wallet.isMine(script: Script(rawOutputScript: Data(bytes)))
                }
            ),
            selectedTotalSats - feeSats
        )
        let signedInputOutpoints = signedTx.input().map {
            UTXOOutpoint(txid: $0.previousOutput.txid.description, vout: $0.previousOutput.vout)
        }
        try SendInputVerifier.verifyAfterSigning(
            signedInputOutpoints: signedInputOutpoints,
            reviewedInputs: prepared.inputs,
            frozenOutpoints: []
        )
    }

    // MARK: - Helpers

    private func makeBIP84Descriptors(
        mnemonic: String,
        passphrase: String?,
        networkKind: NetworkKind
    ) throws -> (external: Descriptor, internal: Descriptor) {
        let parsedMnemonic = try Mnemonic.fromString(mnemonic: mnemonic)
        let rootKey = DescriptorSecretKey(
            networkKind: networkKind,
            mnemonic: parsedMnemonic,
            password: passphrase
        )
        let external = Descriptor.newBip84(
            secretKey: rootKey,
            keychainKind: .external,
            networkKind: networkKind
        )
        let internalDesc = Descriptor.newBip84(
            secretKey: rootKey,
            keychainKind: .internal,
            networkKind: networkKind
        )
        return (external, internalDesc)
    }

    /// Loads a mainnet BIP84 wallet seeded with a synthetic confirmed non-coinbase funding transaction.
    private func makeFundedMainnetWallet(
        mnemonic: String,
        fundingSatoshis: UInt64
    ) throws -> (wallet: Wallet, fundingTx: Transaction) {
        let (external, internalDesc) = try makeBIP84Descriptors(
            mnemonic: mnemonic,
            passphrase: "",
            networkKind: .main
        )
        let receive0Script = try external.deriveAddress(index: 0, network: .bitcoin).scriptPubkey()
        let fundingTx = try makeSyntheticFundingTransaction(
            recipientScript: receive0Script,
            valueSatoshis: fundingSatoshis
        )
        XCTAssertFalse(fundingTx.isCoinbase())

        let genesisHash = try BlockHash.fromString(hex: Self.mainnetGenesisHash)
        let confirmedHeight: UInt32 = 850_000
        let confirmedHash = try BlockHash.fromString(hex: Self.syntheticConfirmedBlockHash)

        let localChain = LocalChainChangeSet(changes: [
            ChainChange(height: 0, hash: genesisHash),
            ChainChange(height: confirmedHeight, hash: confirmedHash),
        ])
        let anchor = Anchor(
            confirmationBlockTime: ConfirmationBlockTime(
                blockId: BlockId(height: confirmedHeight, hash: confirmedHash),
                confirmationTime: 1_720_000_000
            ),
            txid: fundingTx.computeTxid()
        )
        let txGraph = TxGraphChangeSet(
            txs: [fundingTx],
            txouts: [:],
            anchors: [anchor],
            lastSeen: [:],
            firstSeen: [:],
            lastEvicted: [:]
        )
        let indexer = IndexerChangeSet(lastRevealed: [
            external.descriptorId(): 0,
        ])
        let initialChangeSet = ChangeSet.fromAggregate(
            descriptor: external,
            changeDescriptor: internalDesc,
            network: .bitcoin,
            localChain: localChain,
            txGraph: txGraph,
            indexer: indexer
        )

        let persistence = InMemoryTestPersistence(initialChangeSet: initialChangeSet)
        let persister = Persister.custom(persistence: persistence)
        let wallet = try Wallet.load(
            descriptor: external,
            changeDescriptor: internalDesc,
            persister: persister
        )
        return (wallet, fundingTx)
    }

    /// Builds a consensus-valid version-2 non-coinbase Bitcoin transaction paying `valueSatoshis` to `recipientScript`.
    private func makeSyntheticFundingTransaction(
        recipientScript: Script,
        valueSatoshis: UInt64,
        prevoutVout: UInt32 = 0
    ) throws -> Transaction {
        var bytes = Data()

        // Version = 2 (int32 little-endian)
        var version = Int32(2).littleEndian
        bytes.append(Data(bytes: &version, count: 4))

        // Input count = 1
        bytes.append(0x01)

        // Non-zero synthetic prevout txid (32 bytes) so this is NOT a coinbase transaction.
        bytes.append(Data(repeating: 0x42, count: 32))
        // Prevout vout (uint32 little-endian)
        var vout = prevoutVout.littleEndian
        bytes.append(Data(bytes: &vout, count: 4))
        // Empty scriptSig
        bytes.append(0x00)
        // Sequence = 0xffffffff
        var sequence = UInt32(0xffff_ffff).littleEndian
        bytes.append(Data(bytes: &sequence, count: 4))

        // Output count = 1
        bytes.append(0x01)
        // Value in satoshis (uint64 little-endian)
        var value = valueSatoshis.littleEndian
        bytes.append(Data(bytes: &value, count: 8))
        // ScriptPubKey compact-size length + bytes
        let spkBytes = recipientScript.toBytes()
        XCTAssertLessThan(spkBytes.count, 0xfd)
        bytes.append(UInt8(spkBytes.count))
        bytes.append(spkBytes)

        // Locktime = 0 (uint32 little-endian)
        var locktime = UInt32(0).littleEndian
        bytes.append(Data(bytes: &locktime, count: 4))

        return try Transaction(transactionBytes: bytes)
    }

    private func makeSyntheticTwoOutputTransaction(
        output0Script: Script,
        output0Sats: UInt64,
        output1Script: Script,
        output1Sats: UInt64
    ) throws -> Transaction {
        var bytes = Data()
        var version = Int32(2).littleEndian
        bytes.append(Data(bytes: &version, count: 4))
        bytes.append(0x01)
        bytes.append(Data(repeating: 0x53, count: 32))
        var vout = UInt32(0).littleEndian
        bytes.append(Data(bytes: &vout, count: 4))
        bytes.append(0x00)
        var sequence = UInt32(0xffff_ffff).littleEndian
        bytes.append(Data(bytes: &sequence, count: 4))

        // 2 outputs
        bytes.append(0x02)
        var v0 = output0Sats.littleEndian
        bytes.append(Data(bytes: &v0, count: 8))
        let spk0 = output0Script.toBytes()
        bytes.append(UInt8(spk0.count))
        bytes.append(spk0)

        var v1 = output1Sats.littleEndian
        bytes.append(Data(bytes: &v1, count: 8))
        let spk1 = output1Script.toBytes()
        bytes.append(UInt8(spk1.count))
        bytes.append(spk1)

        var locktime = UInt32(0).littleEndian
        bytes.append(Data(bytes: &locktime, count: 4))
        return try Transaction(transactionBytes: bytes)
    }

    private func assertValidSignedP2WPKHTransaction(
        _ signedTx: Transaction,
        expectedInputCount: Int,
        expectedOutputCount: Int,
        recipientScriptBytes: [UInt8],
        expectedRecipientSats: UInt64,
        expectedFeeSats: UInt64,
        fundingSats: UInt64,
        minFeeRateSatPerVb: UInt64,
        maxFeeRateSatPerVb: UInt64,
        wallet: Wallet
    ) throws {
        // Consensus serialization round-trip proves wire-format validity.
        let serialized = signedTx.serialize()
        XCTAssertFalse(serialized.isEmpty)
        let reparsed = try Transaction(transactionBytes: serialized)
        XCTAssertEqual(reparsed.computeTxid().description, signedTx.computeTxid().description)
        XCTAssertEqual(reparsed.computeWtxid().description, signedTx.computeWtxid().description)

        // SegWit signed transaction MUST have a distinct wtxid != txid because of witness data.
        XCTAssertNotEqual(
            signedTx.computeWtxid().description,
            signedTx.computeTxid().description,
            "Finalized SegWit transaction must include witness data"
        )

        let inputs = signedTx.input()
        XCTAssertEqual(inputs.count, expectedInputCount)
        for input in inputs {
            // Native SegWit P2WPKH has empty scriptSig and a 2-element witness: [DER_sig||sighash, 33-byte pubkey].
            XCTAssertTrue(input.scriptSig.toBytes().isEmpty, "Native SegWit P2WPKH input must have empty scriptSig")
            XCTAssertEqual(input.witness.count, 2, "P2WPKH witness must contain [signature, compressed pubkey]")

            let signature = input.witness[0]
            let pubkey = input.witness[1]
            XCTAssertTrue((70...73).contains(signature.count), "DER ECDSA signature + sighash length out of range: \(signature.count)")
            XCTAssertEqual(signature.first, 0x30, "DER signature must start with SEQUENCE tag 0x30")
            XCTAssertEqual(signature.last, 0x01, "Expected SIGHASH_ALL (0x01) suffix")
            XCTAssertEqual(pubkey.count, 33, "P2WPKH public key must be 33-byte compressed secp256k1 key")
            XCTAssertTrue(pubkey[0] == 0x02 || pubkey[0] == 0x03, "Compressed pubkey must start with 0x02 or 0x03")
            let pubkeyHex = pubkey.map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(
                pubkeyHex,
                "0330d54fd0dd420a6e5f8d3624f5f3482cae350f79d5f0753bf5beef9c2d91af3c",
                "Signed witness pubkey must match BIP-0084 m/84'/0'/0'/0/0 public key"
            )
        }

        let outputs = signedTx.output()
        XCTAssertEqual(outputs.count, expectedOutputCount)

        var recipientTotal: UInt64 = 0
        var totalOutputSats: UInt64 = 0
        for output in outputs {
            totalOutputSats += output.value.toSat()
            if Array(output.scriptPubkey.toBytes()) == recipientScriptBytes {
                recipientTotal += output.value.toSat()
            } else {
                XCTAssertTrue(wallet.isMine(script: output.scriptPubkey))
            }
        }
        XCTAssertEqual(recipientTotal, expectedRecipientSats)
        XCTAssertEqual(fundingSats - totalOutputSats, expectedFeeSats)

        // Verify realized fee rate is within expected bounds on the real signed virtual size.
        let vsize = signedTx.vsize()
        XCTAssertGreaterThan(vsize, 0)
        let realizedFeeRate = Double(expectedFeeSats) / Double(vsize)
        XCTAssertGreaterThanOrEqual(
            realizedFeeRate,
            Double(minFeeRateSatPerVb) - 0.1,
            "Realized fee rate \(realizedFeeRate) sat/vB fell below requested \(minFeeRateSatPerVb) sat/vB"
        )
        XCTAssertLessThanOrEqual(
            realizedFeeRate,
            Double(maxFeeRateSatPerVb),
            "Realized fee rate \(realizedFeeRate) sat/vB exceeded ceiling \(maxFeeRateSatPerVb) sat/vB"
        )
    }

    private func extractExtendedPublicKeyToken(from raw: String) -> String {
        for prefix in ["tpub", "xpub", "vpub", "zpub", "upub", "ypub"] {
            if let range = raw.range(of: prefix) {
                let tail = raw[range.lowerBound...]
                return String(tail.prefix { $0.isLetter || $0.isNumber })
            }
        }
        return raw
    }

    /// Drives `wallet.startSyncWithRevealedSpks()` against an ephemeral loopback Esplora stub
    /// to observe the exact scriptPubKeys emitted by BDK's sync request iterator.
    private func collectSyncScriptsFromRevealedSpks(wallet: Wallet) throws -> [Data] {
        let collector = RecordingSyncScriptInspector()
        let request = try wallet
            .startSyncWithRevealedSpks()
            .inspectSpks(inspector: collector)
            .build()

        let stub = try LoopbackEsploraStubServer()
        defer { stub.stop() }

        let client = EsploraClient(
            url: "http://127.0.0.1:\(stub.port)",
            proxy: nil,
            timeout: 3
        )
        _ = try client.sync(request: request, parallelRequests: 1)
        return collector.snapshot()
    }

    private func electrumScriptHashHex(for script: Script) -> String {
        let digest = Data(CryptoKit.SHA256.hash(data: script.toBytes()))
        return Data(digest.reversed()).map { String(format: "%02x", $0) }.joined()
    }

    private func makeSyntheticHeader(
        merkleRootTxidHex: String,
        timestamp: UInt32,
        prevBlockHashHex: String = BDKWalletCoreTests.mainnetGenesisHash
    ) -> Data {
        var header = Data()
        var version = Int32(1).littleEndian
        header.append(Data(bytes: &version, count: 4))
        let prevBytes = Data(hexString: prevBlockHashHex) ?? Data(repeating: 0, count: 32)
        header.append(Data(prevBytes.reversed()))
        // Merkle root = single txid in internal byte order (reversed display hex)
        let txidBytes = Data(hexString: merkleRootTxidHex) ?? Data(repeating: 0, count: 32)
        header.append(Data(txidBytes.reversed()))
        var ts = timestamp.littleEndian
        header.append(Data(bytes: &ts, count: 4))
        var bits = UInt32(0x1d00_ffff).littleEndian
        header.append(Data(bytes: &bits, count: 4))
        var nonce = UInt32(1).littleEndian
        header.append(Data(bytes: &nonce, count: 4))
        XCTAssertEqual(header.count, 80)
        return header
    }

    func testElectrumNativeTLSStrictDomainValidationAndHandshakeErrorHandling() throws {
        // 1. Direct ssl:// with empty host must fail fast with MissingDomain when validateDomain == true.
        XCTAssertThrowsError(
            try ElectrumClient(
                url: "ssl://:50002",
                socks5: nil,
                timeout: 2,
                retry: 0,
                validateDomain: true
            )
        ) { error in
            guard case ElectrumError.MissingDomain = error else {
                XCTFail("Expected ElectrumError.MissingDomain for empty SSL host, got \(error)")
                return
            }
        }

        // 2. SOCKS5 + ssl:// with raw IP target must fail fast with MissingDomain when validateDomain == true
        //    (without even opening a SOCKS5 connection).
        XCTAssertThrowsError(
            try ElectrumClient(
                url: "ssl://127.0.0.1:50002",
                socks5: "127.0.0.1:1",
                timeout: 2,
                retry: 0,
                validateDomain: true
            )
        ) { error in
            guard case ElectrumError.MissingDomain = error else {
                XCTFail("Expected ElectrumError.MissingDomain for SOCKS5 SSL IP target, got \(error)")
                return
            }
        }

        // 3. Connecting via ssl:// to a non-TLS loopback TCP socket must fail cleanly with a
        //    handshake/connection error (never panic, never silently downgrade to plaintext).
        let stub = try LoopbackElectrumStubServer(
            tipHeight: 1,
            headerByHeight: [0: LoopbackElectrumStubServer.genesisHeaderHex],
            historyByScripthash: [:],
            txHexByTxid: [:]
        )
        defer { stub.stop() }

        XCTAssertThrowsError(
            try ElectrumClient(
                url: "ssl://localhost:\(stub.port)",
                socks5: nil,
                timeout: 2,
                retry: 0,
                validateDomain: true
            )
        )
    }

    // MARK: - Multi-Script (BIP86 Taproot, BIP49 Nested SegWit, BIP44 Legacy) & Public Output Descriptors

    private func makeMultiScriptDescriptors(
        mnemonic phrase: String,
        passphrase: String = "",
        scriptType: WatchOnlyScriptType,
        accountIndex: UInt32 = 0,
        network: AppNetwork
    ) throws -> (external: Descriptor, internal: Descriptor) {
        let mnemonic = try Mnemonic.fromString(mnemonic: phrase)
        let kind: NetworkKind = network.isTestNetwork ? .test : .main
        let rootKey = DescriptorSecretKey(networkKind: kind, mnemonic: mnemonic, password: passphrase)
        if accountIndex == 0 {
            switch scriptType {
            case .bip84NativeSegwit:
                return (
                    Descriptor.newBip84(secretKey: rootKey, keychainKind: .external, networkKind: kind),
                    Descriptor.newBip84(secretKey: rootKey, keychainKind: .internal, networkKind: kind)
                )
            case .bip86Taproot:
                return (
                    Descriptor.newBip86(secretKey: rootKey, keychainKind: .external, networkKind: kind),
                    Descriptor.newBip86(secretKey: rootKey, keychainKind: .internal, networkKind: kind)
                )
            case .bip49NestedSegwit:
                return (
                    Descriptor.newBip49(secretKey: rootKey, keychainKind: .external, networkKind: kind),
                    Descriptor.newBip49(secretKey: rootKey, keychainKind: .internal, networkKind: kind)
                )
            case .bip44Legacy:
                return (
                    Descriptor.newBip44(secretKey: rootKey, keychainKind: .external, networkKind: kind),
                    Descriptor.newBip44(secretKey: rootKey, keychainKind: .internal, networkKind: kind)
                )
            }
        }
        let accountPath = try DerivationPath(
            path: scriptType.accountDerivationPath(for: network, account: accountIndex)
        )
        let accountKey = try rootKey.derive(path: accountPath)
        var baseKeyExpr = accountKey.description
        if baseKeyExpr.hasSuffix("/*") {
            baseKeyExpr.removeLast(2)
        }
        let ext = try Descriptor(
            descriptor: scriptType.descriptorExpression(forKeyExpression: "\(baseKeyExpr)/0/*"),
            networkKind: kind
        )
        let intDesc = try Descriptor(
            descriptor: scriptType.descriptorExpression(forKeyExpression: "\(baseKeyExpr)/1/*"),
            networkKind: kind
        )
        return (ext, intDesc)
    }

    func testOfficialBIP86TaprootBIP49NestedAndBIP44LegacyTestVectorsAndFingerprintSeparation() throws {
        // Official BIP-0086 Mainnet vectors (https://github.com/bitcoin/bips/blob/master/bip-0086.mediawiki):
        let (trExt, trInt) = try makeMultiScriptDescriptors(
            mnemonic: Self.bip84VectorMnemonic,
            scriptType: .bip86Taproot,
            network: .mainnet
        )
        let trReceive0 = try trExt.deriveAddress(index: 0, network: .bitcoin).description
        let trReceive1 = try trExt.deriveAddress(index: 1, network: .bitcoin).description
        let trChange0 = try trInt.deriveAddress(index: 0, network: .bitcoin).description
        XCTAssertEqual(trReceive0, "bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr")
        XCTAssertEqual(trReceive1, "bc1p4qhjn9zdvkux4e44uhx8tc55attvtyu358kutcqkudyccelu0was9fqzwh")
        XCTAssertEqual(trChange0, "bc1p3qkhfews2uk44qtvauqyr2ttdsw7svhkl9nkm9s9c3x4ax5h60wqwruhk7")
        XCTAssertEqual(try AddressValidator.validate(trReceive0, for: .mainnet), trReceive0)
        XCTAssertEqual(try AddressValidator.validate(trReceive1, for: .mainnet), trReceive1)
        XCTAssertEqual(try AddressValidator.validate(trChange0, for: .mainnet), trChange0)

        // Official BIP-0049 Mainnet vector:
        let (nestedExt, _) = try makeMultiScriptDescriptors(
            mnemonic: Self.bip84VectorMnemonic,
            scriptType: .bip49NestedSegwit,
            network: .mainnet
        )
        let nestedReceive0 = try nestedExt.deriveAddress(index: 0, network: .bitcoin).description
        XCTAssertEqual(nestedReceive0, "37VucYSaXLCAsxYyAPfbSi9eh4iEcbShgf")
        XCTAssertEqual(try AddressValidator.validate(nestedReceive0, for: .mainnet), nestedReceive0)

        // Official BIP-0044 Mainnet vector:
        let (legacyExt, _) = try makeMultiScriptDescriptors(
            mnemonic: Self.bip84VectorMnemonic,
            scriptType: .bip44Legacy,
            network: .mainnet
        )
        let legacyReceive0 = try legacyExt.deriveAddress(index: 0, network: .bitcoin).description
        XCTAssertEqual(legacyReceive0, "1LqBGSKuX5yYUonjxT5qGfpUsXKYYWeabA")
        XCTAssertEqual(try AddressValidator.validate(legacyReceive0, for: .mainnet), legacyReceive0)

        // BIP-0084 Mainnet vector:
        let (segwitExt, _) = try makeMultiScriptDescriptors(
            mnemonic: Self.bip84VectorMnemonic,
            scriptType: .bip84NativeSegwit,
            network: .mainnet
        )
        let segwitReceive0 = try segwitExt.deriveAddress(index: 0, network: .bitcoin).description
        XCTAssertEqual(segwitReceive0, "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu")

        // Same-seed multi-script wallets MUST yield 4 completely distinct fingerprints & DescriptorIds.
        let fingerprints = Set([
            WalletFingerprint.recordName(firstAddress: segwitReceive0),
            WalletFingerprint.recordName(firstAddress: trReceive0),
            WalletFingerprint.recordName(firstAddress: nestedReceive0),
            WalletFingerprint.recordName(firstAddress: legacyReceive0),
        ])
        XCTAssertEqual(fingerprints.count, 4)

        let descriptorIDs = Set([
            segwitExt.asPublic().descriptorId().description,
            trExt.asPublic().descriptorId().description,
            nestedExt.asPublic().descriptorId().description,
            legacyExt.asPublic().descriptorId().description,
        ])
        XCTAssertEqual(descriptorIDs.count, 4)

        // Signet & Testnet4 Taproot (tb1p…) derivation validates cleanly.
        let (signetTrExt, _) = try makeMultiScriptDescriptors(
            mnemonic: Self.bip84VectorMnemonic,
            scriptType: .bip86Taproot,
            network: .signet
        )
        let signetTr0 = try signetTrExt.deriveAddress(index: 0, network: .signet).description
        XCTAssertTrue(signetTr0.hasPrefix("tb1p"))
        XCTAssertEqual(try AddressValidator.validate(signetTr0, for: .signet), signetTr0)
        XCTAssertEqual(try AddressValidator.validate(signetTr0, for: .testnet4), signetTr0)
    }

    func testCustomAccountIndexDerivationParityAndDistinctness() throws {
        let mnemonic = try Mnemonic.fromString(mnemonic: Self.bip84VectorMnemonic)
        let rootKey = DescriptorSecretKey(networkKind: .main, mnemonic: mnemonic, password: "")

        for scriptType in WatchOnlyScriptType.seedRecoveryProbeOrder {
            // Built-in account 0 descriptor
            let (builtinExt, builtinInt) = try makeMultiScriptDescriptors(
                mnemonic: Self.bip84VectorMnemonic,
                scriptType: scriptType,
                accountIndex: 0,
                network: .mainnet
            )

            // Explicit account 0 derivation via rootKey.derive(path:) MUST match built-in descriptorId() & addresses!
            let path0 = try DerivationPath(path: scriptType.accountDerivationPath(for: .mainnet, account: 0))
            var base0 = try rootKey.derive(path: path0).description
            if base0.hasSuffix("/*") { base0.removeLast(2) }
            let explicitExt0 = try Descriptor(
                descriptor: scriptType.descriptorExpression(forKeyExpression: "\(base0)/0/*"),
                networkKind: .main
            )
            let explicitInt0 = try Descriptor(
                descriptor: scriptType.descriptorExpression(forKeyExpression: "\(base0)/1/*"),
                networkKind: .main
            )
            XCTAssertEqual(explicitExt0.asPublic().descriptorId().description, builtinExt.asPublic().descriptorId().description)
            XCTAssertEqual(explicitInt0.asPublic().descriptorId().description, builtinInt.asPublic().descriptorId().description)
            XCTAssertEqual(
                try explicitExt0.deriveAddress(index: 0, network: .bitcoin).description,
                try builtinExt.deriveAddress(index: 0, network: .bitcoin).description
            )

            // Account #1 must produce a distinct first receive address & fingerprint from Account #0.
            let (ext1, int1) = try makeMultiScriptDescriptors(
                mnemonic: Self.bip84VectorMnemonic,
                scriptType: scriptType,
                accountIndex: 1,
                network: .mainnet
            )
            let addr0 = try builtinExt.deriveAddress(index: 0, network: .bitcoin).description
            let addr1 = try ext1.deriveAddress(index: 0, network: .bitcoin).description
            XCTAssertNotEqual(addr0, addr1)
            XCTAssertNotEqual(
                WalletFingerprint.recordName(firstAddress: addr0),
                WalletFingerprint.recordName(firstAddress: addr1)
            )

            // Transient signing checksum parity for custom account index #1:
            let publicWallet = try Wallet(
                descriptor: ext1.asPublic(),
                changeDescriptor: int1.asPublic(),
                network: .bitcoin,
                persister: try Persister.newInMemory()
            )
            let secretWallet = try Wallet(
                descriptor: ext1,
                changeDescriptor: int1,
                network: .bitcoin,
                persister: try Persister.newInMemory()
            )
            XCTAssertEqual(
                publicWallet.descriptorChecksum(keychain: .external),
                secretWallet.descriptorChecksum(keychain: .external)
            )
            XCTAssertEqual(
                publicWallet.descriptorChecksum(keychain: .internal),
                secretWallet.descriptorChecksum(keychain: .internal)
            )
        }
    }

    func testOutputDescriptorValidatorChecksumMatchesRustBDKAndWatchOnlyRoundTrip() throws {
        let mnemonic = try Mnemonic.fromString(mnemonic: Self.bip84VectorMnemonic)
        let rootMain = DescriptorSecretKey(networkKind: .main, mnemonic: mnemonic, password: "")

        for scriptType in WatchOnlyScriptType.seedRecoveryProbeOrder {
            // 1. Export public descriptor from signing seed (matching BDKWalletEngine.exportWatchOnlyKeys).
            let pathStr = scriptType.accountDerivationPath(for: .mainnet, account: 0)
            let accountPubStr = try rootMain.derive(path: try DerivationPath(path: pathStr)).asPublic().description
            let originEnd = try XCTUnwrap(accountPubStr.firstIndex(of: "]"))
            let keyOrigin = String(accountPubStr[...originEnd])
            let xpubToken = extractExtendedPublicKeyToken(from: accountPubStr)
            let multipathBody = scriptType.multipathDescriptorBody(bip32PublicKey: xpubToken, keyOrigin: keyOrigin)
            let exportedMultipath = try XCTUnwrap(OutputDescriptorValidator.appendChecksum(to: multipathBody))

            // 2. Validate exported multipath descriptor via OutputDescriptorValidator.
            let validated = try OutputDescriptorValidator.validate(exportedMultipath, for: .mainnet)
            XCTAssertEqual(validated.scriptType, scriptType)
            XCTAssertTrue(validated.wasMultipath)

            // 3. Cross-check pure-Swift BIP-380 checksum against rust-bitcoin/BDK's `Descriptor.description`!
            let bdkWatchExt = try Descriptor(descriptor: validated.externalDescriptor, networkKind: .main)
            let bdkWatchInt = try Descriptor(descriptor: validated.internalDescriptor, networkKind: .main)
            XCTAssertEqual(bdkWatchExt.description, validated.externalDescriptor)
            XCTAssertEqual(bdkWatchInt.description, validated.internalDescriptor)

            // 4. Verify derived receive 0/1 and change 0 addresses match the signing wallet identically.
            let (signExt, signInt) = try makeMultiScriptDescriptors(
                mnemonic: Self.bip84VectorMnemonic,
                scriptType: scriptType,
                network: .mainnet
            )
            XCTAssertEqual(
                try bdkWatchExt.deriveAddress(index: 0, network: .bitcoin).description,
                try signExt.deriveAddress(index: 0, network: .bitcoin).description
            )
            XCTAssertEqual(
                try bdkWatchExt.deriveAddress(index: 1, network: .bitcoin).description,
                try signExt.deriveAddress(index: 1, network: .bitcoin).description
            )
            XCTAssertEqual(
                try bdkWatchInt.deriveAddress(index: 0, network: .bitcoin).description,
                try signInt.deriveAddress(index: 0, network: .bitcoin).description
            )
        }
    }

    func testOfflinePSBTPerScriptWeightAndEphemeralSigningAcrossAllFourScriptTypes() throws {
        // Test all 4 script types on Mainnet + Taproot on Signet + Legacy/Nested SegWit on Testnet4.
        let testMatrix: [(scriptType: WatchOnlyScriptType, network: AppNetwork, bdkNet: Network, genesis: String)] = [
            (.bip84NativeSegwit, .mainnet, .bitcoin, Self.mainnetGenesisHash),
            (.bip86Taproot, .mainnet, .bitcoin, Self.mainnetGenesisHash),
            (.bip49NestedSegwit, .mainnet, .bitcoin, Self.mainnetGenesisHash),
            (.bip44Legacy, .mainnet, .bitcoin, Self.mainnetGenesisHash),
            (.bip86Taproot, .signet, .signet, AppNetwork.signet.genesisBlockHash),
            (.bip49NestedSegwit, .testnet4, .testnet4, AppNetwork.testnet4.genesisBlockHash),
            (.bip44Legacy, .testnet4, .testnet4, AppNetwork.testnet4.genesisBlockHash),
        ]

        let fundingSats: UInt64 = 100_000
        let spendSats: UInt64 = 40_000
        let targetRate: UInt64 = 5

        for entry in testMatrix {
            let (secretExt, secretInt) = try makeMultiScriptDescriptors(
                mnemonic: Self.bip84VectorMnemonic,
                scriptType: entry.scriptType,
                network: entry.network
            )
            let pubExt = secretExt.asPublic()
            let pubInt = secretInt.asPublic()

            let receiveScript = try pubExt.deriveAddress(index: 0, network: entry.bdkNet).scriptPubkey()
            let fundingTx = try makeSyntheticFundingTransaction(
                recipientScript: receiveScript,
                valueSatoshis: fundingSats,
                prevoutVout: 0
            )
            let genesisHash = try BlockHash.fromString(hex: entry.genesis)
            let confirmedHeight: UInt32 = 850_000
            let confirmedHash = try BlockHash.fromString(hex: Self.syntheticConfirmedBlockHash)

            let changeSet = ChangeSet.fromAggregate(
                descriptor: pubExt,
                changeDescriptor: pubInt,
                network: entry.bdkNet,
                localChain: LocalChainChangeSet(changes: [
                    ChainChange(height: 0, hash: genesisHash),
                    ChainChange(height: confirmedHeight, hash: confirmedHash),
                ]),
                txGraph: TxGraphChangeSet(
                    txs: [fundingTx],
                    txouts: [:],
                    anchors: [
                        Anchor(
                            confirmationBlockTime: ConfirmationBlockTime(
                                blockId: BlockId(height: confirmedHeight, hash: confirmedHash),
                                confirmationTime: 1_720_000_000
                            ),
                            txid: fundingTx.computeTxid()
                        ),
                    ],
                    lastSeen: [:],
                    firstSeen: [:],
                    lastEvicted: [:]
                ),
                indexer: IndexerChangeSet(lastRevealed: [pubExt.descriptorId(): 0])
            )

            // 1. Open PUBLIC-ONLY wallet (matching BDKWalletEngine's zero-resident-key invariant).
            let publicWallet = try Wallet.load(
                descriptor: pubExt,
                changeDescriptor: pubInt,
                persister: Persister.custom(persistence: InMemoryTestPersistence(initialChangeSet: changeSet))
            )

            let (recipExt, _) = try makeMultiScriptDescriptors(
                mnemonic: Self.externalRecipientMnemonic,
                scriptType: entry.scriptType,
                network: entry.network
            )
            let recipAddr = try recipExt.deriveAddress(index: 0, network: entry.bdkNet)
            let recipScript = recipAddr.scriptPubkey()
            let recipBytes = Array(recipScript.toBytes())

            // 2. Build unsigned PSBT on the public-only wallet.
            let psbt = try TxBuilder()
                .addRecipient(script: recipScript, amount: Amount.fromSat(satoshi: spendSats))
                .feeRate(feeRate: try FeeRate.fromSatPerVb(satVb: targetRate))
                .excludeUnconfirmed()
                .finish(wallet: publicWallet)

            let unsignedTx = psbt.extractTxUncheckedFeeRate()
            let estimatedWeight = try XCTUnwrap(
                entry.scriptType.estimatedSignedTransactionWeightUnits(
                    unsignedTxWeight: unsignedTx.weight(),
                    inputCount: UInt64(unsignedTx.input().count)
                )
            )

            // 3. Sign inside a transient ephemeral signing wallet with strict SignOptions!
            let transientSigner = try Wallet(
                descriptor: secretExt,
                changeDescriptor: secretInt,
                network: entry.bdkNet,
                persister: try Persister.newInMemory(),
                lookahead: 1
            )
            XCTAssertEqual(
                transientSigner.descriptorChecksum(keychain: .external),
                publicWallet.descriptorChecksum(keychain: .external)
            )
            XCTAssertEqual(
                transientSigner.descriptorChecksum(keychain: .internal),
                publicWallet.descriptorChecksum(keychain: .internal)
            )

            let signOptions = SignOptions(
                trustWitnessUtxo: entry.scriptType == .bip86Taproot,
                assumeHeight: nil,
                allowAllSighashes: false,
                tryFinalize: true,
                signWithTapInternalKey: true,
                allowGrinding: true
            )
            let finalized = try transientSigner.sign(psbt: psbt, signOptions: signOptions)
            XCTAssertTrue(finalized, "Failed to finalize \(entry.scriptType.displayName) on \(entry.network.displayName)")

            let signedTx = psbt.extractTxUncheckedFeeRate()
            let actualWeight = signedTx.weight()

            // Verify per-script weight estimate is accurate (never underestimates signed weight,
            // exact for P2TR Schnorr, and within low-R ECDSA grinding margin <= 8 WU for others).
            XCTAssertLessThanOrEqual(
                actualWeight,
                estimatedWeight,
                "\(entry.scriptType.displayName) actual weight \(actualWeight) exceeded estimate \(estimatedWeight)"
            )
            let slack = estimatedWeight - actualWeight
            if entry.scriptType == .bip86Taproot {
                XCTAssertEqual(slack, 0, "P2TR key-path Schnorr weight must match 66 WU + 2 WU marker exactly")
            } else {
                XCTAssertLessThanOrEqual(
                    slack,
                    12,
                    "\(entry.scriptType.displayName) weight estimate slack \(slack) WU was too loose"
                )
            }

            // Verify outputs belong strictly to recipient + wallet change.
            let signedOutputs = signedTx.output().map {
                SendOutputVerifier.Output(
                    script: Array($0.scriptPubkey.toBytes()),
                    valueSatoshis: $0.value.toSat()
                )
            }
            let verified = SendOutputVerifier.verifyAllOutputs(
                outputs: signedOutputs,
                recipientScript: recipBytes,
                expectedRecipientAmount: spendSats,
                isDrain: false,
                isOwnedByWallet: { scriptBytes in
                    signedTx.output().first(where: { Array($0.scriptPubkey.toBytes()) == scriptBytes })
                        .map { publicWallet.isMine(script: $0.scriptPubkey) } ?? false
                }
            )
            XCTAssertNotNil(verified, "Output verification failed for \(entry.scriptType.displayName)")
            XCTAssertEqual(verified?.recipientSatoshis, spendSats)
        }
    }

    func testCorruptedSQLiteDatabaseAndWALRecoveryRecreatesCleanPublicWallet() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BreakerSQLiteRecoveryTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("mainnet-corrupt-test.sqlite").path
        let (rawExternal, rawInternal) = try makeBIP84Descriptors(
            mnemonic: Self.bip84VectorMnemonic,
            passphrase: "",
            networkKind: .main
        )
        let pubExternal = rawExternal.asPublic()
        let pubInternal = rawInternal.asPublic()

        // 1. Create a valid persisted public-descriptor wallet and capture its index-0 address.
        let expectedAddress: String = try {
            let persister = try Persister.newSqlite(path: dbPath)
            let wallet = try Wallet(
                descriptor: pubExternal,
                changeDescriptor: pubInternal,
                network: .bitcoin,
                persister: persister,
                lookahead: 20
            )
            let addr0 = wallet.revealNextAddress(keychain: .external).address.description
            _ = try wallet.persist(persister: persister)
            return addr0
        }()

        // 2. Corrupt the SQLite file header and plant corrupt WAL/SHM sidecar files.
        try Data("NOT A VALID SQLITE DATABASE HEADER — CORRUPTED BY POWER LOSS".utf8)
            .write(to: URL(fileURLWithPath: dbPath), options: .atomic)
        try Data(repeating: 0xFF, count: 256)
            .write(to: URL(fileURLWithPath: "\(dbPath)-wal"), options: .atomic)
        try Data(repeating: 0xEE, count: 128)
            .write(to: URL(fileURLWithPath: "\(dbPath)-shm"), options: .atomic)

        // 3. Attempting to open the corrupted DB must throw a SQLite persistence/load error.
        var caughtCorruptionError: Error?
        do {
            let persister = try Persister.newSqlite(path: dbPath)
            _ = try Wallet.load(
                descriptor: pubExternal,
                changeDescriptor: pubInternal,
                persister: persister,
                lookahead: 20
            )
        } catch {
            caughtCorruptionError = error
        }
        let corruptionError = try XCTUnwrap(caughtCorruptionError, "Corrupted SQLite DB must throw on open/load")
        let errorDescription = String(describing: corruptionError).lowercased()
        XCTAssertTrue(
            errorDescription.contains("not a database")
                || errorDescription.contains("malformed")
                || errorDescription.contains("corrupt")
                || errorDescription.contains("invalid"),
            "Unexpected corruption error message: \(errorDescription)"
        )

        // 4. Recovery removes the corrupt DB + sidecars and cleanly recreates the public-descriptor wallet.
        for candidate in [dbPath, "\(dbPath)-wal", "\(dbPath)-shm", "\(dbPath)-journal"] {
            if FileManager.default.fileExists(atPath: candidate) {
                try FileManager.default.removeItem(atPath: candidate)
            }
        }
        let recoveredPersister = try Persister.newSqlite(path: dbPath)
        let recoveredWallet = try Wallet(
            descriptor: pubExternal,
            changeDescriptor: pubInternal,
            network: .bitcoin,
            persister: recoveredPersister,
            lookahead: 20
        )
        let recoveredAddr0 = recoveredWallet.revealNextAddress(keychain: .external).address.description
        XCTAssertEqual(recoveredAddr0, expectedAddress)
        _ = try recoveredWallet.persist(persister: recoveredPersister)

        // 5. Reopening the recovered SQLite cache succeeds cleanly on subsequent launch.
        let reopenPersister = try Persister.newSqlite(path: dbPath)
        let reopenedWallet = try Wallet.load(
            descriptor: pubExternal,
            changeDescriptor: pubInternal,
            persister: reopenPersister,
            lookahead: 20
        )
        XCTAssertEqual(reopenedWallet.peekAddress(keychain: .external, index: 0).address.description, expectedAddress)
    }

    private func doubleSHA256DisplayHex(_ data: Data) -> String {
        let first = Data(CryptoKit.SHA256.hash(data: data))
        let second = Data(CryptoKit.SHA256.hash(data: first))
        return Data(second.reversed()).map { String(format: "%02x", $0) }.joined()
    }
}

private extension Data {
    init?(hexString: String) {
        let chars = Array(hexString)
        guard chars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let byte = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.init(bytes)
    }
}

// MARK: - Test Support Types

private final class InMemoryTestPersistence: Persistence, @unchecked Sendable {
    private let lock = NSLock()
    private var aggregate: ChangeSet

    init(initialChangeSet: ChangeSet) {
        self.aggregate = initialChangeSet
    }

    func initialize() throws -> ChangeSet {
        lock.lock()
        defer { lock.unlock() }
        return aggregate
    }

    func persist(changeset: ChangeSet) throws {
        lock.lock()
        defer { lock.unlock() }
        aggregate = ChangeSet.fromMerge(left: aggregate, right: changeset)
    }
}

private final class CountingTestPersistence: Persistence, @unchecked Sendable {
    private let lock = NSLock()
    private var aggregate: ChangeSet
    private var calls: Int = 0

    var persistCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    init(initialChangeSet: ChangeSet) {
        self.aggregate = initialChangeSet
    }

    func initialize() throws -> ChangeSet {
        lock.lock()
        defer { lock.unlock() }
        return aggregate
    }

    func persist(changeset: ChangeSet) throws {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        aggregate = ChangeSet.fromMerge(left: aggregate, right: changeset)
    }
}

private final class RecordingSyncScriptInspector: SyncScriptInspector, @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [Data] = []

    func inspect(script: Script, total: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        scripts.append(script.toBytes())
    }

    func snapshot() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return scripts
    }
}

/// Minimal loopback-only HTTP/1.1 stub implementing just enough of the Esplora API
/// (`/blocks/tip/hash`, `/block-height/0`, `/scripthash/.../txs`) so `EsploraClient.sync`
/// drains every script in `SyncRequest` completely offline.
private final class LoopbackEsploraStubServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let stopLock = NSLock()
    private var stopped = false
    private let acceptQueue = DispatchQueue(label: "com.artsabintsev.breaker.test.esplora-stub")

    /// Official Bitcoin Mainnet genesis header (80 bytes hex).
    private static let genesisHeaderHex =
        "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a29ab5f49ffff001d1dac2b7c"

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &addrLen)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        acceptQueue.async { [weak self] in
            self?.serveLoop()
        }
    }

    func stop() {
        stopLock.lock()
        let wasStopped = stopped
        stopped = true
        stopLock.unlock()
        if !wasStopped {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }
    }

    private func isStopped() -> Bool {
        stopLock.lock()
        defer { stopLock.unlock() }
        return stopped
    }

    private func serveLoop() {
        while !isStopped() {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                break
            }
            handleConnection(clientFD)
            Darwin.close(clientFD)
        }
    }

    private func handleConnection(_ clientFD: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = Darwin.recv(clientFD, &buffer, buffer.count, 0)
        guard bytesRead > 0 else { return }

        let requestText = String(decoding: buffer[0..<bytesRead], as: UTF8.self)
        let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = firstLine.split(separator: " ")
        let path = parts.count >= 2 ? String(parts[1]) : "/"

        let (status, contentType, body): (String, String, String)
        if path == "/blocks/tip/hash" || path == "/block-height/0" {
            status = "200 OK"
            contentType = "text/plain"
            body = AppNetwork.mainnetGenesisBlockHash
        } else if path == "/blocks/tip/height" {
            status = "200 OK"
            contentType = "text/plain"
            body = "0"
        } else if path.hasSuffix("/header") {
            status = "200 OK"
            contentType = "text/plain"
            body = Self.genesisHeaderHex
        } else if path.hasPrefix("/scripthash/") && path.hasSuffix("/txs") {
            status = "200 OK"
            contentType = "application/json"
            body = "[]"
        } else if path.hasPrefix("/blocks") {
            status = "200 OK"
            contentType = "application/json"
            body = """
            [{"id":"\(AppNetwork.mainnetGenesisBlockHash)","height":0,"version":1,"timestamp":1231006505,"tx_count":1,"size":285,"weight":1140,"merkle_root":"4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b","previousblockhash":null,"mediantime":1231006505,"nonce":2083236893,"bits":486604799,"difficulty":1}]
            """
        } else {
            status = "404 Not Found"
            contentType = "text/plain"
            body = "not found"
        }

        let response =
            "HTTP/1.1 \(status)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.utf8.count)\r\n" +
            "Connection: close\r\n" +
            "\r\n" +
            body

        _ = response.withCString { ptr in
            Darwin.send(clientFD, ptr, strlen(ptr), 0)
        }
    }
}

/// Minimal loopback-only Electrum 1.4 TCP JSON-RPC stub that records RPC method counts so tests
/// can deterministically verify `populateTxCache`, `populateAnchorCache`, and `batchSize` offline.
private final class LoopbackElectrumStubServer: @unchecked Sendable {
    let port: UInt16
    private let tipHeight: Int
    private let headerByHeight: [Int: String]
    private let historyByScripthash: [String: [(txHash: String, height: Int)]]
    private let txHexByTxid: [String: String]
    private let maxBatchSize: Int?

    private let listenFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var methodCounts: [String: Int] = [:]
    private let acceptQueue = DispatchQueue(label: "com.artsabintsev.breaker.test.electrum-stub", attributes: .concurrent)

    static let genesisHeaderHex =
        "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a29ab5f49ffff001d1dac2b7c"

    init(
        tipHeight: Int,
        headerByHeight: [Int: String],
        historyByScripthash: [String: [(txHash: String, height: Int)]],
        txHexByTxid: [String: String],
        maxBatchSize: Int? = nil
    ) throws {
        self.tipHeight = tipHeight
        self.headerByHeight = headerByHeight
        self.historyByScripthash = historyByScripthash
        self.txHexByTxid = txHexByTxid
        self.maxBatchSize = maxBatchSize

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &addrLen)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        acceptQueue.async { [weak self] in
            self?.serveLoop()
        }
    }

    func resetCounts() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        let snapshot = methodCounts
        methodCounts.removeAll()
        return snapshot
    }

    func stop() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        lock.unlock()
        if !wasStopped {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func recordMethod(_ method: String) {
        lock.lock()
        methodCounts[method, default: 0] += 1
        lock.unlock()
    }

    private func serveLoop() {
        while !isStopped() {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 { break }
            acceptQueue.async { [weak self] in
                self?.handleClient(clientFD)
                Darwin.close(clientFD)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while !isStopped() {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            pending.append(contentsOf: buf[0..<n])
            var linesInBurst: [Data] = []
            while let nlIdx = pending.firstIndex(of: 0x0A) {
                let lineData = pending.subdata(in: 0..<nlIdx)
                pending.removeSubrange(0...nlIdx)
                if !lineData.isEmpty {
                    linesInBurst.append(lineData)
                }
            }
            if let maxBatchSize, linesInBurst.count > maxBatchSize {
                // Simulate a strict Electrum server rejecting an oversized pipelined batch.
                return
            }
            for lineData in linesInBurst {
                if let reply = processJSONLine(lineData) {
                    reply.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var sent = 0
                        while sent < raw.count {
                            let w = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                            if w <= 0 { break }
                            sent += w
                        }
                    }
                }
            }
        }
    }

    private func processJSONLine(_ data: Data) -> Data? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let arr = obj as? [[String: Any]] {
            if let maxBatchSize, arr.count > maxBatchSize {
                let errReplies: [[String: Any]] = arr.map { req in
                    ["jsonrpc": "2.0", "id": req["id"] ?? 0, "error": ["code": -32000, "message": "batch size limit exceeded"]]
                }
                guard let out = try? JSONSerialization.data(withJSONObject: errReplies) else { return nil }
                var line = out
                line.append(0x0A)
                return line
            }
            let replies = arr.map { handleRequest($0) }
            guard let out = try? JSONSerialization.data(withJSONObject: replies) else { return nil }
            var line = out
            line.append(0x0A)
            return line
        }
        if let dict = obj as? [String: Any] {
            let reply = handleRequest(dict)
            guard let out = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
            var line = out
            line.append(0x0A)
            return line
        }
        return nil
    }

    private func handleRequest(_ req: [String: Any]) -> [String: Any] {
        let id = req["id"] ?? 0
        let method = req["method"] as? String ?? ""
        let params = req["params"] as? [Any] ?? []
        recordMethod(method)

        let result: Any
        switch method {
        case "server.version":
            result = ["electrs-stub 1.0", "1.4"]
        case "server.features":
            result = [
                "genesis_hash": AppNetwork.mainnetGenesisBlockHash,
                "server_version": "electrs-stub 1.0",
                "protocol_min": "1.4",
                "protocol_max": "1.4",
                "hash_function": "sha256",
            ]
        case "blockchain.headers.subscribe":
            result = [
                "height": tipHeight,
                "hex": headerByHeight[tipHeight] ?? Self.genesisHeaderHex,
            ]
        case "blockchain.block.headers":
            let start = (params.first as? Int) ?? 0
            let count = (params.count > 1 ? params[1] as? Int : nil) ?? 0
            var hex = ""
            var actual = 0
            for h in start..<(start + count) {
                if let hdr = headerByHeight[h] {
                    hex += hdr
                    actual += 1
                } else {
                    break
                }
            }
            result = ["count": actual, "hex": hex, "max": 2016]
        case "blockchain.block.header":
            let height = (params.first as? Int) ?? 0
            result = headerByHeight[height] ?? Self.genesisHeaderHex
        case "blockchain.scripthash.get_history":
            let sh = (params.first as? String) ?? ""
            let entries = historyByScripthash[sh] ?? []
            result = entries.map { ["tx_hash": $0.txHash, "height": $0.height] }
        case "blockchain.transaction.get":
            let txid = (params.first as? String) ?? ""
            if let hex = txHexByTxid[txid] {
                result = hex
            } else {
                return ["jsonrpc": "2.0", "id": id, "error": ["code": -1, "message": "tx not found"]]
            }
        case "blockchain.transaction.get_merkle":
            let height = (params.count > 1 ? params[1] as? Int : nil) ?? 1
            result = ["block_height": height, "merkle": [] as [String], "pos": 0]
        default:
            result = NSNull()
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }
}
