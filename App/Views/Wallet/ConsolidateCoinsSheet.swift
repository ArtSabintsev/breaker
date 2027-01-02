import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

/// Sheet for selecting multiple UTXOs and consolidating them into a single output at a fresh
/// receive address in the active HD wallet.
///
/// Mirrors `CoinSelectionSheet`, `SendReviewView`, and `TransactionAccelerationSheet` security
/// and transport invariants:
/// - Presented with `.privacyShielded()` from `WalletInfoView`.
/// - Unavailable for watch-only wallets, single-key WIF wallets, and active Travel Lock.
/// - Requires explicit selection of at least 2 spendable unfrozen coins; `"Select All Confirmed"`
///   automatically skips uneconomical coins whose value is `<=` their marginal spending fee.
/// - Defaults to the standard `.normal` fee preset and supports Economy / Normal / Fast / Custom.
/// - Enforces `SendOutputVerifier.verifySelfOnlyOutputs` and `SendInputVerifier` pre- and post-signing.
/// - Broadcasts over Tor (fail-closed) with explicit `"Retry over Tor"` / `"Broadcast Directly (TLS)"`
///   choices and `"Retry Broadcast"` recovery if a signed transaction times out in transit.
struct ConsolidateCoinsSheet: View {
    private enum BroadcastPhase: Equatable {
        case idle
        case preparing
        case authorizing
        case broadcasting
    }

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false
    @AppStorage("breaker.coinSelectionSortOrder") private var sortOrderRawValue: String = WalletUTXOSortOrder.largestFirst.rawValue

    // Stage 1: Coin & fee selection state
    @State private var draftSelection: Set<UTXOOutpoint> = []
    @State private var selectedFeePreset: FeePreset = .normal
    @State private var customFeeInput: String = "2"
    @FocusState private var isCustomFeeFocused: Bool
    @State private var expandedOutpointID: String?
    @State private var editingNoteOutpointID: String?
    @State private var noteDraft: String = ""
    @State private var noteError: String?
    @State private var copiedOutpointID: String?
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var selectionNotice: String?
    @State private var prepareError: String?
    @State private var prepareTask: Task<Void, Never>?
    @State private var cachedPartitionKey: UTXOPartitionKey?
    @State private var cachedPartition: UTXOPartitionSnapshot = .empty

    // Stage 2 & 3: Review & broadcast state
    @State private var preparedPreview: PreparedConsolidationPreview?
    @State private var showInputsDetail: Bool = false
    @State private var broadcastPhase: BroadcastPhase = .idle
    @State private var activeAttemptUsesDirectFallback: Bool = false
    @State private var torBroadcastFailureDetail: String?
    @State private var showTorFailureDetails: Bool = false
    @State private var broadcastError: String?
    @State private var broadcastTxid: String?
    @State private var completedRoute: BroadcastRoute?
    @State private var broadcastTask: Task<Void, Never>?
    @State private var confirmHighFee: Bool = false
    @State private var confirmUntrustedSpend: Bool = false
    @State private var canRebroadcast: Bool = false
    @State private var transactionAlreadySigned: Bool = false
    @State private var confirmLeaveAfterFailedBroadcast: Bool = false

    private struct UTXOPartitionKey: Equatable {
        let utxos: [WalletUTXO]
        let labelsRevision: UInt64
        let sortOrder: WalletUTXOSortOrder
    }

    private struct UTXOPartitionSnapshot {
        let confirmed: [WalletUTXO]
        let unconfirmed: [WalletUTXO]
        let frozen: [WalletUTXO]
        let immature: [WalletUTXO]
        let unfrozenSpendable: [WalletUTXO]
        let spendableOutpointSet: Set<UTXOOutpoint>
        let confirmedOutpointSet: Set<UTXOOutpoint>

        static let empty = UTXOPartitionSnapshot(
            confirmed: [],
            unconfirmed: [],
            frozen: [],
            immature: [],
            unfrozenSpendable: [],
            spendableOutpointSet: [],
            confirmedOutpointSet: []
        )
    }

    private static let selectableSortOrders: [WalletUTXOSortOrder] = [
        .largestFirst,
        .smallestFirst,
        .newestFirst,
        .oldestFirst,
    ]

    private var sortOrder: WalletUTXOSortOrder {
        get { WalletUTXOSortOrder(rawValue: sortOrderRawValue) ?? .largestFirst }
        nonmutating set { sortOrderRawValue = newValue.rawValue }
    }

    private var displayUnit: BitcoinAmount.Unit {
        preferSatsDisplay ? .sats : .btc
    }

