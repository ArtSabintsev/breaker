import XCTest
@testable import WalletCore

final class PendingIncomingSummaryTests: XCTestCase {
    // MARK: - WalletTransactionItem Helpers

    func testTransactionItemUnconfirmedPredicates() {
        let unconfirmedIncoming = makeTx(
            txid: "tx-unconf-in",
            sent: 0,
            received: 50_000,
            delta: 50_000,
            isConfirmed: false
        )
        XCTAssertTrue(unconfirmedIncoming.isUnconfirmed)
        XCTAssertTrue(unconfirmedIncoming.isUnconfirmedIncoming)
        XCTAssertTrue(unconfirmedIncoming.isUnconfirmedWithReceivedOutputs)

        // Zero-delta unconfirmed tx (e.g. 0-sat or OP_RETURN) is NOT strictly incoming.
        let unconfirmedZeroDeltaNoCredit = makeTx(
            txid: "tx-unconf-zero-nocredit",
            sent: 0,
            received: 0,
            delta: 0,
            isConfirmed: false
        )
        XCTAssertTrue(unconfirmedZeroDeltaNoCredit.isUnconfirmed)
        XCTAssertFalse(unconfirmedZeroDeltaNoCredit.isUnconfirmedIncoming)
        XCTAssertFalse(unconfirmedZeroDeltaNoCredit.isUnconfirmedWithReceivedOutputs)

        let unconfirmedZeroDeltaSelfTransfer = makeTx(
            txid: "tx-unconf-zero-self",
            sent: 25_000,
            received: 25_000,
            delta: 0,
            isConfirmed: false
        )
        XCTAssertTrue(unconfirmedZeroDeltaSelfTransfer.isUnconfirmed)
        XCTAssertFalse(unconfirmedZeroDeltaSelfTransfer.isUnconfirmedIncoming)
        XCTAssertTrue(unconfirmedZeroDeltaSelfTransfer.isUnconfirmedWithReceivedOutputs)

        // Unconfirmed outgoing with change has negative delta but positive receivedSatoshis.
        let unconfirmedOutgoingWithChange = makeTx(
            txid: "tx-unconf-out-change",
            sent: 100_000,
            received: 40_000,
            delta: -60_000,
            isConfirmed: false
        )
        XCTAssertTrue(unconfirmedOutgoingWithChange.isUnconfirmed)
        XCTAssertFalse(unconfirmedOutgoingWithChange.isUnconfirmedIncoming)
        XCTAssertTrue(unconfirmedOutgoingWithChange.isUnconfirmedWithReceivedOutputs)

        // Unconfirmed outgoing drain (no change) has neither incoming nor received outputs.
        let unconfirmedOutgoingDrain = makeTx(
            txid: "tx-unconf-out-drain",
            sent: 100_000,
            received: 0,
            delta: -100_000,
            isConfirmed: false
        )
        XCTAssertTrue(unconfirmedOutgoingDrain.isUnconfirmed)
        XCTAssertFalse(unconfirmedOutgoingDrain.isUnconfirmedIncoming)
        XCTAssertFalse(unconfirmedOutgoingDrain.isUnconfirmedWithReceivedOutputs)

        // Confirmed incoming is never unconfirmed.
        let confirmedIncoming = makeTx(
            txid: "tx-conf-in",
            sent: 0,
            received: 50_000,
            delta: 50_000,
            isConfirmed: true,
            confirmations: 1
        )
        XCTAssertFalse(confirmedIncoming.isUnconfirmed)
        XCTAssertFalse(confirmedIncoming.isUnconfirmedIncoming)
        XCTAssertFalse(confirmedIncoming.isUnconfirmedWithReceivedOutputs)
    }

    // MARK: - PendingIncomingSummary: 0, 1, Multiple Incoming & Overflow

