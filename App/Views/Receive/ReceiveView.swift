import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

private enum ReceiveAction {
    case toggleShowAmountRequest
    case closeAmountRequest
    case clearRequestedAmount
    case toggleShowAddressNote
    case closeAddressNote
    case saveAddressNote(String)
    case clearAddressNote
    case toggleAmountUnit
    case dismissKeyboard
    case copyRawAddress
    case triggerCopyFeedback(isURI: Bool)
    case generateFreshAddress
    case syncUnitIfEmpty
    case resetTransientState
    case cancelCopyTaskAndDismiss
}

struct ReceiveView: View {
    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false
    @State private var viewport: WalletViewport = .compact
    @State private var isWideStageWidth: Bool = false
    @State private var isNarrowQRWidth: Bool = false
    @State private var requestedAmountInput: String = ""
    @State private var amountUnit: BitcoinAmount.Unit
    @State private var lastAmountUnit: BitcoinAmount.Unit
    @State private var showAmountRequest = false
    @State private var showAddressNote = false
    @State private var addressNoteDraft: String = ""
    @State private var addressNoteError: String?
    @State private var copiedAddress: Bool = false
    @State private var copiedURI: Bool = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @FocusState private var isAmountFieldFocused: Bool

    init() {
        let initialUnit: BitcoinAmount.Unit = UserDefaults.standard.bool(forKey: "breaker.preferSatsDisplay") ? .sats : .btc
        self._amountUnit = State(initialValue: initialUnit)
        self._lastAmountUnit = State(initialValue: initialUnit)
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var addressAccentColor: Color {
        WalletTheme.accentTextColor(for: walletStore.serverConfig.network, colorScheme: colorScheme)
    }

    private var requestedAmountResult: Result<BitcoinAmount?, BitcoinAmount.ParseError> {
        let trimmed = requestedAmountInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .success(nil) }
        do {
            return .success(try BitcoinAmount.parse(trimmed, unit: amountUnit))
        } catch let error as BitcoinAmount.ParseError {
            return .failure(error)
        } catch {
            return .failure(.invalidFormat)
        }
    }

    private var requestedAmount: BitcoinAmount? {
        if case .success(let parsed) = requestedAmountResult, let amount = parsed, amount.satoshis > 0 {
            return amount
        }
        return nil
    }

    private var isAnyCopyActive: Bool {
        copiedAddress || copiedURI
    }

    private var copyFeedbackText: String {
        guard requestedAmount != nil else {
            return "Copied \u{00B7} clears in 60s"
        }
        if copiedURI {
            return "Request copied \u{00B7} clears in 60s"
        }
        return "Address copied \u{00B7} clears in 60s"
    }

    private var requestedAmountError: String? {
        if case .failure(let error) = requestedAmountResult {
            return error.localizedDescription
        }
        return nil
    }

    private var addressHeaderTitle: String {
        if walletStore.isImportedKeyWallet {
            return "Single-Key Address"
        }
        return walletStore.serverConfig.network == .mainnet
            ? "Bitcoin Address"
            : "\(walletStore.serverConfig.network.displayName) Address"
    }

    private var showWalletContextHeader: Bool {
        walletStore.hasMultipleWallets || walletStore.isWatchOnlyWallet
    }

    private var isNewAddressDisabled: Bool {
        walletStore.isWipingWallet
            || walletStore.isSwitchingWallet
            || walletStore.isActivatingWallet
            || walletStore.isGeneratingReceiveAddress
            || walletStore.isBroadcasting
    }

    private var currentAddressNote: String? {
        guard !walletStore.receiveAddress.isEmpty else { return nil }
        return walletStore.explicitAddressLabel(forAddress: walletStore.receiveAddress)
    }

    private var qrPayload: String {
        guard !walletStore.receiveAddress.isEmpty else { return "" }
        let uri = BIP21URI(address: walletStore.receiveAddress, amount: requestedAmount)
        return uri.uriString
    }

    private var widePrimaryCTAHeight: CGFloat {
        #if os(macOS)
        return 46
        #else
        return 50
        #endif
    }

