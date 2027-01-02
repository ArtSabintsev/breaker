import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

/// Streamlined liquid-splash celebration modal presented for genuine live `.received`
/// and `.confirmed` transaction milestones.
///
/// Mirrors `SendSuccessView`'s focused hierarchy: the hardware-decoded HEVC-with-Alpha
/// splash animation plays full-sheet, glides seamlessly into the settled transparent
/// `Received` or `Confirmed` wordmark header (with no redundant text pills or duplicate
/// navigation titles), followed by the tappable BTC/sats + fiat hero amount, a concise
/// receipt summary card, a secondary `"View Details"` action pushing `TransactionDetailContent`,
/// and a sticky `"Done"` CTA over an emerald atmospheric canvas glow.
struct TransactionCelebrationView: View {
    let event: TransactionCelebrationEvent
    let onDone: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false

    @State private var displayUnit: BitcoinAmount.Unit = .btc
    @State private var didInitializeDisplayUnit = false
    @State private var splashSettled = false
    @State private var headerMarkFrame: CGRect = .zero
    @State private var showFullTxid = false
    @State private var copiedTxidInline = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var navigationPath: [String] = []

    /// Tracks live confirmation updates while the celebration sheet remains open,
    /// strictly scoped to the event's `(walletID, network)` so a concurrent wallet or
    /// network switch can never resolve another wallet's matching `txid`.
    private var liveTransaction: WalletTransactionItem {
        guard walletStore.activeWalletID == event.walletID,
              walletStore.serverConfig.network == event.network else {
            return event.transaction
        }
        return walletStore.transactions.first(where: { $0.txid == event.txid }) ?? event.transaction
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: event.network)
    }

    private var isCompact: Bool {
        #if os(macOS)
        return false
        #else
        return horizontalSizeClass == .compact
        #endif
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            TransactionCelebrationStageView(
                event: event,
                liveTransaction: liveTransaction,
                activeAccent: activeAccent,
                isCompact: isCompact,
                displayUnit: $displayUnit,
                splashSettled: $splashSettled,
                headerMarkFrame: $headerMarkFrame,
                showFullTxid: $showFullTxid,
                copiedTxidInline: copiedTxidInline,
                onCopyTxid: { copyTxidInline() },
                onDone: onDone
            )
            .navigationTitle("")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationDestination(for: String.self) { _ in
                TransactionDetailContent(
                    transaction: liveTransaction,
                    network: event.network,
                    onDismissSheet: onDone
                )
            }
        }
        .walletSheetSizing(.form)
        .onAppear {
            if !didInitializeDisplayUnit {
                displayUnit = preferSatsDisplay ? .sats : .btc
                didInitializeDisplayUnit = true
            }
            #if DEBUG
            if ScreenshotLaunch.isDemo {
                splashSettled = true
                return
            }
            #endif
            if reduceMotion {
                splashSettled = true
                #if os(iOS)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                #endif
            }
        }
        .onChange(of: reduceMotion) { _, newValue in
            if newValue {
                splashSettled = true
            }
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
        }
    }

    private func copyTxidInline() {
        ClipboardManager.shared.copy(liveTransaction.txid, isSensitive: false)
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        copiedTxidInline = true
        WalletAccessibility.announce("Copied transaction ID")
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            copiedTxidInline = false
        }
    }
}

private struct TransactionCelebrationStageView: View {
    let event: TransactionCelebrationEvent
    let liveTransaction: WalletTransactionItem
    let activeAccent: Color
    let isCompact: Bool
    @Binding var displayUnit: BitcoinAmount.Unit
    @Binding var splashSettled: Bool
    @Binding var headerMarkFrame: CGRect
    @Binding var showFullTxid: Bool
    let copiedTxidInline: Bool
    let onCopyTxid: () -> Void
    let onDone: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let stageCoordinateSpaceName = "TransactionCelebrationStage"

    private var splashAsset: TransactionSplashAsset {
        switch event.kind {
        case .received: return .received
        case .confirmed: return .confirmed
        }
    }

    private var headerWordHeight: CGFloat {
        switch event.kind {
        case .received: return 54
        case .confirmed: return 52
        }
    }

    private var deltaMagnitude: BitcoinAmount {
        BitcoinAmount(satoshis: liveTransaction.balanceDelta.magnitude)
    }

    private var primarySignPrefix: String {
        if liveTransaction.balanceDelta > 0 {
            return "+"
        }
        if liveTransaction.balanceDelta < 0 {
            return "-"
        }
        return ""
    }

    private var primaryNumeric: String {
        displayUnit == .sats
            ? BitcoinAmount.groupDigits(deltaMagnitude.satoshis)
            : deltaMagnitude.btcDecimalString()
    }

    private var primaryUnitLabel: String {
        displayUnit == .sats ? "sats" : "BTC"
    }

    private var secondaryAmountDisplay: String {
        let counterpart = displayUnit == .sats
            ? deltaMagnitude.cleanBTCDisplay
            : deltaMagnitude.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: deltaMagnitude, approximate: true) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    private var isSplashInteractiveContentVisible: Bool {
        splashSettled || reduceMotion
    }

