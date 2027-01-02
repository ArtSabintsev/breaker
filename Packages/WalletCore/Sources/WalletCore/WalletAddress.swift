import Foundation

/// Which BIP84 HD derivation branch an address belongs to.
public enum WalletAddressChain: String, CaseIterable, Identifiable, Sendable {
    case receive
    case change

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .receive: return "Receive"
        case .change: return "Change"
        }
    }

    /// BIP44/BIP84 chain index (`0` for external/receive, `1` for internal/change).
    public var bip44ChainIndex: UInt32 {
        switch self {
        case .receive: return 0
        case .change: return 1
        }
    }
}

/// Filter options for viewing wallet addresses by usage state.
public enum WalletAddressUsageFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case unused
    case used

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all: return "All"
        case .unused: return "Unused"
        case .used: return "Used"
        }
    }
}

/// Immutable UI-facing summary of a single wallet address, its usage state, and transaction count.
public struct WalletAddressItem: Identifiable, Equatable, Sendable {
    public let address: String
    public let chain: WalletAddressChain
    public let index: UInt32
    /// Full BIP84 derivation path (e.g. `m/84'/0'/0'/0/0`), or `nil` for imported single-key wallets.
    public let derivationPath: String?
    /// True if the address has appeared in any transaction or been marked used by the wallet.
    public let isUsed: Bool
    /// Number of distinct wallet transactions that sent to or spent from this address.
    public let transactionCount: Int
    /// Current unspent balance held at this address (confirmed + pending).
    public let balanceSatoshis: UInt64
    /// Cumulative satoshis ever received at this address across wallet history.
    public let totalReceivedSatoshis: UInt64
    /// Count of current unspent outputs (UTXOs) at this address.
    public let utxoCount: Int
    /// True if the wallet's derivation cursor has already revealed this address.
    public let isRevealed: Bool

    public var id: String {
        "\(chain.rawValue)-\(index)-\(address)"
    }

    public var balance: BitcoinAmount {
        BitcoinAmount(satoshis: balanceSatoshis)
    }

    public var totalReceived: BitcoinAmount {
        BitcoinAmount(satoshis: totalReceivedSatoshis)
    }

    public var hasBalance: Bool {
        balanceSatoshis > 0
    }

    public var transactionCountLabel: String {
        transactionCount == 1 ? "1 tx" : "\(transactionCount) txs"
    }

    public var transactionCountLongLabel: String {
        transactionCount == 1 ? "1 transaction" : "\(transactionCount) transactions"
    }

    public init(
        address: String,
        chain: WalletAddressChain,
        index: UInt32,
        derivationPath: String?,
        isUsed: Bool,
        transactionCount: Int,
        balanceSatoshis: UInt64,
        totalReceivedSatoshis: UInt64,
        utxoCount: Int,
        isRevealed: Bool
    ) {
        self.address = address
        self.chain = chain
        self.index = index
        self.derivationPath = derivationPath
        self.isUsed = isUsed
        self.transactionCount = transactionCount
        self.balanceSatoshis = balanceSatoshis
        self.totalReceivedSatoshis = totalReceivedSatoshis
        self.utxoCount = utxoCount
        self.isRevealed = isRevealed
    }

    /// Formats a BIP84 derivation path for an account path, chain, and child index.
    public static func bip84DerivationPath(
        accountPath: String,
        chain: WalletAddressChain,
        index: UInt32
    ) -> String {
        "\(accountPath)/\(chain.bip44ChainIndex)/\(index)"
    }
}

/// Pure filtering and summary helpers for collections of `WalletAddressItem`.
public enum WalletAddressBook {
    /// Standard BIP44/BIP84 address gap limit enforced when generating new receive addresses
    /// so other wallets can still recover them.
    public static let standardGapLimit = 20
    /// Consecutive unused addresses scanned past the last used address during full blockchain scans
    /// (101 catches a funded address right after 100 consecutive skipped addresses, then scans 101 more).
    public static let fullScanStopGap = 101
    /// Soft warning threshold before reaching the standard 20-address gap limit.
    public static let gapWarningThreshold = 15

