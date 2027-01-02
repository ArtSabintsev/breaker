import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

private enum SendReviewAction {
    case toggleUnit
    case copyInputOutpoint(PreparedSendInput)
    case confirmSignAndBroadcast(allowDirectFallback: Bool)
    case rebroadcastSamePayment(allowDirectFallback: Bool)
    case triggerSendFlow
    case closeAndRefreshAfterSigned
    case cancelSheet
    case confirmCloseAfterFailedBroadcast
    case onDisappearCleanup
}

struct SendReviewView: View {
    private enum BroadcastPhase: Equatable {
        case idle
        case authorizing
        case broadcasting
    }

    let preview: PreparedSendPreview
    var paymentRequestLabel: String? = nil
    var paymentRequestMessage: String? = nil
    /// Called immediately when broadcast succeeds (before the user dismisses the receipt) so
    /// parent draft state can mark the preview consumed regardless of dismissal path.
    var onBroadcastSucceeded: () -> Void = {}
    /// Called when the user closes the sheet after a successful send.
    let onFinished: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var displayUnit: BitcoinAmount.Unit
    @State private var broadcastPhase: BroadcastPhase = .idle
    @State private var activeAttemptUsesDirectFallback = false
    @State private var errorMessage: String?
    @State private var torBroadcastFailureDetail: String?
    @State private var showTorFailureDetails = false
    @State private var broadcastTxid: String?
    @State private var completedRoute: BroadcastRoute?
    @State private var broadcastTask: Task<Void, Never>?
    @State private var confirmHighFee = false
    @State private var confirmUntrustedSpend = false
    @State private var showInputsDetail: Bool
    @State private var copiedOutpointID: String?
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var canRebroadcast = false
    @State private var paymentAlreadySigned = false
    @State private var confirmLeaveAfterFailedBroadcast = false

    init(
        preview: PreparedSendPreview,
        displayUnit: BitcoinAmount.Unit = .btc,
        paymentRequestLabel: String? = nil,
        paymentRequestMessage: String? = nil,
        onBroadcastSucceeded: @escaping () -> Void = {},
        onFinished: @escaping () -> Void
    ) {
        self.preview = preview
        self.paymentRequestLabel = paymentRequestLabel
        self.paymentRequestMessage = paymentRequestMessage
        self._displayUnit = State(initialValue: displayUnit)
        self._showInputsDetail = State(
            initialValue: preview.isManualCoinSelection || preview.spendsUnconfirmedInputs
        )
        self.onBroadcastSucceeded = onBroadcastSucceeded
        self.onFinished = onFinished
    }