    var body: some View {
        let useWideStage = isWideStageWidth && dynamicTypeSize < .xxLarge

        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                    if viewport.isCompact && showWalletContextHeader {
                        ReceiveWalletContextHeader(activeAccent: activeAccent, centered: true)
                    }

                    if walletStore.receiveAddress.isEmpty {
                        WalletCard(padding: viewport.cardPadding) {
                            HStack(spacing: 12) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Generating address\u{2026}")
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                        }
                    } else if useWideStage {
                        ReceiveWideStageLayoutView(
                            qrPayload: qrPayload,
                            requestedAmount: requestedAmount,
                            requestedAmountResult: requestedAmountResult,
                            requestedAmountInput: $requestedAmountInput,
                            amountUnit: amountUnit,
                            showAmountRequest: showAmountRequest,
                            currentAddressNote: currentAddressNote,
                            showAddressNote: showAddressNote,
                            addressNoteDraft: $addressNoteDraft,
                            addressNoteError: $addressNoteError,
                            isAnyCopyActive: isAnyCopyActive,
                            copyFeedbackText: copyFeedbackText,
                            addressHeaderTitle: addressHeaderTitle,
                            isNewAddressDisabled: isNewAddressDisabled,
                            widePrimaryCTAHeight: widePrimaryCTAHeight,
                            receiveGapNotice: receiveGapNotice,
                            isAmountFieldFocused: $isAmountFieldFocused,
                            onAction: handleAction
                        )
                    } else {
                        ReceiveCompactLayoutView(
                            isNarrowQR: isNarrowQRWidth,
                            qrPayload: qrPayload,
                            requestedAmount: requestedAmount,
                            requestedAmountResult: requestedAmountResult,
                            requestedAmountInput: $requestedAmountInput,
                            amountUnit: amountUnit,
                            showAmountRequest: showAmountRequest,
                            currentAddressNote: currentAddressNote,
                            showAddressNote: showAddressNote,
                            addressNoteDraft: $addressNoteDraft,
                            addressNoteError: $addressNoteError,
                            isAnyCopyActive: isAnyCopyActive,
                            copyFeedbackText: copyFeedbackText,
                            addressHeaderTitle: addressHeaderTitle,
                            isNewAddressDisabled: isNewAddressDisabled,
                            receiveGapNotice: receiveGapNotice,
                            isAmountFieldFocused: $isAmountFieldFocused,
                            onAction: handleAction
                        )
                    }
                }
                .padding(.horizontal, viewport.screenPadding)
                .padding(.top, viewport.isCompact ? 10 : viewport.screenPadding)
                .padding(.bottom, viewport.isCompact ? 32 : 24)
                .frame(maxWidth: useWideStage ? WalletContentWidth.wide : WalletContentWidth.narrow)
                .frame(maxWidth: .infinity)
            }
            .background {
                BreakerCanvasBackground(accent: activeAccent)
            }
            .onChange(of: showAmountRequest) { _, expanded in
                if expanded {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        guard showAmountRequest else { return }
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                            scrollProxy.scrollTo("receive-amount-card", anchor: .bottom)
                        }
                        isAmountFieldFocused = true
                    }
                } else {
                    dismissAmountKeyboard()
                }
            }
            .onChange(of: showAddressNote) { _, expanded in
                if expanded {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        guard showAddressNote else { return }
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                            scrollProxy.scrollTo("receive-note-card", anchor: .bottom)
                        }
                    }
                }
            }
            .onChange(of: walletStore.receiveAddress) { _, _ in
                if showAddressNote {
                    addressNoteDraft = currentAddressNote ?? ""
                    addressNoteError = nil
                }
            }
        }
        .modifier(ReceiveWidthMeasureModifier(
            viewport: $viewport,
            isWideStageWidth: $isWideStageWidth,
            isNarrowQRWidth: $isNarrowQRWidth
        ))
        .modifier(ReceiveLifecycleModifier(
            preferSatsDisplay: preferSatsDisplay,
            requestedAmountSatoshis: requestedAmount?.satoshis,
            copiedURI: $copiedURI,
            isAmountFieldFocused: $isAmountFieldFocused,
            onAction: handleAction
        ))
    }

    private func handleAction(_ action: ReceiveAction) {
        switch action {
        case .toggleShowAmountRequest:
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                showAmountRequest.toggle()
                if showAmountRequest {
                    showAddressNote = false
                }
            }
            triggerLightHaptic()
        case .closeAmountRequest:
            dismissAmountKeyboard()
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                showAmountRequest = false
            }
        case .clearRequestedAmount:
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                requestedAmountInput = ""
            }
        case .toggleShowAddressNote:
            dismissAmountKeyboard()
            addressNoteDraft = currentAddressNote ?? ""
            addressNoteError = nil
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                showAddressNote.toggle()
                if showAddressNote {
                    showAmountRequest = false
                }
            }
            triggerLightHaptic()
        case .closeAddressNote:
            WalletKeyboard.dismiss()
            addressNoteError = nil
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                showAddressNote = false
            }
        case .saveAddressNote(let rawText):
            guard !walletStore.receiveAddress.isEmpty else { return }
            do {
                try walletStore.setAddressLabel(rawText, forAddress: walletStore.receiveAddress)
                addressNoteError = nil
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    showAddressNote = false
                }
                triggerLightHaptic()
            } catch {
                addressNoteError = UserFacingError.message(for: error)
            }
        case .clearAddressNote:
            guard !walletStore.receiveAddress.isEmpty else { return }
            try? walletStore.setAddressLabel(nil, forAddress: walletStore.receiveAddress)
            addressNoteDraft = ""
            addressNoteError = nil
            triggerLightHaptic()
        case .toggleAmountUnit:
            toggleAmountUnit()
        case .dismissKeyboard:
            dismissAmountKeyboard()
        case .copyRawAddress:
            copyRawAddress()
        case .triggerCopyFeedback(let isURI):
            dismissAmountKeyboard()
            triggerCopyFeedback(isURI: isURI)
        case .generateFreshAddress:
            generateFreshAddress()
        case .syncUnitIfEmpty:
            syncUnitWithPreferenceIfEmpty()
        case .resetTransientState:
            resetTransientState()
        case .cancelCopyTaskAndDismiss:
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
            copiedAddress = false
            copiedURI = false
            addressNoteError = nil
            dismissAmountKeyboard()
        }
    }

    private var receiveGapNotice: String? {
        guard !walletStore.isImportedKeyWallet, walletStore.lastSyncedAt != nil else { return nil }
        let unusedGap = walletStore.consecutiveUnusedReceiveCount

        if unusedGap >= WalletAddressBook.standardGapLimit {
            return "20 unused addresses reached. New Address cycles existing unused addresses to stay within the recovery gap limit."
        }
        if unusedGap >= WalletAddressBook.gapWarningThreshold {
            return "\(unusedGap) unused addresses in a row. Standard recovery scans up to 20."
        }
        return nil
    }

    // MARK: - Actions

    private func resetTransientState() {
        copyFeedbackTask?.cancel()
        copiedAddress = false
        copiedURI = false
        requestedAmountInput = ""
        showAmountRequest = false
        showAddressNote = false
        addressNoteDraft = ""
        addressNoteError = nil
        dismissAmountKeyboard()
        syncUnitWithPreferenceIfEmpty()
    }

    private func dismissAmountKeyboard() {
        isAmountFieldFocused = false
        WalletKeyboard.dismiss()
    }

    private func syncUnitWithPreferenceIfEmpty() {
        guard requestedAmountInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let preferred: BitcoinAmount.Unit = preferSatsDisplay ? .sats : .btc
        amountUnit = preferred
        lastAmountUnit = preferred
    }

    private func toggleAmountUnit() {
        let wasFocused = isAmountFieldFocused
        let nextUnit: BitcoinAmount.Unit = (amountUnit == .sats) ? .btc : .sats
        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
            requestedAmountInput = BitcoinAmount.convertedInput(
                requestedAmountInput,
                from: lastAmountUnit,
                to: nextUnit
            )
            amountUnit = nextUnit
            lastAmountUnit = nextUnit
        }
        triggerLightHaptic()
        #if os(iOS)
        if wasFocused {
            isAmountFieldFocused = false
            Task { @MainActor in
                isAmountFieldFocused = true
            }
        }
        #endif
    }

    private func copyRawAddress() {
        dismissAmountKeyboard()
        ClipboardManager.shared.copyAddress(walletStore.receiveAddress)
        triggerLightHaptic()
        triggerCopyFeedback(isURI: false)
    }

    private func generateFreshAddress() {
        dismissAmountKeyboard()
        triggerLightHaptic()
        Task {
            await walletStore.generateNextReceiveAddress()
            copyFeedbackTask?.cancel()
            copiedAddress = false
            copiedURI = false
        }
    }

    private func triggerCopyFeedback(isURI: Bool) {
        copyFeedbackTask?.cancel()
        copiedAddress = !isURI
        copiedURI = isURI
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            copiedAddress = false
            copiedURI = false
        }
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

