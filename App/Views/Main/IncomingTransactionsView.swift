import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

/// Sheet presentation payload for inspecting multiple unconfirmed incoming/pending transactions.
struct IncomingTransactionsSession: Identifiable, Equatable {
    let id: UUID
    let title: String
    let initialTransactions: [WalletTransactionItem]
    let useHeroUntrustedBalance: Bool

    init(
        id: UUID = UUID(),
        title: String,
        initialTransactions: [WalletTransactionItem],
        useHeroUntrustedBalance: Bool
    ) {
        self.id = id
        self.title = title
        self.initialTransactions = initialTransactions
        self.useHeroUntrustedBalance = useHeroUntrustedBalance
    }
}

/// Dedicated sheet listing unconfirmed incoming (or single-key unconfirmed) transactions
/// with live confirmation updates and native push navigation into `TransactionDetailContent`.
struct IncomingTransactionsView: View {
    let session: IncomingTransactionsSession
    let network: AppNetwork

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false

    @State private var viewport: WalletViewport = .compact
    @State private var trackedTxids: [String]
    @State private var initialSnapshotsByTxid: [String: WalletTransactionItem]
    @State private var navigationPath: [String] = []
    @State private var explorerDestination: TorExplorerDestination?

    init(session: IncomingTransactionsSession, network: AppNetwork) {
        self.session = session
        self.network = network

        var seen = Set<String>()
        var orderedTxids: [String] = []
        var snapshots: [String: WalletTransactionItem] = [:]
        for tx in session.initialTransactions where seen.insert(tx.txid).inserted {
            orderedTxids.append(tx.txid)
            snapshots[tx.txid] = tx
        }
        _trackedTxids = State(initialValue: orderedTxids)
        _initialSnapshotsByTxid = State(initialValue: snapshots)
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: network)
    }

    private func buildLiveTransactionsByTxid() -> [String: WalletTransactionItem] {
        Dictionary(
            walletStore.transactions.map { ($0.txid, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func computeDisplayedTransactions(
        liveMap: [String: WalletTransactionItem]
    ) -> [WalletTransactionItem] {
        trackedTxids.compactMap { txid in
            liveMap[txid] ?? initialSnapshotsByTxid[txid]
        }
    }

    private func computeHeaderTotalAmount(
        items: [WalletTransactionItem],
        confirmedCount: Int
    ) -> BitcoinAmount {
        if session.useHeroUntrustedBalance
            && confirmedCount == 0
            && walletStore.balance.untrustedPending.satoshis > 0 {
            return walletStore.balance.untrustedPending
        }
        var totalSatoshis: UInt64 = 0
        for tx in items {
            let contribution: UInt64 = tx.balanceDelta > 0
                ? UInt64(tx.balanceDelta)
                : tx.receivedSatoshis
            let (next, overflow) = totalSatoshis.addingReportingOverflow(contribution)
            totalSatoshis = overflow ? UInt64.max : next
        }
        return BitcoinAmount(satoshis: totalSatoshis)
    }

    private func computeHeaderSignPrefix(
        totalAmount: BitcoinAmount,
        items: [WalletTransactionItem]
    ) -> String {
        guard totalAmount.satoshis > 0 else { return "" }
        if session.useHeroUntrustedBalance && items.contains(where: { !$0.isIncoming }) {
            return ""
        }
        return "+"
    }

    private func headerPrimaryNumeric(for totalAmount: BitcoinAmount) -> String {
        preferSatsDisplay
            ? BitcoinAmount.groupDigits(totalAmount.satoshis)
            : totalAmount.btcDecimalString(trimTrailingZeros: true)
    }

    private var headerPrimaryUnit: String {
        preferSatsDisplay ? "sats" : "BTC"
    }

    private func headerPrimaryAmountLabel(
        totalAmount: BitcoinAmount,
        signPrefix: String
    ) -> String {
        preferSatsDisplay
            ? "\(signPrefix)\(totalAmount.formattedSats)"
            : "\(signPrefix)\(totalAmount.cleanBTCDisplay)"
    }

    private func headerSecondaryAmount(for totalAmount: BitcoinAmount) -> String {
        let counterpart = preferSatsDisplay
            ? totalAmount.cleanBTCDisplay
            : totalAmount.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: totalAmount, approximate: true) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    var body: some View {
        let liveMap = buildLiveTransactionsByTxid()
        let items = computeDisplayedTransactions(liveMap: liveMap)

        NavigationStack(path: $navigationPath) {
            ScrollView {
                VStack(spacing: 22) {
                    summaryHeader(items: items)
                    transactionsCard(items: items)
                }
                .padding(.horizontal, viewport.screenPadding)
                .padding(.top, 16)
                .padding(.bottom, 28)
                .frame(maxWidth: WalletContentWidth.narrow)
                .frame(maxWidth: .infinity)
            }
            .background {
                BreakerCanvasBackground(accent: activeAccent)
            }
            .measureViewport($viewport)
            .navigationTitle(session.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .navigationDestination(for: String.self) { txid in
                if let tx = liveMap[txid] ?? initialSnapshotsByTxid[txid] {
                    TransactionDetailContent(
                        transaction: tx,
                        network: network,
                        onDismissSheet: { dismiss() }
                    )
                }
            }
        }
        .walletSheetSizing(.form)
        .onAppear {
            mergeNewlyArrivedTransactions()
        }
        .onChange(of: walletStore.transactionsRevision) { _, _ in
            mergeNewlyArrivedTransactions()
        }
        .sheet(item: $explorerDestination) { destination in
            TorExplorerSheet(destination: destination)
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
        }
    }

    // MARK: - Summary Header

    private func summaryHeader(items: [WalletTransactionItem]) -> some View {
        let unconfirmed = items.filter(\.isUnconfirmed).count
        let confirmed = items.count - unconfirmed
        let allFinalized = !items.isEmpty && items.allSatisfy(\.isFullyConfirmed)
        let totalAmount = computeHeaderTotalAmount(items: items, confirmedCount: confirmed)
        let signPrefix = computeHeaderSignPrefix(totalAmount: totalAmount, items: items)
        let primaryLabel = headerPrimaryAmountLabel(totalAmount: totalAmount, signPrefix: signPrefix)
        let secondaryLabel = headerSecondaryAmount(for: totalAmount)

        return VStack(spacing: 12) {
            Button {
                #if os(iOS)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                #endif
                withAnimation(reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86)) {
                    preferSatsDisplay.toggle()
                }
            } label: {
                VStack(spacing: 4) {
                    ScaledBitcoinHeroAmount(
                        signPrefix: signPrefix,
                        numericText: headerPrimaryNumeric(for: totalAmount),
                        unitLabel: headerPrimaryUnit,
                        baseSize: 42,
                        minSize: 26,
                        alignment: .center
                    )

                    Text(secondaryLabel)
                        .font(.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
                            value: preferSatsDisplay
                        )
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
                            value: totalAmount.satoshis
                        )
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(primaryLabel), \(secondaryLabel)")
            .accessibilityHint("Tap to switch between BTC and sats")

            headerStatusCapsule(
                totalCount: items.count,
                unconfirmedCount: unconfirmed,
                confirmedCount: confirmed,
                allFinalized: allFinalized
            )
            .padding(.top, 2)

            if unconfirmed > 0 {
                Text("Auto-spendable after 1 confirmation.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func headerStatusCapsule(
        totalCount: Int,
        unconfirmedCount: Int,
        confirmedCount: Int,
        allFinalized: Bool
    ) -> some View {
        if unconfirmedCount > 0 && confirmedCount == 0 {
            WalletStatusBadge(
                "\(unconfirmedCount) Unconfirmed \u{00B7} 0/6",
                tone: .amber,
                size: .regular,
                systemImage: "clock.fill"
            )
            .accessibilityLabel("\(unconfirmedCount) unconfirmed, 0 of 6 confirmations")
        } else if unconfirmedCount > 0 {
            WalletStatusBadge(
                "\(unconfirmedCount) Unconfirmed \u{00B7} \(confirmedCount) Confirmed",
                tone: .amber,
                size: .regular,
                systemImage: "clock.fill"
            )
            .accessibilityLabel("\(unconfirmedCount) unconfirmed and \(confirmedCount) confirmed")
        } else if totalCount > 0 {
            WalletStatusBadge(
                allFinalized ? "All Confirmed" : "\(totalCount) Confirmed \u{00B7} Spendable",
                tone: .emerald,
                size: .regular,
                systemImage: "checkmark"
            )
        }
    }

    // MARK: - Grouped Transaction List

    private func transactionsCard(items: [WalletTransactionItem]) -> some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.txid) { index, tx in
                    NavigationLink(value: tx.txid) {
                        IncomingTransactionListRow(
                            transaction: tx,
                            preferSatsDisplay: preferSatsDisplay,
                            priceQuote: walletStore.activeFiatPriceQuote,
                            outgoingAccent: activeAccent
                        )
                        .walletHoverHighlight()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            #if os(iOS)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            #endif
                            ClipboardManager.shared.copy(tx.txid, isSensitive: false)
                        } label: {
                            Label("Copy Transaction ID", systemImage: "doc.on.doc")
                        }

                        Button {
                            navigationPath.append(tx.txid)
                        } label: {
                            Label("View Details", systemImage: "doc.text.magnifyingglass")
                        }

                        Divider()

                        Button {
                            openInExplorer(txid: tx.txid)
                        } label: {
                            Label("View on mempool.space", systemImage: "globe")
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("Shows transaction details")

                    if index < items.count - 1 {
                        WalletRowDivider(leadingInset: 72)
                    }
                }
            }
        }
        .animation(
            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
            value: walletStore.transactionsRevision
        )
    }

    // MARK: - Live Tracking & Explorer Helpers

    private func mergeNewlyArrivedTransactions() {
        var candidates: [WalletTransactionItem] = []
        if session.useHeroUntrustedBalance {
            let summary = PendingIncomingSummary(
                transactions: walletStore.transactions,
                balance: walletStore.balance,
                isSingleKeyWallet: walletStore.isImportedKeyWallet
            )
            candidates = summary.heroTransactions
        }

        let liveUnconfirmedIncoming = walletStore.transactions.filter(\.isUnconfirmedIncoming)
        if candidates.isEmpty {
            candidates = liveUnconfirmedIncoming
        } else {
            let candidateIds = Set(candidates.map(\.txid))
            for tx in liveUnconfirmedIncoming where !candidateIds.contains(tx.txid) {
                candidates.append(tx)
            }
        }

        let existing = Set(trackedTxids)
        var newlyArrived: [String] = []
        for tx in candidates {
            if initialSnapshotsByTxid[tx.txid] == nil {
                initialSnapshotsByTxid[tx.txid] = tx
            }
            if !existing.contains(tx.txid) {
                newlyArrived.append(tx.txid)
            }
        }
        if !newlyArrived.isEmpty {
            trackedTxids.insert(contentsOf: newlyArrived, at: 0)
        }
    }

    private func openInExplorer(txid: String) {
        let destination = TorExplorerDestination.transaction(
            txid: txid,
            network: network
        )
        guard destination.clearnetURL != nil else { return }
        explorerDestination = destination
    }
}

private struct IncomingTransactionListRow: View {
    let transaction: WalletTransactionItem
    let preferSatsDisplay: Bool
    let priceQuote: BitcoinPriceQuote?
    let outgoingAccent: Color

    private var amountMagnitude: BitcoinAmount {
        let magnitude: UInt64 = transaction.balanceDelta == Int64.min
            ? UInt64(Int64.max) + 1
            : UInt64(abs(transaction.balanceDelta))
        return BitcoinAmount(satoshis: magnitude)
    }

    private var signedAmountNumber: String {
        let sign = transaction.balanceDelta >= 0 ? "+" : "-"
        let raw = preferSatsDisplay
            ? BitcoinAmount.groupDigits(amountMagnitude.satoshis)
            : amountMagnitude.btcDecimalString(trimTrailingZeros: true)
        return "\(sign)\(raw)"
    }

    private var amountUnit: String {
        preferSatsDisplay ? "sats" : "BTC"
    }

    private var counterpartText: String {
        if let priceQuote {
            return priceQuote.formattedFiat(forSignedDelta: transaction.balanceDelta, approximate: true)
        }
        return preferSatsDisplay
            ? "\(amountMagnitude.btcDecimalString(trimTrailingZeros: true)) BTC"
            : amountMagnitude.formattedSats
    }

    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var amountScaleBase: CGFloat = 17
    @ScaledMetric(relativeTo: .footnote) private var counterpartFontSize: CGFloat = 12.5

    private var amountNumberFontSize: CGFloat {
        let base: CGFloat
        switch signedAmountNumber.count {
        case ...6: base = 17
        case 7...9: base = 16
        default: base = 15
        }
        let scale = min(max(amountScaleBase / 17.0, 1.0), 1.45)
        return (base * scale).rounded()
    }

    private var amountUnitFontSize: CGFloat {
        max(12, (amountNumberFontSize * 0.76).rounded())
    }

    private var subtitleText: String {
        guard let timestamp = transaction.timestamp else {
            return transaction.isConfirmed ? "Confirmed" : "Pending"
        }
        if !transaction.isConfirmed {
            let formatted = Calendar.current.isDateInToday(timestamp)
                ? timestamp.formatted(date: .omitted, time: .shortened)
                : timestamp.formatted(date: .abbreviated, time: .shortened)
            return "First seen \(formatted)"
        }
        return timestamp.formatted(date: .abbreviated, time: .shortened)
    }

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(
                        transaction.isIncoming
                            ? WalletTheme.emerald.opacity(0.14)
                            : WalletTheme.recessedBackground
                    )
                    .frame(width: 44, height: 44)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                transaction.isIncoming
                                    ? WalletTheme.emerald.opacity(0.22)
                                    : WalletTheme.cardBorder,
                                lineWidth: 1
                            )
                    )
                Image(systemName: transaction.isIncoming ? "arrow.down.left" : "arrow.up.right")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(
                        transaction.isIncoming
                            ? WalletTheme.emerald
                            : WalletTheme.textColor(for: outgoingAccent, colorScheme: colorScheme)
                    )
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(transaction.isIncoming ? "Received" : "Sent")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    statusBadge
                }

                Text(subtitleText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 3.5) {
                        Text(signedAmountNumber)
                            .font(.system(size: amountNumberFontSize, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(transaction.isIncoming ? WalletTheme.emerald : Color.primary)
                        Text(amountUnit)
                            .font(.system(size: amountUnitFontSize, weight: .medium, design: .rounded))
                            .foregroundStyle(transaction.isIncoming ? WalletTheme.emerald : Color.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                    Text(counterpartText)
                        .font(.system(size: min(counterpartFontSize, 19), design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.tertiary.opacity(0.75))
                    .accessibilityHidden(true)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch transaction.confirmationState {
        case .unconfirmed:
            WalletStatusBadge(
                transaction.confirmationRatioLabel,
                tone: .amber,
                size: .compact,
                systemImage: "clock.fill"
            )
            .accessibilityLabel("Unconfirmed, 0 of 6 confirmations")

        case .confirming(let count, let target):
            WalletStatusBadge(
                "\(count)/\(target)",
                tone: .emerald,
                size: .compact,
                progress: transaction.confirmationProgressFraction
            )
            .accessibilityLabel("Confirming, \(count) of \(target) confirmations")

        case .finalized:
            WalletStatusBadge(
                "Confirmed",
                tone: .emerald,
                size: .compact,
                systemImage: "checkmark"
            )
            .accessibilityLabel("Confirmed")
        }
    }
}
