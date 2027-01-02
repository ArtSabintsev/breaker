import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

/// Sheet for manually selecting specific coins (UTXOs) to spend from the active wallet.
struct CoinSelectionSheet: View {
    let displayUnit: BitcoinAmount.Unit
    let feeRateSatPerVb: UInt64
    let requestedAmountSatoshis: UInt64?
    let isSendMax: Bool
    let recipientAddress: String?
    let initialSelection: Set<UTXOOutpoint>
    let isCurrentlyManual: Bool
    let onApplyManual: ([UTXOOutpoint]) -> Void
    let onUseAutomatic: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @AppStorage("breaker.coinSelectionSortOrder") private var sortOrderRawValue: String = WalletUTXOSortOrder.largestFirst.rawValue
    @State private var draftSelection: Set<UTXOOutpoint>
    @State private var expandedOutpointID: String?
    @State private var editingNoteOutpointID: String?
    @State private var noteDraft: String = ""
    @State private var noteError: String?
    @State private var copiedOutpointID: String?
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var staleSelectionNotice: String?
    @State private var cachedPartitionKey: UTXOPartitionKey?
    @State private var cachedPartition: UTXOPartitionSnapshot = .empty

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

    private var sortOrder: WalletUTXOSortOrder {
        get { WalletUTXOSortOrder(rawValue: sortOrderRawValue) ?? .largestFirst }
        nonmutating set { sortOrderRawValue = newValue.rawValue }
    }

    private static let selectableSortOrders: [WalletUTXOSortOrder] = [
        .largestFirst,
        .smallestFirst,
        .newestFirst,
        .oldestFirst,
    ]

    init(
        displayUnit: BitcoinAmount.Unit,
        feeRateSatPerVb: UInt64,
        requestedAmountSatoshis: UInt64?,
        isSendMax: Bool,
        recipientAddress: String?,
        initialSelection: Set<UTXOOutpoint>,
        isCurrentlyManual: Bool,
        onApplyManual: @escaping ([UTXOOutpoint]) -> Void,
        onUseAutomatic: @escaping () -> Void
    ) {
        self.displayUnit = displayUnit
        self.feeRateSatPerVb = max(1, feeRateSatPerVb)
        self.requestedAmountSatoshis = requestedAmountSatoshis
        self.isSendMax = isSendMax
        self.recipientAddress = recipientAddress
        self.initialSelection = initialSelection
        self.isCurrentlyManual = isCurrentlyManual
        self.onApplyManual = onApplyManual
        self.onUseAutomatic = onUseAutomatic
        self._draftSelection = State(initialValue: initialSelection)
    }

