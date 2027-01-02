import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

/// Active acceleration or replacement sheet launched from `TransactionDetailContent`.
enum TransactionAccelerationSheetMode: Identifiable, Equatable {
    case bumpFee(WalletTransactionItem)
    case attemptCancel(WalletTransactionItem)
    case cpfpAccelerate(WalletTransactionItem)

    var id: String {
        switch self {
        case .bumpFee(let tx): return "bump-\(tx.txid)"
        case .attemptCancel(let tx): return "cancel-\(tx.txid)"
        case .cpfpAccelerate(let tx): return "cpfp-\(tx.txid)"
        }
    }

    var transaction: WalletTransactionItem {
        switch self {
        case .bumpFee(let tx), .attemptCancel(let tx), .cpfpAccelerate(let tx):
            return tx
        }
    }

    var navigationTitle: String {
        switch self {
        case .bumpFee: return "Speed Up Payment"
        case .attemptCancel: return "Attempt to Cancel"
        case .cpfpAccelerate: return "Accelerate Incoming"
        }
    }

    var primaryButtonTitle: String {
        switch self {
        case .bumpFee: return "Authorize & Broadcast Replacement"
        case .attemptCancel: return "Authorize & Attempt Cancel"
        case .cpfpAccelerate: return "Authorize & Broadcast Child Tx"
        }
    }

    var authVerb: String {
        switch self {
        case .bumpFee: return "Speed up payment"
        case .attemptCancel: return "Attempt to cancel payment"
        case .cpfpAccelerate: return "Accelerate incoming transaction"
        }
    }

    var isRBFReplacement: Bool {
        switch self {
        case .bumpFee, .attemptCancel: return true
        case .cpfpAccelerate: return false
        }
    }

    var isCancelMode: Bool {
        if case .attemptCancel = self { return true }
        return false
    }

    var isCPFPMode: Bool {
        if case .cpfpAccelerate = self { return true }
        return false
    }
}

/// Interactive sheet for RBF Bump Fee, RBF Attempt to Cancel, and CPFP Accelerate Incoming.
///
/// Mirrors `SendReviewView` security and transport invariants:
/// - Applies `.privacyShielded()` at presentation.
/// - Applies Breaker's high-fee confirmation gate before biometric auth.
/// - Authorizes via `appLockManager.authenticateForSend(...)` + `isAuthorizationStillValid`.
/// - Broadcasts over Tor (fail-closed) with explicit `"Retry over Tor"` / `"Broadcast Directly (TLS)"`
///   choices and `"Retry Broadcast"` recovery if a signed transaction times out in transit.
struct TransactionAccelerationSheet: View {
    private enum BroadcastPhase: Equatable {
        case idle
        case preparing
        case authorizing
        case broadcasting
    }

    private enum LoadState: Equatable {
        case loading
        case readyRBF(RBFTransactionContext)
        case readyCPFP(CPFPTransactionContext)
        case failed(String)
    }

    let mode: TransactionAccelerationSheetMode
    let network: AppNetwork
    var onCompleted: (_ replacedOriginal: Bool) -> Void = { _ in }

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false

    @State private var loadState: LoadState = .loading
    @State private var selectedPreset: FeePreset = .normal
    @State private var customFeeInput: String = ""
    @State private var allowConfirmedFundingForCPFP: Bool = true
    @State private var preparedPreview: PreparedAccelerationPreview?
    @State private var previewError: String?
    @State private var prepareTask: Task<Void, Never>?

    @State private var broadcastPhase: BroadcastPhase = .idle
    @State private var activeAttemptUsesDirectFallback: Bool = false
    @State private var torBroadcastFailureDetail: String?
    @State private var showTorFailureDetails: Bool = false
    @State private var broadcastError: String?
    @State private var broadcastTxid: String?
    @State private var completedRoute: BroadcastRoute?
    @State private var broadcastTask: Task<Void, Never>?
    @State private var confirmHighFee: Bool = false
    @State private var canRebroadcast: Bool = false
    @State private var transactionAlreadySigned: Bool = false
    @State private var confirmLeaveAfterFailedBroadcast: Bool = false
    @FocusState private var isCustomFeeFocused: Bool

