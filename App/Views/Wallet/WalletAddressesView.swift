import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

/// Formats a VoiceOver label that spells out a Bitcoin address character by character.
private func spelledOutAddressLabel(_ address: String, prefix: String) -> AttributedString {
    var label = AttributedString("\(prefix) ")
    var addr = AttributedString(address)
    var attrs = AttributeContainer()
    attrs[AttributeScopes.AccessibilityAttributes.SpellOutAttribute.self] = true
    addr.mergeAttributes(attrs)
    label.append(addr)
    return label
}

/// Displays unused and used wallet addresses along with per-address balances,
/// transaction counts, derivation paths, and QR inspection.
struct WalletAddressesView: View {
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false

    @State private var viewport: WalletViewport = .compact
    @State private var selectedChain: WalletAddressChain = .receive
    @State private var selectedUsage: WalletAddressUsageFilter = .all
    @State private var searchQuery: String = ""
    @State private var selectedAddress: WalletAddressItem?
    @State private var notification: WalletNotification?
    @State private var cachedFilterKey: AddressFilterCacheKey?
    @State private var cachedSummary: WalletAddressBook.Summary = WalletAddressBook.summarize([], chain: .receive)
    @State private var cachedFilteredAddresses: [WalletAddressItem] = []

    private struct AddressFilterCacheKey: Equatable {
        let addresses: [WalletAddressItem]
        let chain: WalletAddressChain
        let usage: WalletAddressUsageFilter
        let query: String
    }

    private var activeChain: WalletAddressChain {
        walletStore.isImportedKeyWallet ? .receive : selectedChain
    }

    private var currentFilterKey: AddressFilterCacheKey {
        AddressFilterCacheKey(
            addresses: walletStore.addresses,
            chain: activeChain,
            usage: selectedUsage,
            query: searchQuery
        )
    }

    private var activeChainSummary: WalletAddressBook.Summary {
        if cachedFilterKey == currentFilterKey {
            return cachedSummary
        }
        return WalletAddressBook.summarize(walletStore.addresses, chain: activeChain)
    }

    private var filteredAddresses: [WalletAddressItem] {
        if cachedFilterKey == currentFilterKey {
            return cachedFilteredAddresses
        }
        return WalletAddressBook.filter(
            walletStore.addresses,
            chain: activeChain,
            usage: selectedUsage,
            query: searchQuery
        )
    }