    // MARK: - Derived State

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: walletStore.serverConfig.network, colorScheme: colorScheme)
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

    private var confirmedUTXOs: [WalletUTXO] { partition.confirmed }
    private var unconfirmedUTXOs: [WalletUTXO] { partition.unconfirmed }
    private var frozenUTXOs: [WalletUTXO] { partition.frozen }
    private var immatureUTXOs: [WalletUTXO] { partition.immature }
    private var spendableOutpointSet: Set<UTXOOutpoint> { partition.spendableOutpointSet }
    private var confirmedOutpointSet: Set<UTXOOutpoint> { partition.confirmedOutpointSet }

    private var effectiveDraftSelection: Set<UTXOOutpoint> {
        draftSelection.intersection(spendableOutpointSet)
    }

    private var orderedSelectedUTXOs: [WalletUTXO] {
        let active = effectiveDraftSelection
        return partition.unfrozenSpendable.filter { active.contains($0.outpoint) }
    }

    private var orderedSelectedOutpoints: [UTXOOutpoint] {
        orderedSelectedUTXOs.map(\.outpoint)
    }

    private var selectedCount: Int {
        orderedSelectedUTXOs.count
    }

    private var selectedTotalSats: UInt64 {
        var total: UInt64 = 0
        for utxo in orderedSelectedUTXOs {
            let (sum, overflow) = total.addingReportingOverflow(utxo.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return total
    }

    private var selectedIncludesUntrustedPending: Bool {
        orderedSelectedUTXOs.contains(where: \.isUntrustedPending)
    }

    private var selectedIncludesTrustedPending: Bool {
        orderedSelectedUTXOs.contains(where: \.isTrustedPending)
    }

    private var allConfirmedSelected: Bool {
        !confirmedOutpointSet.isEmpty && effectiveDraftSelection == confirmedOutpointSet
    }

    private var assessment: SendFundingAssessment {
        SendFundingAssessment.evaluate(
            utxos: walletStore.utxos,
            coinSelection: .manual(outpoints: orderedSelectedOutpoints),
            requestedAmountSatoshis: isSendMax ? nil : requestedAmountSatoshis,
            isSendMax: isSendMax,
            feeRateSatPerVb: feeRateSatPerVb,
            recipientAddress: recipientAddress,
            frozenOutpoints: walletStore.walletLabels.frozenOutpoints,
            scriptType: walletStore.activeScriptType
        )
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
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: amount) {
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

    private func abbreviatedAddress(_ address: String) -> String {
        guard address.count > 16 else { return address }
        return "\(address.prefix(8))\u{2026}\(address.suffix(6))"
    }

    // MARK: - Body

    var body: some View {
        let snapshot = partition
        let activeSelection = draftSelection.intersection(snapshot.spendableOutpointSet)
        let selectedUTXOs = snapshot.unfrozenSpendable.filter { activeSelection.contains($0.outpoint) }
        let selectedOutpoints = selectedUTXOs.map(\.outpoint)
        let totalSelectedSats = saturatingSum(selectedUTXOs)
        let hasUntrustedSelected = selectedUTXOs.contains(where: \.isUntrustedPending)
        let hasTrustedSelected = selectedUTXOs.contains(where: \.isTrustedPending)
        let currentAssessment = SendFundingAssessment.evaluate(
            utxos: walletStore.utxos,
            coinSelection: .manual(outpoints: selectedOutpoints),
            requestedAmountSatoshis: isSendMax ? nil : requestedAmountSatoshis,
            isSendMax: isSendMax,
            feeRateSatPerVb: feeRateSatPerVb,
            recipientAddress: recipientAddress,
            frozenOutpoints: walletStore.walletLabels.frozenOutpoints,
            scriptType: walletStore.activeScriptType
        )

        NavigationStack {
            Group {
                if walletStore.utxos.isEmpty {
                    ScrollView {
                        WalletEmptyStateCard(
                            systemImage: "bitcoinsign.circle",
                            title: "No Coins Available",
                            message: "This wallet doesn't have any unspent coins to select yet.",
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
                            if let staleSelectionNotice {
                                InfoCallout(
                                    style: .warning,
                                    message: staleSelectionNotice,
                                    onDismiss: { self.staleSelectionNotice = nil }
                                )
                            }

                            if !isCurrentlyManual {
                                Text("Automatic selects confirmed coins for lowest fee. Pick coins below to override.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 4)
                            }

                            if snapshot.unfrozenSpendable.count > 1 || !activeSelection.isEmpty {
                                quickActionsBar(snapshot: snapshot, activeSelection: activeSelection)
                            }

                            if !snapshot.confirmed.isEmpty {
                                utxoSection(
                                    title: "Confirmed",
                                    utxos: snapshot.confirmed,
                                    activeSelection: activeSelection,
                                    isFrozenSection: false,
                                    footer: nil
                                )
                            }

                            if !snapshot.unconfirmed.isEmpty {
                                utxoSection(
                                    title: "Unconfirmed",
                                    utxos: snapshot.unconfirmed,
                                    activeSelection: activeSelection,
                                    isFrozenSection: false,
                                    footer: "Unconfirmed coins may delay confirmation. Incoming unconfirmed payments can be replaced by the sender until mined."
                                )
                            }

                            if !snapshot.frozen.isEmpty {
                                utxoSection(
                                    title: "Frozen",
                                    utxos: snapshot.frozen,
                                    activeSelection: activeSelection,
                                    isFrozenSection: true,
                                    footer: "Excluded from automatic sends and Send Max. Tap a coin to inspect or unfreeze it."
                                )
                            }

                            if !snapshot.immature.isEmpty {
                                utxoSection(
                                    title: "Immature",
                                    utxos: snapshot.immature,
                                    activeSelection: activeSelection,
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
                    CoinSelectionStickySummaryBar(
                        displayUnit: displayUnit,
                        feeRateSatPerVb: feeRateSatPerVb,
                        requestedAmountSatoshis: requestedAmountSatoshis,
                        isSendMax: isSendMax,
                        isCurrentlyManual: isCurrentlyManual,
                        activeAccent: activeAccent,
                        selectedCount: selectedUTXOs.count,
                        selectedTotalSats: totalSelectedSats,
                        selectedIncludesUntrustedPending: hasUntrustedSelected,
                        selectedIncludesTrustedPending: hasTrustedSelected,
                        assessment: currentAssessment,
                        onApply: {
                            guard !selectedOutpoints.isEmpty else { return }
                            triggerLightHaptic()
                            onApplyManual(selectedOutpoints)
                            dismiss()
                        },
                        onUseAutomatic: {
                            triggerLightHaptic()
                            onUseAutomatic()
                            dismiss()
                        }
                    )
                }
            }
            .navigationTitle("Select Coins")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }

                if !walletStore.utxos.isEmpty {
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
        .walletSheetSizing(.form)
        .onAppear {
            refreshPartitionCache()
        }
        .onChange(of: walletStore.utxos) { _, newUTXOs in
            refreshPartitionCache()
            reconcileDraftSelection(against: newUTXOs)
        }
        .onChange(of: walletStore.walletLabelsRevision) { _, _ in
            refreshPartitionCache()
            reconcileDraftSelection(against: walletStore.utxos)
        }
        .onChange(of: sortOrderRawValue) { _, _ in
            refreshPartitionCache()
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    // MARK: - Quick Actions Strip

    private func quickActionsBar(
        snapshot: UTXOPartitionSnapshot,
        activeSelection: Set<UTXOOutpoint>
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                quickActionPills(snapshot: snapshot, activeSelection: activeSelection)
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 8) {
                quickActionPills(snapshot: snapshot, activeSelection: activeSelection)
            }
        }
    }

    @ViewBuilder
    private func quickActionPills(
        snapshot: UTXOPartitionSnapshot,
        activeSelection: Set<UTXOOutpoint>
    ) -> some View {
        let allConfirmed = !snapshot.confirmedOutpointSet.isEmpty
            && activeSelection == snapshot.confirmedOutpointSet
        if !snapshot.confirmedOutpointSet.isEmpty {
            WalletActionChip(
                allConfirmed ? "Deselect All" : "Select All Confirmed",
                systemImage: allConfirmed ? "xmark.circle" : "checkmark.circle"
            ) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    if allConfirmed {
                        draftSelection.removeAll()
                    } else {
                        draftSelection = snapshot.confirmedOutpointSet
                    }
                    staleSelectionNotice = nil
                }
                triggerLightHaptic()
            }
        }

        if !activeSelection.isEmpty && !allConfirmed {
            WalletActionChip("Clear") {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    draftSelection.removeAll()
                    staleSelectionNotice = nil
                }
                triggerLightHaptic()
            }
        }
    }

    // MARK: - Section & UTXO Rows

    private func utxoSection(
        title: String,
        utxos: [WalletUTXO],
        activeSelection: Set<UTXOOutpoint>,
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
                        CoinSelectionUTXORowView(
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
                            onCopyOutpoint: { copyOutpoint(utxo) },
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

    // MARK: - Actions

    private func toggleSelection(for utxo: WalletUTXO) {
        guard utxo.isSpendable, !walletStore.isUTXOFrozen(utxo.outpoint) else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
            if draftSelection.contains(utxo.outpoint) {
                draftSelection.remove(utxo.outpoint)
            } else {
                draftSelection.insert(utxo.outpoint)
            }
            staleSelectionNotice = nil
        }
        triggerLightHaptic()
    }

    private func toggleFreeze(for utxo: WalletUTXO) {
        let wasFrozen = walletStore.isUTXOFrozen(utxo.outpoint)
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
                if wasFrozen != nowFrozen {
                    staleSelectionNotice = nil
                }
            }
            triggerLightHaptic()
            WalletAccessibility.announce(nowFrozen ? "Coin frozen and moved to Frozen section" : "Coin unfrozen and moved to Available section")
        } catch {
            staleSelectionNotice = UserFacingError.message(for: error)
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

    private func reconcileDraftSelection(against latestUTXOs: [WalletUTXO]) {
        guard !draftSelection.isEmpty else { return }
        let liveSpendable = Set(
            latestUTXOs
                .filter { $0.isSpendable && !walletStore.isUTXOFrozen($0.outpoint) }
                .map(\.outpoint)
        )
        let pruned = draftSelection.intersection(liveSpendable)
        if pruned.count != draftSelection.count {
            let removedFrozen = draftSelection.subtracting(pruned).contains { walletStore.isUTXOFrozen($0) }
            draftSelection = pruned
            if !removedFrozen {
                staleSelectionNotice = "A selected coin is no longer available and was removed from your selection."
            }
        }
    }

    private func copyOutpoint(_ utxo: WalletUTXO) {
        ClipboardManager.shared.copy(utxo.outpoint.id, isSensitive: false)
        triggerLightHaptic()
        copiedOutpointID = utxo.id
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

// MARK: - Extracted CoinSelectionSheet Subviews

private struct CoinSelectionUTXORowView: View {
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

                                if !walletStore.isImportedKeyWallet {
                                    chainTag
                                }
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
                        ? "Frozen coin excluded from spending. Double tap to view details, unfreeze, or edit note."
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
                    // Inline Note section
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
                                placeholder: "e.g., Exchange withdrawal \u{2013} KYC",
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
                ? "Allows this coin to be spent again"
                : "Excludes this coin from automatic sends and Send Max",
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
        func appendSegment(_ text: String, spellOut: Bool = false) {
            if !result.characters.isEmpty {
                result.append(AttributedString(", "))
            }
            var segment = AttributedString(text)
            if spellOut {
                var attrs = AttributeContainer()
                attrs[AttributeScopes.AccessibilityAttributes.SpellOutAttribute.self] = true
                segment.mergeAttributes(attrs)
            }
            result.append(segment)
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
        if !walletStore.isImportedKeyWallet {
            appendSegment("\(utxo.chain == .change ? "Change" : "Receive") address ")
        } else {
            appendSegment("Address ")
        }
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

private struct CoinSelectionStickySummaryBar: View {
    let displayUnit: BitcoinAmount.Unit
    let feeRateSatPerVb: UInt64
    let requestedAmountSatoshis: UInt64?
    let isSendMax: Bool
    let isCurrentlyManual: Bool
    let activeAccent: Color
    let selectedCount: Int
    let selectedTotalSats: UInt64
    let selectedIncludesUntrustedPending: Bool
    let selectedIncludesTrustedPending: Bool
    let assessment: SendFundingAssessment
    let onApply: () -> Void
    let onUseAutomatic: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme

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

    var body: some View {
        let totalDisplay: String = {
            let base = formatAmount(selectedTotalSats)
            if selectedTotalSats > 0,
               let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: BitcoinAmount(satoshis: selectedTotalSats))
            {
                return "\(base) (\(fiat))"
            }
            return base
        }()

        WalletStickyFooterBar(
            maxWidth: 560,
            horizontalPadding: 18,
            topPadding: 12,
            bottomPadding: 12
        ) {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(selectedCount) \(selectedCount == 1 ? "coin" : "coins") selected")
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
                        Text("\(selectedCount) \(selectedCount == 1 ? "coin" : "coins") selected")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(totalDisplay)
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }

                summaryFeedback

                Button(action: onApply) {
                    Text(
                        selectedCount == 0
                            ? "Select Coins"
                            : "Use \(selectedCount) \(selectedCount == 1 ? "Coin" : "Coins")"
                    )
                }
                .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                .disabled(selectedCount == 0)
                #if os(macOS)
                .keyboardShortcut(.return, modifiers: .command)
                #endif

                if isCurrentlyManual {
                    HStack {
                        Spacer(minLength: 0)
                        Button("Switch back to Automatic", action: onUseAutomatic)
                            .buttonStyle(WalletGhostButtonStyle())
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    private var warningStatusMessage: String? {
        guard selectedCount > 0 else { return nil }
        if !isSendMax, let target = requestedAmountSatoshis, target > 0 {
            switch assessment.status {
            case .coveredByConfirmed, .manualSelectionIncludesUnconfirmed:
                return nil
            case .insufficientSelectedCoins(let sel, let needed):
                let shortfall = needed > sel ? (needed - sel) : 0
                return "Short by ~\(formatFeeOrDust(shortfall)) for \(formatAmount(target)) + fee. Select more coins, or apply and tap Max."
            case .dustAfterFee(_, let estFee):
                return "Selected coins aren't enough for ~\(formatFeeOrDust(estFee)) fee at \(feeRateSatPerVb) sat/vB"
            case .insufficientFunds,
                 .noCoinsSelected,
                 .noSpendableCoins,
                 .onlyUnconfirmedAvailable,
                 .requiresUnconfirmedForFee,
                 .requiresUnconfirmedForAmount:
                return "Selected coins can't cover \(formatAmount(target)) + fee. Select more coins, or apply and tap Max."
            }
        }
        if case .dustAfterFee(_, let estFee) = assessment.status {
            return "Selected coins aren't enough for ~\(formatFeeOrDust(estFee)) fee at \(feeRateSatPerVb) sat/vB"
        }
        return nil
    }

    private var summaryFeedback: some View {
        VStack(alignment: .leading, spacing: 4) {
            if selectedCount == 0 {
                let emptyMessage: String = {
                    if walletStore.unfrozenSpendableUTXOs.isEmpty {
                        return walletStore.frozenUTXOs.isEmpty
                            ? "No spendable coins yet."
                            : "All spendable coins are frozen. Unfreeze a coin above to spend."
                    }
                    if isSendMax {
                        return "Send Max \u{2014} selected coins will be drained minus fee."
                    }
                    if let target = requestedAmountSatoshis, target > 0 {
                        return "Target: \(formatAmount(target)) + network fee."
                    }
                    return isCurrentlyManual
                        ? "Choose coins to spend, or switch back to Automatic below."
                        : "Select one or more coins to spend."
                }()
                Text(emptyMessage)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let warning = warningStatusMessage {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            } else if !isSendMax, let target = requestedAmountSatoshis, target > 0 {
                Label(
                    "Covers \(formatAmount(target)) + ~\(formatFeeOrDust(assessment.estimatedFeeSats)) fee",
                    systemImage: "checkmark.circle.fill"
                )
                .font(.footnote.monospacedDigit().weight(.medium))
                .foregroundStyle(WalletTheme.emerald)
                .fixedSize(horizontal: false, vertical: true)

                if assessment.estimatedSurplusToFeeSats > 0 {
                    Label(
                        "Remainder (~\(formatFeeOrDust(assessment.estimatedSurplusToFeeSats))) is below dust and will go to miners",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else if isSendMax && assessment.estimatedMaxSelectedSendSats > 0 {
                Text(
                    "Sends ~\(formatAmount(assessment.estimatedMaxSelectedSendSats)) after ~\(formatFeeOrDust(assessment.estimatedFeeSats)) fee"
                )
                .font(.footnote.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(
                    "Est. fee for \(selectedCount) \(selectedCount == 1 ? "input" : "inputs"): ~\(formatFeeOrDust(assessment.estimatedFeeSats))"
                )
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            if selectedIncludesUntrustedPending {
                Label("Includes unconfirmed incoming coin", systemImage: "clock.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
            } else if selectedIncludesTrustedPending {
                Label("Includes unconfirmed change", systemImage: "arrow.uturn.backward")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            if assessment.uneconomicalSelectedCount > 0 {
                let n = assessment.uneconomicalSelectedCount
                Label(
                    "\(n) selected \(n == 1 ? "coin costs" : "coins cost") more in fee than its value at \(feeRateSatPerVb) sat/vB",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