private struct ReceiveWidthMeasureModifier: ViewModifier {
    @Binding var viewport: WalletViewport
    @Binding var isWideStageWidth: Bool
    @Binding var isNarrowQRWidth: Bool

    private struct Measurements: Equatable {
        let viewport: WalletViewport
        let isWideStageWidth: Bool
        let isNarrowQRWidth: Bool

        init(width: CGFloat) {
            self.viewport = WalletViewport(width: width)
            self.isWideStageWidth = width >= 720
            self.isNarrowQRWidth = width < 390
        }
    }

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onGeometryChange(for: Measurements.self) { proxy in
                Measurements(width: proxy.size.width)
            } action: { next in
                if viewport != next.viewport {
                    viewport = next.viewport
                }
                if isWideStageWidth != next.isWideStageWidth {
                    isWideStageWidth = next.isWideStageWidth
                }
                if isNarrowQRWidth != next.isNarrowQRWidth {
                    isNarrowQRWidth = next.isNarrowQRWidth
                }
            }
        } else {
            content.background {
                GeometryReader { proxy in
                    Color.clear.task(id: Measurements(width: proxy.size.width)) {
                        let next = Measurements(width: proxy.size.width)
                        if viewport != next.viewport {
                            viewport = next.viewport
                        }
                        if isWideStageWidth != next.isWideStageWidth {
                            isWideStageWidth = next.isWideStageWidth
                        }
                        if isNarrowQRWidth != next.isNarrowQRWidth {
                            isNarrowQRWidth = next.isNarrowQRWidth
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Extracted ReceiveView Subviews & Modifiers

private struct ReceiveLifecycleModifier: ViewModifier {
    let preferSatsDisplay: Bool
    let requestedAmountSatoshis: UInt64?
    @Binding var copiedURI: Bool
    var isAmountFieldFocused: FocusState<Bool>.Binding
    let onAction: (ReceiveAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .keyboardDismissible {
                isAmountFieldFocused.wrappedValue = false
            }
            .navigationTitle("Receive")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .onAppear {
                onAction(.syncUnitIfEmpty)
                guard !appLockManager.isLocked else { return }
                Task { @MainActor in
                    await walletStore.ensureAddressesLoaded()
                    await walletStore.refreshBTCPrice(force: false)
                }
            }
            .task(id: "\(walletStore.activeWalletID?.uuidString ?? "")|\(walletStore.serverConfig.network.rawValue)|\(walletStore.fiatCurrency.rawValue)|\(scenePhase == .active)|\(appLockManager.isLocked)") {
                guard scenePhase == .active, !appLockManager.isLocked else { return }
                await walletStore.ensureAddressesLoaded()
                await walletStore.refreshBTCPrice(force: false)
            }
            .onChange(of: preferSatsDisplay) { _, _ in
                onAction(.syncUnitIfEmpty)
            }
            .onChange(of: walletStore.activeWalletID) { _, _ in
                onAction(.resetTransientState)
            }
            .onChange(of: walletStore.serverConfig.network) { _, _ in
                onAction(.resetTransientState)
            }
            .onChange(of: requestedAmountSatoshis) { _, _ in
                if copiedURI {
                    copiedURI = false
                }
            }
            .onDisappear {
                onAction(.cancelCopyTaskAndDismiss)
            }
    }
}

private struct ReceiveWalletContextHeader: View {
    let activeAccent: Color
    let centered: Bool

    @EnvironmentObject private var walletStore: WalletStore

    var body: some View {
        let walletName = walletStore.activeWalletName
        let suppressesDuplicateWatchOnlyLabel = walletStore.isWatchOnlyWallet
            && walletName.localizedCaseInsensitiveContains("watch-only")

        HStack(spacing: 8) {
            if centered {
                Spacer(minLength: 0)
            }

            WalletKindIcon(
                kind: walletStore.activeWalletKind,
                networkAccent: activeAccent,
                variant: .inline(size: 14)
            )

            Text(walletName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if walletStore.activeWalletKind != .seed && !suppressesDuplicateWatchOnlyLabel {
                if let profile = walletStore.activeWallet {
                    WalletKindPill(
                        profile: profile,
                        includeDetail: false,
                        networkAccent: activeAccent,
                        compact: true
                    )
                } else {
                    WalletKindPill(
                        kind: walletStore.activeWalletKind,
                        detail: nil,
                        networkAccent: activeAccent,
                        compact: true
                    )
                }
            }

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ReceiveCompactLayoutView: View {
    let isNarrowQR: Bool
    let qrPayload: String
    let requestedAmount: BitcoinAmount?
    let requestedAmountResult: Result<BitcoinAmount?, BitcoinAmount.ParseError>
    @Binding var requestedAmountInput: String
    let amountUnit: BitcoinAmount.Unit
    let showAmountRequest: Bool
    let currentAddressNote: String?
    let showAddressNote: Bool
    @Binding var addressNoteDraft: String
    @Binding var addressNoteError: String?
    let isAnyCopyActive: Bool
    let copyFeedbackText: String
    let addressHeaderTitle: String
    let isNewAddressDisabled: Bool
    let receiveGapNotice: String?
    var isAmountFieldFocused: FocusState<Bool>.Binding
    let onAction: (ReceiveAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var addressAccentColor: Color {
        WalletTheme.accentTextColor(for: walletStore.serverConfig.network, colorScheme: colorScheme)
    }

    var body: some View {
        let qrSize: CGFloat = isNarrowQR ? 212 : 220
        let isURI = requestedAmount != nil
        let isAmountActive = showAmountRequest || isURI
        let isNoteActive = showAddressNote || currentAddressNote != nil

        VStack(spacing: 16) {
            WalletHeroCard(
                accent: activeAccent,
                highlightedBorderColor: isAnyCopyActive ? WalletTheme.emerald : nil,
                compactPadding: 18,
                regularPadding: 20
            ) {
                VStack(spacing: 0) {
                    ZStack {
                        if isAnyCopyActive {
                            WalletStatusBadge(
                                copyFeedbackText,
                                tone: .emerald,
                                size: .regular,
                                systemImage: "checkmark"
                            )
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
                        } else {
                            HStack(spacing: 7) {
                                BreakerBitcoinIcon(size: 17, color: activeAccent, style: .coin)
                                Text(addressHeaderTitle)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .transition(.opacity)
                        }
                    }
                    .frame(minHeight: 26)
                    .padding(.bottom, 18)

                    QRCodeView(
                        payload: qrPayload,
                        cornerRadius: WalletTheme.insetCornerRadius,
                        quietZonePadding: 15,
                        showsShadow: false
                    )
                    .frame(width: qrSize, height: qrSize)
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.08),
                        radius: 14,
                        y: 6
                    )
                    .onTapGesture {
                        if isAmountFieldFocused.wrappedValue {
                            onAction(.dismissKeyboard)
                        }
                    }
                    .accessibilityLabel("QR code of your receive address")

                    if let requestedAmount {
                        ReceiveRequestedAmountBadge(
                            amount: requestedAmount,
                            amountUnit: amountUnit,
                            activeAccent: activeAccent,
                            onClear: { onAction(.clearRequestedAmount) }
                        )
                        .padding(.top, 16)
                    }

                    if let currentAddressNote {
                        ReceiveAddressNoteBadge(
                            note: currentAddressNote,
                            activeAccent: activeAccent,
                            onEdit: { onAction(.toggleShowAddressNote) },
                            onClear: { onAction(.clearAddressNote) }
                        )
                        .padding(.top, requestedAmount == nil ? 14 : 8)
                    }

                    Rectangle()
                        .fill(WalletTheme.cardBorder)
                        .frame(height: 1)
                        .padding(.top, 20)
                        .padding(.bottom, 16)

                    WalletAddressWell(
                        address: walletStore.receiveAddress,
                        centered: true,
                        fontSize: 18,
                        accentColor: activeAccent,
                        accessibilityPrefix: "Receive address",
                        padding: isNarrowQR ? 12 : 14,
                        onTap: { onAction(.copyRawAddress) },
                        accessibilityHint: "Copies your Bitcoin address"
                    )
                }
                .frame(maxWidth: .infinity)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isAnyCopyActive)

            VStack(spacing: 12) {
                CopyFeedbackButton(
                    title: isURI ? "Copy Request" : "Copy Address",
                    copiedTitle: isURI ? "Request copied \u{00B7} clears in 60s" : "Copied \u{00B7} clears in 60s",
                    value: isURI ? qrPayload : walletStore.receiveAddress,
                    copyKind: .address,
                    style: .primary(height: 54, fullWidth: true),
                    accent: activeAccent,
                    resetDelaySeconds: 3.0
                ) {
                    onAction(.triggerCopyFeedback(isURI: isURI))
                }
                #if os(macOS)
                .help(isURI ? "Copy BIP21 payment request" : "Copy Bitcoin receive address")
                #endif

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            ShareLink(item: isURI ? qrPayload : walletStore.receiveAddress) {
                                compactSegmentLabel(title: "Share", systemImage: "square.and.arrow.up", isActive: false)
                            }
                            .buttonStyle(.plain)

                            Rectangle()
                                .fill(WalletTheme.cardBorder)
                                .frame(width: 1)
                                .padding(.vertical, 10)

                            Button {
                                onAction(.toggleShowAmountRequest)
                            } label: {
                                compactSegmentLabel(
                                    title: "Amount",
                                    systemImage: showAmountRequest ? "chevron.up" : "plus.circle",
                                    isActive: isAmountActive
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(isURI ? "Edit Amount" : "Amount")
                            .accessibilityValue(showAmountRequest ? "Expanded" : "Collapsed")
                            .accessibilityAddTraits(isAmountActive ? .isSelected : [])
                        }

                        Divider().opacity(0.6)

                        HStack(spacing: 0) {
                            Button {
                                onAction(.toggleShowAddressNote)
                            } label: {
                                compactSegmentLabel(
                                    title: "Note",
                                    systemImage: showAddressNote ? "chevron.up" : "note.text",
                                    isActive: isNoteActive
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(currentAddressNote == nil ? "Add Note" : "Edit Note")
                            .accessibilityValue(showAddressNote ? "Expanded" : "Collapsed")
                            .accessibilityAddTraits(isNoteActive ? .isSelected : [])

                            if !walletStore.isImportedKeyWallet {
                                Rectangle()
                                    .fill(WalletTheme.cardBorder)
                                    .frame(width: 1)
                                    .padding(.vertical, 10)

                                Button {
                                    onAction(.generateFreshAddress)
                                } label: {
                                    compactSegmentLabel(
                                        title: "New",
                                        systemImage: "arrow.triangle.2.circlepath",
                                        isActive: false
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isNewAddressDisabled)
                                .opacity(isNewAddressDisabled ? 0.45 : 1)
                                .accessibilityLabel("New Address")
                            }
                        }
                    }
                    .background(WalletTheme.recessedBackground)
                    .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                            .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                    )
                } else {
                    HStack(spacing: 0) {
                        ShareLink(item: isURI ? qrPayload : walletStore.receiveAddress) {
                            compactSegmentLabel(title: "Share", systemImage: "square.and.arrow.up", isActive: false)
                        }
                        .buttonStyle(.plain)

                        Rectangle()
                            .fill(WalletTheme.cardBorder)
                            .frame(width: 1)
                            .padding(.vertical, 10)

                        Button {
                            onAction(.toggleShowAmountRequest)
                        } label: {
                            compactSegmentLabel(
                                title: "Amount",
                                systemImage: showAmountRequest ? "chevron.up" : "plus.circle",
                                isActive: isAmountActive
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isURI ? "Edit Amount" : "Amount")
                        .accessibilityValue(showAmountRequest ? "Expanded" : "Collapsed")
                        .accessibilityAddTraits(isAmountActive ? .isSelected : [])

                        Rectangle()
                            .fill(WalletTheme.cardBorder)
                            .frame(width: 1)
                            .padding(.vertical, 10)

                        Button {
                            onAction(.toggleShowAddressNote)
                        } label: {
                            compactSegmentLabel(
                                title: "Note",
                                systemImage: showAddressNote ? "chevron.up" : "note.text",
                                isActive: isNoteActive
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(currentAddressNote == nil ? "Add Note" : "Edit Note")
                        .accessibilityValue(showAddressNote ? "Expanded" : "Collapsed")
                        .accessibilityAddTraits(isNoteActive ? .isSelected : [])

                        if !walletStore.isImportedKeyWallet {
                            Rectangle()
                                .fill(WalletTheme.cardBorder)
                                .frame(width: 1)
                                .padding(.vertical, 10)

                            Button {
                                onAction(.generateFreshAddress)
                            } label: {
                                compactSegmentLabel(
                                    title: "New",
                                    systemImage: "arrow.triangle.2.circlepath",
                                    isActive: false
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(isNewAddressDisabled)
                            .opacity(isNewAddressDisabled ? 0.45 : 1)
                            .accessibilityLabel("New Address")
                        }
                    }
                    .background(WalletTheme.recessedBackground)
                    .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                            .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                    )
                }
            }

            if showAmountRequest {
                ReceiveRequestAmountCard(
                    padding: 16,
                    requestedAmountInput: $requestedAmountInput,
                    requestedAmountResult: requestedAmountResult,
                    amountUnit: amountUnit,
                    isAmountFieldFocused: isAmountFieldFocused,
                    onAction: onAction
                )
            }

            if showAddressNote {
                ReceiveAddressNoteCard(
                    padding: 16,
                    activeAccent: activeAccent,
                    draftText: $addressNoteDraft,
                    errorMessage: $addressNoteError,
                    onAction: onAction
                )
            }

            ReceiveStatusNotesView(centered: false, receiveGapNotice: receiveGapNotice)
        }
        .frame(maxWidth: .infinity)
    }

    private func compactSegmentLabel(title: String, systemImage: String, isActive: Bool) -> some View {
        VStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.body.weight(.medium))
                .foregroundStyle(isActive ? addressAccentColor : Color.primary.opacity(0.88))
                .frame(height: 22)
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(isActive ? addressAccentColor : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(isActive ? activeAccent.opacity(0.10) : Color.clear)
        .contentShape(Rectangle())
    }
}

private struct ReceiveWideStageLayoutView: View {
    let qrPayload: String
    let requestedAmount: BitcoinAmount?
    let requestedAmountResult: Result<BitcoinAmount?, BitcoinAmount.ParseError>
    @Binding var requestedAmountInput: String
    let amountUnit: BitcoinAmount.Unit
    let showAmountRequest: Bool
    let currentAddressNote: String?
    let showAddressNote: Bool
    @Binding var addressNoteDraft: String
    @Binding var addressNoteError: String?
    let isAnyCopyActive: Bool
    let copyFeedbackText: String
    let addressHeaderTitle: String
    let isNewAddressDisabled: Bool
    let widePrimaryCTAHeight: CGFloat
    let receiveGapNotice: String?
    var isAmountFieldFocused: FocusState<Bool>.Binding
    let onAction: (ReceiveAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var addressAccentColor: Color {
        WalletTheme.accentTextColor(for: walletStore.serverConfig.network, colorScheme: colorScheme)
    }

    var body: some View {
        let isURI = requestedAmount != nil
        let isAmountActive = showAmountRequest || isURI
        let isNoteActive = showAddressNote || currentAddressNote != nil

        VStack(alignment: .leading, spacing: 14) {
            WalletHeroCard(
                accent: activeAccent,
                highlightedBorderColor: isAnyCopyActive ? WalletTheme.emerald : nil,
                padding: 0
            ) {
                HStack(alignment: .center, spacing: 0) {
                    VStack(spacing: 0) {
                        QRCodeView(
                            payload: qrPayload,
                            cornerRadius: WalletTheme.insetCornerRadius,
                            quietZonePadding: 14,
                            showsShadow: false
                        )
                        .frame(width: 224, height: 224)
                        .shadow(
                            color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.08),
                            radius: 14,
                            y: 6
                        )
                        .accessibilityLabel("QR code of your receive address")

                        if let requestedAmount {
                            ReceiveRequestedAmountBadge(
                                amount: requestedAmount,
                                amountUnit: amountUnit,
                                activeAccent: activeAccent,
                                onClear: { onAction(.clearRequestedAmount) }
                            )
                            .padding(.top, 14)
                        }

                        if let currentAddressNote {
                            ReceiveAddressNoteBadge(
                                note: currentAddressNote,
                                activeAccent: activeAccent,
                                onEdit: { onAction(.toggleShowAddressNote) },
                                onClear: { onAction(.clearAddressNote) }
                            )
                            .padding(.top, requestedAmount == nil ? 12 : 8)
                        }
                    }
                    .padding(24)
                    .frame(width: 276)

                    Rectangle()
                        .fill(WalletTheme.cardBorder)
                        .frame(width: 1)
                        .padding(.vertical, 22)

                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .center, spacing: 8) {
                            WalletSectionLabel(addressHeaderTitle)
                                .lineLimit(1)
                                .minimumScaleFactor(0.78)
                            Spacer(minLength: 8)
                            if isAnyCopyActive {
                                WalletStatusBadge(
                                    copyFeedbackText,
                                    tone: .emerald,
                                    size: .regular,
                                    systemImage: "checkmark"
                                )
                                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
                            } else {
                                Image(systemName: "doc.on.doc")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 24)

                        WalletAddressWell(
                            address: walletStore.receiveAddress,
                            centered: false,
                            fontSize: 18,
                            accentColor: activeAccent,
                            accessibilityPrefix: "Receive address",
                            padding: 14,
                            onTap: { onAction(.copyRawAddress) },
                            accessibilityHint: "Copies your Bitcoin address"
                        )
                        .padding(.top, 12)

                        CopyFeedbackButton(
                            title: isURI ? "Copy Request" : "Copy Address",
                            copiedTitle: isURI ? "Request copied \u{00B7} clears in 60s" : "Copied \u{00B7} clears in 60s",
                            value: isURI ? qrPayload : walletStore.receiveAddress,
                            copyKind: .address,
                            style: .primary(height: widePrimaryCTAHeight, fullWidth: true),
                            accent: activeAccent,
                            resetDelaySeconds: 3.0
                        ) {
                            onAction(.triggerCopyFeedback(isURI: isURI))
                        }
                        #if os(macOS)
                        .help(isURI ? "Copy BIP21 payment request" : "Copy Bitcoin receive address")
                        #endif
                        .padding(.top, 16)

                        HStack(spacing: 0) {
                            ShareLink(item: isURI ? qrPayload : walletStore.receiveAddress) {
                                wideSegmentLabel(title: "Share", systemImage: "square.and.arrow.up", isActive: false)
                            }
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .help("Share receive address or payment request")
                            #endif

                            Rectangle()
                                .fill(WalletTheme.cardBorder)
                                .frame(width: 1)
                                .padding(.vertical, 10)

                            Button {
                                onAction(.toggleShowAmountRequest)
                            } label: {
                                wideSegmentLabel(
                                    title: isURI ? "Edit Amount" : "Amount",
                                    systemImage: showAmountRequest ? "chevron.up" : "plus.circle",
                                    isActive: isAmountActive
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(showAmountRequest ? "Expanded" : "Collapsed")
                            .accessibilityAddTraits(isAmountActive ? .isSelected : [])
                            #if os(macOS)
                            .help("Include a requested amount in the QR code")
                            #endif

                            Rectangle()
                                .fill(WalletTheme.cardBorder)
                                .frame(width: 1)
                                .padding(.vertical, 10)

                            Button {
                                onAction(.toggleShowAddressNote)
                            } label: {
                                wideSegmentLabel(
                                    title: currentAddressNote == nil ? "Add Note" : "Edit Note",
                                    systemImage: showAddressNote ? "chevron.up" : "note.text",
                                    isActive: isNoteActive
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(showAddressNote ? "Expanded" : "Collapsed")
                            .accessibilityAddTraits(isNoteActive ? .isSelected : [])
                            #if os(macOS)
                            .help("Attach a private local note to this receive address")
                            #endif

                            if !walletStore.isImportedKeyWallet {
                                Rectangle()
                                    .fill(WalletTheme.cardBorder)
                                    .frame(width: 1)
                                    .padding(.vertical, 10)

                                Button {
                                    onAction(.generateFreshAddress)
                                } label: {
                                    wideSegmentLabel(
                                        title: "New",
                                        systemImage: "arrow.triangle.2.circlepath",
                                        isActive: false
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isNewAddressDisabled)
                                .opacity(isNewAddressDisabled ? 0.45 : 1)
                                .accessibilityLabel("New Address")
                                #if os(macOS)
                                .help("Generate a fresh address. Previous addresses remain valid.")
                                #endif
                            }
                        }
                        .frame(minHeight: 44)
                        .background(WalletTheme.recessedBackground)
                        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                                .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                        )
                        .padding(.top, 10)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isAnyCopyActive)

            if showAmountRequest {
                ReceiveRequestAmountCard(
                    padding: 18,
                    requestedAmountInput: $requestedAmountInput,
                    requestedAmountResult: requestedAmountResult,
                    amountUnit: amountUnit,
                    isAmountFieldFocused: isAmountFieldFocused,
                    onAction: onAction
                )
            }

            if showAddressNote {
                ReceiveAddressNoteCard(
                    padding: 18,
                    activeAccent: activeAccent,
                    draftText: $addressNoteDraft,
                    errorMessage: $addressNoteError,
                    onAction: onAction
                )
            }

            ReceiveStatusNotesView(centered: false, receiveGapNotice: receiveGapNotice)
        }
        .frame(maxWidth: .infinity)
    }

    private func wideSegmentLabel(title: String, systemImage: String, isActive: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.medium))
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .foregroundStyle(isActive ? addressAccentColor : .primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .frame(minHeight: 44)
        .background(isActive ? activeAccent.opacity(0.10) : Color.clear)
        .walletHoverHighlight()
        .contentShape(Rectangle())
    }
}

private struct ReceiveRequestedAmountBadge: View {
    let amount: BitcoinAmount
    let amountUnit: BitcoinAmount.Unit
    let activeAccent: Color
    let onClear: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let primaryText = amountUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
        let counterpart = amountUnit == .sats ? amount.cleanBTCDisplay : amount.formattedSats
        let secondaryText: String = {
            if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: amount) {
                return "\(fiat) \u{00B7} \(counterpart)"
            }
            return counterpart
        }()

        HStack(spacing: 8) {
            BreakerBitcoinIcon(size: 15, color: activeAccent, style: .coin)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(primaryText)
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                    Text("\u{00B7} \(secondaryText)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }
                .fixedSize(horizontal: true, vertical: false)

                VStack(alignment: .leading, spacing: 1) {
                    Text(primaryText)
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                    Text(secondaryText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }
            }
            .animation(
                reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                value: amount.satoshis
            )
            .animation(
                reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                value: amountUnit
            )

            WalletIconCircleButton(
                systemImage: "xmark",
                size: 22,
                accessibilityLabel: "Clear requested amount",
                action: onClear
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(WalletTheme.recessedBackground)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(activeAccent.opacity(0.28), lineWidth: 1)
        )
    }
}

private struct ReceiveRequestAmountCard: View {
    let padding: CGFloat
    @Binding var requestedAmountInput: String
    let requestedAmountResult: Result<BitcoinAmount?, BitcoinAmount.ParseError>
    let amountUnit: BitcoinAmount.Unit
    var isAmountFieldFocused: FocusState<Bool>.Binding
    let onAction: (ReceiveAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title3) private var scaledInputBase: CGFloat = 20

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var addressAccentColor: Color {
        WalletTheme.accentTextColor(for: walletStore.serverConfig.network, colorScheme: colorScheme)
    }

    private var requestedAmountError: String? {
        if case .failure(let error) = requestedAmountResult {
            return error.localizedDescription
        }
        return nil
    }

    var body: some View {
        let scale = min(max(scaledInputBase / 20.0, 1.0), 1.4)
        let inputFontSize = SecondaryAmountTypography.inlineInputFontSize(
            for: requestedAmountInput,
            baseSize: (20 * scale).rounded(),
            minSize: (15.5 * scale).rounded()
        )

        WalletCard(padding: padding) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    WalletSectionLabel("Request Amount")
                    Spacer(minLength: 8)
                    Button {
                        onAction(.closeAmountRequest)
                    } label: {
                        Text("Done")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(addressAccentColor)
                            #if os(iOS)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                            #endif
                    }
                    .buttonStyle(.plain)
                    #if os(iOS)
                    .padding(.vertical, -12)
                    #endif
                }

                VStack(alignment: .leading, spacing: 10) {
                    WalletInputContainer(
                        isFocused: isAmountFieldFocused.wrappedValue,
                        hasError: requestedAmountError != nil,
                        horizontalPadding: 14,
                        verticalPadding: 12,
                        accentColor: activeAccent
                    ) {
                        HStack(spacing: 10) {
                            TextField(
                                amountUnit == .sats ? "Amount in sats" : "Amount in BTC",
                                text: $requestedAmountInput
                            )
                            .font(.system(size: inputFontSize, weight: .semibold, design: .rounded).monospacedDigit())
                            .textFieldStyle(.plain)
                            .animation(
                                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.88),
                                value: inputFontSize
                            )
                            .focused(isAmountFieldFocused)
                            .submitLabel(.done)
                            .onSubmit {
                                onAction(.dismissKeyboard)
                            }
                            #if os(iOS)
                            .keyboardType(amountUnit == .sats ? .numberPad : .decimalPad)
                            #endif

                            if !requestedAmountInput.isEmpty {
                                WalletIconCircleButton(
                                    systemImage: "xmark",
                                    size: 24,
                                    accessibilityLabel: "Clear amount"
                                ) {
                                    requestedAmountInput = ""
                                }
                            }

                            Button {
                                onAction(.toggleAmountUnit)
                            } label: {
                                HStack(spacing: 5) {
                                    Text(amountUnit.label)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Image(systemName: "arrow.up.arrow.down")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(WalletTheme.cardBackground)
                                .walletHoverHighlight(cornerRadius: 100)
                                .clipShape(Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                                )
                                #if os(iOS)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                                #else
                                .contentShape(Capsule())
                                #endif
                            }
                            .buttonStyle(.plain)
                            #if os(iOS)
                            .padding(.vertical, -7)
                            #endif
                            #if os(macOS)
                            .help("Switch between BTC and sats")
                            #endif
                            .accessibilityLabel("Switch unit from \(amountUnit.label)")
                        }
                    }

                    switch requestedAmountResult {
                    case .failure(let error):
                        Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(WalletTheme.danger)
                    case .success(let parsed?) where parsed.satoshis == 0:
                        Label("Enter an amount greater than zero, or leave empty.", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(addressAccentColor)
                    case .success(let parsed?):
                        let counterpart = amountUnit == .sats
                            ? parsed.cleanBTCDisplay
                            : parsed.formattedSats
                        let conversionText: String = {
                            if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: parsed) {
                                return "= \(fiat) \u{00B7} \(counterpart)"
                            }
                            return "= \(counterpart)"
                        }()
                        Text(conversionText)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .animation(
                                reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                                value: parsed.satoshis
                            )
                            .animation(
                                reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                                value: amountUnit
                            )
                    case .success(nil):
                        EmptyView()
                    }
                }
            }
        }
        .id("receive-amount-card")
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
    }
}

private struct ReceiveAddressNoteBadge: View {
    let note: String
    let activeAccent: Color
    let onEdit: () -> Void
    let onClear: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onEdit) {
                HStack(spacing: 6) {
                    Image(systemName: "note.text")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme))
                        .accessibilityHidden(true)

                    Text(note)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                #if os(iOS)
                .frame(minHeight: 44)
                #endif
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .padding(.vertical, -10)
            #endif
            .accessibilityLabel("Address note: \(note)")
            .accessibilityHint("Tap to edit address note")

            WalletIconCircleButton(
                systemImage: "xmark",
                size: 22,
                accessibilityLabel: "Clear address note",
                action: onClear
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(WalletTheme.recessedBackground)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
        )
    }
}

private struct ReceiveAddressNoteCard: View {
    let padding: CGFloat
    let activeAccent: Color
    @Binding var draftText: String
    @Binding var errorMessage: String?
    let onAction: (ReceiveAction) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        WalletCard(padding: padding) {
            VStack(alignment: .leading, spacing: 10) {
                WalletSectionLabel("Address Note")

                InlineNoteEditorView(
                    placeholder: "e.g., Freelance invoice #14",
                    footerNote: "Stored privately on this device only \u{2014} not included in the QR code.",
                    activeAccent: activeAccent,
                    draftText: $draftText,
                    errorMessage: $errorMessage,
                    onSave: { newText in
                        onAction(.saveAddressNote(newText))
                    },
                    onCancel: {
                        onAction(.closeAddressNote)
                    }
                )
            }
        }
        .id("receive-note-card")
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
    }
}

private struct ReceiveStatusNotesView: View {
    let centered: Bool
    let receiveGapNotice: String?

    @EnvironmentObject private var walletStore: WalletStore

    var body: some View {
        VStack(alignment: centered ? .center : .leading, spacing: 10) {
            if let receiveError = walletStore.receiveAddressError {
                InfoCallout(
                    style: .danger,
                    message: receiveError,
                    dismissAccessibilityLabel: "Dismiss address error"
                ) {
                    walletStore.receiveAddressError = nil
                }
            }

            if walletStore.lastSyncedAt == nil {
                InfoCallout(
                    style: .warning,
                    message: "Syncing wallet. Wait for sync to finish before sharing a restored wallet's address."
                )
            }

            if let gapNotice = receiveGapNotice {
                InfoCallout(
                    style: .warning,
                    message: gapNotice
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }
}
