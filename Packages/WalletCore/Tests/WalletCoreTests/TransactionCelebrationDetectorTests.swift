import XCTest
@testable import WalletCore

final class TransactionCelebrationDetectorTests: XCTestCase {
    private let walletA = UUID()
    private let walletB = UUID()

    private var scopeAMainnet: TransactionCelebrationScope {
        TransactionCelebrationScope(walletID: walletA, network: .mainnet)
    }

    private var scopeATestnet: TransactionCelebrationScope {
        TransactionCelebrationScope(walletID: walletA, network: .testnet4)
    }

    private var scopeBMainnet: TransactionCelebrationScope {
        TransactionCelebrationScope(walletID: walletB, network: .mainnet)
    }

    // MARK: - Baseline Gate & Cold Launch Safety

    func testProcessSnapshotBeforeBaselineNeverEmits() {
        var detector = TransactionCelebrationDetector()
        let incoming = makeTx(txid: "tx-incoming-1", received: 50_000, delta: 50_000, isConfirmed: false)

        XCTAssertNil(detector.activeScope)
        XCTAssertFalse(detector.isBaselineSeeded(for: scopeAMainnet))

        let emittedEmpty = detector.processSnapshot(scope: scopeAMainnet, transactions: [])
        XCTAssertTrue(emittedEmpty.isEmpty)
        XCTAssertFalse(detector.isBaselineSeeded(for: scopeAMainnet))

        let emittedIncoming = detector.processSnapshot(scope: scopeAMainnet, transactions: [incoming])
        XCTAssertTrue(emittedIncoming.isEmpty)
        XCTAssertFalse(detector.hasPendingEvents)
        XCTAssertFalse(detector.isBaselineSeeded(for: scopeAMainnet))
    }

    func testSeedBaselineNeverEmitsForExistingConfirmedOrUnconfirmedTransactions() {
        var detector = TransactionCelebrationDetector()
        let confirmedIn = makeTx(txid: "tx-base-conf-in", received: 100_000, delta: 100_000, isConfirmed: true, confirmations: 10)
        let unconfirmedIn = makeTx(txid: "tx-base-unconf-in", received: 25_000, delta: 25_000, isConfirmed: false)
        let unconfirmedOut = makeTx(txid: "tx-base-unconf-out", sent: 40_000, received: 10_000, delta: -30_000, isConfirmed: false)

        detector.seedBaseline(
            scope: scopeAMainnet,
            transactions: [confirmedIn, unconfirmedIn, unconfirmedOut]
        )

        XCTAssertEqual(detector.activeScope, scopeAMainnet)
        XCTAssertTrue(detector.isBaselineSeeded(for: scopeAMainnet))
        XCTAssertTrue(detector.isBaselineSeeded(walletID: walletA, network: .mainnet))
        XCTAssertFalse(detector.hasPendingEvents)
        XCTAssertNil(detector.dequeueNext())

        // Repeating the exact baseline snapshot must still emit nothing.
        let repeatEvents = detector.processSnapshot(
            scope: scopeAMainnet,
            transactions: [confirmedIn, unconfirmedIn, unconfirmedOut]
        )
        XCTAssertTrue(repeatEvents.isEmpty)
        XCTAssertFalse(detector.hasPendingEvents)
    }

    func testEmptyBaselineAllowsFirstLiveReceiveOnFreshWallet() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(walletID: walletA, network: .signet, transactions: [])

