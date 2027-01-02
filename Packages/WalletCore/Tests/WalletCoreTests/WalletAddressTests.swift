import XCTest
@testable import WalletCore

final class WalletAddressTests: XCTestCase {
    private func makeSampleAddresses() -> [WalletAddressItem] {
        [
            WalletAddressItem(
                address: "bc1qreceive00000000000000000000000000000000",
                chain: .receive,
                index: 0,
                derivationPath: WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/0'/0'", chain: .receive, index: 0),
                isUsed: true,
                transactionCount: 2,
                balanceSatoshis: 0,
                totalReceivedSatoshis: 50_000,
                utxoCount: 0,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1qreceive11111111111111111111111111111111",
                chain: .receive,
                index: 1,
                derivationPath: WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/0'/0'", chain: .receive, index: 1),
                isUsed: true,
                transactionCount: 1,
                balanceSatoshis: 120_000,
                totalReceivedSatoshis: 120_000,
                utxoCount: 1,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1qreceive22222222222222222222222222222222",
                chain: .receive,
                index: 2,
                derivationPath: WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/0'/0'", chain: .receive, index: 2),
                isUsed: false,
                transactionCount: 0,
                balanceSatoshis: 0,
                totalReceivedSatoshis: 0,
                utxoCount: 0,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1qchange000000000000000000000000000000000",
                chain: .change,
                index: 0,
                derivationPath: WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/0'/0'", chain: .change, index: 0),
                isUsed: true,
                transactionCount: 1,
                balanceSatoshis: 30_000,
                totalReceivedSatoshis: 30_000,
                utxoCount: 1,
                isRevealed: true
            ),
            WalletAddressItem(
                address: "bc1qchange111111111111111111111111111111111",
                chain: .change,
                index: 1,
                derivationPath: WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/0'/0'", chain: .change, index: 1),
                isUsed: false,
                transactionCount: 0,
                balanceSatoshis: 0,
                totalReceivedSatoshis: 0,
                utxoCount: 0,
                isRevealed: false
            ),
        ]
    }

    func testDerivationPathFormatting() {
        XCTAssertEqual(
            WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/0'/0'", chain: .receive, index: 0),
            "m/84'/0'/0'/0/0"
        )
        XCTAssertEqual(
            WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/1'/0'", chain: .change, index: 7),
            "m/84'/1'/0'/1/7"
        )
    }

    func testTransactionCountLabels() {
        let items = makeSampleAddresses()
        XCTAssertEqual(items[0].transactionCountLabel, "2 txs")
        XCTAssertEqual(items[0].transactionCountLongLabel, "2 transactions")
        XCTAssertEqual(items[1].transactionCountLabel, "1 tx")
        XCTAssertEqual(items[1].transactionCountLongLabel, "1 transaction")
        XCTAssertEqual(items[2].transactionCountLabel, "0 txs")
        XCTAssertEqual(items[2].transactionCountLongLabel, "0 transactions")
    }

    func testSummarizeAllAndPerChain() {
        let items = makeSampleAddresses()

        let overall = WalletAddressBook.summarize(items)
        XCTAssertEqual(overall.totalCount, 5)
        XCTAssertEqual(overall.usedCount, 3)
        XCTAssertEqual(overall.unusedCount, 2)
        XCTAssertEqual(overall.fundedCount, 2)

        let receive = WalletAddressBook.summarize(items, chain: .receive)
        XCTAssertEqual(receive.totalCount, 3)
        XCTAssertEqual(receive.usedCount, 2)
        XCTAssertEqual(receive.unusedCount, 1)
        XCTAssertEqual(receive.fundedCount, 1)

        let change = WalletAddressBook.summarize(items, chain: .change)
        XCTAssertEqual(change.totalCount, 2)
        XCTAssertEqual(change.usedCount, 1)
        XCTAssertEqual(change.unusedCount, 1)
        XCTAssertEqual(change.fundedCount, 1)
    }

    func testFilteringByChainUsageAndSearchQuery() {
        let items = makeSampleAddresses()

        XCTAssertEqual(WalletAddressBook.filter(items, chain: .receive, usage: .used).map(\.index), [0, 1])
        XCTAssertEqual(WalletAddressBook.filter(items, chain: .receive, usage: .unused).map(\.index), [2])
        XCTAssertEqual(WalletAddressBook.filter(items, chain: .change, usage: .all).map(\.index), [0, 1])

        // Search by address substring
        XCTAssertEqual(
            WalletAddressBook.filter(items, chain: .receive, usage: .all, query: "receive111").map(\.index),
            [1]
        )

        // Search by index with or without leading '#'
        XCTAssertEqual(
            WalletAddressBook.filter(items, chain: .receive, usage: .all, query: "#2").map(\.index),
            [2]
        )
        XCTAssertEqual(
            WalletAddressBook.filter(items, chain: .change, usage: .all, query: "0").map(\.index),
            [0]
        )

        // Search by derivation path
        XCTAssertEqual(
            WalletAddressBook.filter(items, chain: .receive, usage: .all, query: "/0/1").map(\.index),
            [1]
        )
    }