    func testZeroIncomingTransactions() {
        let confirmed = makeTx(
            txid: "tx-conf-1",
            sent: 0,
            received: 100_000,
            delta: 100_000,
            isConfirmed: true,
            confirmations: 6
        )
        let balance = makeBalance(confirmed: 100_000, trustedPending: 0, untrustedPending: 0)
        let summary = PendingIncomingSummary(
            transactions: [confirmed],
            balance: balance,
            isSingleKeyWallet: false
        )

        XCTAssertTrue(summary.incomingTransactions.isEmpty)
        XCTAssertTrue(summary.unconfirmedCreditTransactions.isEmpty)
        XCTAssertEqual(summary.incomingTotalAmount, .zero)
        XCTAssertEqual(summary.incomingCount, 0)
        XCTAssertEqual(summary.heroDisplayAmount, .zero)
        XCTAssertTrue(summary.heroTransactions.isEmpty)
        XCTAssertEqual(summary.heroTransactionCount, 0)
        XCTAssertFalse(summary.hasMultipleHeroTransactions)
        XCTAssertEqual(summary.heroTapDestination, .none)
    }

    func testSingleIncomingTransaction() {
        let tx = makeTx(
            txid: "tx-in-1",
            sent: 0,
            received: 75_000,
            delta: 75_000,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_100)
        )
        let balance = makeBalance(confirmed: 200_000, trustedPending: 0, untrustedPending: 75_000)
        let summary = PendingIncomingSummary(
            transactions: [tx],
            balance: balance,
            isSingleKeyWallet: false
        )

