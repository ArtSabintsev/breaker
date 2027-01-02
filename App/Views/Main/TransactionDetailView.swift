import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

struct TransactionDetailView: View {
    let transaction: WalletTransactionItem
    let network: AppNetwork

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TransactionDetailContent(
                transaction: transaction,
                network: network,
                onDismissSheet: { dismiss() }
            )
        }
        .walletSheetSizing(.form)
    }
}

struct TransactionDetailContent: View {
    let transaction: WalletTransactionItem
    let network: AppNetwork
    var onDismissSheet: (() -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false
    @State private var viewport: WalletViewport = .compact
    @State private var showTechnicalDetails = false
    @State private var activeAccelerationSheet: TransactionAccelerationSheetMode?
    @State private var isEditingNote = false
    @State private var noteDraft = ""
    @State private var noteError: String?

    /// Tracks live confirmation updates while the detail sheet stays open.
    private var liveTransaction: WalletTransactionItem {
        walletStore.transactions.first(where: { $0.txid == transaction.txid }) ?? transaction
    }

    private var explicitNote: String? {
        walletStore.explicitTransactionLabel(forTxid: liveTransaction.txid)
    }

    private var effectiveNote: EffectiveLabel? {
        walletStore.effectiveLabel(for: liveTransaction)
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: network)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: network, colorScheme: colorScheme)
    }

    private var heroAccent: Color {
        liveTransaction.isIncoming ? WalletTheme.emerald : WalletTheme.accentColor(for: network)
    }

    private var deltaMagnitude: BitcoinAmount {
        let magnitude: UInt64 = liveTransaction.balanceDelta == Int64.min
            ? UInt64(Int64.max) + 1
            : UInt64(abs(liveTransaction.balanceDelta))
        return BitcoinAmount(satoshis: magnitude)
    }

    private var primarySignPrefix: String {
        liveTransaction.balanceDelta >= 0 ? "+" : "-"
    }

    private var primaryHeroNumeric: String {
        preferSatsDisplay
            ? BitcoinAmount.groupDigits(deltaMagnitude.satoshis)
            : deltaMagnitude.btcDecimalString()
    }

    private var primaryHeroUnit: String {
        preferSatsDisplay ? "sats" : "BTC"
    }

    private var primaryHeroAmount: String {
        preferSatsDisplay
            ? "\(primarySignPrefix)\(deltaMagnitude.formattedSats)"
            : "\(primarySignPrefix)\(deltaMagnitude.cleanBTCDisplay)"
    }

    private var secondaryHeroAmount: String {
        let counterpart = preferSatsDisplay
            ? deltaMagnitude.cleanBTCDisplay
            : deltaMagnitude.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: deltaMagnitude, approximate: true) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(spacing: 22) {
                    receiptHeroHeader
                    summaryCard
                    if shouldShowAccelerationCard {
                        accelerationActionsCard
                    }
                    noteCard
                        .id("tx-detail-note-card")
                    technicalDetailsCard
                }
                .padding(.horizontal, viewport.screenPadding)
                .padding(.top, 16)
                .padding(.bottom, 28)
                .frame(maxWidth: WalletContentWidth.narrow)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: isEditingNote) { _, editing in
                if editing {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        scrollProxy.scrollTo("tx-detail-note-card", anchor: .center)
                    }
                }
            }
        }
        .sheet(item: $activeAccelerationSheet) { sheetMode in
            TransactionAccelerationSheet(
                mode: sheetMode,
                network: network
            ) { replacedOriginal in
                if replacedOriginal {
                    onDismissSheet?()
                }
            }
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .background {
            BreakerCanvasBackground(accent: WalletTheme.accentColor(for: network))
        }
        .measureViewport($viewport)
        .navigationTitle(liveTransaction.isIncoming ? "Received" : "Sent")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let onDismissSheet {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDismissSheet)
                        .fontWeight(.semibold)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
    }

    // MARK: - Receipt Hero

    private var receiptHeroHeader: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(WalletTheme.recessedBackground)
                    .frame(width: 56, height: 56)
                    .overlay(
                        Circle()
                            .strokeBorder(heroAccent.opacity(0.38), lineWidth: 1)
                    )
                Image(systemName: liveTransaction.isIncoming ? "arrow.down.left" : "arrow.up.right")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(WalletTheme.textColor(for: heroAccent, colorScheme: colorScheme))
            }
            .accessibilityHidden(true)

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
                        signPrefix: primarySignPrefix,
                        numericText: primaryHeroNumeric,
                        unitLabel: primaryHeroUnit,
                        baseSize: 44,
                        minSize: 26,
                        alignment: .center
                    )

                    Text(secondaryHeroAmount)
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
                            value: liveTransaction.balanceDelta
                        )
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(primaryHeroAmount), \(secondaryHeroAmount)")
            .accessibilityHint("Tap to switch between BTC and sats")

            statusPill
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var statusPill: some View {
        switch liveTransaction.confirmationState {
        case .unconfirmed:
            WalletStatusBadge(
                "Unconfirmed \u{00B7} \(liveTransaction.confirmationRatioLabel)",
                tone: .amber,
                size: .regular,
                systemImage: "clock.fill"
            )
            .accessibilityLabel("Unconfirmed, 0 of 6 confirmations")

        case .confirming(let count, let target):
            WalletStatusBadge(
                "Confirming \u{00B7} \(count)/\(target)",
                tone: .emerald,
                size: .regular,
                progress: liveTransaction.confirmationProgressFraction
            )
            .accessibilityLabel("Confirming, \(count) of \(target) confirmations")

        case .finalized:
            WalletStatusBadge(
                "Confirmed",
                tone: .emerald,
                size: .regular,
                systemImage: "checkmark"
            )
            .accessibilityLabel("Confirmed")
        }
    }

    // MARK: - Summary Card

    @ViewBuilder
    private var summaryCard: some View {
        let hasFee = liveTransaction.feeSatoshis != nil && !liveTransaction.isIncoming
        let hasSummaryRows = liveTransaction.timestamp != nil || hasFee
        let showConfirmationProgress = !liveTransaction.isFullyConfirmed

        if showConfirmationProgress || hasSummaryRows {
            VStack(alignment: .leading, spacing: 14) {
                if showConfirmationProgress {
                    confirmationProgressCard
                }

                if hasSummaryRows {
                    WalletGroupedCard {
                        VStack(spacing: 0) {
                            if let timestamp = liveTransaction.timestamp {
                                WalletReceiptRow(
                                    title: liveTransaction.isConfirmed ? "Date" : "First seen",
                                    value: timestamp.formatted(date: .long, time: .shortened)
                                )
                            }

                            if let fee = liveTransaction.feeSatoshis, !liveTransaction.isIncoming {
                                if liveTransaction.timestamp != nil {
                                    WalletReceiptDivider()
                                }

                                WalletReceiptRow(title: "Network fee") {
                                    let feeAmount = BitcoinAmount(satoshis: fee)
                                    let feeLabel: String = {
                                        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: feeAmount, approximate: true) {
                                            return "\(feeAmount.formattedSats) (\(fiat))"
                                        }
                                        return feeAmount.formattedSats
                                    }()
                                    Text(feeLabel)
                                        .font(.subheadline.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var confirmationProgressCard: some View {
        let isUnconfirmed = !liveTransaction.isConfirmed
        let ratioColor: Color = isUnconfirmed ? WalletTheme.amberText(for: colorScheme) : WalletTheme.emerald

        return WalletGroupedCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Confirmations")
                        .font(.body)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(liveTransaction.confirmationRatioLabel)
                        .font(.body.monospacedDigit().weight(.semibold))
                        .foregroundStyle(ratioColor)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                            value: liveTransaction.confirmations
                        )
                }

                ConfirmationStepperBar(
                    filledSegments: liveTransaction.clampedConfirmationsForProgress,
                    totalSegments: Int(WalletTransactionItem.finalityConfirmations),
                    isUnconfirmed: isUnconfirmed
                )

                Text(confirmationGuidanceText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var confirmationGuidanceText: String {
        switch liveTransaction.confirmationState {
        case .unconfirmed:
            if liveTransaction.isIncoming {
                return "Auto-spendable after 1 confirmation."
            }
            return "Waiting for first confirmation."

        case .confirming(let count, let target):
            let remaining = max(1, Int(target - count))
            let blockWord = remaining == 1 ? "block" : "blocks"
            let etaText = liveTransaction.estimatedMinutesToFinality.map { " (~\($0) min)" } ?? ""
            if liveTransaction.isIncoming {
                return "Spendable \u{00B7} \(remaining) \(blockWord) remaining\(etaText)."
            }
            return "\(remaining) \(blockWord) remaining\(etaText)."

        case .finalized:
            return "6/6 confirmations reached."
        }
    }

    // MARK: - RBF & CPFP Acceleration Actions

    /// True when the active wallet can sign and the transaction is still unconfirmed in the mempool.
    /// Hidden on confirmed transactions and watch-only wallets, and hidden for incoming CPFP on
    /// single-key (WIF) wallets (which reuse a single scriptPubKey).
    private var shouldShowAccelerationCard: Bool {
        guard liveTransaction.confirmationState == .unconfirmed,
              walletStore.canSign
        else {
            return false
        }
        if liveTransaction.isIncoming && walletStore.isImportedKeyWallet {
            return false
        }
        return true
    }

    private var accelerationActionsCard: some View {
        WalletGroupedCard {
            VStack(alignment: .leading, spacing: 12) {
                if !liveTransaction.isIncoming {
                    Button {
                        activeAccelerationSheet = .bumpFee(liveTransaction)
                    } label: {
                        Label("Speed Up (Bump Fee)", systemImage: "bolt.fill")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 50, accent: WalletTheme.accentColor(for: network)))
                    .accessibilityHint("Increase the network fee on this unconfirmed payment using Replace-By-Fee.")

                    if !walletStore.isImportedKeyWallet && !liveTransaction.externalOutputAddresses.isEmpty {
                        Button {
                            activeAccelerationSheet = .attemptCancel(liveTransaction)
                        } label: {
                            Label("Attempt to Cancel", systemImage: "arrow.uturn.backward")
                        }
                        .buttonStyle(WalletSecondaryButtonStyle(height: 50))
                        .accessibilityHint("Best-effort attempt to replace this unconfirmed payment with a send back to your own wallet.")
                    }
                } else {
                    let cpfpBlockedByTravelLock = walletStore.isTravelLockActive || walletStore.travelLockLoadFailed
                    Button {
                        activeAccelerationSheet = .cpfpAccelerate(liveTransaction)
                    } label: {
                        Label("Accelerate (CPFP)", systemImage: "bolt.fill")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 50, accent: WalletTheme.accentColor(for: network)))
                    .disabled(cpfpBlockedByTravelLock)
                    .accessibilityHint("Spend this unconfirmed incoming transaction to yourself at a higher fee to speed up confirmation.")

                    Text(
                        cpfpBlockedByTravelLock
                            ? "CPFP acceleration is unavailable while Travel Lock is active."
                            : "Spends unconfirmed coins to yourself with a higher fee."
                    )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Local Note Card

    private var noteCard: some View {
        WalletGroupedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 8) {
                    Text("Note")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Spacer(minLength: 8)

                    if !isEditingNote {
                        Button {
                            noteDraft = explicitNote ?? ""
                            noteError = nil
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                isEditingNote = true
                            }
                        } label: {
                            Text(explicitNote == nil ? "Add" : "Edit")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(accentTextColor)
                                #if os(iOS)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 10)
                                .contentShape(Rectangle())
                                #endif
                        }
                        .buttonStyle(.plain)
                        #if os(iOS)
                        .padding(.horizontal, -10)
                        .padding(.vertical, -10)
                        #endif
                        .accessibilityLabel(explicitNote == nil ? "Add note" : "Edit note")
                    }
                }

                if isEditingNote {
                    if explicitNote == nil, let inherited = effectiveNote, inherited.isInherited {
                        Text("\(inherited.inheritedSourceCaption ?? "Inherited"): \"\(inherited.text)\"")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    InlineNoteEditorView(
                        placeholder: "What was this payment for?",
                        footerNote: "Stored privately on this device only.",
                        activeAccent: activeAccent,
                        draftText: $noteDraft,
                        errorMessage: $noteError,
                        onSave: { newText in
                            do {
                                try walletStore.setTransactionLabel(newText, forTxid: liveTransaction.txid)
                                noteError = nil
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                    isEditingNote = false
                                }
                                #if os(iOS)
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                #endif
                            } catch {
                                noteError = UserFacingError.message(for: error)
                            }
                        },
                        onCancel: {
                            noteError = nil
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                isEditingNote = false
                            }
                        }
                    )
                } else if let note = effectiveNote {
                    Button {
                        noteDraft = explicitNote ?? ""
                        noteError = nil
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                            isEditingNote = true
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(note.text)
                                .font(.body)
                                .foregroundStyle(note.isInherited ? .secondary : .primary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)

                            if let sourceCaption = note.inheritedSourceCaption {
                                Text(sourceCaption)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Double-tap to edit note")
                } else {
                    Button {
                        noteDraft = ""
                        noteError = nil
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                            isEditingNote = true
                        }
                    } label: {
                        Text("Add a private note\u{2026}")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            #if os(iOS)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            #else
                            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                            #endif
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add a private note")
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
        }
    }

    // MARK: - Technical Details Disclosure

    private var technicalDetailsCard: some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        showTechnicalDetails.toggle()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("Technical details")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showTechnicalDetails ? 90 : 0))
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 15)
                    .walletHoverHighlight()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showTechnicalDetails ? "Expanded" : "Collapsed")
                .accessibilityHint(showTechnicalDetails ? "Hides technical transaction details" : "Shows technical transaction details")

                if showTechnicalDetails {
                    Divider()
                        .opacity(0.45)

                    VStack(spacing: 0) {
                        WalletReceiptRow(title: "Confirmations") {
                            Text(
                                liveTransaction.isFullyConfirmed
                                    ? BitcoinAmount.groupDigits(UInt64(liveTransaction.confirmations))
                                    : liveTransaction.confirmationRatioLabel
                            )
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                        }
                        WalletReceiptDivider()

                        if let height = liveTransaction.confirmationHeight {
                            WalletReceiptRow(title: "Block height") {
                                Text("#\(BitcoinAmount.groupDigits(UInt64(height)))")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                            WalletReceiptDivider()
                        }

                        if let rate = liveTransaction.feeRateSatPerVb {
                            WalletReceiptRow(title: "Fee rate") {
                                Text("\(rate) sat/vB")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                            WalletReceiptDivider()
                        }

                        WalletReceiptRow(title: "Virtual size") {
                            Text("\(liveTransaction.vsize) vB")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.primary)
                        }

                        WalletReceiptDivider()

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Transaction ID")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(liveTransaction.txid)
                                .font(.callout.monospaced())
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(
                                    WalletAccessibility.spelledOutIdentifier(
                                        prefix: "Transaction ID",
                                        identifier: liveTransaction.txid
                                    )
                                )
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)

                        VStack(spacing: 10) {
                            CopyFeedbackButton(
                                title: "Copy Transaction ID",
                                copiedTitle: "Copied",
                                value: liveTransaction.txid,
                                copyKind: .publicText,
                                style: .secondary(height: 48)
                            )

                            ExplorerLinkButton(
                                txid: liveTransaction.txid,
                                network: network
                            )
                            .buttonStyle(WalletSecondaryButtonStyle(height: 48))
                        }
                        .padding(.horizontal, 18)
                        .padding(.bottom, 18)
                        .padding(.top, 4)
                    }
                }
            }
        }
    }
}