    func testExplorerAddressBaseURL() {
        XCTAssertEqual(AppNetwork.mainnet.explorerAddressBaseURL, "https://mempool.space/address/")
        XCTAssertEqual(AppNetwork.testnet4.explorerAddressBaseURL, "https://mempool.space/testnet4/address/")
        XCTAssertEqual(AppNetwork.signet.explorerAddressBaseURL, "https://mempool.space/signet/address/")
    }

    func testConsecutiveUnusedCountIgnoresPriorUsedAddressesAndUnrevealedPreviews() {
        // 16 used receive addresses (#0..#15) + 1 revealed unused (#16) + 3 unrevealed previews (#17..#19)
        var items: [WalletAddressItem] = []
        for idx: UInt32 in 0..<20 {
            let isUsed = idx < 16
            let isRevealed = idx <= 16
            items.append(
                WalletAddressItem(
                    address: "bc1qaddr\(idx)",
                    chain: .receive,
                    index: idx,
                    derivationPath: WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/0'/0'", chain: .receive, index: idx),
                    isUsed: isUsed,
                    transactionCount: isUsed ? 1 : 0,
                    balanceSatoshis: 0,
                    totalReceivedSatoshis: isUsed ? 10_000 : 0,
                    utxoCount: 0,
                    isRevealed: isRevealed
                )
            )
        }
        XCTAssertEqual(WalletAddressBook.consecutiveUnusedCount(items, chain: .receive), 1)
    }

    func testConsecutiveUnusedCountAndCyclingAtGapLimit() {
        // #0 used, #1..#20 revealed and unused (20 consecutive unused)
        var items: [WalletAddressItem] = []
        for idx: UInt32 in 0...20 {
            let isUsed = idx == 0
            items.append(
                WalletAddressItem(
                    address: "bc1qaddr\(idx)",
                    chain: .receive,
                    index: idx,
                    derivationPath: WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/0'/0'", chain: .receive, index: idx),
                    isUsed: isUsed,
                    transactionCount: isUsed ? 1 : 0,
                    balanceSatoshis: 0,
                    totalReceivedSatoshis: isUsed ? 5_000 : 0,
                    utxoCount: 0,
                    isRevealed: true
                )
            )
        }
        XCTAssertEqual(WalletAddressBook.consecutiveUnusedCount(items, chain: .receive), 20)
        // Wrapping from #20 returns #1 (the earliest unused after #0)
        XCTAssertEqual(WalletAddressBook.nextCycledUnusedAddress(items, chain: .receive, after: 20)?.index, 1)
        // Advancing from #1 returns #2
        XCTAssertEqual(WalletAddressBook.nextCycledUnusedAddress(items, chain: .receive, after: 1)?.index, 2)
    }

    func testGapLimitConstantsAndPostSkipRecoveryCycling() {
        XCTAssertEqual(WalletAddressBook.standardGapLimit, 20)
        XCTAssertEqual(WalletAddressBook.fullScanStopGap, 101)

        // 100 skipped receive addresses (#0..#99) + funded #100 + 20 revealed unused (#101..#120)
        var items: [WalletAddressItem] = []
        for idx: UInt32 in 0...120 {
            let isUsed = idx == 100
            items.append(
                WalletAddressItem(
                    address: "bc1qaddr\(idx)",
                    chain: .receive,
                    index: idx,
                    derivationPath: WalletAddressItem.bip84DerivationPath(accountPath: "m/84'/0'/0'", chain: .receive, index: idx),
                    isUsed: isUsed,
                    transactionCount: isUsed ? 1 : 0,
                    balanceSatoshis: isUsed ? 25_000 : 0,
                    totalReceivedSatoshis: isUsed ? 25_000 : 0,
                    utxoCount: isUsed ? 1 : 0,
                    isRevealed: true
                )
            )
        }
        // Only trailing unused addresses after #100 count toward the 20-address derivation cap
        XCTAssertEqual(WalletAddressBook.consecutiveUnusedCount(items, chain: .receive), 20)
        // Cycling wraps within the trailing unused window (#101..#120), not back to #0
        XCTAssertEqual(WalletAddressBook.nextCycledUnusedAddress(items, chain: .receive, after: 120)?.index, 101)
    }
}