    private var isSigningAndBroadcasting: Bool {
        broadcastPhase != .idle
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: preview.network)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: preview.network, colorScheme: colorScheme)
    }

    private var matchedSavedAddress: SavedAddress? {
        walletStore.savedAddress(matching: preview.recipientAddress, network: preview.network)
    }

    private var authNetworkSuffix: String {
        preview.network == .mainnet ? "" : " on \(preview.network.displayName)"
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

    private var primaryButtonInk: Color {
        activeAccent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white
    }

    private var liveBroadcastPhaseText: String {
        switch broadcastPhase {
        case .idle:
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

    private func primaryNumeric(for amount: BitcoinAmount) -> String {
        displayUnit == .sats ? BitcoinAmount.groupDigits(amount.satoshis) : amount.btcDecimalString()
    }

    private var primaryUnitLabel: String {
        displayUnit == .sats ? "sats" : "BTC"
    }

    private func primaryDisplay(for amount: BitcoinAmount) -> String {
        displayUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
    }

    private func feeOrDustDisplay(for amount: BitcoinAmount) -> String {
        if amount.satoshis < 100_000 {
            return amount.formattedSats
        }
        return primaryDisplay(for: amount)
    }

    private var untrustedUnconfirmedInputAmount: BitcoinAmount {
        var total: UInt64 = 0
        for input in preview.selectedInputs where input.isUntrustedPending {
            let (sum, overflow) = total.addingReportingOverflow(input.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return BitcoinAmount(satoshis: total)
    }

    private var trustedPendingInputAmount: BitcoinAmount {
        var total: UInt64 = 0
        for input in preview.selectedInputs where input.isTrustedPending {
            let (sum, overflow) = total.addingReportingOverflow(input.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return BitcoinAmount(satoshis: total)
    }

    private func secondaryDisplay(for amount: BitcoinAmount) -> String {
        let counterpart = displayUnit == .sats ? amount.cleanBTCDisplay : amount.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: amount, approximate: true) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    private var stalePriceQuoteRelative: String? {
        guard let quote = walletStore.activeFiatPriceQuote else { return nil }
        let age = Date().timeIntervalSince(quote.fetchedAt)
        guard age >= 15 * 60 else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: quote.fetchedAt, relativeTo: Date())
    }

    var body: some View {
        NavigationStack {
            Group {
                if let broadcastTxid {
                    let route = completedRoute ?? .directTLS
                    SendSuccessView(
                        txid: broadcastTxid,
                        amount: preview.amount,
                        network: preview.network,
                        recipientAddress: preview.recipientAddress,
                        fee: preview.fee,
                        displayUnit: displayUnit,
                        routingLabel: route.label,
                        priceQuote: walletStore.activeFiatPriceQuote,
                        paymentRequestLabel: paymentRequestLabel
                    ) {
                        onFinished()
                        dismiss()
                    }
                } else {
                    SendReviewContentView(
                        preview: preview,
                        paymentRequestMemoText: paymentRequestMemoText,
                        displayUnit: displayUnit,
                        activeAccent: activeAccent,
                        accentTextColor: accentTextColor,
                        primaryButtonInk: primaryButtonInk,
                        currentRoute: currentRoute,
                        liveBroadcastPhaseText: liveBroadcastPhaseText,
                        isSigningAndBroadcasting: isSigningAndBroadcasting,
                        activeAttemptUsesDirectFallback: activeAttemptUsesDirectFallback,
                        canRebroadcast: canRebroadcast,
                        paymentAlreadySigned: paymentAlreadySigned,
                        torBroadcastFailureDetail: torBroadcastFailureDetail,
                        errorMessage: errorMessage,
                        stalePriceQuoteRelative: stalePriceQuoteRelative,
                        untrustedUnconfirmedInputAmount: untrustedUnconfirmedInputAmount,
                        trustedPendingInputAmount: trustedPendingInputAmount,
                        copiedOutpointID: copiedOutpointID,
                        showInputsDetail: $showInputsDetail,
                        showTorFailureDetails: $showTorFailureDetails,
                        onAction: handleAction
                    )
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .modifier(SendReviewDialogsModifier(
            isDismissDisabled: isSigningAndBroadcasting || broadcastTxid != nil || canRebroadcast,
            feeWarning: preview.feeWarning,
            untrustedDialogMessage: untrustedConfirmationDialogMessage,
            confirmHighFee: $confirmHighFee,
            confirmUntrustedSpend: $confirmUntrustedSpend,
            confirmLeaveAfterFailedBroadcast: $confirmLeaveAfterFailedBroadcast,
            onAction: handleAction
        ))
    }

    private func handleAction(_ action: SendReviewAction) {
        switch action {
        case .toggleUnit:
            withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
                displayUnit = (displayUnit == .sats) ? .btc : .sats
            }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        case .copyInputOutpoint(let input):
            copyInputOutpoint(input)
        case .confirmSignAndBroadcast(let allowDirectFallback):
            confirmSignAndBroadcast(allowDirectFallback: allowDirectFallback)
        case .rebroadcastSamePayment(let allowDirectFallback):
            rebroadcastSamePayment(allowDirectFallback: allowDirectFallback)
        case .triggerSendFlow:
            if preview.spendsUntrustedUnconfirmedInputs {
                confirmUntrustedSpend = true
            } else if preview.feeWarning != nil {
                confirmHighFee = true
            } else {
                confirmSignAndBroadcast()
            }
        case .closeAndRefreshAfterSigned:
            Task {
                await walletStore.syncWallet(fullScan: false, trigger: .postBroadcast)
            }
            dismiss()
        case .cancelSheet:
            if canRebroadcast {
                confirmLeaveAfterFailedBroadcast = true
            } else {
                dismiss()
            }
        case .confirmCloseAfterFailedBroadcast:
            Task {
                await walletStore.syncWallet(fullScan: false, trigger: .postBroadcast)
            }
            dismiss()
        case .onDisappearCleanup:
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
            // Never cancel an in-flight irreversible broadcast on view teardown (e.g. iPad Split View
            // resize); only cancel while still awaiting pre-broadcast authorization.
            if broadcastPhase != .broadcasting {
                broadcastTask?.cancel()
                broadcastTask = nil
            }
        }
    }

    private var untrustedConfirmationDialogMessage: String {
        let base: String
        if preview.spendsTrustedPendingInputs && trustedPendingInputAmount.satoshis > 0 {
            base = "This payment spends \(primaryDisplay(for: untrustedUnconfirmedInputAmount)) in unconfirmed incoming coins (plus \(primaryDisplay(for: trustedPendingInputAmount)) in unconfirmed change). If the sender replaces or cancels the incoming payment before it confirms, this transaction may fail."
        } else {
            base = "This payment spends an unconfirmed incoming coin (\(primaryDisplay(for: untrustedUnconfirmedInputAmount))). If the sender replaces or cancels it before it confirms, this payment may fail."
        }
        if let feeWarning = preview.feeWarning {
            return "\(base)\n\n\(feeWarning)"
        }
        return base
    }

    private func copyInputOutpoint(_ input: PreparedSendInput) {
        ClipboardManager.shared.copy(input.outpoint.id, isSensitive: false)
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        copiedOutpointID = input.id
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            copiedOutpointID = nil
        }
    }

    private var paymentRequestMemoText: String? {
        let parts = [paymentRequestLabel, paymentRequestMessage]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    // MARK: - Signing & Broadcasting

    private func confirmSignAndBroadcast(allowDirectFallback: Bool = false) {
        guard !isSigningAndBroadcasting else { return }
        activeAttemptUsesDirectFallback = allowDirectFallback
        broadcastPhase = .authorizing
        errorMessage = nil

        broadcastTask?.cancel()
        broadcastTask = Task {
            defer {
                broadcastPhase = .idle
                activeAttemptUsesDirectFallback = false
                broadcastTask = nil
            }

            let auth = await appLockManager.authenticateForSend(
                reason: "Send \(primaryDisplay(for: preview.amount))\(authNetworkSuffix)"
            )
            guard !Task.isCancelled else { return }
            guard auth.ok else {
                errorMessage = auth.message ?? "Authentication failed. Nothing was sent."
                return
            }

            let authGeneration = appLockManager.lockGeneration
            broadcastPhase = .broadcasting

            do {
                let (txid, route) = try await walletStore.signAndBroadcast(
                    preview: preview,
                    allowDirectFallback: allowDirectFallback,
                    canProceedBeforeSigning: { appLockManager.isAuthorizationStillValid(for: authGeneration) }
                )
                torBroadcastFailureDetail = nil
                showTorFailureDetails = false
                completedRoute = route
                broadcastTxid = txid
                canRebroadcast = false
                paymentAlreadySigned = true
                onBroadcastSucceeded()
            } catch is CancellationError {
                return
            } catch WalletEngineError.torBroadcastUnavailable(let detail) {
                torBroadcastFailureDetail = detail
                showTorFailureDetails = false
            } catch WalletEngineError.broadcastTorFailed(let detail) {
                torBroadcastFailureDetail = detail
                showTorFailureDetails = false
                canRebroadcast = true
                paymentAlreadySigned = true
            } catch WalletEngineError.broadcastFailed(let detail) {
                torBroadcastFailureDetail = nil
                showTorFailureDetails = false
                errorMessage = UserFacingError.message(for: WalletEngineError.broadcastFailed(detail))
                canRebroadcast = true
                paymentAlreadySigned = true
            } catch {
                torBroadcastFailureDetail = nil
                showTorFailureDetails = false
                errorMessage = UserFacingError.message(for: error)
            }
        }
    }

    private func rebroadcastSamePayment(allowDirectFallback: Bool = false) {
        guard !isSigningAndBroadcasting else { return }
        activeAttemptUsesDirectFallback = allowDirectFallback
        broadcastPhase = .authorizing
        errorMessage = nil

        broadcastTask?.cancel()
        broadcastTask = Task {
            defer {
                broadcastPhase = .idle
                activeAttemptUsesDirectFallback = false
                broadcastTask = nil
            }

            let auth = await appLockManager.authenticateForSend(
                reason: "Retry sending \(primaryDisplay(for: preview.amount))\(authNetworkSuffix)",
                isRetry: true
            )
            guard !Task.isCancelled else { return }
            guard auth.ok else {
                errorMessage = auth.message ?? "Authentication failed. Nothing was resent."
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
                paymentAlreadySigned = true
                onBroadcastSucceeded()
            } catch is CancellationError {
                return
            } catch WalletEngineError.torBroadcastUnavailable(let detail) {
                torBroadcastFailureDetail = detail
                showTorFailureDetails = false
                canRebroadcast = true
                paymentAlreadySigned = true
            } catch WalletEngineError.broadcastTorFailed(let detail) {
                torBroadcastFailureDetail = detail
                showTorFailureDetails = false
                canRebroadcast = true
                paymentAlreadySigned = true
            } catch {
                torBroadcastFailureDetail = nil
                showTorFailureDetails = false
                errorMessage = UserFacingError.message(for: error)
                // Keep retry available for transient/unknown transport errors or if authorization
                // was interrupted while waiting for Tor; only clear it when the signed transaction
                // is genuinely gone or the wallet session itself was invalidated.
                switch error {
                case WalletEngineError.noPendingSignedPayment:
                    canRebroadcast = false
                    paymentAlreadySigned = true
                case WalletEngineError.staleSession:
                    let authInterruptedOnly = !appLockManager.isAuthorizationStillValid(for: authGeneration)
                        && walletStore.hasWallet
                        && !walletStore.isWipingWallet
                    canRebroadcast = authInterruptedOnly
                    paymentAlreadySigned = true
                default:
                    canRebroadcast = true
                    paymentAlreadySigned = true
                }
            }
        }
    }
}

private struct SendReviewSheetSizingModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            content.presentationSizing(SendReviewPresentationSizing())
        } else {
            content.walletSheetSizing(.form)
        }
        #else
        content.walletSheetSizing(.form)
        #endif
    }
}

// MARK: - Extracted SendReviewView Subviews & Modifiers

private struct SendReviewDialogsModifier: ViewModifier {
    let isDismissDisabled: Bool
    let feeWarning: String?
    let untrustedDialogMessage: String
    @Binding var confirmHighFee: Bool
    @Binding var confirmUntrustedSpend: Bool
    @Binding var confirmLeaveAfterFailedBroadcast: Bool
    let onAction: (SendReviewAction) -> Void

    func body(content: Content) -> some View {
        content
            .interactiveDismissDisabled(isDismissDisabled)
            .confirmationDialog(
                "This fee is unusually high",
                isPresented: $confirmHighFee,
                titleVisibility: .visible
            ) {
                Button("Send Anyway", role: .destructive) {
                    onAction(.confirmSignAndBroadcast(allowDirectFallback: false))
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(feeWarning ?? "Check the fee before sending.")
            }
            .confirmationDialog(
                feeWarning != nil
                    ? "Confirm unconfirmed coin & high fee"
                    : "Spend unconfirmed incoming coin?",
                isPresented: $confirmUntrustedSpend,
                titleVisibility: .visible
            ) {
                Button("Send Anyway", role: .destructive) {
                    onAction(.confirmSignAndBroadcast(allowDirectFallback: false))
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(untrustedDialogMessage)
            }
            .alert("Close this payment?", isPresented: $confirmLeaveAfterFailedBroadcast) {
                Button("Stay", role: .cancel) {}
                Button("Close", role: .destructive) {
                    onAction(.confirmCloseAfterFailedBroadcast)
                }
            } message: {
                Text("Closing this screen discards the retry option. Breaker will refresh your wallet to check if it went through.")
            }
            .onDisappear {
                onAction(.onDisappearCleanup)
            }
            .modifier(SendReviewSheetSizingModifier())
    }
}

private struct SendReviewContentView: View {
    let preview: PreparedSendPreview
    let paymentRequestMemoText: String?
    let displayUnit: BitcoinAmount.Unit
    let activeAccent: Color
    let accentTextColor: Color
    let primaryButtonInk: Color
    let currentRoute: BroadcastRouteBadge.Route
    let liveBroadcastPhaseText: String
    let isSigningAndBroadcasting: Bool
    let activeAttemptUsesDirectFallback: Bool
    let canRebroadcast: Bool
    let paymentAlreadySigned: Bool
    let torBroadcastFailureDetail: String?
    let errorMessage: String?
    let stalePriceQuoteRelative: String?
    let untrustedUnconfirmedInputAmount: BitcoinAmount
    let trustedPendingInputAmount: BitcoinAmount
    let copiedOutpointID: String?
    @Binding var showInputsDetail: Bool
    @Binding var showTorFailureDetails: Bool
    let onAction: (SendReviewAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if preview.network.isTestNetwork {
                    TestNetworkBanner(network: preview.network)
                        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                }

                if walletStore.isTravelLockActive {
                    TravelLockNoticeCallout(
                        tone: walletStore.travelLockLoadFailed ? .danger : .locked,
                        title: walletStore.travelLockLoadFailed ? "Travel Lock Verification Failed" : "Travel Lock",
                        badge: walletStore.travelLockLoadFailed ? "Blocked" : "Verified",
                        message: walletStore.travelLockLoadFailed
                            ? "Travel Lock could not be verified. Signing is paused."
                            : "Recipient and fee limit are verified against your Travel Lock settings before and after signing."
                    )
                }

                WizardStepBar(
                    steps: ["Recipient", "Amount", "Review"],
                    currentIndex: 2,
                    accent: activeAccent
                )
                .padding(.top, 2)

                SendReviewHeroHeader(
                    preview: preview,
                    displayUnit: displayUnit,
                    accentTextColor: accentTextColor,
                    stalePriceQuoteRelative: stalePriceQuoteRelative,
                    onToggleUnit: { onAction(.toggleUnit) }
                )

                SendReviewSummaryCard(
                    preview: preview,
                    paymentRequestMemoText: paymentRequestMemoText,
                    displayUnit: displayUnit,
                    activeAccent: activeAccent,
                    currentRoute: currentRoute,
                    copiedOutpointID: copiedOutpointID,
                    showInputsDetail: $showInputsDetail,
                    onCopyInputOutpoint: { onAction(.copyInputOutpoint($0)) }
                )

                SendReviewCalloutsView(
                    preview: preview,
                    displayUnit: displayUnit,
                    canRebroadcast: canRebroadcast,
                    untrustedUnconfirmedInputAmount: untrustedUnconfirmedInputAmount,
                    trustedPendingInputAmount: trustedPendingInputAmount,
                    torBroadcastFailureDetail: torBroadcastFailureDetail,
                    errorMessage: errorMessage,
                    showTorFailureDetails: $showTorFailureDetails
                )
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 20)
            .frame(maxWidth: WalletContentWidth.narrow)
            .frame(maxWidth: .infinity)
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .safeAreaInset(edge: .bottom) {
            SendReviewBottomActionBar(
                preview: preview,
                displayUnit: displayUnit,
                activeAccent: activeAccent,
                primaryButtonInk: primaryButtonInk,
                liveBroadcastPhaseText: liveBroadcastPhaseText,
                isSigningAndBroadcasting: isSigningAndBroadcasting,
                activeAttemptUsesDirectFallback: activeAttemptUsesDirectFallback,
                canRebroadcast: canRebroadcast,
                paymentAlreadySigned: paymentAlreadySigned,
                hasTorBroadcastFailure: torBroadcastFailureDetail != nil,
                onAction: onAction
            )
        }
        .navigationTitle("Review Payment")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    onAction(.cancelSheet)
                }
                .foregroundStyle(accentTextColor)
                .keyboardShortcut(.cancelAction)
                .disabled(isSigningAndBroadcasting)
            }
        }
    }
}

private struct SendReviewHeroHeader: View {
    let preview: PreparedSendPreview
    let displayUnit: BitcoinAmount.Unit
    let accentTextColor: Color
    let stalePriceQuoteRelative: String?
    let onToggleUnit: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var primaryNumeric: String {
        displayUnit == .sats ? BitcoinAmount.groupDigits(preview.amount.satoshis) : preview.amount.btcDecimalString()
    }

    private var secondaryDisplay: String {
        let counterpart = displayUnit == .sats ? preview.amount.cleanBTCDisplay : preview.amount.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: preview.amount, approximate: true) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    var body: some View {
        Button(action: onToggleUnit) {
            VStack(spacing: 3) {
                Text("Sending")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)

                ScaledBitcoinHeroAmount(
                    signPrefix: "",
                    numericText: primaryNumeric,
                    unitLabel: displayUnit == .sats ? "sats" : "BTC",
                    baseSize: 38,
                    minSize: 26,
                    alignment: .center
                )

                Group {
                    if let staleRelative = stalePriceQuoteRelative,
                       walletStore.activeFiatPriceQuote != nil
                    {
                        (
                            Text(secondaryDisplay)
                            + Text(" \u{00B7} \(staleRelative)")
                                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        )
                    } else {
                        Text(secondaryDisplay)
                    }
                }
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.80)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(
                    reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
                    value: displayUnit
                )

                if preview.isDrainMax {
                    Text(
                        preview.isManualCoinSelection
                            ? "Selected coins minus network fee"
                            : (walletStore.balance.hasPending
                                ? "Full confirmed balance minus network fee"
                                : "Full balance minus network fee")
                    )
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(accentTextColor)
                    .padding(.top, 2)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Tap to switch between BTC and sats")
    }
}

private struct SendReviewSummaryCard: View {
    let preview: PreparedSendPreview
    let paymentRequestMemoText: String?
    let displayUnit: BitcoinAmount.Unit
    let activeAccent: Color
    let currentRoute: BroadcastRouteBadge.Route
    let copiedOutpointID: String?
    @Binding var showInputsDetail: Bool
    let onCopyInputOutpoint: (PreparedSendInput) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var totalScaleBase: CGFloat = 18

    private func primaryNumeric(for amount: BitcoinAmount) -> String {
        displayUnit == .sats ? BitcoinAmount.groupDigits(amount.satoshis) : amount.btcDecimalString()
    }

    private func primaryDisplay(for amount: BitcoinAmount) -> String {
        displayUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
    }

    private func secondaryDisplay(for amount: BitcoinAmount) -> String {
        let counterpart = displayUnit == .sats ? amount.cleanBTCDisplay : amount.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: amount, approximate: true) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    var body: some View {
        let matchedSavedAddress = walletStore.savedAddress(matching: preview.recipientAddress, network: preview.network)

        WalletGroupedCard {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        WalletSectionLabel("To")
                        Spacer(minLength: 8)
                        Text("Verify start & end")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    if let contact = matchedSavedAddress {
                        SavedAddressIdentityBanner(contact: contact, accent: activeAccent, style: .inline)
                    }

                    WalletAddressWell(
                        address: preview.recipientAddress,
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

                if preview.network.isTestNetwork {
                    WalletReceiptRow(title: "Network", horizontalPadding: 16, verticalPadding: 10, alignment: .center) {
                        WalletStatusBadge(
                            preview.network.displayName,
                            tone: preview.network == .testnet4 ? .testnet : .signet,
                            size: .regular,
                            systemImage: "flask.fill"
                        )
                    }

                    WalletReceiptDivider(leadingInset: 16)
                }

                if walletStore.hasMultipleWallets {
                    WalletReceiptRow(title: "From", horizontalPadding: 16, verticalPadding: 10, alignment: .center) {
                        HStack(spacing: 6) {
                            WalletKindIcon(
                                kind: walletStore.activeWalletKind,
                                networkAccent: activeAccent,
                                variant: .inline(size: 14)
                            )
                            Text(walletStore.activeWalletName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                    }

                    WalletReceiptDivider(leadingInset: 16)
                }

                if preview.isDrainMax {
                    WalletReceiptRow(title: "Amount", horizontalPadding: 16, verticalPadding: 10, alignment: .center) {
                        Text(primaryDisplay(for: preview.amount))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .animation(
                                reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                                value: displayUnit
                            )
                    }

                    WalletReceiptDivider(leadingInset: 16)
                }

                WalletReceiptRow(title: "Network fee", horizontalPadding: 16, verticalPadding: 10, alignment: .center) {
                    let rateLabel: String = {
                        if preview.surplusToFee.satoshis > 0
                            && preview.feeRateSatPerVb > preview.requestedFeeRateSatPerVb
                        {
                            return "\(preview.feeRateSatPerVb) sat/vB (target \(preview.requestedFeeRateSatPerVb))"
                        }
                        return "\(preview.feeRateSatPerVb) sat/vB"
                    }()
                    let feeSecondary: String = {
                        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: preview.fee, approximate: true) {
                            return "\(fiat) \u{00B7} \(rateLabel)"
                        }
                        return rateLabel
                    }()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(preview.fee.formattedSats)
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                        Text(feeSecondary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    .accessibilityElement(children: .combine)
                }

                if let changeAmount = preview.changeAmount, changeAmount.satoshis > 0 {
                    WalletReceiptDivider(leadingInset: 16)

                    WalletReceiptRow(title: "Change", horizontalPadding: 16, verticalPadding: 10, alignment: .center) {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(primaryDisplay(for: changeAmount))
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                                .contentTransition(reduceMotion ? .identity : .numericText())
                                .animation(
                                    reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                                    value: displayUnit
                                )
                            Text("Returned to your wallet")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }

                if !preview.selectedInputs.isEmpty {
                    WalletReceiptDivider(leadingInset: 16)

                    SendReviewVerifiedInputsSection(
                        preview: preview,
                        displayUnit: displayUnit,
                        copiedOutpointID: copiedOutpointID,
                        showInputsDetail: $showInputsDetail,
                        onCopyInputOutpoint: onCopyInputOutpoint
                    )
                }

                if let memoText = paymentRequestMemoText {
                    WalletReceiptDivider(leadingInset: 16)

                    WalletReceiptRow(title: "Payment request", horizontalPadding: 16, verticalPadding: 10, alignment: .firstTextBaseline) {
                        Text(memoText)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                WalletReceiptDivider(leadingInset: 16)

                WalletReceiptRow(title: "Routing", horizontalPadding: 16, verticalPadding: 10, alignment: .center) {
                    BroadcastRouteBadge(route: currentRoute, style: .icon)
                }

                WalletReceiptDivider(leadingInset: 16)

                WalletReceiptRow(title: "Total", horizontalPadding: 16, verticalPadding: 11, alignment: .center) {
                    let totalNumeric = primaryNumeric(for: preview.totalDeducted)
                    let scale = min(max(totalScaleBase / 18.0, 1.0), 1.4)
                    let totalSize = SecondaryAmountTypography.rowNumericFontSize(
                        for: totalNumeric,
                        baseSize: (18 * scale).rounded(),
                        minSize: (15 * scale).rounded()
                    )
                    let totalUnitSize = max(12.5, (totalSize * 0.74).rounded())

                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(totalNumeric)
                                .font(.system(size: totalSize, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.primary)
                                .contentTransition(reduceMotion ? .identity : .numericText())
                            Text(displayUnit == .sats ? "sats" : "BTC")
                                .font(.system(size: totalUnitSize, weight: .semibold, design: .rounded))
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(primaryDisplay(for: preview.totalDeducted))

                        Text(secondaryDisplay(for: preview.totalDeducted))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                    }
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                        value: displayUnit
                    )
                }
            }
        }
    }
}

private struct SendReviewVerifiedInputsSection: View {
    let preview: PreparedSendPreview
    let displayUnit: BitcoinAmount.Unit
    let copiedOutpointID: String?
    @Binding var showInputsDetail: Bool
    let onCopyInputOutpoint: (PreparedSendInput) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func primaryDisplay(for amount: BitcoinAmount) -> String {
        displayUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    showInputsDetail.toggle()
                }
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    Text("Coins")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if preview.spendsUntrustedUnconfirmedInputs {
                            Image(systemName: "clock.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                                .accessibilityHidden(true)
                        } else if preview.spendsTrustedPendingInputs {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }

                        Text(
                            "\(preview.inputCount) \(preview.inputCount == 1 ? "coin" : "coins") \u{00B7} \(preview.isManualCoinSelection ? "Manual" : "Automatic")"
                        )
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showInputsDetail ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                #if os(iOS)
                .frame(minHeight: 44)
                #endif
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .walletHoverHighlight()
            .accessibilityLabel(
                "Coins: \(preview.inputCount) \(preview.inputCount == 1 ? "coin" : "coins"), \(preview.isManualCoinSelection ? "Manual" : "Automatic")"
            )
            .accessibilityValue(showInputsDetail ? "Expanded" : "Collapsed")
            .accessibilityHint(showInputsDetail ? "Collapses coin details" : "Expands coin details")

            if showInputsDetail {
                VStack(spacing: 0) {
                    ForEach(Array(preview.selectedInputs.enumerated()), id: \.element.id) { index, input in
                        if index > 0 {
                            Rectangle()
                                .fill(WalletTheme.cardBorder)
                                .frame(height: 1)
                                .padding(.horizontal, 12)
                        }
                        inputDetailRow(input)
                    }
                }
                .background(WalletTheme.recessedBackground)
                .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func inputDetailRow(_ input: PreparedSendInput) -> some View {
        let isCopied = copiedOutpointID == input.id
        let inputLabel: EffectiveLabel? = {
            if let liveUTXO = walletStore.utxo(for: input.outpoint) {
                return walletStore.effectiveLabel(for: liveUTXO)
            }
            if let explicit = walletStore.explicitOutputLabel(for: input.outpoint) {
                return EffectiveLabel(text: explicit, source: .explicit)
            }
            if let addrLabel = walletStore.explicitAddressLabel(forAddress: input.address) {
                return EffectiveLabel(text: addrLabel, source: .address)
            }
            if let txLabel = walletStore.explicitTransactionLabel(forTxid: input.outpoint.txid) {
                return EffectiveLabel(text: txLabel, source: .transaction)
            }
            return nil
        }()

        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 8) {
                Text(primaryDisplay(for: input.amount))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                        value: displayUnit
                    )

                Spacer(minLength: 6)

                inputStatusBadge(for: input)
            }

            if let inputLabel {
                HStack(spacing: 5) {
                    Image(systemName: "note.text")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(inputLabel.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            HStack(alignment: .center, spacing: 6) {
                if !walletStore.isImportedKeyWallet {
                    Text(input.chain == .change ? "Change" : "Receive")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(WalletTheme.cardBackground)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(WalletTheme.cardBorder, lineWidth: 0.75)
                        )
                }

                Text(input.outpoint.shortDisplay)
                    .font(.caption.monospaced().weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                WalletActionChip(
                    isCopied ? "Copied" : "Copy",
                    systemImage: isCopied ? "checkmark" : "doc.on.doc",
                    accent: isCopied ? WalletTheme.emerald : nil,
                    isActive: isCopied,
                    accessibilityLabel: "Copy outpoint \(input.outpoint.id)"
                ) {
                    onCopyInputOutpoint(input)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9.5)
    }

    @ViewBuilder
    private func inputStatusBadge(for input: PreparedSendInput) -> some View {
        switch input.confirmationStatus {
        case .confirmed(let confs, _):
            if confs >= WalletTransactionItem.finalityConfirmations {
                WalletStatusBadge("Confirmed", tone: .emerald, size: .compact, systemImage: "checkmark")
            } else {
                let progress = Double(min(confs, WalletTransactionItem.finalityConfirmations))
                    / Double(WalletTransactionItem.finalityConfirmations)
                WalletStatusBadge(
                    "\(confs)/\(WalletTransactionItem.finalityConfirmations)",
                    tone: .emerald,
                    size: .compact,
                    progress: progress
                )
            }

        case .trustedPending:
            WalletStatusBadge("Pending change", tone: .amber, size: .compact, systemImage: "arrow.uturn.backward")

        case .untrustedPending:
            WalletStatusBadge("Pending incoming", tone: .amber, size: .compact, systemImage: "clock.fill")

        case .immature:
            WalletStatusBadge("Immature", tone: .neutral, size: .compact)
        }
    }
}

private struct SendReviewCalloutsView: View {
    let preview: PreparedSendPreview
    let displayUnit: BitcoinAmount.Unit
    let canRebroadcast: Bool
    let untrustedUnconfirmedInputAmount: BitcoinAmount
    let trustedPendingInputAmount: BitcoinAmount
    let torBroadcastFailureDetail: String?
    let errorMessage: String?
    @Binding var showTorFailureDetails: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func primaryDisplay(for amount: BitcoinAmount) -> String {
        displayUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
    }

    private func feeOrDustDisplay(for amount: BitcoinAmount) -> String {
        if amount.satoshis < 100_000 {
            return amount.formattedSats
        }
        return primaryDisplay(for: amount)
    }

    var body: some View {
        if preview.spendsUntrustedUnconfirmedInputs {
            let hasTrustedToo = preview.spendsTrustedPendingInputs && trustedPendingInputAmount.satoshis > 0
            let calloutTitle = hasTrustedToo
                ? "Spending unconfirmed coins"
                : "Spending unconfirmed incoming coin"
            let calloutMessage = hasTrustedToo
                ? "This payment spends \(primaryDisplay(for: untrustedUnconfirmedInputAmount)) in unconfirmed incoming coins and \(primaryDisplay(for: trustedPendingInputAmount)) in unconfirmed change. If the sender replaces or cancels the incoming payment, this transaction may fail or wait longer to confirm."
                : "This payment spends an unconfirmed incoming transaction (\(primaryDisplay(for: untrustedUnconfirmedInputAmount))). If the sender replaces or cancels it, this payment may fail or wait longer to confirm."
            InfoCallout(
                style: .warning,
                title: calloutTitle,
                message: calloutMessage,
                systemImage: "clock.badge.exclamationmark"
            )
        } else if preview.spendsTrustedPendingInputs {
            InfoCallout(
                style: .info,
                title: "Spending unconfirmed change",
                message: "This payment spends change from your pending transaction (\(primaryDisplay(for: trustedPendingInputAmount))). It will confirm once that earlier transaction confirms.",
                systemImage: "arrow.uturn.backward"
            )
        }

        let feeWarningIncludesSurplus = preview.feeWarning?.contains("No change output") == true
        if preview.surplusToFee.satoshis > 0 && !feeWarningIncludesSurplus {
            InfoCallout(
                style: .warning,
                title: "Leftover dust added to fee",
                message: "No change output: \(feeOrDustDisplay(for: preview.surplusToFee)) remaining from your coins was added to the network fee (effective rate: \(preview.feeRateSatPerVb) sat/vB)."
            )
        }

        if let feeWarning = preview.feeWarning {
            InfoCallout(style: .warning, message: feeWarning)
        }

        if let torBroadcastFailureDetail {
            let baseMessage = canRebroadcast
                ? "Transaction is signed, but Tor could not reach the network. Nothing was sent over clearnet."
                : "Tor could not reach the network. Nothing was signed or sent over clearnet."
            let safeDetail = SecretRedactor.redact(torBroadcastFailureDetail).trimmingCharacters(in: .whitespacesAndNewlines)

            VStack(alignment: .leading, spacing: 8) {
                InfoCallout(
                    style: .warning,
                    title: "Tor Connection Unavailable",
                    message: baseMessage,
                    systemImage: "network.slash"
                )

                if !safeDetail.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                showTorFailureDetails.toggle()
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text("Details")
                                    .font(.caption.weight(.semibold))
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .rotationEffect(.degrees(showTorFailureDetails ? 90 : 0))
                                    .accessibilityHidden(true)
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            #if os(iOS)
                            .frame(minHeight: 44)
                            #endif
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(showTorFailureDetails ? "Expanded" : "Collapsed")

                        if showTorFailureDetails {
                            Text(safeDetail)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(WalletTheme.recessedBackground)
                                .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                                )
                                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }
            }
        }

        if let errorMessage {
            InfoCallout(style: .danger, message: errorMessage)
        }
    }
}

private struct SendReviewBottomActionBar: View {
    let preview: PreparedSendPreview
    let displayUnit: BitcoinAmount.Unit
    let activeAccent: Color
    let primaryButtonInk: Color
    let liveBroadcastPhaseText: String
    let isSigningAndBroadcasting: Bool
    let activeAttemptUsesDirectFallback: Bool
    let canRebroadcast: Bool
    let paymentAlreadySigned: Bool
    let hasTorBroadcastFailure: Bool
    let onAction: (SendReviewAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var primaryAmountDisplay: String {
        displayUnit == .sats ? preview.amount.formattedSats : preview.amount.cleanBTCDisplay
    }

    private func progressLabel(tint: Color? = nil) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .tint(tint ?? primaryButtonInk)
            Text(liveBroadcastPhaseText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
    }

    var body: some View {
        WalletStickyFooterBar(
            maxWidth: WalletContentWidth.narrow,
            horizontalPadding: 18,
            topPadding: 10,
            bottomPadding: 12
        ) {
            VStack(spacing: 8) {
                if hasTorBroadcastFailure {
                    Button {
                        if canRebroadcast {
                            onAction(.rebroadcastSamePayment(allowDirectFallback: false))
                        } else {
                            onAction(.confirmSignAndBroadcast(allowDirectFallback: false))
                        }
                    } label: {
                        if isSigningAndBroadcasting && !activeAttemptUsesDirectFallback {
                            progressLabel()
                        } else {
                            Label("Retry over Tor", systemImage: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(isSigningAndBroadcasting || walletStore.travelLockLoadFailed)

                    Button {
                        if canRebroadcast {
                            onAction(.rebroadcastSamePayment(allowDirectFallback: true))
                        } else {
                            onAction(.confirmSignAndBroadcast(allowDirectFallback: true))
                        }
                    } label: {
                        if isSigningAndBroadcasting && activeAttemptUsesDirectFallback {
                            progressLabel(tint: .primary)
                        } else {
                            Label("Send Directly (TLS)", systemImage: "network")
                        }
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: 46))
                    .disabled(isSigningAndBroadcasting || walletStore.travelLockLoadFailed)

                    Text("Skips Tor and exposes your IP to the server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 1)
                } else if canRebroadcast {
                    Button {
                        onAction(.rebroadcastSamePayment(allowDirectFallback: false))
                    } label: {
                        if isSigningAndBroadcasting {
                            progressLabel()
                        } else {
                            Label("Retry Broadcast", systemImage: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(isSigningAndBroadcasting)
                } else if paymentAlreadySigned {
                    Text("This payment was already signed. Close and refresh your wallet to confirm its status before sending again.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        onAction(.closeAndRefreshAfterSigned)
                    } label: {
                        Label("Close & Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                } else {
                    Label(
                        "Transactions are irreversible.",
                        systemImage: "lock.shield"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                    Button {
                        onAction(.triggerSendFlow)
                    } label: {
                        if isSigningAndBroadcasting {
                            progressLabel()
                        } else {
                            Label("Send \(primaryAmountDisplay)", systemImage: "paperplane.fill")
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .contentTransition(reduceMotion ? .identity : .numericText())
                                .animation(
                                    reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                                    value: displayUnit
                                )
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(isSigningAndBroadcasting || paymentAlreadySigned || walletStore.travelLockLoadFailed)
                }
            }
        }
    }
}

#if os(iOS)
@available(iOS 18.0, *)
private struct SendReviewPresentationSizing: PresentationSizing {
    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        ProposedViewSize(width: 560, height: 720)
    }
}
#endif