        let firstReceive = makeTx(txid: "tx-first-ever", received: 10_000, delta: 10_000, isConfirmed: false)
        let events = detector.processSnapshot(walletID: walletA, network: .signet, transactions: [firstReceive])

        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.kind, .received)
        XCTAssertEqual(events.first?.txid, "tx-first-ever")
        XCTAssertEqual(events.first?.network, .signet)
        XCTAssertEqual(events.first?.walletID, walletA)
        XCTAssertEqual(events.first?.displayAmount, BitcoinAmount(satoshis: 10_000))
    }

    // MARK: - Newly Received (.received)

    func testLiveUnconfirmedIncomingEmitsReceivedThenConfirmed() {
        var detector = TransactionCelebrationDetector()
        let baseTx = makeTx(txid: "tx-old", received: 100_000, delta: 100_000, isConfirmed: true, confirmations: 20)
        detector.seedBaseline(scope: scopeAMainnet, transactions: [baseTx])

        // Sync 1: new 0-conf incoming tx appears.
        let incoming0Conf = makeTx(txid: "tx-live-in", received: 75_000, delta: 75_000, isConfirmed: false)
        let sync1 = detector.processSnapshot(scope: scopeAMainnet, transactions: [baseTx, incoming0Conf])
        XCTAssertEqual(sync1.map(\.kind), [.received])
        XCTAssertEqual(sync1.map(\.txid), ["tx-live-in"])
        XCTAssertEqual(detector.dequeueNext()?.kind, .received)

        // Sync 2: still 0-conf -> nothing emitted.
        let sync2 = detector.processSnapshot(scope: scopeAMainnet, transactions: [baseTx, incoming0Conf])
        XCTAssertTrue(sync2.isEmpty)

        // Sync 3: mines into a block (1 conf) -> emits .confirmed.
        let incoming1Conf = makeTx(
            txid: "tx-live-in",
            received: 75_000,
            delta: 75_000,
            isConfirmed: true,
            confirmationHeight: 900_001,
            confirmations: 1
        )
        let sync3 = detector.processSnapshot(scope: scopeAMainnet, transactions: [baseTx, incoming1Conf])
        XCTAssertEqual(sync3.map(\.kind), [.confirmed])
        XCTAssertEqual(sync3.map(\.txid), ["tx-live-in"])
        XCTAssertEqual(detector.dequeueNext()?.kind, .confirmed)

        // Sync 4: reaches 6 confirmations -> nothing emitted.
        let incoming6Conf = incoming1Conf.withConfirmations(6)
        let sync4 = detector.processSnapshot(scope: scopeAMainnet, transactions: [baseTx, incoming6Conf])
        XCTAssertTrue(sync4.isEmpty)
    }

    func testNewlyDiscoveredAlreadyConfirmedIncomingEmitsOnlyReceived() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        // Incoming tx arrives already confirmed (never observed at 0-conf).
        let confirmedIncoming = makeTx(
            txid: "tx-arrived-confirmed",
            received: 250_000,
            delta: 250_000,
            isConfirmed: true,
            confirmationHeight: 900_050,
            confirmations: 2
        )
        let sync1 = detector.processSnapshot(scope: scopeAMainnet, transactions: [confirmedIncoming])
        XCTAssertEqual(sync1.count, 1)
        XCTAssertEqual(sync1.first?.kind, .received)
        XCTAssertEqual(sync1.first?.txid, "tx-arrived-confirmed")

        // Subsequent sync at higher confirmation depth must NOT emit .confirmed.
        let sync2 = detector.processSnapshot(
            scope: scopeAMainnet,
            transactions: [confirmedIncoming.withConfirmations(3)]
        )
        XCTAssertTrue(sync2.isEmpty)
    }

    func testOutgoingAndZeroDeltaTransactionsNeverEmitReceived() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        let outgoingUnconf = makeTx(txid: "tx-out-unconf", sent: 100_000, received: 20_000, delta: -80_000, isConfirmed: false)
        let outgoingConf = makeTx(txid: "tx-out-conf", sent: 50_000, received: 0, delta: -50_000, isConfirmed: true, confirmations: 1)
        let zeroDeltaOpReturn = makeTx(txid: "tx-zero-opret", sent: 0, received: 0, delta: 0, isConfirmed: false)
        let zeroDeltaSelf = makeTx(txid: "tx-zero-self", sent: 30_000, received: 30_000, delta: 0, isConfirmed: false)
        let emptyTxid = makeTx(txid: "   ", received: 50_000, delta: 50_000, isConfirmed: false)

        let events = detector.processSnapshot(
            scope: scopeAMainnet,
            transactions: [outgoingUnconf, outgoingConf, zeroDeltaOpReturn, zeroDeltaSelf, emptyTxid]
        )
        XCTAssertTrue(events.isEmpty)
        XCTAssertFalse(detector.hasPendingEvents)
    }

    // MARK: - Newly Confirmed (.confirmed)

    func testBaselineUnconfirmedOutgoingAndIncomingEmitConfirmedOnFirstConfirmation() {
        var detector = TransactionCelebrationDetector()
        let baseUnconfOut = makeTx(txid: "tx-out-pending", sent: 60_000, received: 10_000, delta: -50_000, isConfirmed: false)
        let baseUnconfIn = makeTx(txid: "tx-in-pending", received: 45_000, delta: 45_000, isConfirmed: false)

        detector.seedBaseline(scope: scopeAMainnet, transactions: [baseUnconfOut, baseUnconfIn])
        XCTAssertFalse(detector.hasPendingEvents)

        let nowConfOut = makeTx(
            txid: "tx-out-pending",
            sent: 60_000,
            received: 10_000,
            delta: -50_000,
            isConfirmed: true,
            confirmationHeight: 900_100,
            confirmations: 1,
            timestamp: Date(timeIntervalSince1970: 1_750_000_200)
        )
        let nowConfIn = makeTx(
            txid: "tx-in-pending",
            received: 45_000,
            delta: 45_000,
            isConfirmed: true,
            confirmationHeight: 900_100,
            confirmations: 1,
            timestamp: Date(timeIntervalSince1970: 1_750_000_200)
        )

        let events = detector.processSnapshot(scope: scopeAMainnet, transactions: [nowConfOut, nowConfIn])
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events.allSatisfy { $0.kind == .confirmed })
        // Same height & timestamp -> larger magnitude (50,000 sats) sorts ahead of 45,000 sats.
        XCTAssertEqual(events.map(\.txid), ["tx-out-pending", "tx-in-pending"])
        XCTAssertEqual(events[0].displayAmount, BitcoinAmount(satoshis: 50_000))
        XCTAssertFalse(events[0].isIncoming)
        XCTAssertTrue(events[1].isIncoming)
    }

    func testLiveOutgoingSendTracksUnconfirmedThenEmitsConfirmed() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        // Post-broadcast sync shows 0-conf outgoing tx -> no .received modal.
        let send0Conf = makeTx(txid: "tx-my-send", sent: 120_000, received: 19_500, delta: -100_500, isConfirmed: false)
        let sync1 = detector.processSnapshot(scope: scopeAMainnet, transactions: [send0Conf])
        XCTAssertTrue(sync1.isEmpty)

        // Next sync mines it into a block -> emits .confirmed.
        let send1Conf = makeTx(
            txid: "tx-my-send",
            sent: 120_000,
            received: 19_500,
            delta: -100_500,
            isConfirmed: true,
            confirmationHeight: 900_200,
            confirmations: 1
        )
        let sync2 = detector.processSnapshot(scope: scopeAMainnet, transactions: [send1Conf])
        XCTAssertEqual(sync2.count, 1)
        XCTAssertEqual(sync2.first?.kind, .confirmed)
        XCTAssertEqual(sync2.first?.txid, "tx-my-send")
        XCTAssertEqual(sync2.first?.displayAmount, BitcoinAmount(satoshis: 100_500))
    }

    func testConfirmedItemWithClampedConfirmationsNeverFalselyEmitsConfirmed() {
        var detector = TransactionCelebrationDetector()
        let confirmedBaseline = makeTx(
            txid: "tx-clamped",
            sent: 20_000,
            received: 0,
            delta: -20_000,
            isConfirmed: true,
            confirmations: 1
        ).withConfirmations(0)

        // WalletTransactionItem.init clamps confirmed items to >= 1 confirmation.
        XCTAssertEqual(confirmedBaseline.confirmations, 1)
        detector.seedBaseline(scope: scopeAMainnet, transactions: [confirmedBaseline])

        let laterSync = confirmedBaseline.withConfirmations(2)
        let events = detector.processSnapshot(scope: scopeAMainnet, transactions: [laterSync])
        XCTAssertTrue(events.isEmpty)
    }

    func testBatchOrderingTieBreakersAndPermutationInvariance() {
        let sameDate = Date(timeIntervalSince1970: 1_750_000_500)
        let datedLarger = makeTx(txid: "tx-b", received: 90_000, delta: 90_000, isConfirmed: false, timestamp: sameDate)
        let datedSmallerA = makeTx(txid: "tx-a", received: 50_000, delta: 50_000, isConfirmed: false, timestamp: sameDate)
        let datedSmallerC = makeTx(txid: "tx-c", received: 50_000, delta: 50_000, isConfirmed: false, timestamp: sameDate)
        let nilTimestamp = makeTx(txid: "tx-0", received: 999_000, delta: 999_000, isConfirmed: false, timestamp: nil)

        let expectedOrder = ["tx-b", "tx-a", "tx-c", "tx-0"]
        let permutations: [[WalletTransactionItem]] = [
            [datedLarger, datedSmallerA, datedSmallerC, nilTimestamp],
            [nilTimestamp, datedSmallerC, datedSmallerA, datedLarger],
            [datedSmallerC, nilTimestamp, datedLarger, datedSmallerA],
        ]

        for input in permutations {
            var detector = TransactionCelebrationDetector(maxEventsPerBatch: 10, maxQueuedEvents: 10)
            detector.seedBaseline(scope: scopeAMainnet, transactions: [])
            let emitted = detector.processSnapshot(scope: scopeAMainnet, transactions: input)
            XCTAssertEqual(emitted.map(\.txid), expectedOrder)
        }
    }

    // MARK: - Deduplication, Reorg Flaps, Disappearances & RBF

    func testReorgFlapNeverDoubleEmitsConfirmed() {
        var detector = TransactionCelebrationDetector()
        let unconf = makeTx(txid: "tx-reorg", sent: 50_000, received: 0, delta: -50_000, isConfirmed: false)
        let conf1 = makeTx(txid: "tx-reorg", sent: 50_000, received: 0, delta: -50_000, isConfirmed: true, confirmationHeight: 900_300, confirmations: 1)

        detector.seedBaseline(scope: scopeAMainnet, transactions: [unconf])

        // First confirmation emits .confirmed.
        XCTAssertEqual(detector.processSnapshot(scope: scopeAMainnet, transactions: [conf1]).map(\.kind), [.confirmed])
        XCTAssertTrue(detector.hasEmitted(txid: "tx-reorg", kind: .confirmed, in: scopeAMainnet))

        // Block reorg drops tx back to mempool (0-conf).
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: [unconf]).isEmpty)

        // Re-mined in new block -> MUST NOT emit .confirmed a second time.
        let confReMined = makeTx(txid: "tx-reorg", sent: 50_000, received: 0, delta: -50_000, isConfirmed: true, confirmationHeight: 900_301, confirmations: 1)
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: [confReMined]).isEmpty)
    }

    func testBaselineConfirmedTxReorgFlapNeverEmitsConfirmed() {
        var detector = TransactionCelebrationDetector()
        let baseConfirmed = makeTx(txid: "tx-base-reorg", received: 90_000, delta: 90_000, isConfirmed: true, confirmationHeight: 900_000, confirmations: 1)
        let droppedUnconf = makeTx(txid: "tx-base-reorg", received: 90_000, delta: 90_000, isConfirmed: false)

        detector.seedBaseline(scope: scopeAMainnet, transactions: [baseConfirmed])

        // Temporarily reorgs back to unconfirmed, then confirms again.
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: [droppedUnconf]).isEmpty)
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: [baseConfirmed]).isEmpty)
    }

    func testTransientSnapshotOmissionAndReappearanceNeverReEmitsReceived() {
        var detector = TransactionCelebrationDetector()
        let baseIncoming = makeTx(txid: "tx-base-in", received: 33_000, delta: 33_000, isConfirmed: true, confirmations: 3)
        let baseUnconfOut = makeTx(txid: "tx-base-out", sent: 40_000, received: 0, delta: -40_000, isConfirmed: false)

        detector.seedBaseline(scope: scopeAMainnet, transactions: [baseIncoming, baseUnconfOut])

        // Glitchy sync omits both transactions temporarily.
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: []).isEmpty)

        // Next sync restores baseIncoming (must NOT emit .received) and confirms baseUnconfOut (DOES emit .confirmed).
        let nowConfOut = makeTx(txid: "tx-base-out", sent: 40_000, received: 0, delta: -40_000, isConfirmed: true, confirmations: 1)
        let events = detector.processSnapshot(scope: scopeAMainnet, transactions: [baseIncoming, nowConfOut])
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.kind, .confirmed)
        XCTAssertEqual(events.first?.txid, "tx-base-out")
    }

    func testCaseInsensitiveTxidAndDuplicateSnapshotEntriesDeduplicate() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        let lowerUnconf = makeTx(txid: "abcdef01", received: 50_000, delta: 50_000, isConfirmed: false)
        let upperConf = makeTx(txid: "ABCDEF01", received: 50_000, delta: 50_000, isConfirmed: true, confirmations: 1)

        // Single batch contains both lower unconfirmed and upper confirmed copies of same txid.
        let sync1 = detector.processSnapshot(scope: scopeAMainnet, transactions: [lowerUnconf, upperConf])
        XCTAssertEqual(sync1.count, 1)
        XCTAssertEqual(sync1.first?.kind, .received)
        XCTAssertTrue(sync1.first?.transaction.isConfirmed == true)

        // Later refresh with lowercase confirmed must not emit anything.
        let lowerConf = makeTx(txid: "abcdef01", received: 50_000, delta: 50_000, isConfirmed: true, confirmations: 2)
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: [lowerConf]).isEmpty)
        XCTAssertTrue(detector.hasEmitted(txid: "ABCDEF01", kind: .received, in: scopeAMainnet))
    }

    func testRBFReplacementEmitsOnceForNewTxidAndNeverReEmitsEvictedTxid() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        let originalTx = makeTx(txid: "tx-rbf-v1", received: 50_000, delta: 50_000, isConfirmed: false)
        XCTAssertEqual(detector.processSnapshot(scope: scopeAMainnet, transactions: [originalTx]).map(\.txid), ["tx-rbf-v1"])

        // RBF replaces v1 with v2.
        let replacementTx = makeTx(txid: "tx-rbf-v2", received: 50_000, delta: 50_000, isConfirmed: false)
        XCTAssertEqual(detector.processSnapshot(scope: scopeAMainnet, transactions: [replacementTx]).map(\.txid), ["tx-rbf-v2"])

        // If stale server briefly serves v1 again, v1 is already observed & emitted -> no duplicate.
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: [originalTx, replacementTx]).isEmpty)
    }

    // MARK: - Priority Ordering, Batch Cap & FIFO Queueing

    func testSingleBatchOrdersReceivedBeforeConfirmedAndNewestFirst() {
        var detector = TransactionCelebrationDetector(maxEventsPerBatch: 10, maxQueuedEvents: 10)
        let pendingOutOld = makeTx(txid: "tx-conf-old", sent: 10_000, received: 0, delta: -10_000, isConfirmed: false)
        let pendingOutNew = makeTx(txid: "tx-conf-new", sent: 10_000, received: 0, delta: -10_000, isConfirmed: false)
        detector.seedBaseline(scope: scopeAMainnet, transactions: [pendingOutOld, pendingOutNew])

        let recv0ConfNewer = makeTx(
            txid: "tx-recv-0conf-newer",
            received: 20_000,
            delta: 20_000,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_500)
        )
        let recv0ConfOlder = makeTx(
            txid: "tx-recv-0conf-older",
            received: 99_000,
            delta: 99_000,
            isConfirmed: false,
            timestamp: Date(timeIntervalSince1970: 1_750_000_100)
        )
        let recvConfirmed = makeTx(
            txid: "tx-recv-confirmed",
            received: 500_000,
            delta: 500_000,
            isConfirmed: true,
            confirmationHeight: 900_400,
            confirmations: 1,
            timestamp: Date(timeIntervalSince1970: 1_750_000_600)
        )
        let confirmedHigherBlock = makeTx(
            txid: "tx-conf-new",
            sent: 10_000,
            received: 0,
            delta: -10_000,
            isConfirmed: true,
            confirmationHeight: 900_402,
            confirmations: 1,
            timestamp: Date(timeIntervalSince1970: 1_750_000_700)
        )
        let confirmedLowerBlock = makeTx(
            txid: "tx-conf-old",
            sent: 10_000,
            received: 0,
            delta: -10_000,
            isConfirmed: true,
            confirmationHeight: 900_401,
            confirmations: 2,
            timestamp: Date(timeIntervalSince1970: 1_750_000_650)
        )

        // Pass in intentionally scrambled order to verify deterministic output.
        let events = detector.processSnapshot(
            scope: scopeAMainnet,
            transactions: [
                confirmedLowerBlock,
                recvConfirmed,
                confirmedHigherBlock,
                recv0ConfOlder,
                recv0ConfNewer,
            ]
        )

        XCTAssertEqual(
            events.map(\.txid),
            [
                "tx-recv-0conf-newer",
                "tx-recv-0conf-older",
                "tx-recv-confirmed",
                "tx-conf-new",
                "tx-conf-old",
            ]
        )
        XCTAssertEqual(events.map(\.kind), [.received, .received, .received, .confirmed, .confirmed])
    }

    func testHugeBatchIsCappedAtThreeAndDroppedEventsNeverFireLater() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        // Simulate 20 simultaneous incoming transactions in one sync burst.
        let burst: [WalletTransactionItem] = (1...20).map { index in
            makeTx(
                txid: String(format: "tx-burst-%02d", index),
                received: UInt64(index) * 1_000,
                delta: Int64(index) * 1_000,
                isConfirmed: false,
                timestamp: Date(timeIntervalSince1970: 1_750_000_000 + TimeInterval(index))
            )
        }

        let emitted = detector.processSnapshot(scope: scopeAMainnet, transactions: burst)
        XCTAssertEqual(emitted.count, TransactionCelebrationDetector.defaultMaxEventsPerBatch)
        // Newest 3 timestamps (#20, #19, #18) win.
        XCTAssertEqual(emitted.map(\.txid), ["tx-burst-20", "tx-burst-19", "tx-burst-18"])
        XCTAssertEqual(detector.pendingEvents.count, 3)

        // Dropped transactions (#01..#17) are also recorded in session dedup so they never fire later.
        XCTAssertTrue(detector.hasEmitted(txid: "tx-burst-01", kind: .received, in: scopeAMainnet))
        XCTAssertTrue(detector.hasEmitted(txid: "tx-burst-17", kind: .received, in: scopeAMainnet))

        // Repeating the same burst emits zero events.
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: burst).isEmpty)
    }

    func testFIFOQueueOrderingAcrossMultipleSyncBatchesAndQueueCap() {
        var detector = TransactionCelebrationDetector(maxEventsPerBatch: 3, maxQueuedEvents: 4)
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        let tx1 = makeTx(txid: "tx-1", received: 10_000, delta: 10_000, isConfirmed: false, timestamp: Date(timeIntervalSince1970: 100))
        let tx2 = makeTx(txid: "tx-2", received: 20_000, delta: 20_000, isConfirmed: false, timestamp: Date(timeIntervalSince1970: 200))
        let tx3 = makeTx(txid: "tx-3", received: 30_000, delta: 30_000, isConfirmed: false, timestamp: Date(timeIntervalSince1970: 300))
        let tx4 = makeTx(txid: "tx-4", received: 40_000, delta: 40_000, isConfirmed: false, timestamp: Date(timeIntervalSince1970: 400))
        let tx5 = makeTx(txid: "tx-5", received: 50_000, delta: 50_000, isConfirmed: false, timestamp: Date(timeIntervalSince1970: 500))

        // Batch 1: [tx2, tx1] (ordered newest first inside batch).
        _ = detector.processSnapshot(scope: scopeAMainnet, transactions: [tx1, tx2])
        XCTAssertEqual(detector.pendingEvents.map(\.txid), ["tx-2", "tx-1"])

        // Batch 2: [tx3] appended FIFO after batch 1 -> [tx2, tx1, tx3].
        _ = detector.processSnapshot(scope: scopeAMainnet, transactions: [tx1, tx2, tx3])
        XCTAssertEqual(detector.pendingEvents.map(\.txid), ["tx-2", "tx-1", "tx-3"])

        // Batch 3: [tx5, tx4] -> total would be 5, cap is 4 -> oldest ("tx-2") trimmed from front.
        _ = detector.processSnapshot(scope: scopeAMainnet, transactions: [tx1, tx2, tx3, tx4, tx5])
        XCTAssertEqual(detector.pendingEvents.map(\.txid), ["tx-1", "tx-3", "tx-5", "tx-4"])
        XCTAssertEqual(detector.nextPendingEvent?.txid, "tx-1")

        // Dequeue strictly FIFO.
        XCTAssertEqual(detector.dequeueNext()?.txid, "tx-1")
        XCTAssertEqual(detector.dequeueNext()?.txid, "tx-3")
        XCTAssertEqual(detector.dequeueNext()?.txid, "tx-5")
        XCTAssertEqual(detector.dequeueNext()?.txid, "tx-4")
        XCTAssertNil(detector.dequeueNext())
        XCTAssertFalse(detector.hasPendingEvents)
    }

    func testCustomConfigClampingAndSmallerQueueCapThanBatchCap() {
        // Non-positive caps clamp safely to 1.
        let clamped = TransactionCelebrationDetector(maxEventsPerBatch: 0, maxQueuedEvents: -5)
        XCTAssertEqual(clamped.maxEventsPerBatch, 1)
        XCTAssertEqual(clamped.maxQueuedEvents, 1)

        // When maxQueuedEvents < maxEventsPerBatch, highest-priority events win (never truncated away).
        var tightQueue = TransactionCelebrationDetector(maxEventsPerBatch: 5, maxQueuedEvents: 2)
        tightQueue.seedBaseline(scope: scopeAMainnet, transactions: [])

        let txs = [
            makeTx(txid: "tx-a", received: 1_000, delta: 1_000, isConfirmed: false, timestamp: Date(timeIntervalSince1970: 10)),
            makeTx(txid: "tx-b", received: 2_000, delta: 2_000, isConfirmed: false, timestamp: Date(timeIntervalSince1970: 20)),
            makeTx(txid: "tx-c", received: 3_000, delta: 3_000, isConfirmed: false, timestamp: Date(timeIntervalSince1970: 30)),
        ]
        let emitted = tightQueue.processSnapshot(scope: scopeAMainnet, transactions: txs)
        XCTAssertEqual(emitted.map(\.txid), ["tx-c", "tx-b"])
        XCTAssertEqual(tightQueue.pendingEvents.map(\.txid), ["tx-c", "tx-b"])
    }

    func testClearPendingQueuePreservesBaselineAndDeduplication() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        let tx1 = makeTx(txid: "tx-queued", received: 15_000, delta: 15_000, isConfirmed: false)
        _ = detector.processSnapshot(scope: scopeAMainnet, transactions: [tx1])
        XCTAssertEqual(detector.pendingEvents.count, 1)

        detector.clearPendingQueue()
        XCTAssertFalse(detector.hasPendingEvents)
        XCTAssertTrue(detector.isBaselineSeeded(for: scopeAMainnet))

        // Re-syncing tx1 must NOT re-emit .received, but confirming it DOES emit .confirmed.
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: [tx1]).isEmpty)
        let tx1Confirmed = makeTx(txid: "tx-queued", received: 15_000, delta: 15_000, isConfirmed: true, confirmations: 1)
        XCTAssertEqual(detector.processSnapshot(scope: scopeAMainnet, transactions: [tx1Confirmed]).map(\.kind), [.confirmed])
    }

    // MARK: - Scope Switching, Network Isolation & Resets

    func testMismatchedWalletOrNetworkScopeIsIgnoredWithoutSideEffects() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        let otherWalletTx = makeTx(txid: "tx-other-wallet", received: 100_000, delta: 100_000, isConfirmed: false)
        let otherNetworkTx = makeTx(txid: "tx-other-net", received: 200_000, delta: 200_000, isConfirmed: false)

        XCTAssertTrue(detector.processSnapshot(scope: scopeBMainnet, transactions: [otherWalletTx]).isEmpty)
        XCTAssertTrue(detector.processSnapshot(scope: scopeATestnet, transactions: [otherNetworkTx]).isEmpty)
        XCTAssertEqual(detector.activeScope, scopeAMainnet)
        XCTAssertFalse(detector.hasPendingEvents)

        // Active scope still functions normally.
        let activeTx = makeTx(txid: "tx-active", received: 50_000, delta: 50_000, isConfirmed: false)
        XCTAssertEqual(detector.processSnapshot(scope: scopeAMainnet, transactions: [activeTx]).map(\.txid), ["tx-active"])
    }

    func testWalletAndNetworkSwitchRequireFreshBaselineAndPreserveSessionDedup() {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])

        let liveTxA = makeTx(txid: "tx-wallet-a", received: 80_000, delta: 80_000, isConfirmed: false)
        let emittedA = detector.processSnapshot(scope: scopeAMainnet, transactions: [liveTxA])
        XCTAssertEqual(emittedA.map(\.txid), ["tx-wallet-a"])
        XCTAssertEqual(detector.pendingEvents.count, 1)

        // Switch wallet/network -> resetActiveScope clears active scope & pending queue.
        detector.resetActiveScope()
        XCTAssertNil(detector.activeScope)
        XCTAssertFalse(detector.isBaselineSeeded(for: scopeAMainnet))
        XCTAssertFalse(detector.hasPendingEvents)

        // Before seeding new wallet B, snapshots cannot emit.
        let txB = makeTx(txid: "tx-wallet-b", received: 40_000, delta: 40_000, isConfirmed: false)
        XCTAssertTrue(detector.processSnapshot(scope: scopeBMainnet, transactions: [txB]).isEmpty)

        // Seed wallet B baseline -> emits nothing.
        detector.seedBaseline(scope: scopeBMainnet, transactions: [txB])
        XCTAssertFalse(detector.hasPendingEvents)

        // Switch back to Wallet A with empty baseline -> liveTxA still in session dedup, so cannot re-emit .received!
        detector.resetActiveScope()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])
        XCTAssertTrue(detector.processSnapshot(scope: scopeAMainnet, transactions: [liveTxA]).isEmpty)

        // Same txid on a DIFFERENT network scope (testnet4) is isolated and allowed after its own baseline.
        detector.seedBaseline(scope: scopeATestnet, transactions: [])
        XCTAssertEqual(detector.processSnapshot(scope: scopeATestnet, transactions: [liveTxA]).map(\.kind), [.received])
    }

    func testResetScopeResetWalletAndResetAll() {
        var detector = TransactionCelebrationDetector()

        // Emit on walletA mainnet, walletA testnet4, and walletB mainnet.
        let tx = makeTx(txid: "tx-shared", received: 12_345, delta: 12_345, isConfirmed: false)

        detector.seedBaseline(scope: scopeAMainnet, transactions: [])
        XCTAssertEqual(detector.processSnapshot(scope: scopeAMainnet, transactions: [tx]).count, 1)

        detector.seedBaseline(scope: scopeATestnet, transactions: [])
        XCTAssertEqual(detector.processSnapshot(scope: scopeATestnet, transactions: [tx]).count, 1)

        detector.seedBaseline(scope: scopeBMainnet, transactions: [])
        XCTAssertEqual(detector.processSnapshot(scope: scopeBMainnet, transactions: [tx]).count, 1)

        // resetScope clears only scopeAMainnet.
        detector.resetScope(scopeAMainnet)
        XCTAssertFalse(detector.hasEmitted(txid: "tx-shared", kind: .received, in: scopeAMainnet))
        XCTAssertTrue(detector.hasEmitted(txid: "tx-shared", kind: .received, in: scopeATestnet))
        XCTAssertTrue(detector.hasEmitted(txid: "tx-shared", kind: .received, in: scopeBMainnet))
        XCTAssertEqual(detector.activeScope, scopeBMainnet)

        // resetWallet(walletA) clears all walletA networks without touching walletB.
        detector.resetWallet(walletA)
        XCTAssertFalse(detector.hasEmitted(txid: "tx-shared", kind: .received, in: scopeATestnet))
        XCTAssertTrue(detector.hasEmitted(txid: "tx-shared", kind: .received, in: scopeBMainnet))
        XCTAssertEqual(detector.activeScope, scopeBMainnet)

        // resetAll wipes active scope, queue, and all dedup keys.
        detector.resetAll()
        XCTAssertNil(detector.activeScope)
        XCTAssertFalse(detector.hasPendingEvents)
        XCTAssertFalse(detector.hasEmitted(txid: "tx-shared", kind: .received, in: scopeBMainnet))
    }

    // MARK: - Event Properties, Overflow Safety & Strict Concurrency

    func testEventDisplayAmountIsOverflowSafeForInt64Min() {
        let extremeOut = makeTx(txid: "tx-extreme", sent: UInt64(Int64.max) + 1, received: 0, delta: Int64.min, isConfirmed: true, confirmations: 1)
        let event = TransactionCelebrationEvent(kind: .confirmed, scope: scopeAMainnet, transaction: extremeOut)

        XCTAssertEqual(event.displayAmount, BitcoinAmount(satoshis: UInt64(Int64.max) + 1))
        XCTAssertFalse(event.isIncoming)
        XCTAssertEqual(
            event.id,
            "\(walletA.uuidString.lowercased()):mainnet:confirmed:tx-extreme"
        )
    }

    func testStrictConcurrencySendableConformance() async {
        var detector = TransactionCelebrationDetector()
        detector.seedBaseline(scope: scopeAMainnet, transactions: [])
        let tx = makeTx(txid: "tx-sendable", received: 21_000, delta: 21_000, isConfirmed: false)
        let scope = scopeAMainnet

        let result: [TransactionCelebrationEvent] = await Task.detached {
            var localDetector = detector
            return localDetector.processSnapshot(scope: scope, transactions: [tx])
        }.value

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.txid, "tx-sendable")
        XCTAssertEqual(result.first?.kind, .received)
    }

    // MARK: - CelebrationPresentationGate State & Dismissal Invariants

    func testCelebrationPresentationGateAllowsOnlyWhenForegroundUnlockedAndClear() {
        let clear = CelebrationPresentationGate(
            pendingCount: 1,
            isSceneActive: true,
            isLocked: false,
            isAuthenticating: false,
            isPrivacyCovered: false,
            isWalletReady: true,
            isBroadcasting: false,
            isWalletActionBusy: false,
            hasActiveSheet: false,
            isDismissingActiveSheet: false,
            hasSendReviewPresented: false,
            isDismissingSendReview: false,
            hasAppLockAlert: false,
            hasExternalModal: false
        )
        XCTAssertTrue(clear.isRootShellClear)
        XCTAssertTrue(clear.canPresentNow)
        XCTAssertTrue(clear.shouldWaitForExternalModalDismissal)
    }

    func testCelebrationPresentationGateBlocksAndStopsPollingWhenLockedBackgroundedOrDismissing() {
        func makeGate(
            pendingCount: Int = 2,
            isSceneActive: Bool = true,
            isLocked: Bool = false,
            isAuthenticating: Bool = false,
            isPrivacyCovered: Bool = false,
            isWalletReady: Bool = true,
            isBroadcasting: Bool = false,
            isWalletActionBusy: Bool = false,
            hasActiveSheet: Bool = false,
            isDismissingActiveSheet: Bool = false,
            hasSendReviewPresented: Bool = false,
            isDismissingSendReview: Bool = false,
            hasAppLockAlert: Bool = false,
            hasExternalModal: Bool = false
        ) -> CelebrationPresentationGate {
            CelebrationPresentationGate(
                pendingCount: pendingCount,
                isSceneActive: isSceneActive,
                isLocked: isLocked,
                isAuthenticating: isAuthenticating,
                isPrivacyCovered: isPrivacyCovered,
                isWalletReady: isWalletReady,
                isBroadcasting: isBroadcasting,
                isWalletActionBusy: isWalletActionBusy,
                hasActiveSheet: hasActiveSheet,
                isDismissingActiveSheet: isDismissingActiveSheet,
                hasSendReviewPresented: hasSendReviewPresented,
                isDismissingSendReview: isDismissingSendReview,
                hasAppLockAlert: hasAppLockAlert,
                hasExternalModal: hasExternalModal
            )
        }

        // Zero polling & zero presentation while backgrounded, locked, covered, or mid-dismissal.
        let blockedRootCases: [(String, CelebrationPresentationGate)] = [
            ("empty queue", makeGate(pendingCount: 0)),
            ("backgrounded", makeGate(isSceneActive: false)),
            ("locked", makeGate(isLocked: true)),
            ("authenticating", makeGate(isAuthenticating: true)),
            ("privacy covered", makeGate(isPrivacyCovered: true)),
            ("wallet not ready", makeGate(isWalletReady: false)),
            ("broadcasting", makeGate(isBroadcasting: true)),
            ("wallet action busy", makeGate(isWalletActionBusy: true)),
            ("active sheet open", makeGate(hasActiveSheet: true)),
            ("dismissing active sheet", makeGate(isDismissingActiveSheet: true)),
            ("send review presented", makeGate(hasSendReviewPresented: true)),
            ("dismissing send review", makeGate(isDismissingSendReview: true)),
            ("app lock alert shown", makeGate(hasAppLockAlert: true)),
        ]

        for (label, gate) in blockedRootCases {
            XCTAssertFalse(gate.canPresentNow, "Must not present while \(label)")
            XCTAssertFalse(gate.shouldWaitForExternalModalDismissal, "Must not poll while \(label)")
        }

        // External child-VC modal open while active & unlocked: blocks presentation, waits for dismissal.
        let behindChildSheet = makeGate(hasExternalModal: true)
        XCTAssertTrue(behindChildSheet.isRootShellClear)
        XCTAssertFalse(behindChildSheet.canPresentNow)
        XCTAssertTrue(behindChildSheet.shouldWaitForExternalModalDismissal)
    }

    // MARK: - Helpers

    private func makeTx(
        txid: String,
        sent: UInt64 = 0,
        received: UInt64 = 0,
        delta: Int64,
        isConfirmed: Bool,
        confirmationHeight: UInt32? = nil,
        confirmations: UInt32? = nil,
        timestamp: Date? = Date(timeIntervalSince1970: 1_750_000_000)
    ) -> WalletTransactionItem {
        WalletTransactionItem(
            txid: txid,
            sentSatoshis: sent,
            receivedSatoshis: received,
            balanceDelta: delta,
            feeSatoshis: sent > 0 ? 500 : nil,
            feeRateSatPerVb: sent > 0 ? 4 : nil,
            vsize: 141,
            isConfirmed: isConfirmed,
            confirmationHeight: isConfirmed ? (confirmationHeight ?? 900_000) : nil,
            confirmations: confirmations,
            timestamp: timestamp
        )
    }
}