    public struct Summary: Equatable, Sendable {
        public let totalCount: Int
        public let usedCount: Int
        public let unusedCount: Int
        public let fundedCount: Int

        public init(totalCount: Int, usedCount: Int, unusedCount: Int, fundedCount: Int) {
            self.totalCount = totalCount
            self.usedCount = usedCount
            self.unusedCount = unusedCount
            self.fundedCount = fundedCount
        }
    }

    public static func summarize(_ items: [WalletAddressItem], chain: WalletAddressChain? = nil) -> Summary {
        let scoped = chain.map { target in items.filter { $0.chain == target } } ?? items
        var used = 0
        var unused = 0
        var funded = 0
        for item in scoped {
            if item.isUsed {
                used += 1
            } else {
                unused += 1
            }
            if item.hasBalance {
                funded += 1
            }
        }
        return Summary(
            totalCount: scoped.count,
            usedCount: used,
            unusedCount: unused,
            fundedCount: funded
        )
    }

    public static func filter(
        _ items: [WalletAddressItem],
        chain: WalletAddressChain,
        usage: WalletAddressUsageFilter,
        query: String = ""
    ) -> [WalletAddressItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isExplicitIndexQuery = trimmed.hasPrefix("#")
        let numericQuery = isExplicitIndexQuery ? String(trimmed.dropFirst()) : trimmed
        let isPureDigits = !numericQuery.isEmpty && numericQuery.allSatisfy(\.isNumber)

        return items.filter { item in
            guard item.chain == chain else { return false }
            switch usage {
            case .all:
                break
            case .unused:
                guard !item.isUsed else { return false }
            case .used:
                guard item.isUsed else { return false }
            }
            guard !trimmed.isEmpty else { return true }
            if isExplicitIndexQuery {
                return isPureDigits && String(item.index) == numericQuery
            }
            if isPureDigits {
                return String(item.index) == numericQuery || item.address.lowercased().contains(trimmed)
            }
            if item.address.lowercased().contains(trimmed) {
                return true
            }
            if let path = item.derivationPath?.lowercased(), path.contains(trimmed) {
                return true
            }
            return false
        }
    }

    /// Counts revealed unused addresses strictly after the highest used address on `chain`.
    /// This reflects the true BIP44 consecutive-unused gap rather than the absolute derivation index.
    public static func consecutiveUnusedCount(
        _ items: [WalletAddressItem],
        chain: WalletAddressChain = .receive
    ) -> Int {
        let revealed = items.filter { $0.chain == chain && $0.isRevealed }
        guard !revealed.isEmpty else { return 0 }
        let highestUsedIndex = revealed.filter(\.isUsed).map(\.index).max()
        return revealed.filter { item in
            guard !item.isUsed else { return false }
            if let highestUsedIndex {
                return item.index > highestUsedIndex
            }
            return true
        }.count
    }

    /// Returns the next revealed unused address on `chain` after `currentIndex`, wrapping back
    /// to the earliest revealed unused address after the highest used address.
    public static func nextCycledUnusedAddress(
        _ items: [WalletAddressItem],
        chain: WalletAddressChain = .receive,
        after currentIndex: UInt32
    ) -> WalletAddressItem? {
        let revealed = items
            .filter { $0.chain == chain && $0.isRevealed }
            .sorted { $0.index < $1.index }
        let highestUsedIndex = revealed.filter(\.isUsed).map(\.index).max()
        let trailingUnused = revealed.filter { item in
            guard !item.isUsed else { return false }
            if let highestUsedIndex {
                return item.index > highestUsedIndex
            }
            return true
        }
        let pool = trailingUnused.isEmpty ? revealed.filter { !$0.isUsed } : trailingUnused
        guard !pool.isEmpty else { return nil }
        if let next = pool.first(where: { $0.index > currentIndex }) {
            return next
        }
        return pool.first
    }
}