    var body: some View {
        ZStack {
            ScrollView {
                VStack(spacing: 18) {
                    if event.network.isTestNetwork {
                        TestNetworkBanner(network: event.network)
                            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                    }

                    // Liquid "Received" / "Confirmed" hero wordmark + tappable BTC / sats amount
                    VStack(spacing: 10) {
                        SentLiquidHeaderMark(
                            asset: splashAsset,
                            height: headerWordHeight,
                            showAura: true,
                            isRevealed: isSplashInteractiveContentVisible
                        )
                        .background {
                            GeometryReader { markGeo in
                                Color.clear.preference(
                                    key: CelebrationHeaderMarkFramePreferenceKey.self,
                                    value: markGeo.frame(in: .named(Self.stageCoordinateSpaceName))
                                )
                            }
                        }
                        .opacity(isSplashInteractiveContentVisible ? 1.0 : 0.0)
                        .padding(.top, 2)

                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
                                displayUnit = (displayUnit == .sats) ? .btc : .sats
                            }
                            #if os(iOS)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            #endif
                        } label: {
                            VStack(spacing: 4) {
                                ScaledBitcoinHeroAmount(
                                    signPrefix: primarySignPrefix,
                                    numericText: primaryNumeric,
                                    unitLabel: primaryUnitLabel,
                                    baseSize: 36,
                                    minSize: 26,
                                    alignment: .center
                                )

                                Text(secondaryAmountDisplay)
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                    .contentTransition(reduceMotion ? .identity : .numericText())
                                    .animation(
                                        reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
                                        value: displayUnit
                                    )
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(
                            "\(primarySignPrefix)\(primaryNumeric) \(primaryUnitLabel), \(secondaryAmountDisplay)"
                        )
                        .accessibilityHint("Tap to switch between BTC and sats")
                        .padding(.top, 2)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                    .frame(maxWidth: .infinity)

                    TransactionCelebrationReceiptCard(
                        event: event,
                        liveTransaction: liveTransaction,
                        activeAccent: activeAccent,
                        showFullTxid: $showFullTxid,
                        copiedTxidInline: copiedTxidInline,
                        onCopyTxid: onCopyTxid
                    )

                    NavigationLink(value: liveTransaction.txid) {
                        Label("View Details", systemImage: "doc.text.magnifyingglass")
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: 48, fullWidth: true))
                    .accessibilityHint("Opens full transaction details")
                }
                .padding(WalletTheme.screenPadding(compact: isCompact))
                .padding(.bottom, 20)
                .frame(maxWidth: WalletContentWidth.narrow)
                .frame(maxWidth: .infinity)
            }
            .allowsHitTesting(isSplashInteractiveContentVisible)
            .disabled(!isSplashInteractiveContentVisible)
            .background {
                BreakerCanvasBackground(accent: WalletTheme.emerald)
            }
            .safeAreaInset(edge: .bottom) {
                WalletStickyFooterBar(
                    maxWidth: WalletContentWidth.narrow,
                    horizontalPadding: WalletTheme.screenPadding(compact: isCompact),
                    topPadding: 12,
                    bottomPadding: 12
                ) {
                    Button {
                        onDone()
                    } label: {
                        Text("Done")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .keyboardShortcut(.defaultAction)
                }
                .allowsHitTesting(isSplashInteractiveContentVisible)
                .disabled(!isSplashInteractiveContentVisible)
            }

            if !isSplashInteractiveContentVisible {
                SentLiquidSplashOverlay(
                    asset: splashAsset,
                    targetFrame: headerMarkFrame,
                    stageCoordinateSpaceName: Self.stageCoordinateSpaceName,
                    targetWordHeight: headerWordHeight
                ) {
                    splashSettled = true
                }
            }
        }
        .coordinateSpace(name: Self.stageCoordinateSpaceName)
        .onPreferenceChange(CelebrationHeaderMarkFramePreferenceKey.self) { frame in
            if frame.width > 1 && frame.height > 1 {
                headerMarkFrame = frame
            }
        }
    }
}

private struct TransactionCelebrationReceiptCard: View {
    let event: TransactionCelebrationEvent
    let liveTransaction: WalletTransactionItem
    let activeAccent: Color
    @Binding var showFullTxid: Bool
    let copiedTxidInline: Bool
    let onCopyTxid: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var abbreviatedTxid: String {
        let txid = liveTransaction.txid
        guard txid.count > 14 else { return txid }
        return "\(txid.prefix(6))\u{2026}\(txid.suffix(6))"
    }

    var body: some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                if event.network.isTestNetwork {
                    WalletReceiptRow(title: "Network", horizontalPadding: 16, verticalPadding: 11, alignment: .center) {
                        WalletStatusBadge(
                            event.network.displayName,
                            tone: event.network == .testnet4 ? .testnet : .signet,
                            size: .regular,
                            systemImage: "flask.fill"
                        )
                    }
                    WalletReceiptDivider(leadingInset: 16)
                }