    private func refreshAddressCaches() {
        let key = currentFilterKey
        guard cachedFilterKey != key else { return }
        cachedSummary = WalletAddressBook.summarize(key.addresses, chain: key.chain)
        cachedFilteredAddresses = WalletAddressBook.filter(
            key.addresses,
            chain: key.chain,
            usage: key.usage,
            query: key.query
        )
        cachedFilterKey = key
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var isAddressActionBusy: Bool {
        walletStore.isWipingWallet
            || walletStore.isSwitchingWallet
            || walletStore.isActivatingWallet
            || walletStore.isGeneratingReceiveAddress
            || walletStore.isBroadcasting
    }

    private var canRevealNextReceive: Bool {
        !walletStore.isImportedKeyWallet && activeChain == .receive
    }

    private var chainDerivationFooter: String? {
        guard !walletStore.isImportedKeyWallet else { return nil }
        let scriptLabel = walletStore.activeScriptType.displayName
        if let config = walletStore.activeWatchOnlyConfig {
            if let accountPath = config.inferredAccountDerivationPath(for: walletStore.serverConfig.network) {
                return "\(scriptLabel) \u{00B7} \(accountPath)/\(activeChain.bip44ChainIndex)/*"
            }
            return "\(scriptLabel) \u{00B7} \(config.keyPrefix)/\(activeChain.bip44ChainIndex)/*"
        }
        if let accountPath = walletStore.activeDerivationPath {
            return "\(scriptLabel) \u{00B7} \(accountPath)/\(activeChain.bip44ChainIndex)/*"
        }
        return scriptLabel
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                if !walletStore.isImportedKeyWallet {
                    filterHeader
                }

                if walletStore.lastSyncedAt == nil {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Syncing address history\u{2026}")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                addressListSection

                if let footer = chainDerivationFooter {
                    Text(footer)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 2)
                }
            }
            .padding(viewport.screenPadding)
            .padding(.bottom, viewport.isCompact ? 32 : 16)
            .frame(maxWidth: viewport.isWide ? WalletContentWidth.wide : WalletContentWidth.standard)
            .frame(maxWidth: .infinity)
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        #if os(iOS)
        .refreshable {
            await walletStore.syncWallet(fullScan: false)
        }
        #endif
        .modifier(ConditionalAddressSearchModifier(
            enabled: !walletStore.isImportedKeyWallet,
            text: $searchQuery
        ))
        .measureViewport($viewport)
        .navigationTitle("Addresses")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if canRevealNextReceive {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task {
                            let derivedNew = await walletStore.generateNextReceiveAddress()
                            if !derivedNew {
                                if let receiveError = walletStore.receiveAddressError {
                                    notification = .error(receiveError)
                                } else if walletStore.consecutiveUnusedReceiveCount >= walletStore.receiveGapLimit {
                                    notification = .info("Reached 20 unused addresses in a row. Cycling existing unused addresses.")
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .accessibilityLabel("Reveal next receive address")
                    .help("Reveal next receive address")
                    .disabled(isAddressActionBusy)
                }
            }

            #if os(macOS)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await walletStore.syncWallet(fullScan: false) }
                } label: {
                    BreakerRefreshIcon(isSyncing: walletStore.isSyncing)
                }
                .accessibilityLabel("Refresh addresses")
                .help("Refresh (⌘R)")
                .disabled(walletStore.isSyncing || walletStore.isWipingWallet || walletStore.isSwitchingWallet || walletStore.isActivatingWallet || walletStore.isBroadcasting)
            }
            #endif
        }
        .walletNotification($notification)
        .onAppear {
            refreshAddressCaches()
        }
        .onDisappear {
            notification = nil
        }
        .onChange(of: currentFilterKey) { _, _ in
            refreshAddressCaches()
        }
        .task(id: "\(walletStore.activeWalletID?.uuidString ?? "")|\(walletStore.serverConfig.network.rawValue)|\(scenePhase == .active)|\(appLockManager.isLocked)") {
            guard scenePhase == .active, !appLockManager.isLocked else { return }
            await walletStore.ensureAddressesLoaded()
        }
        .sheet(item: $selectedAddress) { item in
            let resolvedPath: String? = {
                if walletStore.isImportedKeyWallet { return nil }
                if let itemPath = item.derivationPath { return itemPath }
                if let config = walletStore.activeWatchOnlyConfig {
                    return config.addressDerivationPath(
                        for: walletStore.serverConfig.network,
                        chain: item.chain,
                        index: item.index
                    )
                }
                if let accountPath = walletStore.activeDerivationPath {
                    return WalletAddressItem.bip84DerivationPath(
                        accountPath: accountPath,
                        chain: item.chain,
                        index: item.index
                    )
                }
                return nil
            }()

            AddressDetailSheet(
                item: item,
                derivationPath: resolvedPath,
                scriptType: walletStore.activeScriptType,
                isSingleKey: walletStore.isImportedKeyWallet,
                isCurrentReceive: item.chain == .receive && item.address == walletStore.receiveAddress,
                network: walletStore.serverConfig.network,
                preferSatsDisplay: $preferSatsDisplay
            )
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
    }

    // MARK: - Filter Header