    private var activeNetwork: AppNetwork {
        walletStore.serverConfig.network
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: activeNetwork)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: activeNetwork, colorScheme: colorScheme)
    }

    private var primaryButtonInk: Color {
        WalletTheme.onFilledAccentInk(for: activeAccent, colorScheme: colorScheme)
    }

    private var isTravelLockBlocked: Bool {
        walletStore.isTravelLockActive || walletStore.travelLockLoadFailed
    }

    private var isSigningAndBroadcasting: Bool {
        broadcastPhase == .authorizing || broadcastPhase == .broadcasting
    }

    private var isPreparing: Bool {
        broadcastPhase == .preparing
    }

    private var parsedCustomFeeRate: UInt64? {
        let trimmed = customFeeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = UInt64(trimmed),
              value >= 1
        else { return nil }
        return value
    }

    private var customFeeValidationMessage: String? {
        guard selectedFeePreset == .custom else { return nil }
        let trimmed = customFeeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Enter at least 1 sat/vB."
        }
        guard parsedCustomFeeRate != nil else {
            return "Use whole numbers only (at least 1 sat/vB)."
        }
        return nil
    }

    private var effectiveFeeRateSatPerVb: UInt64 {
        walletStore.feeSuggestions.satPerVb(
            for: selectedFeePreset,
            custom: parsedCustomFeeRate ?? 1
        )
    }

    private var currentPartitionKey: UTXOPartitionKey {
        UTXOPartitionKey(
            utxos: walletStore.utxos,
            labelsRevision: walletStore.walletLabelsRevision,
            sortOrder: sortOrder
        )
    }

    private var partition: UTXOPartitionSnapshot {
        if cachedPartitionKey == currentPartitionKey {
            return cachedPartition
        }
        return computePartition(for: currentPartitionKey)
    }

    private func computePartition(for key: UTXOPartitionKey) -> UTXOPartitionSnapshot {
        let frozenSet = walletStore.walletLabels.frozenOutpoints
        var confirmedRaw: [WalletUTXO] = []
        var unconfirmedRaw: [WalletUTXO] = []
        var frozenRaw: [WalletUTXO] = []
        var immatureRaw: [WalletUTXO] = []
        var spendableRaw: [WalletUTXO] = []
        confirmedRaw.reserveCapacity(key.utxos.count)
        spendableRaw.reserveCapacity(key.utxos.count)

        for utxo in key.utxos {
            if frozenSet.contains(utxo.outpoint) {
                frozenRaw.append(utxo)
            } else if utxo.isConfirmed {
                confirmedRaw.append(utxo)
                spendableRaw.append(utxo)
            } else if utxo.isUnconfirmed {
                unconfirmedRaw.append(utxo)
                spendableRaw.append(utxo)
            } else if utxo.isImmature {
                immatureRaw.append(utxo)
            }
        }

        let confirmed = WalletUTXOSortOrder.sorted(confirmedRaw, by: key.sortOrder)
        let unconfirmed = WalletUTXOSortOrder.sorted(unconfirmedRaw, by: key.sortOrder)
        let frozen = WalletUTXOSortOrder.sorted(frozenRaw, by: key.sortOrder)
        let immature = WalletUTXOSortOrder.sorted(immatureRaw, by: key.sortOrder)
        let unfrozenSpendable = WalletUTXOSortOrder.sorted(spendableRaw, by: key.sortOrder)
        return UTXOPartitionSnapshot(
            confirmed: confirmed,
            unconfirmed: unconfirmed,
            frozen: frozen,
            immature: immature,
            unfrozenSpendable: unfrozenSpendable,
            spendableOutpointSet: Set(unfrozenSpendable.map(\.outpoint)),
            confirmedOutpointSet: Set(confirmed.map(\.outpoint))
        )
    }

    private func refreshPartitionCache() {
        let key = currentPartitionKey
        guard cachedPartitionKey != key else { return }
        cachedPartition = computePartition(for: key)
        cachedPartitionKey = key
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

    private var liveBroadcastPhaseText: String {
        switch broadcastPhase {
        case .idle:
            return ""
        case .preparing:
            return "Preparing\u{2026}"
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

    private func formatAmount(_ satoshis: UInt64) -> String {
        let amount = BitcoinAmount(satoshis: satoshis)
        return displayUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
    }

    private func formatFeeOrDust(_ satoshis: UInt64) -> String {
        let amount = BitcoinAmount(satoshis: satoshis)
        if satoshis < 100_000 {
            return amount.formattedSats
        }
        return displayUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
    }

    private func formatCounterpart(_ satoshis: UInt64) -> String {
        let amount = BitcoinAmount(satoshis: satoshis)
        let counterpart = displayUnit == .sats ? amount.cleanBTCDisplay : amount.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: amount, approximate: true) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    private func saturatingSum(_ utxos: [WalletUTXO]) -> UInt64 {
        var total: UInt64 = 0
        for utxo in utxos {
            let (sum, overflow) = total.addingReportingOverflow(utxo.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return total
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            Group {
                if let broadcastTxid, let preview = preparedPreview {
                    ConsolidationSuccessView(
                        txid: broadcastTxid,
                        preview: preview,
                        route: completedRoute ?? .directTLS,
                        displayUnit: displayUnit
                    ) {
                        dismiss()
                    }
                } else if let preview = preparedPreview {
                    reviewContent(preview: preview)
                } else {
                    selectionContent
                }
            }
            .navigationTitle(navigationTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if broadcastTxid == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        if preparedPreview != nil {
                            Button("Back") {
                                if canRebroadcast {
                                    confirmLeaveAfterFailedBroadcast = true
                                } else {
                                    returnToCoinSelection()
                                }
                            }
                            .foregroundStyle(accentTextColor)
                            .keyboardShortcut(.cancelAction)
                            .disabled(isSigningAndBroadcasting)
                        } else {
                            Button("Cancel") {
                                dismiss()
                            }
                            .keyboardShortcut(.cancelAction)
                            .disabled(isPreparing)
                        }
                    }

                    if preparedPreview == nil && !walletStore.utxos.isEmpty {
                        ToolbarItem(placement: .primaryAction) {
                            Menu {
                                ForEach(Self.selectableSortOrders) { order in
                                    Button {
                                        sortOrder = order
                                    } label: {
                                        if sortOrder == order {
                                            Label(order.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(order.displayName)
                                        }
                                    }
                                }
                            } label: {
                                Label("Sort", systemImage: "arrow.up.arrow.down")
                                    .font(.subheadline.weight(.medium))
                            }
                            .accessibilityLabel("Sort coins, currently \(sortOrder.displayName)")
                            #if os(macOS)
                            .help("Sort coins")
                            #endif
                        }
                    }
                }
            }
        }
        .walletSheetSizing(.form)
        .interactiveDismissDisabled(isSigningAndBroadcasting || isPreparing || broadcastTxid != nil || canRebroadcast)
        .confirmationDialog(
            "This fee is unusually high",
            isPresented: $confirmHighFee,
            titleVisibility: .visible
        ) {
            Button("Consolidate Anyway", role: .destructive) {
                confirmSignAndBroadcast(allowDirectFallback: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(preparedPreview?.feeWarning ?? "Double-check the network fee before authorizing.")
        }
        .confirmationDialog(
            preparedPreview?.feeWarning != nil
                ? "Confirm unconfirmed coin & high fee"
                : "Consolidate unconfirmed incoming coin?",
            isPresented: $confirmUntrustedSpend,
            titleVisibility: .visible
        ) {
            Button("Consolidate Anyway", role: .destructive) {
                confirmSignAndBroadcast(allowDirectFallback: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(untrustedConfirmationDialogMessage)
        }
        .alert("Close this consolidation?", isPresented: $confirmLeaveAfterFailedBroadcast) {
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
        .onAppear {
            refreshPartitionCache()
        }
        .onChange(of: walletStore.utxos) { _, newUTXOs in
            refreshPartitionCache()
            reconcileSelection(against: newUTXOs)
        }
        .onChange(of: walletStore.walletLabelsRevision) { _, _ in
            refreshPartitionCache()
            reconcileSelection(against: walletStore.utxos)
        }
        .onChange(of: sortOrderRawValue) { _, _ in
            refreshPartitionCache()
        }
        .onChange(of: walletStore.isTravelLockActive) { _, isActive in
            if isActive && broadcastTxid == nil && !isSigningAndBroadcasting && !canRebroadcast {
                preparedPreview = nil
            }
        }
        .onDisappear {
            prepareTask?.cancel()
            prepareTask = nil
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
            if broadcastPhase != .broadcasting {
                broadcastTask?.cancel()
                broadcastTask = nil
            }
        }
    }

    private var navigationTitle: String {
        if broadcastTxid != nil {
            return "Consolidated"
        }
        if preparedPreview != nil {
            return "Review Consolidation"
        }
        return "Consolidate Coins"
    }

    // MARK: - Stage 1: Coin & Fee Selection

    private var selectionContent: some View {
        let snapshot = partition
        let activeSelection = draftSelection.intersection(snapshot.spendableOutpointSet)
        let selectedUTXOs = snapshot.unfrozenSpendable.filter { activeSelection.contains($0.outpoint) }
        let selectedOutpoints = selectedUTXOs.map(\.outpoint)
        let currentRate = effectiveFeeRateSatPerVb
        let assessment = ConsolidationPlanner.evaluate(
            utxos: walletStore.utxos,
            selectedOutpoints: selectedOutpoints,
            feeRateSatPerVb: currentRate,
            frozenOutpoints: walletStore.walletLabels.frozenOutpoints,
            scriptType: walletStore.activeScriptType
        )
        let recommendedConfirmed = ConsolidationPlanner.recommendedConfirmedOutpoints(
            from: walletStore.utxos,
            frozenOutpoints: walletStore.walletLabels.frozenOutpoints,
            feeRateSatPerVb: currentRate,
            scriptType: walletStore.activeScriptType,
            sortOrder: sortOrder
        )

        return Group {
            if walletStore.utxos.isEmpty {
                ScrollView {
                    WalletEmptyStateCard(
                        systemImage: "bitcoinsign.circle",
                        title: "No Coins Available",
                        message: "This wallet doesn't have any unspent coins to consolidate yet.",
                        accent: activeAccent
                    )
                    .padding(20)
                    .frame(maxWidth: 460)
                    .frame(maxWidth: .infinity)
                }
            } else {
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if activeNetwork.isTestNetwork {
                                TestNetworkBanner(network: activeNetwork)
                                    .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                            }

                            if isTravelLockBlocked {
                                TravelLockNoticeCallout(
                                    tone: walletStore.travelLockLoadFailed ? .danger : .locked,
                                    title: walletStore.travelLockLoadFailed ? "Travel Lock Verification Failed" : "Travel Lock Active",
                                    badge: "Blocked",
                                    message: walletStore.travelLockLoadFailed
                                        ? "Travel Lock could not be verified. Consolidating coins is paused until your device is unlocked."
                                        : "Consolidating coins is unavailable while Travel Lock is active."
                                )
                            }

                            Text("Select at least 2 coins to combine into a single output at a fresh receive address in this wallet.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 4)

                            feeRateSelectorCard

                            if let selectionNotice {
                                InfoCallout(
                                    style: .info,
                                    message: selectionNotice,
                                    onDismiss: { self.selectionNotice = nil }
                                )
                            }

                            if let prepareError {
                                InfoCallout(
                                    style: .warning,
                                    message: prepareError,
                                    onDismiss: { self.prepareError = nil }
                                )
                            }

                            if !snapshot.confirmed.isEmpty || !activeSelection.isEmpty {
                                quickActionsBar(
                                    recommendedConfirmed: recommendedConfirmed,
                                    activeSelection: activeSelection,
                                    feeRateSatPerVb: currentRate
                                )
                            }

                            if !snapshot.confirmed.isEmpty {
                                utxoSection(
                                    title: "Confirmed",
                                    utxos: snapshot.confirmed,
                                    activeSelection: activeSelection,
                                    feeRateSatPerVb: currentRate,
                                    isFrozenSection: false,
                                    footer: nil
                                )
                            }

                            if !snapshot.unconfirmed.isEmpty {
                                utxoSection(
                                    title: "Unconfirmed",
                                    utxos: snapshot.unconfirmed,
                                    activeSelection: activeSelection,
                                    feeRateSatPerVb: currentRate,
                                    isFrozenSection: false,
                                    footer: "Unconfirmed coins may delay confirmation. Incoming unconfirmed payments can be replaced by the sender until mined."
                                )
                            }

                            if !snapshot.frozen.isEmpty {
                                utxoSection(
                                    title: "Frozen",
                                    utxos: snapshot.frozen,
                                    activeSelection: activeSelection,
                                    feeRateSatPerVb: currentRate,
                                    isFrozenSection: true,
                                    footer: "Excluded from consolidation. Tap a coin to inspect or unfreeze it."
                                )
                            }

                            if !snapshot.immature.isEmpty {
                                utxoSection(
                                    title: "Immature",
                                    utxos: snapshot.immature,
                                    activeSelection: activeSelection,
                                    feeRateSatPerVb: currentRate,
                                    isFrozenSection: false,
                                    footer: "Newly mined coinbase coins require \(WalletUTXO.coinbaseMaturityConfirmations) confirmations before they can be spent."
                                )
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.top, 12)
                        .padding(.bottom, 24)
                        .frame(maxWidth: 560)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .keyboardDismissible {
                        isCustomFeeFocused = false
                    }
                    .onChange(of: editingNoteOutpointID) { _, newID in
                        if let newID {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                scrollProxy.scrollTo(newID, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .safeAreaInset(edge: .bottom) {
            if !walletStore.utxos.isEmpty {
                selectionStickyFooter(
                    selectedOutpoints: selectedOutpoints,
                    feeRateSatPerVb: currentRate,
                    assessment: assessment
                )
            }
        }
    }

    private var feeRateSelectorCard: some View {
        let suggestions = walletStore.feeSuggestions
        return WalletGroupedCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Network Fee")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if !suggestions.isLiveEstimate {
                        Text("Default estimates")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 8) {
                        feePresetPill(label: "Slow", rate: suggestions.economySatPerVb, preset: .economy)
                        feePresetPill(label: "Standard", rate: suggestions.normalSatPerVb, preset: .normal)
                        feePresetPill(label: "Fast", rate: suggestions.fastSatPerVb, preset: .fast)
                    }
                } else {
                    HStack(spacing: 8) {
                        feePresetPill(label: "Slow", rate: suggestions.economySatPerVb, preset: .economy)
                        feePresetPill(label: "Standard", rate: suggestions.normalSatPerVb, preset: .normal)
                        feePresetPill(label: "Fast", rate: suggestions.fastSatPerVb, preset: .fast)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("Custom")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        WalletInputContainer(
                            isFocused: isCustomFeeFocused || selectedFeePreset == .custom,
                            hasError: customFeeValidationMessage != nil,
                            minHeight: 44,
                            horizontalPadding: 12,
                            verticalPadding: 8,
                            accentColor: activeAccent
                        ) {
                            HStack(spacing: 6) {
                                TextField(
                                    "",
                                    text: $customFeeInput,
                                    prompt: Text("1")
                                        .foregroundStyle(WalletTheme.placeholderText)
                                )
                                .textFieldStyle(.plain)
                                .font(.body.monospacedDigit().weight(.semibold))
                                .focused($isCustomFeeFocused)
                                #if os(iOS)
                                .keyboardType(.numberPad)
                                #endif
                                .onChange(of: isCustomFeeFocused) { _, focused in
                                    if focused && selectedFeePreset != .custom {
                                        if customFeeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            customFeeInput = "\(effectiveFeeRateSatPerVb)"
                                        }
                                        selectedFeePreset = .custom
                                    }
                                }
                                .accessibilityLabel("Custom fee rate in satoshis per virtual byte")

                                Text("sat/vB")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if let validation = customFeeValidationMessage {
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
        let isSelected = (selectedFeePreset == preset)
        return Button {
            triggerLightHaptic()
            isCustomFeeFocused = false
            selectedFeePreset = preset
            prepareError = nil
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
            .foregroundStyle(isSelected ? primaryButtonInk : Color.primary)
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

    private func quickActionsBar(
        recommendedConfirmed: ConsolidationPlanner.ConfirmedSelectionRecommendation,
        activeSelection: Set<UTXOOutpoint>,
        feeRateSatPerVb: UInt64
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                quickActionPills(
                    recommendedConfirmed: recommendedConfirmed,
                    activeSelection: activeSelection,
                    feeRateSatPerVb: feeRateSatPerVb
                )
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 8) {
                quickActionPills(
                    recommendedConfirmed: recommendedConfirmed,
                    activeSelection: activeSelection,
                    feeRateSatPerVb: feeRateSatPerVb
                )
            }
        }
    }

    @ViewBuilder
    private func quickActionPills(
        recommendedConfirmed: ConsolidationPlanner.ConfirmedSelectionRecommendation,
        activeSelection: Set<UTXOOutpoint>,
        feeRateSatPerVb: UInt64
    ) -> some View {
        let recommendedSet = Set(recommendedConfirmed.selectedOutpoints)
        let matchesRecommended = !recommendedSet.isEmpty && activeSelection == recommendedSet

        if !partition.confirmed.isEmpty {
            WalletActionChip(
                matchesRecommended ? "Deselect All" : "Select All Confirmed",
                systemImage: matchesRecommended ? "xmark.circle" : "checkmark.circle"
            ) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    prepareError = nil
                    if matchesRecommended {
                        draftSelection.removeAll()
                        selectionNotice = nil
                    } else if recommendedSet.isEmpty && recommendedConfirmed.skippedUneconomicalCount > 0 {
                        draftSelection.removeAll()
                        selectionNotice = "All confirmed coins cost more in fee than their value at \(feeRateSatPerVb) sat/vB. Try a lower fee rate."
                    } else {
                        draftSelection = recommendedSet
                        if recommendedConfirmed.skippedUneconomicalCount > 0 {
                            let skipped = recommendedConfirmed.skippedUneconomicalCount
                            selectionNotice = "Skipped \(skipped) confirmed \(skipped == 1 ? "coin" : "coins") whose fee \u{2265} value at \(feeRateSatPerVb) sat/vB."
                        } else {
                            selectionNotice = nil
                        }
                    }
                }
                triggerLightHaptic()
            }
        }

        if !activeSelection.isEmpty && !matchesRecommended {
            WalletActionChip("Clear") {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    draftSelection.removeAll()
                    selectionNotice = nil
                    prepareError = nil
                }
                triggerLightHaptic()
            }
        }
    }

    private func utxoSection(
        title: String,
        utxos: [WalletUTXO],
        activeSelection: Set<UTXOOutpoint>,
        feeRateSatPerVb: UInt64,
        isFrozenSection: Bool,
        footer: String?
    ) -> some View {
        let sectionTotal = saturatingSum(utxos)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HStack(spacing: 5) {
                    if isFrozenSection {
                        Image(systemName: "snowflake")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(WalletTheme.textColor(for: WalletTheme.oceanMist, colorScheme: colorScheme))
                            .accessibilityHidden(true)
                    }
                    WalletSectionLabel(title)
                }
                Spacer(minLength: 8)
                Text("\(utxos.count) \u{00B7} \(formatAmount(sectionTotal))")
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .padding(.horizontal, 4)

            WalletGroupedCard {
                LazyVStack(spacing: 0) {
                    ForEach(Array(utxos.enumerated()), id: \.element.id) { index, utxo in
                        if index > 0 {
                            WalletRowDivider(leadingInset: 50)
                        }
                        let isRowFrozen = walletStore.isUTXOFrozen(utxo.outpoint)
                        let isEditingThisNote = editingNoteOutpointID == utxo.id
                        ConsolidationUTXORowView(
                            utxo: utxo,
                            displayUnit: displayUnit,
                            feeRateSatPerVb: feeRateSatPerVb,
                            isSelected: !isRowFrozen && activeSelection.contains(utxo.outpoint),
                            isFrozen: isRowFrozen,
                            effectiveLabel: walletStore.effectiveLabel(for: utxo),
                            explicitLabel: walletStore.explicitOutputLabel(for: utxo.outpoint),
                            isExpanded: expandedOutpointID == utxo.id,
                            isEditingNote: isEditingThisNote,
                            noteDraft: isEditingThisNote ? $noteDraft : .constant(""),
                            noteError: isEditingThisNote ? $noteError : .constant(nil),
                            isCopied: copiedOutpointID == utxo.id,
                            activeAccent: activeAccent,
                            accentTextColor: accentTextColor,
                            onToggleSelection: {
                                if isRowFrozen || utxo.isImmature {
                                    toggleExpand(for: utxo)
                                } else {
                                    toggleSelection(for: utxo)
                                }
                            },
                            onToggleFreeze: { toggleFreeze(for: utxo) },
                            onBeginEditNote: { beginEditNote(for: utxo) },
                            onSaveNote: { newText in saveNote(newText, for: utxo) },
                            onCancelEditNote: { cancelEditNote() },
                            onToggleExpand: { toggleExpand(for: utxo) },
                            onCopyOutpoint: { copyOutpoint(utxo.outpoint) },
                            onCopyAddress: {
                                ClipboardManager.shared.copyAddress(utxo.address)
                                triggerLightHaptic()
                            }
                        )
                    }
                }
            }

            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func selectionStickyFooter(
        selectedOutpoints: [UTXOOutpoint],
        feeRateSatPerVb: UInt64,
        assessment: ConsolidationAssessment
    ) -> some View {
        let totalDisplay: String = {
            let base = formatAmount(assessment.selectedTotalSatoshis)
            if assessment.selectedTotalSatoshis > 0,
               let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(
                   for: BitcoinAmount(satoshis: assessment.selectedTotalSatoshis),
                   approximate: true
               )
            {
                return "\(base) (\(fiat))"
            }
            return base
        }()

        let canPrepare = assessment.canConsolidate
            && customFeeValidationMessage == nil
            && !isTravelLockBlocked
            && !isPreparing

        return WalletStickyFooterBar(
            maxWidth: 560,
            horizontalPadding: 18,
            topPadding: 12,
            bottomPadding: 12
        ) {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(assessment.selectedCount) \(assessment.selectedCount == 1 ? "coin" : "coins") selected")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Text(totalDisplay)
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(assessment.selectedCount) \(assessment.selectedCount == 1 ? "coin" : "coins") selected")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(totalDisplay)
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    switch assessment.status {
                    case .noSpendableCoins:
                        let msg = walletStore.frozenUTXOs.isEmpty
                            ? "No spendable coins available to consolidate."
                            : "All spendable coins are frozen. Unfreeze at least 2 coins above."
                        Text(msg)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                    case .insufficientAvailableCoins:
                        let msg = walletStore.frozenUTXOs.isEmpty
                            ? "At least 2 spendable coins are needed to consolidate."
                            : "At least 2 unfrozen spendable coins are needed. Unfreeze another coin above."
                        Text(msg)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                    case .needsMoreSelected:
                        Text("Select at least 2 coins to consolidate into one output.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                    case .dustAfterFee(_, let estFee):
                        Label(
                            "Selected coins aren't enough for ~\(formatFeeOrDust(estFee)) fee at \(feeRateSatPerVb) sat/vB.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.footnote.monospacedDigit().weight(.medium))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)

                    case .ready(let includesTrusted, let includesUntrusted):
                        Text(
                            "Receives ~\(formatAmount(assessment.estimatedOutputSatoshis)) after ~\(formatFeeOrDust(assessment.estimatedFeeSatoshis)) fee"
                        )
                        .font(.footnote.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                        if includesUntrusted {
                            Label("Includes unconfirmed incoming coin", systemImage: "clock.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        } else if includesTrusted {
                            Label("Includes unconfirmed change", systemImage: "arrow.uturn.backward")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }

                    if assessment.uneconomicalSelectedCount > 0 {
                        let count = assessment.uneconomicalSelectedCount
                        Label(
                            "\(count) selected \(count == 1 ? "coin costs" : "coins cost") more in fee than its value at \(feeRateSatPerVb) sat/vB",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Button {
                    prepareConsolidation(outpoints: selectedOutpoints, feeRateSatPerVb: feeRateSatPerVb)
                } label: {
                    if isPreparing {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(primaryButtonInk)
                            Text("Preparing\u{2026}")
                        }
                    } else {
                        Text(
                            assessment.selectedCount < ConsolidationPlanner.minimumInputCount
                                ? "Select at Least 2 Coins"
                                : "Review Consolidation"
                        )
                    }
                }
                .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                .disabled(!canPrepare)
                #if os(macOS)
                .keyboardShortcut(.return, modifiers: .command)
                #endif
            }
        }
    }

    // MARK: - Stage 2: Review & Broadcast

    private func reviewContent(preview: PreparedConsolidationPreview) -> some View {
        let primaryNumeric = displayUnit == .sats
            ? BitcoinAmount.groupDigits(preview.amount.satoshis)
            : preview.amount.btcDecimalString()
        let primaryUnitLabel = displayUnit == .sats ? "sats" : "BTC"

        return ScrollView {
            VStack(spacing: 14) {
                if preview.network.isTestNetwork {
                    TestNetworkBanner(network: preview.network)
                        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                }

                if isTravelLockBlocked {
                    TravelLockNoticeCallout(
                        tone: walletStore.travelLockLoadFailed ? .danger : .locked,
                        title: walletStore.travelLockLoadFailed ? "Travel Lock Verification Failed" : "Travel Lock Active",
                        badge: "Blocked",
                        message: "Consolidating coins is unavailable while Travel Lock is active."
                    )
                }

                // Hero Output Amount Card
                WalletCard(compactPadding: 18, regularPadding: 22) {
                    VStack(spacing: 8) {
                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
                                preferSatsDisplay.toggle()
                            }
                            triggerLightHaptic()
                        } label: {
                            VStack(spacing: 4) {
                                ScaledBitcoinHeroAmount(
                                    signPrefix: "",
                                    numericText: primaryNumeric,
                                    unitLabel: primaryUnitLabel,
                                    baseSize: 36,
                                    minSize: 24,
                                    alignment: .center
                                )

                                Text(formatCounterpart(preview.amount.satoshis))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Consolidated amount \(primaryNumeric) \(primaryUnitLabel), \(formatCounterpart(preview.amount.satoshis))")
                        .accessibilityHint("Tap to switch between BTC and sats")

                        Text("Combines \(preview.inputCount) coins on-chain into 1 output at a new address in this wallet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }

                // Receipt Breakdown Card
                WalletGroupedCard {
                    VStack(spacing: 0) {
                        // Destination address (verified fresh external receive address in this wallet)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .center, spacing: 8) {
                                WalletSectionLabel("Destination")
                                Spacer(minLength: 8)
                                WalletStatusBadge(
                                    "Receive #\(preview.destinationDerivationIndex)",
                                    tone: .emerald,
                                    size: .compact,
                                    systemImage: "checkmark.shield.fill"
                                )
                            }

                            WalletAddressWell(
                                address: preview.destinationAddress,
                                centered: false,
                                fontSize: 16,
                                accentColor: activeAccent,
                                accessibilityPrefix: "New wallet address",
                                padding: 12
                            )
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)

                        WalletReceiptDivider(leadingInset: 16)

                        // Expandable Inputs row
                        VStack(spacing: 0) {
                            Button {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                    showInputsDetail.toggle()
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Text("Inputs")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    Spacer(minLength: 8)
                                    Text("\(preview.inputCount) coins \u{00B7} \(formatAmount(preview.totalInputAmount.satoshis))")
                                        .font(.subheadline.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.82)
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .rotationEffect(.degrees(showInputsDetail ? 90 : 0))
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .walletHoverHighlight()
                            .accessibilityLabel("Inputs, \(preview.inputCount) coins totaling \(formatAmount(preview.totalInputAmount.satoshis))")
                            .accessibilityValue(showInputsDetail ? "Expanded" : "Collapsed")
                            .accessibilityHint(showInputsDetail ? "Collapses input list" : "Expands input list")

                            if showInputsDetail {
                                WalletReceiptDivider(leadingInset: 16)
                                VStack(spacing: 8) {
                                    ForEach(preview.selectedInputs) { input in
                                        HStack(spacing: 8) {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(formatAmount(input.amount.satoshis))
                                                    .font(.footnote.monospacedDigit().weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                Text(input.outpoint.shortDisplay)
                                                    .font(.caption.monospaced())
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer(minLength: 8)
                                            if input.isUntrustedPending {
                                                WalletStatusBadge("Pending", tone: .amber, size: .compact)
                                            } else if input.isTrustedPending {
                                                WalletStatusBadge("Change", tone: .amber, size: .compact)
                                            }
                                            Button {
                                                copyOutpoint(input.outpoint)
                                            } label: {
                                                Image(systemName: copiedOutpointID == input.id ? "checkmark" : "doc.on.doc")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(copiedOutpointID == input.id ? WalletTheme.emerald : .secondary)
                                                    #if os(iOS)
                                                    .frame(minWidth: 44, minHeight: 44)
                                                    #else
                                                    .frame(minWidth: 36, minHeight: 36)
                                                    #endif
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("Copy input outpoint \(input.outpoint.shortDisplay)")
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(WalletTheme.recessedBackground)
                                        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                            }
                        }

                        WalletReceiptDivider(leadingInset: 16)

                        WalletReceiptRow(title: "Network fee", horizontalPadding: 16, verticalPadding: 12) {
                            VStack(alignment: .trailing, spacing: 2) {
                                let feeFiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: preview.fee, approximate: true)
                                Text(feeFiat.map { "\(preview.fee.formattedSats) (\($0))" } ?? preview.fee.formattedSats)
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                Text("\(preview.feeRateSatPerVb) sat/vB \u{00B7} \(preview.estimatedVsize) vB")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        WalletReceiptDivider(leadingInset: 16)

                        WalletReceiptRow(title: "Broadcast via", horizontalPadding: 16, verticalPadding: 12, alignment: .center) {
                            BroadcastRouteBadge(route: currentRoute)
                        }
                    }
                }

                // Review callouts (unconfirmed, high fee, Tor fallback, broadcast error)
                if preview.spendsUntrustedUnconfirmedInputs {
                    InfoCallout(
                        style: .warning,
                        title: "Includes unconfirmed incoming coin",
                        message: "This consolidation spends \(formatAmount(preview.untrustedUnconfirmedInputAmount.satoshis)) in unconfirmed incoming coins. If the sender replaces that transaction before it confirms, this consolidation may fail."
                    )
                }

                if let feeWarning = preview.feeWarning {
                    InfoCallout(
                        style: .warning,
                        title: "High network fee",
                        message: feeWarning
                    )
                }

                if let torDetail = torBroadcastFailureDetail {
                    VStack(alignment: .leading, spacing: 8) {
                        InfoCallout(
                            style: .warning,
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
                    InfoCallout(
                        style: .danger,
                        title: "Broadcast error",
                        message: broadcastError
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: WalletContentWidth.narrow)
            .frame(maxWidth: .infinity)
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .safeAreaInset(edge: .bottom) {
            reviewBottomActionBar(preview: preview)
        }
    }

    private func reviewBottomActionBar(preview: PreparedConsolidationPreview) -> some View {
        WalletStickyFooterBar(maxWidth: WalletContentWidth.narrow) {
            VStack(spacing: 10) {
                if torBroadcastFailureDetail != nil {
                    Button {
                        if canRebroadcast {
                            rebroadcastSameTransaction(allowDirectFallback: false)
                        } else {
                            confirmSignAndBroadcast(allowDirectFallback: false)
                        }
                    } label: {
                        reviewButtonLabel(title: "Retry over Tor")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(isSigningAndBroadcasting || isTravelLockBlocked)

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
                    .disabled(isSigningAndBroadcasting || isTravelLockBlocked)
                } else if canRebroadcast {
                    Button {
                        rebroadcastSameTransaction(allowDirectFallback: false)
                    } label: {
                        reviewButtonLabel(title: "Retry Broadcast")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(isSigningAndBroadcasting || isTravelLockBlocked)
                } else {
                    Button {
                        if preview.spendsUntrustedUnconfirmedInputs {
                            confirmUntrustedSpend = true
                        } else if preview.feeWarning != nil {
                            confirmHighFee = true
                        } else {
                            confirmSignAndBroadcast(allowDirectFallback: false)
                        }
                    } label: {
                        reviewButtonLabel(title: "Authorize & Consolidate")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(isSigningAndBroadcasting || isTravelLockBlocked)
                }
            }
        }
    }

    @ViewBuilder
    private func reviewButtonLabel(title: String) -> some View {
        if isSigningAndBroadcasting {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .tint(primaryButtonInk)
                Text(liveBroadcastPhaseText)
            }
        } else {
            Text(title)
        }
    }

    private var untrustedConfirmationDialogMessage: String {
        guard let preview = preparedPreview else {
            return "This consolidation includes unconfirmed incoming coins."
        }
        let base: String
        if preview.spendsTrustedPendingInputs && preview.trustedPendingInputAmount.satoshis > 0 {
            base = "This consolidation spends \(formatAmount(preview.untrustedUnconfirmedInputAmount.satoshis)) in unconfirmed incoming coins (plus \(formatAmount(preview.trustedPendingInputAmount.satoshis)) in unconfirmed change). If the sender replaces the incoming payment before it confirms, this transaction may fail."
        } else {
            base = "This consolidation spends an unconfirmed incoming coin (\(formatAmount(preview.untrustedUnconfirmedInputAmount.satoshis))). If the sender replaces it before it confirms, this transaction may fail."
        }
        if let feeWarning = preview.feeWarning {
            return "\(base)\n\n\(feeWarning)"
        }
        return base
    }

    // MARK: - Actions

    private func toggleSelection(for utxo: WalletUTXO) {
        guard utxo.isSpendable, !walletStore.isUTXOFrozen(utxo.outpoint) else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
            if draftSelection.contains(utxo.outpoint) {
                draftSelection.remove(utxo.outpoint)
            } else {
                draftSelection.insert(utxo.outpoint)
            }
            prepareError = nil
        }
        triggerLightHaptic()
    }

    private func toggleFreeze(for utxo: WalletUTXO) {
        do {
            let nowFrozen = try walletStore.toggleUTXOFrozen(for: utxo.outpoint)
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                if nowFrozen {
                    draftSelection.remove(utxo.outpoint)
                }
                if expandedOutpointID == utxo.id {
                    expandedOutpointID = nil
                }
                if editingNoteOutpointID == utxo.id {
                    editingNoteOutpointID = nil
                    noteError = nil
                }
                prepareError = nil
            }
            triggerLightHaptic()
            WalletAccessibility.announce(nowFrozen ? "Coin frozen and moved to Frozen section" : "Coin unfrozen and moved to Available section")
        } catch {
            prepareError = UserFacingError.message(for: error)
        }
    }

    private func toggleExpand(for utxo: WalletUTXO) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            if expandedOutpointID == utxo.id {
                expandedOutpointID = nil
                if editingNoteOutpointID == utxo.id {
                    editingNoteOutpointID = nil
                    noteError = nil
                }
            } else {
                expandedOutpointID = utxo.id
            }
        }
    }

    private func beginEditNote(for utxo: WalletUTXO) {
        noteDraft = walletStore.explicitOutputLabel(for: utxo.outpoint) ?? ""
        noteError = nil
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            expandedOutpointID = utxo.id
            editingNoteOutpointID = utxo.id
        }
    }

    private func saveNote(_ rawText: String, for utxo: WalletUTXO) {
        do {
            try walletStore.setOutputLabel(rawText, for: utxo.outpoint)
            noteError = nil
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                editingNoteOutpointID = nil
            }
            triggerLightHaptic()
        } catch {
            noteError = UserFacingError.message(for: error)
        }
    }

    private func cancelEditNote() {
        noteError = nil
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            editingNoteOutpointID = nil
        }
    }

    private func reconcileSelection(against latestUTXOs: [WalletUTXO]) {
        let liveSpendable = Set(
            latestUTXOs
                .filter { $0.isSpendable && !walletStore.isUTXOFrozen($0.outpoint) }
                .map(\.outpoint)
        )

        if !draftSelection.isEmpty {
            let pruned = draftSelection.intersection(liveSpendable)
            if pruned.count != draftSelection.count {
                let removedFrozen = draftSelection.subtracting(pruned).contains { walletStore.isUTXOFrozen($0) }
                draftSelection = pruned
                if !removedFrozen {
                    selectionNotice = "A selected coin is no longer available and was removed from your selection."
                }
            }
        }

        if let preview = preparedPreview,
           broadcastTxid == nil,
           !isSigningAndBroadcasting,
           !canRebroadcast,
           preview.selectedInputs.contains(where: { !liveSpendable.contains($0.outpoint) })
        {
            preparedPreview = nil
            selectionNotice = "One of your selected coins changed or was frozen. Review your selection again."
        }
    }

    private func returnToCoinSelection() {
        broadcastError = nil
        torBroadcastFailureDetail = nil
        showTorFailureDetails = false
        preparedPreview = nil
    }

    private func prepareConsolidation(outpoints: [UTXOOutpoint], feeRateSatPerVb: UInt64) {
        guard !isPreparing, !isSigningAndBroadcasting else { return }
        isCustomFeeFocused = false
        prepareError = nil
        broadcastError = nil
        torBroadcastFailureDetail = nil
        showTorFailureDetails = false
        broadcastPhase = .preparing

        prepareTask?.cancel()
        prepareTask = Task {
            defer {
                if broadcastPhase == .preparing {
                    broadcastPhase = .idle
                }
                prepareTask = nil
            }
            do {
                let preview = try await walletStore.prepareConsolidation(
                    outpoints: outpoints,
                    feeRateSatPerVb: feeRateSatPerVb
                )
                guard !Task.isCancelled else { return }
                showInputsDetail = preview.spendsUnconfirmedInputs
                preparedPreview = preview
                triggerLightHaptic()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                prepareError = UserFacingError.message(for: error)
            }
        }
    }

    private func confirmSignAndBroadcast(allowDirectFallback: Bool) {
        guard !isSigningAndBroadcasting, let preview = preparedPreview else { return }
        activeAttemptUsesDirectFallback = allowDirectFallback
        broadcastPhase = .authorizing
        broadcastError = nil

        let authNetworkSuffix = preview.network == .mainnet ? "" : " on \(preview.network.displayName)"
        let reason = "Consolidate \(preview.inputCount) coins (\(formatAmount(preview.amount.satoshis)))\(authNetworkSuffix)"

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
                let (txid, route) = try await walletStore.signAndBroadcastConsolidation(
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

        let authNetworkSuffix = activeNetwork == .mainnet ? "" : " on \(activeNetwork.displayName)"

        broadcastTask?.cancel()
        broadcastTask = Task {
            defer {
                broadcastPhase = .idle
                activeAttemptUsesDirectFallback = false
                broadcastTask = nil
            }

            let auth = await appLockManager.authenticateForSend(
                reason: "Retry broadcasting consolidation\(authNetworkSuffix)",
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

    private func copyOutpoint(_ outpoint: UTXOOutpoint) {
        ClipboardManager.shared.copy(outpoint.id, isSensitive: false)
        triggerLightHaptic()
        copiedOutpointID = outpoint.id
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            copiedOutpointID = nil
        }
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

// MARK: - Consolidation UTXO Row

private struct ConsolidationUTXORowView: View {
    let utxo: WalletUTXO
    let displayUnit: BitcoinAmount.Unit
    let feeRateSatPerVb: UInt64
    let isSelected: Bool
    let isFrozen: Bool
    let effectiveLabel: EffectiveLabel?
    let explicitLabel: String?
    let isExpanded: Bool
    let isEditingNote: Bool
    @Binding var noteDraft: String
    @Binding var noteError: String?
    let isCopied: Bool
    let activeAccent: Color
    let accentTextColor: Color
    let onToggleSelection: () -> Void
    let onToggleFreeze: () -> Void
    let onBeginEditNote: () -> Void
    let onSaveNote: (String) -> Void
    let onCancelEditNote: () -> Void
    let onToggleExpand: () -> Void
    let onCopyOutpoint: () -> Void
    let onCopyAddress: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var oceanTextColor: Color {
        WalletTheme.textColor(for: WalletTheme.oceanMist, colorScheme: colorScheme)
    }

    private func formatAmount(_ satoshis: UInt64) -> String {
        let amount = BitcoinAmount(satoshis: satoshis)
        return displayUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
    }

    private func formatCounterpart(_ satoshis: UInt64) -> String {
        let amount = BitcoinAmount(satoshis: satoshis)
        let counterpart = displayUnit == .sats ? amount.cleanBTCDisplay : amount.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: amount) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    private func abbreviatedAddress(_ address: String) -> String {
        guard address.count > 16 else { return address }
        return "\(address.prefix(8))\u{2026}\(address.suffix(6))"
    }

    var body: some View {
        let isUneconomical = !isFrozen && utxo.isSpendable && utxo.isUneconomical(
            atFeeRateSatPerVb: feeRateSatPerVb,
            scriptType: walletStore.activeScriptType
        )

        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 0) {
                Button(action: onToggleSelection) {
                    HStack(alignment: .center, spacing: 12) {
                        selectionIndicator

                        VStack(alignment: .leading, spacing: 4) {
                            if dynamicTypeSize.isAccessibilitySize {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(formatAmount(utxo.amount.satoshis))
                                        .font(.body.monospacedDigit().weight(.semibold))
                                        .foregroundStyle((utxo.isImmature || isFrozen) ? .secondary : .primary)
                                    statusBadge
                                }
                            } else {
                                HStack(alignment: .center, spacing: 8) {
                                    Text(formatAmount(utxo.amount.satoshis))
                                        .font(.body.monospacedDigit().weight(.semibold))
                                        .foregroundStyle((utxo.isImmature || isFrozen) ? .secondary : .primary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.82)

                                    Spacer(minLength: 6)

                                    statusBadge
                                }
                            }

                            if let effectiveLabel {
                                HStack(spacing: 5) {
                                    Image(systemName: "note.text")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(effectiveLabel.isInherited ? Color.secondary : accentTextColor)
                                        .accessibilityHidden(true)

                                    Text(effectiveLabel.text)
                                        .font(.footnote.weight(effectiveLabel.isInherited ? .regular : .medium))
                                        .foregroundStyle(effectiveLabel.isInherited ? .secondary : .primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }

                            Text(formatCounterpart(utxo.amount.satoshis))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)

                            HStack(spacing: 6) {
                                Text(abbreviatedAddress(utxo.address))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                chainTag
                            }

                            if isUneconomical {
                                WalletStatusBadge(
                                    "Fee \u{2265} value",
                                    tone: .amber,
                                    size: .compact,
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 4)
                    .padding(.vertical, 12)
                    .frame(minHeight: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(accessibilityLabel(isUneconomical: isUneconomical)))
                .accessibilityHint(
                    isFrozen
                        ? "Frozen coin excluded from consolidation. Double tap to view details, unfreeze, or edit note."
                        : (utxo.isImmature
                            ? "Immature coinbase output cannot be spent yet. Double tap to view details, edit note, or freeze."
                            : "Double tap to toggle coin selection")
                )
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityAction(named: isFrozen ? "Unfreeze coin" : "Freeze coin", onToggleFreeze)

                Menu {
                    rowMenuItems
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.secondary)
                        #if os(macOS)
                        .frame(width: 34, height: 34)
                        #else
                        .frame(minWidth: 44, minHeight: 44)
                        #endif
                        .contentShape(Rectangle())
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.trailing, 8)
                .help(isFrozen ? "Unfreeze coin, edit note, or view details" : "Freeze coin, edit note, or view details")
                #else
                .padding(.trailing, 4)
                #endif
                .accessibilityLabel("Actions for \(formatAmount(utxo.amount.satoshis)) coin")
                .accessibilityHint(
                    isFrozen
                        ? "Unfreeze coin, edit note, view details, or copy outpoint"
                        : "Freeze coin, edit note, view details, or copy outpoint"
                )
            }
            .walletHoverHighlight(opacity: 0.035)
            .contextMenu {
                rowMenuItems
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 8) {
                            Text("Note")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            if !isEditingNote {
                                Button(explicitLabel == nil ? "Add Note" : "Edit Note", action: onBeginEditNote)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(accentTextColor)
                                    .buttonStyle(.plain)
                                    #if os(iOS)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 12)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                    #endif
                                    .accessibilityLabel(explicitLabel == nil ? "Add note" : "Edit note")
                            }
                        }

                        if isEditingNote {
                            if explicitLabel == nil, let inherited = effectiveLabel, inherited.isInherited {
                                Text("\(inherited.inheritedSourceCaption ?? "Inherited"): \"\(inherited.text)\"")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            InlineNoteEditorView(
                                placeholder: "e.g., Exchange withdrawal",
                                footerNote: nil,
                                activeAccent: activeAccent,
                                draftText: $noteDraft,
                                errorMessage: $noteError,
                                onSave: onSaveNote,
                                onCancel: onCancelEditNote
                            )
                        } else if let effectiveLabel {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(effectiveLabel.text)
                                    .font(.footnote)
                                    .foregroundStyle(effectiveLabel.isInherited ? .secondary : .primary)
                                    .fixedSize(horizontal: false, vertical: true)

                                if let caption = effectiveLabel.inheritedSourceCaption {
                                    Text(caption)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Text("No note")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider().opacity(0.45)

                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 8) {
                            freezeActionChip

                            Spacer(minLength: 8)

                            copyOutpointActionChip
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            freezeActionChip
                            copyOutpointActionChip
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Outpoint")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(utxo.outpoint.id)
                            .font(.caption.monospaced().weight(.medium))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let path = utxo.derivationPath {
                        HStack(spacing: 6) {
                            Text("Path")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(path)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    if let timestamp = utxo.timestamp {
                        HStack(spacing: 6) {
                            Text(utxo.isConfirmed ? "Confirmed" : "First seen")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(timestamp.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WalletTheme.recessedBackground)
                .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
                .transition(.opacity)
            }
        }
        .background(isSelected ? activeAccent.opacity(0.06) : Color.clear)
        .opacity((utxo.isImmature && !isFrozen) ? 0.65 : 1.0)
    }

    @ViewBuilder
    private var rowMenuItems: some View {
        Button(action: onToggleFreeze) {
            Label(
                isFrozen ? "Unfreeze Coin" : "Freeze Coin",
                systemImage: isFrozen ? "snowflake.slash" : "snowflake"
            )
        }

        Button(action: onBeginEditNote) {
            Label(explicitLabel == nil ? "Add Note" : "Edit Note", systemImage: "note.text")
        }

        Button(action: onToggleExpand) {
            Label(
                isExpanded ? "Hide Details" : "Coin Details",
                systemImage: isExpanded ? "info.circle.fill" : "info.circle"
            )
        }

        Divider()

        Button(action: onCopyOutpoint) {
            Label("Copy Outpoint (\(utxo.outpoint.shortDisplay))", systemImage: "doc.on.doc")
        }

        Button(action: onCopyAddress) {
            Label("Copy Address", systemImage: "doc.on.doc")
        }
    }

    private var freezeActionChip: some View {
        WalletActionChip(
            isFrozen ? "Unfreeze Coin" : "Freeze Coin",
            systemImage: isFrozen ? "snowflake.slash" : "snowflake",
            accent: isFrozen ? WalletTheme.oceanMist : nil,
            isActive: isFrozen,
            accessibilityLabel: isFrozen ? "Unfreeze coin" : "Freeze coin",
            accessibilityHint: isFrozen
                ? "Allows this coin to be included in consolidation and spending"
                : "Excludes this coin from consolidation and automatic sends",
            action: onToggleFreeze
        )
    }

    private var copyOutpointActionChip: some View {
        WalletActionChip(
            isCopied ? "Copied" : "Copy Outpoint",
            systemImage: isCopied ? "checkmark" : "doc.on.doc",
            accent: isCopied ? WalletTheme.emerald : nil,
            isActive: isCopied,
            accessibilityLabel: "Copy outpoint \(utxo.outpoint.id)",
            action: onCopyOutpoint
        )
    }

    private var selectionIndicator: some View {
        Group {
            if isFrozen {
                Image(systemName: "snowflake")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(oceanTextColor)
            } else if utxo.isImmature {
                Image(systemName: "lock.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(
                        WalletTheme.onFilledAccentInk(for: activeAccent, colorScheme: colorScheme),
                        activeAccent
                    )
            } else {
                Image(systemName: "circle")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var chainTag: some View {
        if utxo.chain == .change {
            Text("Change #\(utxo.derivationIndex)")
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(WalletTheme.recessedBackground)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 0.75)
                )
        } else {
            Text("Receive #\(utxo.derivationIndex)")
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch utxo.confirmationStatus {
        case .confirmed(let confirmations, _):
            if confirmations >= WalletTransactionItem.finalityConfirmations {
                WalletStatusBadge("Confirmed", tone: .emerald, size: .compact, systemImage: "checkmark")
            } else {
                let progress = Double(min(confirmations, WalletTransactionItem.finalityConfirmations))
                    / Double(WalletTransactionItem.finalityConfirmations)
                WalletStatusBadge(
                    "\(confirmations)/\(WalletTransactionItem.finalityConfirmations)",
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
            WalletStatusBadge(
                "\(utxo.remainingMaturityConfirmations) blocks left",
                tone: .neutral,
                size: .compact,
                systemImage: "hourglass"
            )
        }
    }

    private func accessibilityLabel(isUneconomical: Bool) -> AttributedString {
        var result = AttributedString()
        func appendSegment(_ text: String) {
            if !result.characters.isEmpty {
                result.append(AttributedString(", "))
            }
            result.append(AttributedString(text))
        }

        appendSegment(formatAmount(utxo.amount.satoshis))
        if isFrozen {
            appendSegment("Frozen")
        }
        switch utxo.confirmationStatus {
        case .confirmed(let confs, _):
            if confs >= WalletTransactionItem.finalityConfirmations {
                appendSegment("Confirmed")
            } else {
                appendSegment("\(confs) of \(WalletTransactionItem.finalityConfirmations) confirmations")
            }
        case .trustedPending:
            appendSegment("Pending change")
        case .untrustedPending:
            appendSegment("Pending incoming")
        case .immature:
            appendSegment("Immature, \(utxo.remainingMaturityConfirmations) blocks remaining")
        }
        if let effectiveLabel {
            appendSegment("Note: \(effectiveLabel.text)")
        }
        appendSegment("\(utxo.chain == .change ? "Change" : "Receive") address ")
        var addrSegment = AttributedString(abbreviatedAddress(utxo.address))
        var spellAttrs = AttributeContainer()
        spellAttrs[AttributeScopes.AccessibilityAttributes.SpellOutAttribute.self] = true
        addrSegment.mergeAttributes(spellAttrs)
        result.append(addrSegment)
        if isUneconomical {
            appendSegment("Fee exceeds or equals coin value")
        }
        if !utxo.isImmature && !isFrozen && !isSelected {
            appendSegment("Not selected")
        }
        return result
    }
}

// MARK: - Stage 3: Consolidation Broadcast Receipt

private struct ConsolidationSuccessView: View {
    let txid: String
    let preview: PreparedConsolidationPreview
    let route: BroadcastRoute
    let displayUnit: BitcoinAmount.Unit
    let onDone: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var activeAccent: Color {
        WalletTheme.accentColor(for: preview.network)
    }

    private var badgeRoute: BroadcastRouteBadge.Route {
        switch route {
        case .tor: return .tor
        case .directTLS: return .directTLS
        case .localNode: return .localNode
        }
    }

    private func formatAmount(_ amount: BitcoinAmount) -> String {
        displayUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if preview.network.isTestNetwork {
                    TestNetworkBanner(network: preview.network)
                        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                }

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

                    Text("Coins Consolidated")
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)

                    Text("Combined \(preview.inputCount) coins into \(formatAmount(preview.amount)) at a fresh address in this wallet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 12)

                WalletGroupedCard {
                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                WalletSectionLabel("Destination")
                                Spacer(minLength: 8)
                                WalletStatusBadge(
                                    "Receive #\(preview.destinationDerivationIndex)",
                                    tone: .emerald,
                                    size: .compact
                                )
                            }
                            WalletAddressWell(
                                address: preview.destinationAddress,
                                centered: false,
                                fontSize: 15.5,
                                accentColor: activeAccent,
                                accessibilityPrefix: "New wallet address",
                                padding: 12
                            )
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)

                        WalletReceiptDivider(leadingInset: 16)

                        WalletReceiptRow(title: "Consolidated", horizontalPadding: 16, verticalPadding: 12) {
                            Text("\(preview.inputCount) coins \u{2192} 1 output")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.primary)
                        }

                        WalletReceiptDivider(leadingInset: 16)

                        WalletReceiptRow(title: "Network fee", horizontalPadding: 16, verticalPadding: 12) {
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

                        WalletReceiptDivider(leadingInset: 16)

                        WalletReceiptRow(title: "Broadcast via", horizontalPadding: 16, verticalPadding: 12, alignment: .center) {
                            BroadcastRouteBadge(route: badgeRoute)
                        }

                        WalletReceiptDivider(leadingInset: 16)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Transaction ID")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(txid)
                                .font(.callout.monospaced())
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(
                                    WalletAccessibility.spelledOutIdentifier(
                                        prefix: "Transaction ID",
                                        identifier: txid
                                    )
                                )
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)

                        Group {
                            if dynamicTypeSize.isAccessibilitySize {
                                VStack(spacing: 10) {
                                    CopyFeedbackButton(
                                        title: "Copy TXID",
                                        copiedTitle: "Copied",
                                        value: txid,
                                        copyKind: .publicText,
                                        style: .secondary(height: 46, fullWidth: true)
                                    )
                                    ExplorerLinkButton(txid: txid, network: preview.network)
                                        .buttonStyle(WalletSecondaryButtonStyle(height: 46, fullWidth: true))
                                }
                            } else {
                                HStack(spacing: 10) {
                                    CopyFeedbackButton(
                                        title: "Copy TXID",
                                        copiedTitle: "Copied",
                                        value: txid,
                                        copyKind: .publicText,
                                        style: .secondary(height: 46, fullWidth: true)
                                    )
                                    ExplorerLinkButton(txid: txid, network: preview.network)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                        .buttonStyle(WalletSecondaryButtonStyle(height: 46, fullWidth: true))
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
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
            WalletStickyFooterBar(maxWidth: WalletContentWidth.narrow) {
                Button("Done", action: onDone)
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