                if event.kind == .confirmed {
                    WalletReceiptRow(title: "Direction", horizontalPadding: 16, verticalPadding: 11, alignment: .center) {
                        HStack(spacing: 5) {
                            Image(systemName: liveTransaction.isIncoming ? "arrow.down.left" : "arrow.up.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(
                                    liveTransaction.isIncoming
                                        ? WalletTheme.emerald
                                        : WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme)
                                )
                                .accessibilityHidden(true)
                            Text(liveTransaction.isIncoming ? "Received" : "Sent")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                    WalletReceiptDivider(leadingInset: 16)
                }

                WalletReceiptRow(title: "Confirmations", horizontalPadding: 16, verticalPadding: 11, alignment: .center) {
                    confirmationStatusBadge
                }

                if let height = liveTransaction.confirmationHeight {
                    WalletReceiptDivider(leadingInset: 16)
                    WalletReceiptRow(title: "Block", horizontalPadding: 16, verticalPadding: 11, alignment: .center) {
                        Text("#\(BitcoinAmount.groupDigits(UInt64(height)))")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }

                if let fee = liveTransaction.feeSatoshis, fee > 0, !liveTransaction.isIncoming {
                    WalletReceiptDivider(leadingInset: 16)
                    WalletReceiptRow(title: "Network fee", horizontalPadding: 16, verticalPadding: 11, alignment: .center) {
                        let feeAmount = BitcoinAmount(satoshis: fee)
                        let feeText: String = {
                            if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: feeAmount, approximate: true) {
                                return "\(feeAmount.formattedSats) (\(fiat))"
                            }
                            return feeAmount.formattedSats
                        }()
                        Text(feeText)
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                }

                if let timestamp = liveTransaction.timestamp {
                    WalletReceiptDivider(leadingInset: 16)
                    WalletReceiptRow(
                        title: liveTransaction.isConfirmed ? "Time" : "First seen",
                        horizontalPadding: 16,
                        verticalPadding: 11,
                        alignment: .center
                    ) {
                        Text(timestamp.formatted(date: .abbreviated, time: .shortened))
                            .font(.subheadline.monospacedDigit().weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                }

                WalletReceiptDivider(leadingInset: 16)

                // Transaction ID row with 1-tap inline copy + expandable full TXID
                VStack(spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                showFullTxid.toggle()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text("Transaction ID")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)

                                Spacer(minLength: 6)

                                Text(abbreviatedTxid)
                                    .font(.footnote.monospaced().weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .rotationEffect(.degrees(showFullTxid ? 90 : 0))
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            WalletAccessibility.spelledOutIdentifier(
                                prefix: "Transaction ID",
                                identifier: liveTransaction.txid
                            )
                        )
                        .accessibilityValue(showFullTxid ? "Expanded" : "Collapsed")
                        .accessibilityHint(
                            showFullTxid ? "Collapses full transaction ID" : "Expands full transaction ID"
                        )

                        if copiedTxidInline {
                            WalletStatusBadge("Copied", tone: .emerald, size: .compact, systemImage: "checkmark")
                        } else {
                            WalletIconCircleButton(
                                systemImage: "doc.on.doc",
                                accessibilityLabel: "Copy transaction ID"
                            ) {
                                onCopyTxid()
                            }
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: copiedTxidInline)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)

                    if showFullTxid {
                        WalletReceiptDivider(leadingInset: 16)

                        Text(liveTransaction.txid)
                            .font(.footnote.monospaced().weight(.medium))
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(
                                WalletAccessibility.spelledOutIdentifier(
                                    prefix: "Transaction ID",
                                    identifier: liveTransaction.txid
                                )
                            )
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(WalletTheme.recessedBackground)
                            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                            )
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var confirmationStatusBadge: some View {
        switch liveTransaction.confirmationState {
        case .unconfirmed:
            WalletStatusBadge(
                "Unconfirmed \u{00B7} \(liveTransaction.confirmationRatioLabel)",
                tone: .amber,
                size: .compact,
                systemImage: "clock.fill"
            )
            .accessibilityLabel("Unconfirmed, 0 of 6 confirmations")

        case .confirming(let count, let target):
            let suffix = liveTransaction.isIncoming ? " \u{00B7} Spendable" : ""
            WalletStatusBadge(
                "\(count)/\(target)\(suffix)",
                tone: .emerald,
                size: .compact,
                progress: liveTransaction.confirmationProgressFraction
            )
            .accessibilityLabel(
                liveTransaction.isIncoming
                    ? "\(count) of \(target) confirmations, spendable"
                    : "\(count) of \(target) confirmations"
            )

        case .finalized:
            let countLabel = BitcoinAmount.groupDigits(UInt64(liveTransaction.confirmations))
            WalletStatusBadge(
                "\(countLabel) confirmations",
                tone: .emerald,
                size: .compact,
                systemImage: "checkmark"
            )
            .accessibilityLabel("\(countLabel) confirmations, finalized")
        }
    }
}

private struct CelebrationHeaderMarkFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 {
            value = next
        }
    }
}