    private var filterHeader: some View {
        let summary = activeChainSummary

        return VStack(alignment: .leading, spacing: 12) {
            BreakerSegmentedPill(
                options: [
                    (WalletAddressChain.receive, WalletAddressChain.receive.displayName),
                    (WalletAddressChain.change, WalletAddressChain.change.displayName),
                ],
                selection: $selectedChain
            )

            // Quiet usage filter bar (horizontally scrollable for compact widths & large Dynamic Type)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    usageFilterButton(.all, count: summary.totalCount)
                    usageFilterButton(.unused, count: summary.unusedCount)
                    usageFilterButton(.used, count: summary.usedCount)
                }
            }
        }
    }

    private func usageFilterButton(_ filter: WalletAddressUsageFilter, count: Int) -> some View {
        let isSelected = selectedUsage == filter
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                selectedUsage = filter
            }
        } label: {
            HStack(spacing: 5) {
                Text(filter.displayName)
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                Text("\(count)")
                    .font(.footnote.monospacedDigit().weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme) : .secondary)
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isSelected ? .primary : .secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isSelected ? WalletTheme.cardBackground : Color.clear)
            .walletHoverHighlight()
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? WalletTheme.cardBorder : Color.clear, lineWidth: 1)
            )
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        #if os(macOS)
        .help("Show \(filter.displayName.lowercased()) addresses")
        #endif
    }

    // MARK: - Address List

    private var addressListSection: some View {
        let items = filteredAddresses

        return WalletGroupedCard {
            VStack(spacing: 0) {
                let isAwaitingAddressLoad = walletStore.hasWallet
                    && (walletStore.addressLoadState == .notLoaded || walletStore.addressLoadState == .loading)
                if items.isEmpty && walletStore.addresses.isEmpty && isAwaitingAddressLoad {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading addresses\u{2026}")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                } else if items.isEmpty {
                    emptyStateView
                } else {
                    let lastID = items.last?.id
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            AddressListRow(
                                item: item,
                                addressNote: walletStore.explicitAddressLabel(forAddress: item.address),
                                isCurrentReceive: item.chain == .receive && item.address == walletStore.receiveAddress,
                                isSingleKey: walletStore.isImportedKeyWallet,
                                preferSatsDisplay: preferSatsDisplay,
                                network: walletStore.serverConfig.network,
                                onSelect: { selectedAddress = item },
                                onCopy: { copyAddress(item) }
                            )
                            if item.id != lastID {
                                WalletRowDivider(leadingInset: 16)
                            }
                        }
                    }
                }
            }
        }
    }

    private var emptyStateView: some View {
        WalletEmptyStateCard(
            systemImage: searchQuery.isEmpty ? "tray" : "magnifyingglass",
            title: emptyStateTitle,
            accent: .secondary,
            usesCardSurface: false
        ) {
            if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && selectedUsage == .unused
                && canRevealNextReceive {
                Button {
                    Task {
                        let derivedNew = await walletStore.generateNextReceiveAddress()
                        if !derivedNew, let receiveError = walletStore.receiveAddressError {
                            notification = .error(receiveError)
                        }
                    }
                } label: {
                    Label("Reveal Next Address", systemImage: "plus")
                }
                .buttonStyle(WalletSecondaryButtonStyle(height: 44, fullWidth: false))
                .disabled(isAddressActionBusy)
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 12)
    }

    private var emptyStateTitle: String {
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No matching addresses"
        }
        switch selectedUsage {
        case .used:
            return "No used \(activeChain.displayName.lowercased()) addresses yet"
        case .unused:
            return "No unused \(activeChain.displayName.lowercased()) addresses"
        case .all:
            if activeChain == .change {
                return "No change addresses yet"
            }
            return "No addresses available"
        }
    }

    // MARK: - Actions

    private func copyAddress(_ item: WalletAddressItem) {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        ClipboardManager.shared.copyAddress(item.address)
        notification = .success("Address copied \u{00B7} clears in 60s")
    }
}

private struct ConditionalAddressSearchModifier: ViewModifier {
    let enabled: Bool
    @Binding var text: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            #if os(iOS)
            content.searchable(
                text: $text,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Address or #index"
            )
            #else
            content.searchable(text: $text, prompt: "Address or #index")
            #endif
        } else {
            content
        }
    }
}

// MARK: - Address List Row

private struct AddressListRow: View {
    let item: WalletAddressItem
    let addressNote: String?
    let isCurrentReceive: Bool
    let isSingleKey: Bool
    let preferSatsDisplay: Bool
    let network: AppNetwork
    let onSelect: () -> Void
    let onCopy: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var balanceScaleBase: CGFloat = 15