        XCTAssertEqual(summary.incomingTransactions, [tx])
        XCTAssertEqual(summary.unconfirmedCreditTransactions, [tx])
        XCTAssertEqual(summary.incomingTotalAmount, BitcoinAmount(satoshis: 75_000))
        XCTAssertEqual(summary.incomingCount, 1)
        XCTAssertEqual(summary.heroDisplayAmount, BitcoinAmount(satoshis: 75_000))
        XCTAssertEqual(summary.heroTransactions, [tx])
        XCTAssertEqual(summary.heroTransactionCount, 1)
        XCTAssertFalse(summary.hasMultipleHeroTransactions)
        XCTAssertEqual(summary.heroTapDestination, .single(tx))
    }

    func testMultipleIncomingTransactionsPreservesOrder() {
        let tx1 = makeTx(
            txid: "tx-in-newest",
            sent: 0,
            received: 30_000,
            delta: 30_000,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_300)
        )
        let tx2 = makeTx(
            txid: "tx-in-mid",
            sent: 0,
            received: 45_000,
            delta: 45_000,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_200)
        )
        let tx3 = makeTx(
            txid: "tx-in-oldest",
            sent: 0,
            received: 25_000,
            delta: 25_000,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_100)
        )
        let balance = makeBalance(confirmed: 0, trustedPending: 0, untrustedPending: 100_000)
        let summary = PendingIncomingSummary(
            transactions: [tx1, tx2, tx3],
            balance: balance,
            isSingleKeyWallet: false
        )

        XCTAssertEqual(summary.incomingTransactions, [tx1, tx2, tx3])
        XCTAssertEqual(summary.incomingTotalAmount, BitcoinAmount(satoshis: 100_000))
        XCTAssertEqual(summary.incomingCount, 3)
        XCTAssertEqual(summary.heroDisplayAmount, BitcoinAmount(satoshis: 100_000))
        XCTAssertEqual(summary.heroTransactions, [tx1, tx2, tx3])
        XCTAssertEqual(summary.heroTransactionCount, 3)
        XCTAssertTrue(summary.hasMultipleHeroTransactions)
        XCTAssertEqual(summary.heroTapDestination, .multiple([tx1, tx2, tx3]))
    }

    func testOverflowSaturationForIncomingTotalAndActivityGroup() {
        let maxDelta = Int64.max // 9_223_372_036_854_775_807
        let tx1 = makeTx(
            txid: "tx-max-1",
            sent: 0,
            received: UInt64(maxDelta),
            delta: maxDelta,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_100)
        )
        let tx2 = makeTx(
            txid: "tx-max-2",
            sent: 0,
            received: UInt64(maxDelta),
            delta: maxDelta,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_200)
        )
        let tx3 = makeTx(
            txid: "tx-max-3",
            sent: 0,
            received: 2,
            delta: 2,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_300)
        )

        // Two Int64.max items sum to UInt64.max - 1 without saturating.
        let nearMaxSummary = PendingIncomingSummary(
            transactions: [tx1, tx2],
            balance: makeBalance(confirmed: 0, trustedPending: 0, untrustedPending: UInt64.max - 1),
            isSingleKeyWallet: false
        )
        XCTAssertEqual(nearMaxSummary.incomingTotalAmount, BitcoinAmount(satoshis: UInt64.max - 1))

        // Adding 2 more overflows UInt64 and clamps at UInt64.max.
        let saturatedSummary = PendingIncomingSummary(
            transactions: [tx1, tx2, tx3],
            balance: makeBalance(confirmed: 0, trustedPending: 0, untrustedPending: UInt64.max),
            isSingleKeyWallet: false
        )
        XCTAssertEqual(saturatedSummary.incomingTotalAmount, BitcoinAmount(satoshis: UInt64.max))
        XCTAssertEqual(saturatedSummary.heroTransactions, [tx1, tx2, tx3])

        let partition = PendingIncomingSummary.partitionForActivity([tx1, tx2, tx3])
        XCTAssertEqual(partition.groupedIncoming?.totalAmount, BitcoinAmount(satoshis: UInt64.max))
        XCTAssertEqual(partition.groupedIncoming?.count, 3)
        XCTAssertTrue(partition.regularTransactions.isEmpty)
    }

    // MARK: - Single-Key (WIF), Watch-Only, HD Self-Transfer & Outgoing Internal Change

    func testSingleKeyWIFChangePopulatesHeroTransactions() {
        // WIF wallet sends with change returning to the single external address:
        // BDK reports untrustedPending > 0, trustedPending == 0, while balanceDelta < 0.
        let wifChangeTx = makeTx(
            txid: "tx-wif-change",
            sent: 100_000,
            received: 39_500,
            delta: -60_500,
            isConfirmed: false
        )
        let balance = makeBalance(confirmed: 0, trustedPending: 0, untrustedPending: 39_500)
        let summary = PendingIncomingSummary(
            transactions: [wifChangeTx],
            balance: balance,
            isSingleKeyWallet: true
        )

        XCTAssertTrue(summary.incomingTransactions.isEmpty)
        XCTAssertEqual(summary.incomingCount, 0)
        XCTAssertEqual(summary.incomingTotalAmount, .zero)
        XCTAssertEqual(summary.unconfirmedCreditTransactions, [wifChangeTx])
        XCTAssertEqual(summary.heroDisplayAmount, BitcoinAmount(satoshis: 39_500))
        XCTAssertEqual(summary.heroTransactions, [wifChangeTx])
        XCTAssertEqual(summary.heroTransactionCount, 1)
        XCTAssertFalse(summary.hasMultipleHeroTransactions)
        XCTAssertEqual(summary.heroTapDestination, .single(wifChangeTx))
    }

    func testSingleKeyWIFIncomingPlusChangeIncludesBothInHero() {
        let incomingTx = makeTx(
            txid: "tx-wif-in",
            sent: 0,
            received: 50_000,
            delta: 50_000,
            isConfirmed: false
        )
        let wifChangeTx = makeTx(
            txid: "tx-wif-change",
            sent: 80_000,
            received: 20_000,
            delta: -60_000,
            isConfirmed: false
        )
        // Even if untrustedPending <= incomingTotalAmount (e.g. incoming was partially spent),
        // single-key wallets use unconfirmedCreditTransactions for the hero row.
        let balance = makeBalance(confirmed: 0, trustedPending: 0, untrustedPending: 40_000)
        let summary = PendingIncomingSummary(
            transactions: [incomingTx, wifChangeTx],
            balance: balance,
            isSingleKeyWallet: true
        )

        XCTAssertEqual(summary.incomingTransactions, [incomingTx])
        XCTAssertEqual(summary.heroTransactions, [incomingTx, wifChangeTx])
        XCTAssertEqual(summary.heroTransactionCount, 2)
        XCTAssertTrue(summary.hasMultipleHeroTransactions)
        XCTAssertEqual(summary.heroTapDestination, .multiple([incomingTx, wifChangeTx]))
    }

    func testWatchOnlyWalletUsesStandardHDBehavior() {
        // Watch-only wallets have dual external/internal keychains (isSingleKeyWallet == false).
        let incomingTx = makeTx(
            txid: "tx-watch-in",
            sent: 0,
            received: 60_000,
            delta: 60_000,
            isConfirmed: false
        )
        let outgoingChangeTx = makeTx(
            txid: "tx-watch-out-change",
            sent: 100_000,
            received: 29_700,
            delta: -70_300,
            isConfirmed: false
        )
        let balance = makeBalance(
            confirmed: 500_000,
            trustedPending: 29_700,
            untrustedPending: 60_000
        )
        let summary = PendingIncomingSummary(
            transactions: [incomingTx, outgoingChangeTx],
            balance: balance,
            isSingleKeyWallet: false
        )

        XCTAssertEqual(summary.incomingTransactions, [incomingTx])
        XCTAssertEqual(summary.unconfirmedCreditTransactions, [incomingTx, outgoingChangeTx])
        XCTAssertEqual(summary.heroDisplayAmount, BitcoinAmount(satoshis: 60_000))
        XCTAssertEqual(summary.heroTransactions, [incomingTx])
        XCTAssertEqual(summary.heroTapDestination, .single(incomingTx))
    }

    func testHDSelfTransferToExternalAddressFallsBackToUnconfirmedCredits() {
        // Sending to own external receive address produces negative balanceDelta (-fee)
        // yet BDK places the output in untrustedPending.
        let selfTransfer = makeTx(
            txid: "tx-hd-self",
            sent: 50_000,
            received: 49_700,
            delta: -300,
            isConfirmed: false
        )
        let balance = makeBalance(confirmed: 100_000, trustedPending: 0, untrustedPending: 49_700)
        let summary = PendingIncomingSummary(
            transactions: [selfTransfer],
            balance: balance,
            isSingleKeyWallet: false
        )

        XCTAssertTrue(summary.incomingTransactions.isEmpty)
        XCTAssertEqual(summary.unconfirmedCreditTransactions, [selfTransfer])
        XCTAssertEqual(summary.heroDisplayAmount, BitcoinAmount(satoshis: 49_700))
        XCTAssertEqual(summary.heroTransactions, [selfTransfer])
        XCTAssertEqual(summary.heroTapDestination, .single(selfTransfer))
    }

    func testHDIncomingPlusSelfTransferWhereUntrustedExceedsIncomingTotal() {
        let incomingTx = makeTx(
            txid: "tx-hd-in",
            sent: 0,
            received: 50_000,
            delta: 50_000,
            isConfirmed: false
        )
        let selfTransfer = makeTx(
            txid: "tx-hd-self",
            sent: 40_000,
            received: 39_700,
            delta: -300,
            isConfirmed: false
        )
        let balance = makeBalance(confirmed: 0, trustedPending: 0, untrustedPending: 89_700)
        let summary = PendingIncomingSummary(
            transactions: [incomingTx, selfTransfer],
            balance: balance,
            isSingleKeyWallet: false
        )

        XCTAssertEqual(summary.incomingTransactions, [incomingTx])
        XCTAssertEqual(summary.incomingTotalAmount, BitcoinAmount(satoshis: 50_000))
        // untrustedPending (89_700) > incomingTotalAmount (50_000) -> falls back to unconfirmedCredits.
        XCTAssertEqual(summary.heroTransactions, [incomingTx, selfTransfer])
        XCTAssertEqual(summary.heroTapDestination, .multiple([incomingTx, selfTransfer]))
    }

    func testHDIncomingPlusUnrelatedOutgoingInternalChangeExcludesOutgoingChangeFromHero() {
        let incomingTx = makeTx(
            txid: "tx-hd-in",
            sent: 0,
            received: 80_000,
            delta: 80_000,
            isConfirmed: false
        )
        let outgoingWithInternalChange = makeTx(
            txid: "tx-hd-out-internal-change",
            sent: 200_000,
            received: 149_500,
            delta: -50_500,
            isConfirmed: false
        )
        let balance = makeBalance(
            confirmed: 300_000,
            trustedPending: 149_500,
            untrustedPending: 80_000
        )
        let summary = PendingIncomingSummary(
            transactions: [incomingTx, outgoingWithInternalChange],
            balance: balance,
            isSingleKeyWallet: false
        )

        XCTAssertEqual(summary.incomingTransactions, [incomingTx])
        XCTAssertEqual(summary.unconfirmedCreditTransactions, [incomingTx, outgoingWithInternalChange])
        XCTAssertEqual(summary.heroTransactions, [incomingTx])
        XCTAssertFalse(summary.heroTransactions.contains(outgoingWithInternalChange))
        XCTAssertEqual(summary.heroTransactionCount, 1)
        XCTAssertFalse(summary.hasMultipleHeroTransactions)
        XCTAssertEqual(summary.heroTapDestination, .single(incomingTx))
    }

    // MARK: - 0-Conf Spend & Confirmation Lifecycle Exclusions

    func testZeroConfSpendProducesEmptyHeroWhilePreservingIncomingCount() {
        // Incoming unconfirmed UTXO was spent 0-conf before confirming:
        // BDK drops untrustedPending to 0 while the incoming tx stays unconfirmed in transactions.
        let spentIncoming = makeTx(
            txid: "tx-0conf-in",
            sent: 0,
            received: 50_000,
            delta: 50_000,
            isConfirmed: false
        )
        let zeroConfSpend = makeTx(
            txid: "tx-0conf-spend",
            sent: 50_000,
            received: 0,
            delta: -50_000,
            isConfirmed: false
        )
        let balance = makeBalance(confirmed: 0, trustedPending: 0, untrustedPending: 0)

        let hdSummary = PendingIncomingSummary(
            transactions: [zeroConfSpend, spentIncoming],
            balance: balance,
            isSingleKeyWallet: false
        )
        XCTAssertEqual(hdSummary.incomingCount, 1)
        XCTAssertEqual(hdSummary.incomingTransactions, [spentIncoming])
        XCTAssertEqual(hdSummary.incomingTotalAmount, BitcoinAmount(satoshis: 50_000))
        XCTAssertEqual(hdSummary.heroDisplayAmount, .zero)
        XCTAssertTrue(hdSummary.heroTransactions.isEmpty)
        XCTAssertEqual(hdSummary.heroTransactionCount, 0)
        XCTAssertFalse(hdSummary.hasMultipleHeroTransactions)
        XCTAssertEqual(hdSummary.heroTapDestination, .none)

        // Same invariant holds for single-key wallets when untrustedPending == 0.
        let wifSummary = PendingIncomingSummary(
            transactions: [zeroConfSpend, spentIncoming],
            balance: balance,
            isSingleKeyWallet: true
        )
        XCTAssertEqual(wifSummary.incomingCount, 1)
        XCTAssertTrue(wifSummary.heroTransactions.isEmpty)
        XCTAssertEqual(wifSummary.heroTapDestination, .none)
    }

    func testConfirmingAndFinalizedTransactionsExcludedFromUnconfirmedIncoming() {
        let confirmingTxs = (UInt32(1)...UInt32(5)).map { confs in
            makeTx(
                txid: "tx-confirming-\(confs)",
                sent: 0,
                received: 10_000 * UInt64(confs),
                delta: Int64(10_000 * confs),
                isConfirmed: true,
                confirmations: confs
            )
        }
        let finalizedSix = makeTx(
            txid: "tx-final-6",
            sent: 0,
            received: 60_000,
            delta: 60_000,
            isConfirmed: true,
            confirmations: 6
        )
        let finalizedDeep = makeTx(
            txid: "tx-final-120",
            sent: 0,
            received: 120_000,
            delta: 120_000,
            isConfirmed: true,
            confirmations: 120
        )

        let allConfirmed = confirmingTxs + [finalizedSix, finalizedDeep]
        for tx in allConfirmed {
            XCTAssertFalse(tx.isUnconfirmed)
            XCTAssertFalse(tx.isUnconfirmedIncoming)
            XCTAssertFalse(tx.isUnconfirmedWithReceivedOutputs)
        }

        let balance = makeBalance(confirmed: 330_000, trustedPending: 0, untrustedPending: 0)
        let summary = PendingIncomingSummary(
            transactions: allConfirmed,
            balance: balance,
            isSingleKeyWallet: false
        )
        XCTAssertTrue(summary.incomingTransactions.isEmpty)
        XCTAssertTrue(summary.unconfirmedCreditTransactions.isEmpty)
        XCTAssertEqual(summary.incomingTotalAmount, .zero)
        XCTAssertEqual(summary.heroTapDestination, .none)

        let partition = PendingIncomingSummary.partitionForActivity(allConfirmed)
        XCTAssertNil(partition.groupedIncoming)
        XCTAssertEqual(partition.regularTransactions, allConfirmed)
        XCTAssertFalse(partition.isEmpty)
    }

    // MARK: - Activity Partitioning

    func testPartitionForActivityEmptyList() {
        let partition = PendingIncomingSummary.partitionForActivity([])
        XCTAssertNil(partition.groupedIncoming)
        XCTAssertTrue(partition.regularTransactions.isEmpty)
        XCTAssertTrue(partition.isEmpty)
    }

    func testPartitionForActivityZeroAndOneUnconfirmedIncomingLeavesRowUngrouped() {
        let unconfOutgoing = makeTx(
            txid: "tx-out-0",
            sent: 20_000,
            received: 5_000,
            delta: -15_000,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_500)
        )
        let unconfIncoming = makeTx(
            txid: "tx-in-0",
            sent: 0,
            received: 30_000,
            delta: 30_000,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_400)
        )
        let confirming = makeTx(
            txid: "tx-conf-2",
            sent: 0,
            received: 40_000,
            delta: 40_000,
            isConfirmed: true,
            confirmations: 2,
            timestamp: Date(timeIntervalSince1970: 1_750_000_300)
        )

        // 0 unconfirmed incoming
        let zeroPartition = PendingIncomingSummary.partitionForActivity([unconfOutgoing, confirming])
        XCTAssertNil(zeroPartition.groupedIncoming)
        XCTAssertEqual(zeroPartition.regularTransactions, [unconfOutgoing, confirming])
        XCTAssertFalse(zeroPartition.isEmpty)

        // 1 unconfirmed incoming: remains directly in regularTransactions in original order
        let singleList = [unconfOutgoing, unconfIncoming, confirming]
        let onePartition = PendingIncomingSummary.partitionForActivity(singleList)
        XCTAssertNil(onePartition.groupedIncoming)
        XCTAssertEqual(onePartition.regularTransactions, singleList)
        XCTAssertFalse(onePartition.isEmpty)
    }

    func testPartitionForActivityTwoUnconfirmedIncomingGroupsOnlyIncomingAndPreservesRegularOrder() {
        let t1 = Date(timeIntervalSince1970: 1_750_000_100)
        let t2 = Date(timeIntervalSince1970: 1_750_000_250)
        let tLaterOutgoing = Date(timeIntervalSince1970: 1_750_000_999)

        let unconfOut = makeTx(
            txid: "tx-out-unconf",
            sent: 50_000,
            received: 10_000,
            delta: -40_000,
            isConfirmed: false,
            timestamp: tLaterOutgoing
        )
        let in1 = makeTx(
            txid: "tx-in-1",
            sent: 0,
            received: 12_000,
            delta: 12_000,
            isConfirmed: false,
            timestamp: t2
        )
        let in2 = makeTx(
            txid: "tx-in-2",
            sent: 0,
            received: 18_000,
            delta: 18_000,
            isConfirmed: false,
            timestamp: t1
        )
        let confirming = makeTx(
            txid: "tx-confirming-3",
            sent: 0,
            received: 90_000,
            delta: 90_000,
            isConfirmed: true,
            confirmations: 3,
            timestamp: Date(timeIntervalSince1970: 1_750_000_050)
        )
        let finalizedOut = makeTx(
            txid: "tx-final-out",
            sent: 30_000,
            received: 0,
            delta: -30_000,
            isConfirmed: true,
            confirmations: 12,
            timestamp: Date(timeIntervalSince1970: 1_750_000_010)
        )

        let allFiltered = [unconfOut, in1, in2, confirming, finalizedOut]
        let partition = PendingIncomingSummary.partitionForActivity(allFiltered)

        XCTAssertFalse(partition.isEmpty)
        XCTAssertEqual(
            partition.groupedIncoming,
            ActivityIncomingGroup(
                transactions: [in1, in2],
                totalAmount: BitcoinAmount(satoshis: 30_000),
                latestTimestamp: t2
            )
        )
        XCTAssertEqual(partition.groupedIncoming?.count, 2)
        // Regular rows exclude the grouped incoming txs and preserve relative order.
        XCTAssertEqual(partition.regularTransactions, [unconfOut, confirming, finalizedOut])
    }

    func testPartitionForActivityFiveIncomingAcrossAllReceivedAndSentFilters() {
        let timestamps = (1...5).map { Date(timeIntervalSince1970: 1_750_000_000 + Double($0 * 60)) }
        // Canonical order: nil timestamp first, then descending timestamps.
        let inNil = makeTx(txid: "tx-in-nil", sent: 0, received: 10_000, delta: 10_000, isConfirmed: false, timestamp: nil)
        let in5 = makeTx(txid: "tx-in-5", sent: 0, received: 20_000, delta: 20_000, isConfirmed: false, timestamp: timestamps[4])
        let in4 = makeTx(txid: "tx-in-4", sent: 0, received: 30_000, delta: 30_000, isConfirmed: false, timestamp: timestamps[3])
        let in3 = makeTx(txid: "tx-in-3", sent: 0, received: 40_000, delta: 40_000, isConfirmed: false, timestamp: timestamps[2])
        let in2 = makeTx(txid: "tx-in-2", sent: 0, received: 50_000, delta: 50_000, isConfirmed: false, timestamp: timestamps[0])
        let unconfSent = makeTx(txid: "tx-sent-0", sent: 70_000, received: 20_000, delta: -50_000, isConfirmed: false, timestamp: timestamps[1])
        let confirmedRecv = makeTx(txid: "tx-conf-recv", sent: 0, received: 80_000, delta: 80_000, isConfirmed: true, confirmations: 4, timestamp: Date(timeIntervalSince1970: 1_749_999_000))
        let confirmedSent = makeTx(txid: "tx-conf-sent", sent: 90_000, received: 0, delta: -90_000, isConfirmed: true, confirmations: 10, timestamp: Date(timeIntervalSince1970: 1_749_998_000))

        let allTxs = [inNil, in5, in4, in3, unconfSent, in2, confirmedRecv, confirmedSent]

        // All filter
        let allPartition = PendingIncomingSummary.partitionForActivity(allTxs)
        XCTAssertEqual(allPartition.groupedIncoming?.transactions, [inNil, in5, in4, in3, in2])
        XCTAssertEqual(allPartition.groupedIncoming?.count, 5)
        XCTAssertEqual(allPartition.groupedIncoming?.totalAmount, BitcoinAmount(satoshis: 150_000))
        XCTAssertEqual(allPartition.groupedIncoming?.latestTimestamp, timestamps[4])
        XCTAssertEqual(allPartition.regularTransactions, [unconfSent, confirmedRecv, confirmedSent])

        // Received filter (`isIncoming`, i.e. balanceDelta >= 0)
        let receivedFiltered = allTxs.filter(\.isIncoming)
        let receivedPartition = PendingIncomingSummary.partitionForActivity(receivedFiltered)
        XCTAssertEqual(receivedPartition.groupedIncoming?.transactions, [inNil, in5, in4, in3, in2])
        XCTAssertEqual(receivedPartition.groupedIncoming?.count, 5)
        XCTAssertEqual(receivedPartition.groupedIncoming?.totalAmount, BitcoinAmount(satoshis: 150_000))
        XCTAssertEqual(receivedPartition.groupedIncoming?.latestTimestamp, timestamps[4])
        XCTAssertEqual(receivedPartition.regularTransactions, [confirmedRecv])

        // Sent filter (`!isIncoming`, i.e. balanceDelta < 0)
        let sentFiltered = allTxs.filter { !$0.isIncoming }
        let sentPartition = PendingIncomingSummary.partitionForActivity(sentFiltered)
        XCTAssertNil(sentPartition.groupedIncoming)
        XCTAssertEqual(sentPartition.regularTransactions, [unconfSent, confirmedSent])
        XCTAssertFalse(sentPartition.isEmpty)
    }

    func testPartitionForActivityAllNilTimestampsYieldsNilLatestTimestamp() {
        let in1 = makeTx(txid: "tx-nil-1", sent: 0, received: 15_000, delta: 15_000, isConfirmed: false, timestamp: nil)
        let in2 = makeTx(txid: "tx-nil-2", sent: 0, received: 25_000, delta: 25_000, isConfirmed: false, timestamp: nil)

        let partition = PendingIncomingSummary.partitionForActivity([in1, in2])
        XCTAssertFalse(partition.isEmpty)
        XCTAssertEqual(partition.groupedIncoming?.transactions, [in1, in2])
        XCTAssertEqual(partition.groupedIncoming?.totalAmount, BitcoinAmount(satoshis: 40_000))
        XCTAssertNil(partition.groupedIncoming?.latestTimestamp)
        XCTAssertTrue(partition.regularTransactions.isEmpty)
    }

    // MARK: - Helpers

    private func makeBalance(
        confirmed: UInt64,
        trustedPending: UInt64,
        untrustedPending: UInt64,
        immature: UInt64 = 0
    ) -> WalletBalanceSummary {
        let (p1, o1) = confirmed.addingReportingOverflow(trustedPending)
        let (p2, o2) = (o1 ? UInt64.max : p1).addingReportingOverflow(untrustedPending)
        let (total, o3) = (o2 ? UInt64.max : p2).addingReportingOverflow(immature)
        return WalletBalanceSummary(
            confirmed: BitcoinAmount(satoshis: confirmed),
            trustedPending: BitcoinAmount(satoshis: trustedPending),
            untrustedPending: BitcoinAmount(satoshis: untrustedPending),
            immature: BitcoinAmount(satoshis: immature),
            spendable: BitcoinAmount(satoshis: confirmed),
            total: BitcoinAmount(satoshis: o3 ? UInt64.max : total)
        )
    }

    private func makeTx(
        txid: String,
        sent: UInt64,
        received: UInt64,
        delta: Int64,
        isConfirmed: Bool,
        confirmations: UInt32? = nil,
        timestamp: Date? = Date(timeIntervalSince1970: 1_750_000_000)
    ) -> WalletTransactionItem {
        WalletTransactionItem(
            txid: txid,
            sentSatoshis: sent,
            receivedSatoshis: received,
            balanceDelta: delta,
            feeSatoshis: 300,
            feeRateSatPerVb: 2,
            vsize: 141,
            isConfirmed: isConfirmed,
            confirmationHeight: isConfirmed ? 900_000 : nil,
            confirmations: confirmations,
            timestamp: timestamp
        )
    }
}
