import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

/// Confirmation shown inside the review sheet after a payment was broadcast.
struct SendSuccessView: View {
    let txid: String
    let amount: BitcoinAmount
    let network: AppNetwork
    var recipientAddress: String = ""
    var fee: BitcoinAmount = .zero
    var routingLabel: String = "Direct TLS"
    var priceQuote: BitcoinPriceQuote? = nil
    var paymentRequestLabel: String? = nil
    let onDone: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var displayUnit: BitcoinAmount.Unit
    @State private var splashSettled = false
    @State private var headerMarkFrame: CGRect = .zero
    @State private var showFullTxid = false
    @State private var copiedTxidInline = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var isSaveAddressSheetPresented = false

    private static let stageCoordinateSpaceName = "SendSuccessStage"
    private static let headerWordHeight: CGFloat = 58

    init(
        txid: String,
        amount: BitcoinAmount,
        network: AppNetwork,
        recipientAddress: String = "",
        fee: BitcoinAmount = .zero,
        displayUnit: BitcoinAmount.Unit = .btc,
        routingLabel: String = "Direct TLS",
        priceQuote: BitcoinPriceQuote? = nil,
        paymentRequestLabel: String? = nil,
        onDone: @escaping () -> Void
    ) {
        self.txid = txid
        self.amount = amount
        self.network = network
        self.recipientAddress = recipientAddress
        self.fee = fee
        self._displayUnit = State(initialValue: displayUnit)
        self.routingLabel = routingLabel
        self.priceQuote = priceQuote
        self.paymentRequestLabel = paymentRequestLabel
        self.onDone = onDone
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: network)
    }

    private var matchedSavedAddress: SavedAddress? {
        guard !recipientAddress.isEmpty else { return nil }
        return walletStore.savedAddress(matching: recipientAddress, network: network)
    }

    private var canSaveRecipientAddress: Bool {
        guard !recipientAddress.isEmpty, matchedSavedAddress == nil else { return false }
        return (try? SavedAddress.validateAddress(recipientAddress, expectedNetwork: network)) != nil
    }

    private var primaryNumeric: String {
        displayUnit == .sats ? BitcoinAmount.groupDigits(amount.satoshis) : amount.btcDecimalString()
    }

    private var primaryUnitLabel: String {
        displayUnit == .sats ? "sats" : "BTC"
    }

    private var secondaryAmountDisplay: String {
        let counterpart = displayUnit == .sats ? amount.cleanBTCDisplay : amount.formattedSats
        if let fiat = priceQuote?.formattedFiat(for: amount) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    private var isCompact: Bool {
        #if os(macOS)
        return false
        #else
        return horizontalSizeClass == .compact
        #endif
    }

    private var abbreviatedTxid: String {
        guard txid.count > 14 else { return txid }
        return "\(txid.prefix(6))\u{2026}\(txid.suffix(6))"
    }

    var body: some View {
        ZStack {
            ScrollView {
                VStack(spacing: 18) {
                    if network.isTestNetwork {
                        TestNetworkBanner(network: network)
                            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                    }

                    // Liquid "Sent" hero wordmark + tappable BTC / sats amount
                    VStack(spacing: 10) {
                        SentLiquidHeaderMark(
                            height: Self.headerWordHeight,
                            showAura: true,
                            isRevealed: splashSettled || reduceMotion
                        )
                            .background {
                                GeometryReader { markGeo in
                                    Color.clear.preference(
                                        key: SentHeaderMarkFramePreferenceKey.self,
                                        value: markGeo.frame(in: .named(Self.stageCoordinateSpaceName))
                                    )
                                }
                            }
                            .opacity(splashSettled || reduceMotion ? 1.0 : 0.0)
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
                                    signPrefix: "",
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
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(primaryNumeric) \(primaryUnitLabel), \(secondaryAmountDisplay)")
                        .accessibilityHint("Tap to switch between BTC and sats")
                        .padding(.top, 2)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                    .frame(maxWidth: .infinity)

                // Unified Receipt Card
                WalletGroupedCard {
                    VStack(spacing: 0) {
                        if !recipientAddress.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .center, spacing: 8) {
                                    WalletSectionLabel("To")

                                    Spacer(minLength: 8)

                                    if canSaveRecipientAddress {
                                        WalletActionChip(
                                            "Save",
                                            systemImage: "bookmark",
                                            accent: activeAccent,
                                            accessibilityLabel: "Save recipient address"
                                        ) {
                                            isSaveAddressSheetPresented = true
                                        }
                                    }
                                }
                                .frame(minHeight: 30)

                                if let contact = matchedSavedAddress {
                                    SavedAddressIdentityBanner(contact: contact, accent: activeAccent, style: .inline)
                                }

                                WalletAddressWell(
                                    address: recipientAddress,
                                    centered: false,
                                    fontSize: 17.5,
                                    accentColor: activeAccent,
                                    accessibilityPrefix: "Recipient address",
                                    padding: 12
                                )
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)

                            WalletReceiptDivider(leadingInset: 16)
                        }

                        if network.isTestNetwork {
                            WalletReceiptRow(title: "Network", horizontalPadding: 16, verticalPadding: 11, alignment: .center) {
                                WalletStatusBadge(
                                    network.displayName,
                                    tone: network == .testnet4 ? .testnet : .signet,
                                    size: .regular,
                                    systemImage: "flask.fill"
                                )
                            }
                            WalletReceiptDivider(leadingInset: 16)
                        }

                        if fee.satoshis > 0 {
                            WalletReceiptRow(title: "Network fee", horizontalPadding: 16, verticalPadding: 11, alignment: .center) {
                                let feeText: String = {
                                    if let fiat = priceQuote?.formattedFiat(for: fee, approximate: true) {
                                        return "\(fee.formattedSats) (\(fiat))"
                                    }
                                    return fee.formattedSats
                                }()
                                Text(feeText)
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                            }
                            WalletReceiptDivider(leadingInset: 16)
                        }

                        WalletReceiptRow(title: "Routing", horizontalPadding: 16, verticalPadding: 11, alignment: .center) {
                            BroadcastRouteBadge(routingLabel: routingLabel, style: .icon)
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
                                        identifier: txid
                                    )
                                )
                                .accessibilityValue(showFullTxid ? "Expanded" : "Collapsed")
                                .accessibilityHint(showFullTxid ? "Collapses full transaction ID" : "Expands full transaction ID")

                                if copiedTxidInline {
                                    WalletStatusBadge("Copied", tone: .emerald, size: .compact, systemImage: "checkmark")
                                } else {
                                    WalletIconCircleButton(
                                        systemImage: "doc.on.doc",
                                        accessibilityLabel: "Copy transaction ID"
                                    ) {
                                        copyTxidInline()
                                    }
                                }
                            }
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: copiedTxidInline)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)

                            if showFullTxid {
                                WalletReceiptDivider(leadingInset: 16)

                                Text(txid)
                                    .font(.footnote.monospaced().weight(.medium))
                                    .lineSpacing(4)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityLabel(
                                        WalletAccessibility.spelledOutIdentifier(
                                            prefix: "Transaction ID",
                                            identifier: txid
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

                // Direct Secondary Action Row (immediately reachable without expanding TXID)
                directSecondaryActionsRow
            }
            .padding(WalletTheme.screenPadding(compact: isCompact))
            .padding(.bottom, 20)
            .frame(maxWidth: WalletContentWidth.narrow)
            .frame(maxWidth: .infinity)
            }
            .allowsHitTesting(splashSettled || reduceMotion)
            .disabled(!(splashSettled || reduceMotion))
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
                .allowsHitTesting(splashSettled || reduceMotion)
                .disabled(!(splashSettled || reduceMotion))
            }

            if !splashSettled && !reduceMotion {
                SentLiquidSplashOverlay(
                    targetFrame: headerMarkFrame,
                    stageCoordinateSpaceName: Self.stageCoordinateSpaceName,
                    targetWordHeight: Self.headerWordHeight
                ) {
                    splashSettled = true
                }
            }
        }
        .coordinateSpace(name: Self.stageCoordinateSpaceName)
        .onPreferenceChange(SentHeaderMarkFramePreferenceKey.self) { frame in
            if frame.width > 1 && frame.height > 1 {
                headerMarkFrame = frame
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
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
        .sheet(isPresented: $isSaveAddressSheetPresented) {
            SavedAddressEditorSheet(
                initialAddress: recipientAddress,
                initialName: paymentRequestLabel ?? "",
                network: network
            )
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
    }

    @ViewBuilder
    private var directSecondaryActionsRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 10) {
                copyTxidButton
                explorerActionButton
            }
        } else {
            HStack(spacing: 10) {
                copyTxidButton
                explorerActionButton
            }
        }
    }

    private var copyTxidButton: some View {
        CopyFeedbackButton(
            title: "Copy TXID",
            copiedTitle: "Copied",
            value: txid,
            copyKind: .publicText,
            style: .secondary(height: 46, fullWidth: true)
        )
    }

    private var explorerActionButton: some View {
        ExplorerLinkButton(txid: txid, network: network)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .buttonStyle(WalletSecondaryButtonStyle(height: 46, fullWidth: true))
    }

    private func copyTxidInline() {
        ClipboardManager.shared.copy(txid, isSensitive: false)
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

private struct SentHeaderMarkFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 {
            value = next
        }
    }
}
