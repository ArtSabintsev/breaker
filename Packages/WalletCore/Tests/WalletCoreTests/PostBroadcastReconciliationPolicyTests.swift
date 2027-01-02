import XCTest
@testable import WalletCore

final class PostBroadcastReconciliationPolicyTests: XCTestCase {
    private let sampleTxid = "a4b8f19c2e7d06a14f83b2c9e5d10478f2a9c6b3d8e1047a9c2f5b8e1d4a7c03"
    private let sampleOutpoint = UTXOOutpoint(
        txid: "1111111111111111111111111111111111111111111111111111111111111111",
        vout: 0
    )

    func testConfirmedByServerWhenCanonicalContainsTxidCaseInsensitively() {
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: "  \(sampleTxid.uppercased()) \n",
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 1.5,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [sampleTxid],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_002
        )
        XCTAssertEqual(action, .confirmedByServer)
    }

    func testPreservesLocalInsideGraceWindowWhenServerLags() {
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 2.0,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_002
        )
        XCTAssertEqual(action, .preserveLocal(reapplyLastSeen: 1_750_000_003))
    }

    func testReapplyLastSeenStrictlyExceedsPreviousAppliedTimestampWhenClockDoesNotAdvance() {
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 0.2,
            lastAppliedSeenTimestamp: 1_750_000_010,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_005
        )
        XCTAssertEqual(action, .preserveLocal(reapplyLastSeen: 1_750_000_011))
    }

    func testSupersededByConflictWhenOtherCanonicalTxSpendsSameInput() {
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 1.0,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: ["other_rbf_txid"],
            spentOutpointsByOtherCanonicalTxs: [sampleOutpoint],
            nowUnixSeconds: 1_750_000_001
        )
        XCTAssertEqual(action, .supersededByConflict)
    }

    func testOtherCanonicalTxSpendingDifferentOutpointStillPreservesLocal() {
        let unrelatedOutpoint = UTXOOutpoint(
            txid: "2222222222222222222222222222222222222222222222222222222222222222",
            vout: 1
        )
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 5.0,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: ["other_txid"],
            spentOutpointsByOtherCanonicalTxs: [unrelatedOutpoint],
            nowUnixSeconds: 1_750_000_005
        )
        XCTAssertEqual(action, .preserveLocal(reapplyLastSeen: 1_750_000_006))
    }

    func testGraceWindowBoundariesAndNonFiniteElapsedTimes() {
        let grace = PostBroadcastReconciliationPolicy.propagationGraceSeconds

        let justBeforeExpiry = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: grace - 0.001,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_119
        )
        XCTAssertEqual(justBeforeExpiry, .preserveLocal(reapplyLastSeen: 1_750_000_120))

        let exactExpiry = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: grace,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_120
        )
        XCTAssertEqual(exactExpiry, .expired)

        let negativeElapsed = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: -1,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_001
        )
        XCTAssertEqual(negativeElapsed, .expired)

        let nanElapsed = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: .nan,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_001
        )
        XCTAssertEqual(nanElapsed, .expired)

        let emptyTxid = PostBroadcastReconciliationPolicy.evaluate(
            txid: "   ",
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 1.0,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_001
        )
        XCTAssertEqual(emptyTxid, .expired)
    }

    func testReapplyLastSeenSaturatesWithoutOverflowAtUInt64Max() {
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 1.0,
            lastAppliedSeenTimestamp: UInt64.max,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: UInt64.max
        )
        XCTAssertEqual(action, .preserveLocal(reapplyLastSeen: UInt64.max))
    }

    func testBoundedFollowUpRetrySchedule() {
        XCTAssertEqual(
            PostBroadcastReconciliationPolicy.nextFollowUpDelaySeconds(attemptIndex: 0, hasUnindexedLocalBroadcasts: true),
            3.0
        )
        XCTAssertEqual(
            PostBroadcastReconciliationPolicy.nextFollowUpDelaySeconds(attemptIndex: 1, hasUnindexedLocalBroadcasts: true),
            6.0
        )
        XCTAssertNil(
            PostBroadcastReconciliationPolicy.nextFollowUpDelaySeconds(attemptIndex: 2, hasUnindexedLocalBroadcasts: true)
        )
        XCTAssertNil(
            PostBroadcastReconciliationPolicy.nextFollowUpDelaySeconds(attemptIndex: -1, hasUnindexedLocalBroadcasts: true)
        )
        XCTAssertNil(
            PostBroadcastReconciliationPolicy.nextFollowUpDelaySeconds(attemptIndex: 0, hasUnindexedLocalBroadcasts: false)
        )
    }

    func testShouldSyncOnHomeReturnDecisions() {
        // Never duplicate an already-running sync
        XCTAssertFalse(
            PostBroadcastReconciliationPolicy.shouldSyncOnHomeReturn(
                isSyncing: true,
                sendBlockedUntilRefresh: true,
                hasUnindexedLocalBroadcasts: true,
                didCompleteSyncSinceLastBroadcast: false
            )
        )

        // Already synced, indexed on server, and unblocked -> no redundant sync
        XCTAssertFalse(
            PostBroadcastReconciliationPolicy.shouldSyncOnHomeReturn(
                isSyncing: false,
                sendBlockedUntilRefresh: false,
                hasUnindexedLocalBroadcasts: false,
                didCompleteSyncSinceLastBroadcast: true
            )
        )

        // Still blocked after failed/incomplete post-broadcast sync -> must sync
        XCTAssertTrue(
            PostBroadcastReconciliationPolicy.shouldSyncOnHomeReturn(
                isSyncing: false,
                sendBlockedUntilRefresh: true,
                hasUnindexedLocalBroadcasts: false,
                didCompleteSyncSinceLastBroadcast: true
            )
        )

        // Sync completed before server indexed the broadcast tx -> must sync
        XCTAssertTrue(
            PostBroadcastReconciliationPolicy.shouldSyncOnHomeReturn(
                isSyncing: false,
                sendBlockedUntilRefresh: false,
                hasUnindexedLocalBroadcasts: true,
                didCompleteSyncSinceLastBroadcast: true
            )
        )

        // No sync has completed since the broadcast -> must sync
        XCTAssertTrue(
            PostBroadcastReconciliationPolicy.shouldSyncOnHomeReturn(
                isSyncing: false,
                sendBlockedUntilRefresh: false,
                hasUnindexedLocalBroadcasts: false,
                didCompleteSyncSinceLastBroadcast: false
            )
        )
    }

    func testSameSecondRapidResyncAfterPreserveLocalKeepsTrackingInsteadOfFalseServerConfirmation() {
        // After an earlier lagging sync bumped `lastAppliedSeenTimestamp` to `now + 1`,
        // a rapid second sync starting at `now` cannot trigger BDK eviction (`start_time < last_seen`).
        // The tx stays in `canonicalTxidsAfterSync` with unchanged `observedUnconfirmedLastSeen`,
        // so policy MUST keep tracking instead of falsely marking `.confirmedByServer`.
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 0.4,
            lastAppliedSeenTimestamp: 1_750_000_001,
            canonicalTxidsAfterSync: [sampleTxid],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_000,
            isConfirmedOnServer: false,
            observedUnconfirmedLastSeen: 1_750_000_001,
            syncStartUnixSeconds: 1_750_000_000,
            evictionCheckedBySync: true
        )
        XCTAssertEqual(action, .keepTracking)
    }

    func testProgressiveFullScanWithoutEvictionCheckKeepsTrackingUntilExplicitlyObservedOrConfirmed() {
        let notObserved = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 5.0,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [sampleTxid],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_005,
            isConfirmedOnServer: false,
            observedUnconfirmedLastSeen: 1_750_000_000,
            serverObservedTxids: [],
            syncStartUnixSeconds: 1_750_000_005,
            evictionCheckedBySync: false
        )
        XCTAssertEqual(notObserved, .keepTracking)

        let explicitlyObserved = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 5.0,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [sampleTxid],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_005,
            isConfirmedOnServer: false,
            observedUnconfirmedLastSeen: 1_750_000_000,
            serverObservedTxids: [sampleTxid],
            syncStartUnixSeconds: 1_750_000_005,
            evictionCheckedBySync: false
        )
        XCTAssertEqual(explicitlyObserved, .confirmedByServer)

        let confirmedInBlock = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 5.0,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [sampleTxid],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_000,
            isConfirmedOnServer: true,
            observedUnconfirmedLastSeen: nil,
            serverObservedTxids: [],
            syncStartUnixSeconds: 1_750_000_000,
            evictionCheckedBySync: false
        )
        XCTAssertEqual(confirmedInBlock, .confirmedByServer)
    }

    func testObservedUnconfirmedLastSeenAdvancementProvesServerConfirmationEvenWhenSyncStartLags() {
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: 2.0,
            lastAppliedSeenTimestamp: 1_750_000_001,
            canonicalTxidsAfterSync: [sampleTxid],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_002,
            isConfirmedOnServer: false,
            observedUnconfirmedLastSeen: 1_750_000_002,
            syncStartUnixSeconds: 1_750_000_000,
            evictionCheckedBySync: true
        )
        XCTAssertEqual(action, .confirmedByServer)
    }

    func testKeepTrackingExpiresOnceGraceWindowElapses() {
        let action = PostBroadcastReconciliationPolicy.evaluate(
            txid: sampleTxid,
            spentOutpoints: [sampleOutpoint],
            elapsedSinceBroadcastSeconds: PostBroadcastReconciliationPolicy.propagationGraceSeconds,
            lastAppliedSeenTimestamp: 1_750_000_001,
            canonicalTxidsAfterSync: [sampleTxid],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_000,
            isConfirmedOnServer: false,
            observedUnconfirmedLastSeen: 1_750_000_001,
            syncStartUnixSeconds: 1_750_000_000,
            evictionCheckedBySync: false
        )
        XCTAssertEqual(action, .expired)
    }

    func testTransitiveChildInvalidationWhenParentSupersededOrExpired() {
        let parentTxid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let childTxid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let childSpentOutpoint = UTXOOutpoint(txid: parentTxid, vout: 1)

        let supersededChild = PostBroadcastReconciliationPolicy.evaluate(
            txid: childTxid,
            spentOutpoints: [childSpentOutpoint],
            elapsedSinceBroadcastSeconds: 2.0,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [sampleOutpoint],
            nowUnixSeconds: 1_750_000_002,
            supersededParentTxids: [parentTxid]
        )
        XCTAssertEqual(supersededChild, .supersededByConflict)

        let expiredChild = PostBroadcastReconciliationPolicy.evaluate(
            txid: childTxid,
            spentOutpoints: [childSpentOutpoint],
            elapsedSinceBroadcastSeconds: 2.0,
            lastAppliedSeenTimestamp: 1_750_000_000,
            canonicalTxidsAfterSync: [],
            spentOutpointsByOtherCanonicalTxs: [],
            nowUnixSeconds: 1_750_000_002,
            expiredParentTxids: [parentTxid]
        )
        XCTAssertEqual(expiredChild, .expired)
    }
}