    private var activeAccent: Color {
        WalletTheme.accentColor(for: network)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: network, colorScheme: colorScheme)
    }

    private var isSigningAndBroadcasting: Bool {
        broadcastPhase == .authorizing || broadcastPhase == .broadcasting
    }

    private var currentRoute: BroadcastRouteBadge.Route {
        if walletStore.isLocalCoreConnected || walletStore.serverConfig.isLoopbackServer {
            return .localNode
        }
        if torBroadcastFailureDetail != nil {
            return .torUnavailable
        }
        let status = walletStore.torRoutingPolicy.statusDisplay(
            for: .broadcast,
            isEmbeddedTorAvailable: walletStore.isEmbeddedTorAvailable,
            isLoopbackServer: walletStore.serverConfig.isLoopbackServer
        )
        switch status {
        case .localNode:
            return .localNode
        case .torActive:
            return .tor
        case .torConnecting:
            return .torConnecting
        case .encryptedTLS:
            if walletStore.isEmbeddedTorAvailable && !walletStore.serverConfig.isLoopbackServer {
                return .torUnavailable
            }
            return .directTLS
        }
    }

    private var minimumFeeRateSatPerVb: UInt64 {
        switch loadState {
        case .readyRBF(let ctx):
            switch mode {
            case .bumpFee: return ctx.minimumBumpFeeRateSatPerVb
            case .attemptCancel: return ctx.minimumCancelFeeRateSatPerVb
            case .cpfpAccelerate: return ctx.minimumBumpFeeRateSatPerVb
            }
        case .readyCPFP(let ctx):
            return ctx.minimumTargetPackageFeeRateSatPerVb
        case .loading, .failed:
            return 2
        }
    }

    private var presetRates: (economy: UInt64, normal: UInt64, fast: UInt64) {
        RBFFeePolicy.suggestedPresets(
            from: walletStore.feeSuggestions,
            minimumFeeRateSatPerVb: minimumFeeRateSatPerVb
        )
    }

    private var selectedFeeRateSatPerVb: UInt64? {
        switch selectedPreset {
        case .economy: return presetRates.economy
        case .normal: return presetRates.normal
        case .fast: return presetRates.fast
        case .custom:
            let trimmed = customFeeInput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = UInt64(trimmed),
                  value >= 1
            else {
                return nil
            }
            return value
        }
    }

    private var customRateValidationMessage: String? {
        guard selectedPreset == .custom else { return nil }
        let trimmed = customFeeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Enter a fee rate of at least \(minimumFeeRateSatPerVb) sat/vB."
        }
        guard let rate = selectedFeeRateSatPerVb else {
            return "Use whole numbers only (for example \(minimumFeeRateSatPerVb))."
        }
        if rate < minimumFeeRateSatPerVb {
            return "Minimum required rate is \(minimumFeeRateSatPerVb) sat/vB."
        }
        if let policy = walletStore.travelLockPolicy, rate > policy.maxFeeRateSatPerVB {
            return "Travel Lock caps fees at \(policy.maxFeeRateSatPerVB) sat/vB."
        }
        return nil
    }

    private var liveBroadcastPhaseText: String {
        switch broadcastPhase {
        case .idle, .preparing:
            return ""
        case .authorizing:
            return "Authorizing\u{2026}"
        case .broadcasting:
            if !activeAttemptUsesDirectFallback
                && walletStore.isEmbeddedTorAvailable
                && !walletStore.isLocalCoreConnected
                && !walletStore.serverConfig.isLoopbackServer
            {
                return "Broadcasting via Tor\u{2026}"
            }
            return "Broadcasting\u{2026}"
        }
    }

    /// Tracks live confirmation status so if the target transaction confirms while this sheet is
    /// open, preview/submission controls immediately stop and show a confirmed state.
    private var liveTargetTransaction: WalletTransactionItem? {
        walletStore.transactions.first(where: { $0.txid == mode.transaction.txid })
    }

    private var targetConfirmedWhileOpen: Bool {
        broadcastTxid == nil && (liveTargetTransaction?.isConfirmed == true)
    }

    private var isCPFPBlockedByTravelLock: Bool {
        if case .cpfpAccelerate = mode {
            return walletStore.isTravelLockActive
        }
        return false
    }

    private var areFeeControlsLocked: Bool {
        isSigningAndBroadcasting
            || canRebroadcast
            || targetConfirmedWhileOpen
            || walletStore.travelLockLoadFailed
            || isCPFPBlockedByTravelLock
    }

    private var canSubmit: Bool {
        guard !isSigningAndBroadcasting,
              !targetConfirmedWhileOpen,
              !walletStore.travelLockLoadFailed,
              !isCPFPBlockedByTravelLock,
              broadcastPhase != .preparing,
              preparedPreview != nil,
              customRateValidationMessage == nil,
              previewError == nil
        else {
            return false
        }
        return true
    }

    var body: some View {
        NavigationStack {
            Group {
                if let broadcastTxid {
                    AccelerationSuccessView(
                        mode: mode,
                        network: network,
                        txid: broadcastTxid,
                        preview: preparedPreview,
                        route: completedRoute ?? .directTLS
                    ) {
                        onCompleted(mode.isRBFReplacement)
                        dismiss()
                    }
                } else {
                    mainContent
                }
            }
            .navigationTitle(mode.navigationTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if broadcastTxid == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            if canRebroadcast {
                                confirmLeaveAfterFailedBroadcast = true
                            } else {
                                dismiss()
                            }
                        }
                        .foregroundStyle(accentTextColor)
                        .keyboardShortcut(.cancelAction)
                        .disabled(isSigningAndBroadcasting)
                    }
                }
            }
        }
        .walletSheetSizing(.form)
        .interactiveDismissDisabled(isSigningAndBroadcasting || broadcastTxid != nil || canRebroadcast)
        .confirmationDialog(
            "This fee is unusually high",
            isPresented: $confirmHighFee,
            titleVisibility: .visible
        ) {
            Button(mode.isCancelMode ? "Attempt Cancel Anyway" : "Broadcast Anyway", role: .destructive) {
                confirmSignAndBroadcast(allowDirectFallback: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(preparedPreview?.feeWarning ?? "Double-check the fee rate before authorizing.")
        }
        .alert("Close this screen?", isPresented: $confirmLeaveAfterFailedBroadcast) {
            Button("Stay", role: .cancel) {}
            Button("Close", role: .destructive) {
                Task {
                    await walletStore.syncWallet(fullScan: false, trigger: .postBroadcast)
                }
                dismiss()
            }
        } message: {
            Text("Closing this screen discards the retry option. Breaker will refresh your wallet to check whether the transaction went through.")
        }
        .task(id: mode.id) {
            await loadInitialContext()
        }
        .onChange(of: selectedPreset) { _, _ in
            guard !canRebroadcast, !targetConfirmedWhileOpen else { return }
            if selectedPreset != .custom {
                isCustomFeeFocused = false
            }
            schedulePreparePreview()
        }
        .onChange(of: customFeeInput) { _, _ in
            guard !canRebroadcast, !targetConfirmedWhileOpen else { return }
            if selectedPreset == .custom {
                schedulePreparePreview()
            }
        }
        .onChange(of: allowConfirmedFundingForCPFP) { _, _ in
            guard !canRebroadcast, !targetConfirmedWhileOpen else { return }
            if case .readyCPFP = loadState {
                schedulePreparePreview()
            }
        }
        .onChange(of: targetConfirmedWhileOpen) { _, confirmed in
            if confirmed {
                prepareTask?.cancel()
                prepareTask = nil
                isCustomFeeFocused = false
            }
        }
        .onDisappear {
            prepareTask?.cancel()
            prepareTask = nil
            if broadcastPhase != .broadcasting {
                broadcastTask?.cancel()
                broadcastTask = nil
            }
        }
    }

    // MARK: - Main Content

    private var mainContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                if network.isTestNetwork {
                    TestNetworkBanner(network: network)
                        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                }

                if walletStore.travelLockLoadFailed {
                    TravelLockNoticeCallout(
                        tone: .danger,
                        title: "Travel Lock Verification Failed",
                        badge: "Blocked",
                        message: "Travel Lock could not be verified. Signing and acceleration are paused until your device is unlocked."
                    )
                } else if isCPFPBlockedByTravelLock {
                    TravelLockNoticeCallout(
                        tone: .locked,
                        title: "CPFP Blocked by Travel Lock",
                        badge: "Blocked",
                        message: "CPFP acceleration is unavailable while Travel Lock is active to protect your confirmed coins."
                    )
                } else if let policy = walletStore.travelLockPolicy {
                    TravelLockNoticeCallout(
                        tone: .locked,
                        title: "Travel Lock Fee Cap",
                        badge: "\u{2264} \(policy.maxFeeRateSatPerVB) sat/vB",
                        message: "Max \(policy.maxFeePercentOfOutput)% of output above \(BitcoinAmount(satoshis: policy.absoluteFeeFloorSatoshis).formattedSats)."
                    )
                }

                if targetConfirmedWhileOpen {
                    confirmedWhileOpenCard
                } else {
                    switch loadState {
                    case .loading:
                        loadingCard

                    case .failed(let message):
                        failureCard(message: message)

                    case .readyRBF(let context):
                        if case .attemptCancel = mode {
                            cancelWarningCallout
                        }
                        rbfOriginalSummaryCard(context: context)
                        feeRateSelectorCard(title: "New Fee Rate", presets: presetRates)
                            .disabled(areFeeControlsLocked)
                            .opacity(canRebroadcast ? 0.65 : 1)
                        if case .bumpFee = mode {
                            bumpFeePreviewCard(context: context)
                        } else {
                            cancelPreviewCard(context: context)
                        }
                        calloutsSection

                    case .readyCPFP(let context):
                        cpfpParentSummaryCard(context: context)
                        feeRateSelectorCard(title: "Target Package Rate", presets: presetRates)
                            .disabled(areFeeControlsLocked)
                            .opacity(canRebroadcast ? 0.65 : 1)
                        if context.confirmedAvailableSatoshis > 0 {
                            cpfpFundingToggleCard(context: context)
                                .disabled(areFeeControlsLocked)
                                .opacity(canRebroadcast ? 0.65 : 1)
                        }
                        cpfpPreviewCard(context: context)
                        calloutsSection
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: WalletContentWidth.narrow)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .keyboardDismissible {
            isCustomFeeFocused = false
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .safeAreaInset(edge: .bottom) {
            if targetConfirmedWhileOpen {
                WalletStickyFooterBar {
                    Button("Done") {
                        dismiss()
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                }
            } else if case .readyRBF = loadState {
                bottomActionBar
            } else if case .readyCPFP = loadState {
                bottomActionBar
            }
        }
    }

    private var confirmedWhileOpenCard: some View {
        calloutBox(
            icon: "checkmark.circle.fill",
            tint: WalletTheme.emerald,
            background: WalletTheme.emerald.opacity(colorScheme == .dark ? 0.16 : 0.10),
            title: "Already confirmed",
            message: "This transaction was mined into a block while you were reviewing fees. No replacement or acceleration is needed."
        )
    }

    private var loadingCard: some View {
        WalletGroupedCard {
            HStack(spacing: 14) {
                ProgressView()
                VStack(alignment: .leading, spacing: 4) {
                    Text(mode.isCPFPMode
                         ? "Checking incoming transaction fee\u{2026}"
                         : "Loading transaction details\u{2026}")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(mode.isCPFPMode
                         ? "Verifying the parent fee over your active connection so CPFP package math is exact."
                         : "Inspecting inputs and BIP-125 fee requirements.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func failureCard(message: String) -> some View {
        WalletGroupedCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    Task { await loadInitialContext() }
                } label: {
                    Text("Retry")
                }
                .buttonStyle(WalletSecondaryButtonStyle(height: 46))
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cancelWarningCallout: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Best-effort only")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                Text("Replaces this payment with a send back to your own wallet. If a miner confirms the original first, the original payment still goes through.")
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WalletTheme.bitcoinAmber.opacity(colorScheme == .dark ? 0.14 : 0.10))
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.calloutCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.calloutCornerRadius, style: .continuous)
                .strokeBorder(WalletTheme.bitcoinAmber.opacity(0.38), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private func rbfOriginalSummaryCard(context: RBFTransactionContext) -> some View {
        let minRate = mode.isCancelMode
            ? context.minimumCancelFeeRateSatPerVb
            : context.minimumBumpFeeRateSatPerVb
        let minFee = mode.isCancelMode
            ? context.minimumCancelTotalFeeSatoshis
            : context.minimumBumpTotalFeeSatoshis

        return WalletGroupedCard {
            VStack(spacing: 0) {
                WalletReceiptRow(title: "Current fee") {
                    Text("\(context.originalFeeRateSatPerVb) sat/vB (\(BitcoinAmount(satoshis: context.originalFeeSatoshis).formattedSats))")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.trailing)
                }
                WalletReceiptDivider()
                WalletReceiptRow(title: mode.isCancelMode ? "Minimum cancel fee" : "Minimum bump") {
                    Text("\(minRate) sat/vB (\(BitcoinAmount(satoshis: minFee).formattedSats))")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(accentTextColor)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    private func cpfpParentSummaryCard(context: CPFPTransactionContext) -> some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                WalletReceiptRow(title: "Parent tx") {
                    Text("\(context.parentFeeInfo.feeRateSatPerVb) sat/vB (\(context.parentFeeInfo.vsize) vB)")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                }
                WalletReceiptDivider()
                WalletReceiptRow(title: "Unconfirmed amount") {
                    Text(formatAmount(BitcoinAmount(satoshis: context.unconfirmedTotalSatoshis)))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    private func cpfpFundingToggleCard(context: CPFPTransactionContext) -> some View {
        WalletGroupedCard {
            Toggle(isOn: $allowConfirmedFundingForCPFP) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use confirmed coins if needed")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("Adds confirmed UTXOs if the unconfirmed amount alone can't cover the acceleration fee. All outputs still return to your wallet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(activeAccent)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
    }

    private func feeRateSelectorCard(
        title: String,
        presets: (economy: UInt64, normal: UInt64, fast: UInt64)
    ) -> some View {
        WalletGroupedCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if !walletStore.feeSuggestions.isLiveEstimate {
                        Text("Default estimates")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 8) {
                        feePresetPill(label: "Slow", rate: presets.economy, preset: .economy)
                        feePresetPill(label: "Standard", rate: presets.normal, preset: .normal)
                        feePresetPill(label: "Fast", rate: presets.fast, preset: .fast)
                    }
                } else {
                    HStack(spacing: 8) {
                        feePresetPill(label: "Slow", rate: presets.economy, preset: .economy)
                        feePresetPill(label: "Standard", rate: presets.normal, preset: .normal)
                        feePresetPill(label: "Fast", rate: presets.fast, preset: .fast)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("Custom")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        WalletInputContainer(
                            isFocused: isCustomFeeFocused || selectedPreset == .custom,
                            hasError: customRateValidationMessage != nil,
                            minHeight: 44,
                            horizontalPadding: 12,
                            verticalPadding: 8,
                            accentColor: activeAccent
                        ) {
                            HStack(spacing: 6) {
                                TextField(
                                    "",
                                    text: $customFeeInput,
                                    prompt: Text("\(minimumFeeRateSatPerVb)")
                                        .foregroundStyle(WalletTheme.placeholderText)
                                )
                                    .textFieldStyle(.plain)
                                    .font(.body.monospacedDigit().weight(.semibold))
                                    .focused($isCustomFeeFocused)
                                    #if os(iOS)
                                    .keyboardType(.numberPad)
                                    #endif
                                    .onChange(of: isCustomFeeFocused) { _, focused in
                                        if focused && selectedPreset != .custom {
                                            if customFeeInput.isEmpty {
                                                customFeeInput = "\(selectedFeeRateSatPerVb ?? minimumFeeRateSatPerVb)"
                                            }
                                            selectedPreset = .custom
                                        }
                                    }
                                    .accessibilityLabel("Custom fee rate in satoshis per virtual byte")
                                Text("sat/vB")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if let validation = customRateValidationMessage {
                        Text(validation)
                            .font(.footnote)
                            .foregroundStyle(WalletTheme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(16)
        }
    }

    private func feePresetPill(label: String, rate: UInt64, preset: FeePreset) -> some View {
        let isSelected = (selectedPreset == preset)
        return Button {
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
            isCustomFeeFocused = false
            selectedPreset = preset
        } label: {
            VStack(spacing: 2) {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text("\(rate) sat/vB")
                    .font(.subheadline.monospacedDigit().weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(
                isSelected
                    ? WalletTheme.onFilledAccentInk(for: activeAccent, colorScheme: colorScheme)
                    : Color.primary
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(isSelected ? activeAccent : WalletTheme.recessedBackground)
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                    .strokeBorder(isSelected ? activeAccent : WalletTheme.cardBorder, lineWidth: 1)
            )
            .walletHoverHighlight(cornerRadius: WalletTheme.insetCornerRadius)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label), \(rate) satoshis per virtual byte")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func bumpFeePreviewCard(context: RBFTransactionContext) -> some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                if let preview = preparedPreview,
                   case .rbfBumpFee(_, _, _, _, let fundedFromChange, let addedFundingCount, _) = preview.kind
                {
                    let deltaAmount = BitcoinAmount(satoshis: preview.feeDeltaSatoshis)
                    WalletReceiptRow(title: "Fee delta") {
                        Text("+\(formatFeeWithFiat(deltaAmount))")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(accentTextColor)
                            .multilineTextAlignment(.trailing)
                    }
                    WalletReceiptDivider()
                    WalletReceiptRow(title: "New network fee") {
                        Text("\(formatFeeWithFiat(preview.fee)) (\(preview.feeRateSatPerVb) sat/vB)")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.trailing)
                    }
                    WalletReceiptDivider()
                    WalletReceiptRow(title: "Funded from") {
                        let sourceLabel: String = {
                            if fundedFromChange { return "Change output" }
                            if addedFundingCount > 0 && context.hasChangeOutput {
                                return "Change + \(addedFundingCount) spare \(addedFundingCount == 1 ? "coin" : "coins")"
                            }
                            if addedFundingCount > 0 {
                                return "\(addedFundingCount) spare \(addedFundingCount == 1 ? "coin" : "coins")"
                            }
                            return "Change output"
                        }()
                        Text(sourceLabel)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.trailing)
                    }
                    WalletReceiptDivider()
                    WalletReceiptRow(title: "Recipient preserved") {
                        Text(formatAmount(preview.amount))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    WalletReceiptDivider()
                    WalletReceiptRow(title: "Broadcast via") {
                        BroadcastRouteBadge(route: currentRoute)
                    }
                } else {
                    previewPendingRow
                }
            }
        }
    }

    private func cancelPreviewCard(context: RBFTransactionContext) -> some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                WalletReceiptRow(title: "Original send") {
                    Text(formatAmount(BitcoinAmount(satoshis: context.originalExternalTotalSatoshis)))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                }
                WalletReceiptDivider()
                if let preview = preparedPreview {
                    WalletReceiptRow(title: "Cancel fee") {
                        Text("\(formatFeeWithFiat(preview.fee)) (\(preview.feeRateSatPerVb) sat/vB)")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(accentTextColor)
                            .multilineTextAlignment(.trailing)
                    }
                    WalletReceiptDivider()
                    WalletReceiptRow(title: "Returned to wallet") {
                        Text(formatAmount(preview.amount))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(WalletTheme.emerald)
                    }
                    WalletReceiptDivider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Fresh receive address")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        WalletAddressWell(
                            address: preview.destinationAddress,
                            centered: false,
                            fontSize: 15,
                            accentColor: activeAccent,
                            accessibilityPrefix: "Fresh receive address"
                        )
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    WalletReceiptDivider()
                    WalletReceiptRow(title: "Broadcast via") {
                        BroadcastRouteBadge(route: currentRoute)
                    }
                } else {
                    previewPendingRow
                }
            }
        }
    }

    private func cpfpPreviewCard(context: CPFPTransactionContext) -> some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                if let preview = preparedPreview,
                   case .cpfpAccelerate(_, _, _, _, _, let effectiveRate, let addedConfirmed) = preview.kind
                {
                    WalletReceiptRow(title: "Child tx fee") {
                        Text("\(formatFeeWithFiat(preview.fee)) (~\(preview.feeRateSatPerVb) sat/vB)")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(accentTextColor)
                            .multilineTextAlignment(.trailing)
                    }
                    WalletReceiptDivider()
                    WalletReceiptRow(title: "Effective rate") {
                        Text("\(effectiveRate) sat/vB combined")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(WalletTheme.emerald)
                    }
                    if addedConfirmed > 0 {
                        WalletReceiptDivider()
                        WalletReceiptRow(title: "Funding inputs") {
                            Text("\(context.unconfirmedOutputCount) unconfirmed + \(addedConfirmed) confirmed")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                    WalletReceiptDivider()
                    WalletReceiptRow(title: "Swept to wallet") {
                        Text(formatAmount(preview.amount))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    WalletReceiptDivider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Fresh wallet address")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        WalletAddressWell(
                            address: preview.destinationAddress,
                            centered: false,
                            fontSize: 15,
                            accentColor: activeAccent,
                            accessibilityPrefix: "Fresh wallet address"
                        )
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    WalletReceiptDivider()
                    WalletReceiptRow(title: "Broadcast via") {
                        BroadcastRouteBadge(route: currentRoute)
                    }
                } else {
                    previewPendingRow
                }
            }
        }
    }

    private var previewPendingRow: some View {
        HStack(spacing: 10) {
            if broadcastPhase == .preparing {
                ProgressView()
                    .controlSize(.small)
                Text("Calculating exact transaction fee\u{2026}")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("Select a valid fee rate to preview.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var calloutsSection: some View {
        if let feeWarning = preparedPreview?.feeWarning {
            calloutBox(
                icon: "exclamationmark.triangle.fill",
                tint: WalletTheme.amberText(for: colorScheme),
                background: WalletTheme.bitcoinAmber.opacity(colorScheme == .dark ? 0.14 : 0.10),
                title: "High network fee",
                message: feeWarning
            )
        }

        if let previewError {
            calloutBox(
                icon: "exclamationmark.circle.fill",
                tint: WalletTheme.danger,
                background: WalletTheme.danger.opacity(colorScheme == .dark ? 0.15 : 0.09),
                title: "Cannot prepare transaction",
                message: previewError
            )
        }

        if let torDetail = torBroadcastFailureDetail {
            VStack(alignment: .leading, spacing: 10) {
                calloutBox(
                    icon: "network.slash",
                    tint: WalletTheme.amberText(for: colorScheme),
                    background: WalletTheme.bitcoinAmber.opacity(colorScheme == .dark ? 0.14 : 0.10),
                    title: "Tor broadcast unavailable",
                    message: "Nothing was sent over clearnet. Retry over Tor once connected, or broadcast directly over encrypted TLS."
                )
                DisclosureGroup("Technical details", isExpanded: $showTorFailureDetails) {
                    Text(SecretRedactor.redact(torDetail))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            }
        }

        if let broadcastError {
            calloutBox(
                icon: "xmark.octagon.fill",
                tint: WalletTheme.danger,
                background: WalletTheme.danger.opacity(colorScheme == .dark ? 0.15 : 0.09),
                title: "Broadcast error",
                message: broadcastError
            )
        }
    }

    private func calloutBox(
        icon: String,
        tint: Color,
        background: Color,
        title: String,
        message: String
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.calloutCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.calloutCornerRadius, style: .continuous)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private var bottomActionBar: some View {
        WalletStickyFooterBar {
            VStack(spacing: 10) {
                if torBroadcastFailureDetail != nil {
                    Button {
                        if canRebroadcast {
                            rebroadcastSameTransaction(allowDirectFallback: false)
                        } else {
                            confirmSignAndBroadcast(allowDirectFallback: false)
                        }
                    } label: {
                        actionButtonLabel(title: "Retry over Tor")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(isSigningAndBroadcasting)

                    Button {
                        if canRebroadcast {
                            rebroadcastSameTransaction(allowDirectFallback: true)
                        } else {
                            confirmSignAndBroadcast(allowDirectFallback: true)
                        }
                    } label: {
                        Text("Broadcast Directly (TLS)")
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: 48))
                    .disabled(isSigningAndBroadcasting)
                } else if canRebroadcast {
                    Button {
                        rebroadcastSameTransaction(allowDirectFallback: false)
                    } label: {
                        actionButtonLabel(title: "Retry Broadcast")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(isSigningAndBroadcasting)
                } else {
                    Button {
                        if preparedPreview?.feeWarning != nil {
                            confirmHighFee = true
                        } else {
                            confirmSignAndBroadcast(allowDirectFallback: false)
                        }
                    } label: {
                        actionButtonLabel(title: mode.primaryButtonTitle)
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(!canSubmit)
                }
            }
        }
    }

    @ViewBuilder
    private func actionButtonLabel(title: String) -> some View {
        if isSigningAndBroadcasting {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .tint(activeAccent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white)
                Text(liveBroadcastPhaseText)
            }
        } else {
            Text(title)
        }
    }

    // MARK: - Formatting Helpers

    private func formatAmount(_ amount: BitcoinAmount) -> String {
        preferSatsDisplay ? amount.formattedSats : amount.cleanBTCDisplay
    }

    private func formatFeeWithFiat(_ amount: BitcoinAmount) -> String {
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: amount, approximate: true) {
            return "\(amount.formattedSats) (\(fiat))"
        }
        return amount.formattedSats
    }

    // MARK: - Data Loading & Preparation

    private func loadInitialContext() async {
        loadState = .loading
        preparedPreview = nil
        previewError = nil
        broadcastError = nil
        torBroadcastFailureDetail = nil

        do {
            switch mode {
            case .bumpFee(let tx), .attemptCancel(let tx):
                let ctx = try await walletStore.inspectRBFContext(txid: tx.txid)
                loadState = .readyRBF(ctx)
                schedulePreparePreview()

            case .cpfpAccelerate(let tx):
                let parentFee = try await walletStore.resolveParentFeeInfo(parentTxid: tx.txid)
                let ctx = try await walletStore.inspectCPFPContext(
                    parentTxid: tx.txid,
                    parentFeeInfo: parentFee
                )
                loadState = .readyCPFP(ctx)
                schedulePreparePreview()
            }
        } catch is CancellationError {
            return
        } catch {
            loadState = .failed(UserFacingError.message(for: error))
        }
    }

    private func schedulePreparePreview() {
        prepareTask?.cancel()
        preparedPreview = nil
        previewError = nil
        broadcastError = nil
        torBroadcastFailureDetail = nil

        guard customRateValidationMessage == nil,
              let targetRate = selectedFeeRateSatPerVb
        else {
            return
        }

        let currentLoadState = loadState
        let allowConfirmed = allowConfirmedFundingForCPFP
        prepareTask = Task {
            // Brief debounce while typing custom sat/vB so we don't churn BDK on every keystroke.
            if selectedPreset == .custom {
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled else { return }
            }

            broadcastPhase = .preparing
            defer {
                if broadcastPhase == .preparing {
                    broadcastPhase = .idle
                }
            }

            do {
                let preview: PreparedAccelerationPreview
                switch (mode, currentLoadState) {
                case (.bumpFee(let tx), .readyRBF):
                    preview = try await walletStore.prepareFeeBump(
                        originalTxid: tx.txid,
                        feeRateSatPerVb: targetRate
                    )
                case (.attemptCancel(let tx), .readyRBF):
                    preview = try await walletStore.prepareCancelTransaction(
                        originalTxid: tx.txid,
                        feeRateSatPerVb: targetRate
                    )
                case (.cpfpAccelerate(let tx), .readyCPFP(let ctx)):
                    preview = try await walletStore.prepareCPFP(
                        parentTxid: tx.txid,
                        parentFeeInfo: ctx.parentFeeInfo,
                        targetPackageFeeRateSatPerVb: targetRate,
                        allowConfirmedFunding: allowConfirmed
                    )
                default:
                    return
                }
                guard !Task.isCancelled else { return }
                preparedPreview = preview
                previewError = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                preparedPreview = nil
                previewError = UserFacingError.message(for: error)
            }
        }
    }

    // MARK: - Biometric Auth, Signing & Broadcast

    private func confirmSignAndBroadcast(allowDirectFallback: Bool) {
        guard !isSigningAndBroadcasting, let preview = preparedPreview else { return }
        activeAttemptUsesDirectFallback = allowDirectFallback
        broadcastPhase = .authorizing
        broadcastError = nil

        let authNetworkSuffix = network == .mainnet ? "" : " on \(network.displayName)"
        let reason = "\(mode.authVerb) (\(preview.fee.formattedSats) fee)\(authNetworkSuffix)"

        broadcastTask?.cancel()
        broadcastTask = Task {
            defer {
                broadcastPhase = .idle
                activeAttemptUsesDirectFallback = false
                broadcastTask = nil
            }

            let auth = await appLockManager.authenticateForSend(reason: reason)
            guard !Task.isCancelled else { return }
            guard auth.ok else {
                broadcastError = auth.message ?? "Authentication failed. Nothing was broadcast."
                return
            }

            let authGeneration = appLockManager.lockGeneration
            broadcastPhase = .broadcasting

            do {
                let (txid, route) = try await walletStore.signAndBroadcastAcceleration(
                    preview: preview,
                    allowDirectFallback: allowDirectFallback,
                    canProceedBeforeSigning: { appLockManager.isAuthorizationStillValid(for: authGeneration) }
                )
                torBroadcastFailureDetail = nil
                showTorFailureDetails = false
                completedRoute = route
                broadcastTxid = txid
                canRebroadcast = false
                transactionAlreadySigned = true
            } catch is CancellationError {
                return
            } catch WalletEngineError.torBroadcastUnavailable(let detail) {
                torBroadcastFailureDetail = detail
                showTorFailureDetails = false
            } catch WalletEngineError.broadcastTorFailed(let detail) {
                torBroadcastFailureDetail = detail
                showTorFailureDetails = false
                canRebroadcast = true
                transactionAlreadySigned = true
            } catch WalletEngineError.broadcastFailed(let detail) {
                torBroadcastFailureDetail = nil
                showTorFailureDetails = false
                broadcastError = UserFacingError.message(for: WalletEngineError.broadcastFailed(detail))
                canRebroadcast = true
                transactionAlreadySigned = true
            } catch {
                torBroadcastFailureDetail = nil
                showTorFailureDetails = false
                broadcastError = UserFacingError.message(for: error)
            }
        }
    }

    private func rebroadcastSameTransaction(allowDirectFallback: Bool) {
        guard !isSigningAndBroadcasting else { return }
        activeAttemptUsesDirectFallback = allowDirectFallback
        broadcastPhase = .authorizing
        broadcastError = nil

        let authNetworkSuffix = network == .mainnet ? "" : " on \(network.displayName)"

        broadcastTask?.cancel()
        broadcastTask = Task {
            defer {
                broadcastPhase = .idle
                activeAttemptUsesDirectFallback = false
                broadcastTask = nil
            }

            let auth = await appLockManager.authenticateForSend(
                reason: "Retry broadcasting transaction\(authNetworkSuffix)",
                isRetry: true
            )
            guard !Task.isCancelled else { return }
            guard auth.ok else {
                broadcastError = auth.message ?? "Authentication failed. Nothing was resent."
                return
            }

            let authGeneration = appLockManager.lockGeneration
            broadcastPhase = .broadcasting

            do {
                let (txid, route) = try await walletStore.rebroadcastLastSignedTransaction(
                    allowDirectFallback: allowDirectFallback,
                    canProceedBeforeSigning: { appLockManager.isAuthorizationStillValid(for: authGeneration) }
                )
                torBroadcastFailureDetail = nil
                showTorFailureDetails = false
                completedRoute = route
                broadcastTxid = txid
                canRebroadcast = false
                transactionAlreadySigned = true
            } catch is CancellationError {
                return
            } catch WalletEngineError.torBroadcastUnavailable(let detail) {
                torBroadcastFailureDetail = detail
                showTorFailureDetails = false
                canRebroadcast = true
            } catch WalletEngineError.broadcastTorFailed(let detail) {
                torBroadcastFailureDetail = detail
                showTorFailureDetails = false
                canRebroadcast = true
            } catch {
                torBroadcastFailureDetail = nil
                showTorFailureDetails = false
                broadcastError = UserFacingError.message(for: error)
                if case WalletEngineError.noPendingSignedPayment = error {
                    canRebroadcast = false
                } else {
                    canRebroadcast = transactionAlreadySigned
                }
            }
        }
    }
}

// MARK: - Broadcast Receipt Subview

private struct AccelerationSuccessView: View {
    let mode: TransactionAccelerationSheetMode
    let network: AppNetwork
    let txid: String
    let preview: PreparedAccelerationPreview?
    let route: BroadcastRoute
    let onDone: () -> Void

    @EnvironmentObject private var walletStore: WalletStore

    private var headline: String {
        switch mode {
        case .bumpFee: return "Fee Bump Broadcast"
        case .attemptCancel: return "Cancel Broadcast"
        case .cpfpAccelerate: return "Acceleration Broadcast"
        }
    }

    private var subtitle: String {
        switch mode {
        case .bumpFee:
            return "Your higher-fee replacement has been broadcast to the Bitcoin network."
        case .attemptCancel:
            return "Your replacement back to your own wallet has been broadcast. Remember that cancellation is best-effort until mined."
        case .cpfpAccelerate:
            return "Your child transaction has been broadcast to incentivize miners to confirm both transactions together."
        }
    }

    private var badgeRoute: BroadcastRouteBadge.Route {
        switch route {
        case .tor: return .tor
        case .directTLS: return .directTLS
        case .localNode: return .localNode
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(WalletTheme.emerald.opacity(0.16))
                            .frame(width: 64, height: 64)
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(WalletTheme.emerald)
                    }
                    .accessibilityHidden(true)

                    Text(headline)
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)

                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 12)

                WalletGroupedCard {
                    VStack(spacing: 0) {
                        if let preview {
                            WalletReceiptRow(title: "Network fee") {
                                let feeText: String = {
                                    if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: preview.fee, approximate: true) {
                                        return "\(preview.fee.formattedSats) (\(fiat)) \u{00B7} \(preview.feeRateSatPerVb) sat/vB"
                                    }
                                    return "\(preview.fee.formattedSats) (\(preview.feeRateSatPerVb) sat/vB)"
                                }()
                                Text(feeText)
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.trailing)
                            }
                            WalletReceiptDivider()
                        }

                        WalletReceiptRow(title: "Broadcast via") {
                            BroadcastRouteBadge(route: badgeRoute)
                        }

                        WalletReceiptDivider()

                        VStack(alignment: .leading, spacing: 6) {
                            Text("New Transaction ID")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(txid)
                                .font(.callout.monospaced())
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(
                                    WalletAccessibility.spelledOutIdentifier(
                                        prefix: "New Transaction ID",
                                        identifier: txid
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
                                value: txid,
                                copyKind: .publicText,
                                style: .secondary(height: 48)
                            )

                            ExplorerLinkButton(
                                txid: txid,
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
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            .frame(maxWidth: WalletContentWidth.narrow)
            .frame(maxWidth: .infinity)
        }
        .background {
            BreakerCanvasBackground(accent: WalletTheme.emerald)
        }
        .safeAreaInset(edge: .bottom) {
            WalletStickyFooterBar {
                Button("Done", action: onDone)
                    .buttonStyle(WalletPrimaryButtonStyle(accent: WalletTheme.accentColor(for: network)))
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