    private var accent: Color {
        WalletTheme.accentColor(for: network)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: network, colorScheme: colorScheme)
    }

    private var balanceText: String {
        preferSatsDisplay ? item.balance.formattedSats : item.balance.cleanBTCDisplay
    }

    private var balanceNumericText: String {
        preferSatsDisplay
            ? BitcoinAmount.groupDigits(item.balance.satoshis)
            : item.balance.btcDecimalString()
    }

    private var balanceUnitLabel: String {
        preferSatsDisplay ? "sats" : "BTC"
    }

    private var balanceNumericFontSize: CGFloat {
        let scale = min(max(balanceScaleBase / 15.0, 1.0), 1.45)
        return SecondaryAmountTypography.rowNumericFontSize(
            for: balanceNumericText,
            baseSize: (15 * scale).rounded(),
            minSize: (12.5 * scale).rounded()
        )
    }

    private var balanceUnitFontSize: CGFloat {
        max(10.5, (balanceNumericFontSize * 0.78).rounded())
    }

    private var statusColor: Color {
        if isCurrentReceive { return accent }
        return item.isUsed ? .secondary : WalletTheme.emerald
    }

    private var statusLabel: String {
        if isCurrentReceive { return "Active" }
        return item.isUsed ? "Used" : "Unused"
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: item.address)
                        .font(.subheadline.monospaced().weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(Text(spelledOutAddressLabel(item.address, prefix: "Address")))

                    if let addressNote {
                        HStack(spacing: 5) {
                            Image(systemName: "note.text")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(accentTextColor)
                                .accessibilityHidden(true)
                            Text(addressNote)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .accessibilityLabel("Note: \(addressNote)")
                        }
                    }

                    HStack(spacing: 6) {
                        if !isSingleKey {
                            Text("#\(item.index)")
                                .font(.footnote.monospacedDigit().weight(.medium))
                                .foregroundStyle(.secondary)
                            Text("\u{00B7}")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                        }

                        HStack(spacing: 5) {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                            Text(statusLabel)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(isCurrentReceive ? accentTextColor : .secondary)
                        }

                        if item.transactionCount > 0 {
                            Text("\u{00B7}")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                            Text(item.transactionCountLabel)
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        if item.utxoCount > 0 {
                            Text("\u{00B7}")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                            Text(item.utxoCount == 1 ? "1 UTXO" : "\(item.utxoCount) UTXOs")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if item.hasBalance {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(balanceNumericText)
                            .font(.system(size: balanceNumericFontSize, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(WalletTheme.emerald)
                            .contentTransition(reduceMotion ? .identity : .numericText())

                        Text(balanceUnitLabel)
                            .font(.system(size: balanceUnitFontSize, weight: .medium, design: .rounded))
                            .foregroundStyle(WalletTheme.emerald)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .layoutPriority(1)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                        value: preferSatsDisplay
                    )
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                        value: item.balanceSatoshis
                    )
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(balanceText)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .walletHoverHighlight()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows address details and QR code")
        .contextMenu {
            Button {
                onCopy()
            } label: {
                Label("Copy Address", systemImage: "doc.on.doc")
            }

            Button {
                onSelect()
            } label: {
                Label("View Details", systemImage: "qrcode")
            }
        }
    }
}

// MARK: - Address Detail Sheet

private struct AddressDetailSheet: View {
    let item: WalletAddressItem
    let derivationPath: String?
    let scriptType: WatchOnlyScriptType
    let isSingleKey: Bool
    let isCurrentReceive: Bool
    let network: AppNetwork
    @Binding var preferSatsDisplay: Bool

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var detailAmountScaleBase: CGFloat = 16.5
    @State private var viewport: WalletViewport = .compact
    @State private var isEditingNote = false
    @State private var noteDraft = ""
    @State private var noteError: String?

    private var explicitNote: String? {
        walletStore.explicitAddressLabel(forAddress: item.address)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: network, colorScheme: colorScheme)
    }

    private var liveItem: WalletAddressItem {
        walletStore.addresses.first(where: { $0.id == item.id }) ?? item
    }

    private var liveIsCurrentReceive: Bool {
        guard !walletStore.receiveAddress.isEmpty else { return isCurrentReceive }
        return liveItem.chain == .receive && liveItem.address == walletStore.receiveAddress
    }

    private var accent: Color {
        WalletTheme.accentColor(for: network)
    }

    private var statusSummaryText: String {
        var parts: [String] = [liveItem.isUsed ? "Used" : "Unused"]
        if liveIsCurrentReceive {
            parts.append("Active Receive")
        } else if liveItem.transactionCount > 0 {
            parts.append(liveItem.transactionCountLongLabel)
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    private var statusDotColor: Color {
        if liveIsCurrentReceive { return accent }
        return liveItem.isUsed ? .secondary : WalletTheme.emerald
    }

    private var primaryBalanceText: String {
        if liveItem.balanceSatoshis == 0 {
            return preferSatsDisplay ? "0 sats" : "0 BTC"
        }
        return preferSatsDisplay ? liveItem.balance.formattedSats : liveItem.balance.cleanBTCDisplay
    }

    private var secondaryBalanceText: String? {
        guard liveItem.balanceSatoshis > 0 else { return nil }
        let counterpart = preferSatsDisplay ? liveItem.balance.cleanBTCDisplay : liveItem.balance.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: liveItem.balance) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return counterpart
    }

    private var primaryBalanceNumeric: String {
        preferSatsDisplay
            ? BitcoinAmount.groupDigits(liveItem.balance.satoshis)
            : liveItem.balance.btcDecimalString()
    }

    private var totalReceivedText: String {
        preferSatsDisplay ? liveItem.totalReceived.formattedSats : liveItem.totalReceived.cleanBTCDisplay
    }

    private var totalReceivedSecondaryText: String? {
        guard liveItem.totalReceivedSatoshis > 0 else { return nil }
        let counterpart = preferSatsDisplay ? liveItem.totalReceived.cleanBTCDisplay : liveItem.totalReceived.formattedSats
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: liveItem.totalReceived, approximate: true) {
            return "\(fiat) \u{00B7} \(counterpart)"
        }
        return nil
    }

    private var totalReceivedNumeric: String {
        preferSatsDisplay
            ? BitcoinAmount.groupDigits(liveItem.totalReceived.satoshis)
            : liveItem.totalReceived.btcDecimalString()
    }

    private func toggleUnitDisplay() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
            preferSatsDisplay.toggle()
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(spacing: 16) {
                        // QR + Address Card
                        WalletCard(compactPadding: 18, regularPadding: 22) {
                            VStack(spacing: 18) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(statusDotColor)
                                        .frame(width: 7, height: 7)
                                    Text(statusSummaryText)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }

                                QRCodeView(payload: item.address, cornerRadius: WalletTheme.insetCornerRadius, quietZonePadding: 14)
                                    .frame(width: 204, height: 204)
                                    .accessibilityLabel(Text(spelledOutAddressLabel(item.address, prefix: "QR code for address")))

                                WalletAddressWell(
                                    address: item.address,
                                    centered: true,
                                    fontSize: 18,
                                    accentColor: accent,
                                    accessibilityPrefix: "Wallet address",
                                    padding: 14
                                )

                                CopyFeedbackButton(
                                    title: "Copy Address",
                                    copiedTitle: "Copied \u{00B7} clears in 60s",
                                    value: item.address,
                                    copyKind: .address,
                                    style: .primary(height: 48),
                                    accent: accent
                                )
                            }
                        }

                        // Local Address Note Card
                        WalletCard(compactPadding: 16, regularPadding: 20) {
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
                                                .frame(minWidth: 44, minHeight: 44)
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
                                    InlineNoteEditorView(
                                        placeholder: "What is this address for?",
                                        footerNote: "Stored privately on this device only.",
                                        activeAccent: accent,
                                        draftText: $noteDraft,
                                        errorMessage: $noteError,
                                        onSave: { newText in
                                            do {
                                                try walletStore.setAddressLabel(newText, forAddress: item.address)
                                                noteError = nil
                                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                                    isEditingNote = false
                                                }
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
                                } else if let explicitNote {
                                    Button {
                                        noteDraft = explicitNote
                                        noteError = nil
                                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                            isEditingNote = true
                                        }
                                    } label: {
                                        Text(explicitNote)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)
                                            .fixedSize(horizontal: false, vertical: true)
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
                        }
                        .id("address-detail-note-card")

                    // Compact Details Card
                    WalletCard(compactPadding: 16, regularPadding: 20) {
                        VStack(alignment: .leading, spacing: 10) {
                            addressAmountDetailRow(
                                label: "Balance",
                                primaryText: primaryBalanceText,
                                primaryNumericForScale: primaryBalanceNumeric,
                                secondaryText: secondaryBalanceText,
                                emphasized: true
                            )

                            if liveItem.totalReceivedSatoshis > 0 && liveItem.totalReceivedSatoshis != liveItem.balanceSatoshis {
                                Divider().opacity(0.45)
                                addressAmountDetailRow(
                                    label: "Total received",
                                    primaryText: totalReceivedText,
                                    primaryNumericForScale: totalReceivedNumeric,
                                    secondaryText: totalReceivedSecondaryText,
                                    emphasized: false
                                )
                            }

                            if liveItem.transactionCount > 0 {
                                Divider().opacity(0.45)
                                SettingsDetailRow(label: "Transactions", value: liveItem.transactionCountLongLabel)
                            }

                            if liveItem.utxoCount > 0 {
                                Divider().opacity(0.45)
                                SettingsDetailRow(
                                    label: "Unspent outputs",
                                    value: liveItem.utxoCount == 1 ? "1 UTXO" : "\(liveItem.utxoCount) UTXOs"
                                )
                            }

                            Divider().opacity(0.45)
                            SettingsDetailRow(
                                label: "Script type",
                                value: isSingleKey ? "\(scriptType.shortName) (single key)" : scriptType.displayName
                            )

                            if let path = derivationPath {
                                Divider().opacity(0.45)
                                SettingsDetailRow(label: "Derivation path", value: path, monospaced: true)
                            }
                        }
                    }

                    AddressExplorerLinkButton(
                        address: item.address,
                        network: network
                    )
                    .buttonStyle(WalletSecondaryButtonStyle(height: 48))
                }
                .padding(viewport.screenPadding)
                .frame(maxWidth: WalletContentWidth.narrow)
                .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: isEditingNote) { _, editing in
                    if editing {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            scrollProxy.scrollTo("address-detail-note-card", anchor: .center)
                        }
                    }
                }
            }
            .background {
                BreakerCanvasBackground(accent: accent)
            }
            .measureViewport($viewport)
            .navigationTitle(!isSingleKey ? "\(item.chain.displayName) #\(item.index)" : "Wallet Address")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: item.address) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share address")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .walletSheetSizing(.form)
    }

    private func addressAmountDetailRow(
        label: String,
        primaryText: String,
        primaryNumericForScale: String,
        secondaryText: String?,
        emphasized: Bool
    ) -> some View {
        let scale = min(max(detailAmountScaleBase / 16.5, 1.0), 1.4)
        let primarySize = SecondaryAmountTypography.rowNumericFontSize(
            for: primaryNumericForScale,
            baseSize: (16.5 * scale).rounded(),
            minSize: (14 * scale).rounded()
        )

        return Button {
            toggleUnitDisplay()
        } label: {
            HStack(alignment: secondaryText == nil ? .firstTextBaseline : .top, spacing: 12) {
                Text(label)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(primaryText)
                        .font(.system(size: primarySize, weight: emphasized ? .semibold : .medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .contentTransition(reduceMotion ? .identity : .numericText())

                    if let secondaryText {
                        Text(secondaryText)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                    }
                }
                .animation(
                    reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                    value: preferSatsDisplay
                )
            }
            .padding(.vertical, 3)
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Tap to switch between BTC and sats")
    }
}
