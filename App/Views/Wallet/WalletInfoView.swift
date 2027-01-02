import SwiftUI
import UniformTypeIdentifiers
import WalletCore

/// Dedicated Bitcoin wallet information and management screen, separated from app-level Settings.
/// Surfaces wallet addresses, extended public keys, backup (for signing wallets), rescan, and removal.
struct WalletInfoView: View {
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewport: WalletViewport = .compact
    @State private var notification: WalletNotification?

    // Backup reveal sheets
    @State private var revealedBackupItem: BackupSheetItem?
    @State private var revealedWIFItem: WIFBackupSheetItem?
    @State private var showConsolidateCoins = false

    // Wipe confirmation
    @State private var showWipeConfirmation = false
    @State private var wipeConfirmInput = ""
    @State private var requiresTypedWipeConfirmation = false

    // Rename wallet
    @State private var showRenameAlert = false
    @State private var renameDraft = ""

    // BIP-329 labels import / export
    @State private var isImportingLabels = false
    @State private var isProcessingLabelImport = false
    #if os(macOS)
    @State private var isExportingLabels = false
    @State private var exportLabelsDocument: BIP329ExportDocument?
    #endif

    private enum WalletInfoDestination: Hashable {
        case addresses
        case watchOnlyKeys
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var isWipeDisabled: Bool {
        walletStore.isWipingWallet
            || walletStore.isSwitchingWallet
            || walletStore.isActivatingWallet
            || walletStore.isBroadcasting
            || appLockManager.isAuthenticating
    }

    private var isBackupRevealDisabled: Bool {
        walletStore.isTravelLockActive
            || appLockManager.isAuthenticating
            || walletStore.isBroadcasting
            || walletStore.isSwitchingWallet
            || walletStore.isWipingWallet
    }

    private var isWatchOnlyExportBlockedByTravelLock: Bool {
        walletStore.isTravelLockActive && walletStore.requiresAuthenticationForWatchOnlyExport
    }

    private var isConsolidationBlockedByTravelLock: Bool {
        walletStore.isTravelLockActive || walletStore.travelLockLoadFailed
    }

    private var isConsolidationActionDisabled: Bool {
        isConsolidationBlockedByTravelLock
            || walletStore.utxos.count < ConsolidationPlanner.minimumInputCount
            || walletStore.isWipingWallet
            || walletStore.isSwitchingWallet
            || walletStore.isActivatingWallet
            || walletStore.isBroadcasting
    }

    private var consolidateCoinsSubtitle: String {
        if isConsolidationBlockedByTravelLock {
            return "Blocked while Travel Lock is active"
        }
        let spendableCount = walletStore.unfrozenSpendableUTXOs.count
        let frozenCount = walletStore.frozenUTXOs.count
        if walletStore.utxos.count < ConsolidationPlanner.minimumInputCount {
            return "Needs at least 2 coins"
        }
        if frozenCount > 0 {
            return "\(spendableCount) spendable \u{00B7} \(frozenCount) frozen"
        }
        return "\(spendableCount) spendable \(spendableCount == 1 ? "coin" : "coins")"
    }

    private var addressSummarySubtitle: String {
        if walletStore.isImportedKeyWallet {
            guard let single = walletStore.addresses.first else {
                return "Single imported address"
            }
            let status = single.isUsed ? "Used" : "Unused"
            return single.transactionCount > 0
                ? "\(status) \u{00B7} \(single.transactionCountLongLabel)"
                : status
        }
        let receive = WalletAddressBook.summarize(walletStore.addresses, chain: .receive)
        let change = WalletAddressBook.summarize(walletStore.addresses, chain: .change)
        let totalUsed = receive.usedCount + change.usedCount
        let totalUnused = receive.unusedCount + change.unusedCount
        if totalUsed == 0 {
            return "Receive & change addresses"
        }
        return "\(totalUsed) used \u{00B7} \(totalUnused) unused"
    }

    private var suppressesDuplicateKindPill: Bool {
        switch walletStore.activeWalletKind {
        case .seed:
            return walletStore.activeWallet?.nonDefaultSeedScriptLabel == nil
        case .watchOnly:
            return walletStore.activeWalletName.localizedCaseInsensitiveContains("watch-only")
        case .singleKey:
            return walletStore.activeWalletName.localizedCaseInsensitiveContains("single key")
        }
    }

    private var watchOnlyRowTitle: String {
        walletStore.isWatchOnlyWallet ? "Extended Public Key" : "Watch-Only Keys"
    }

    private var watchOnlyRowSubtitle: String {
        let isTest = walletStore.serverConfig.network.isTestNetwork
        if walletStore.isWatchOnlyWallet {
            if let config = walletStore.activeWatchOnlyConfig {
                if config.isDescriptorImport || config.scriptType == .bip86Taproot {
                    return "\(config.keyPrefix.uppercased()) & Descriptor"
                }
                return config.keyPrefix.uppercased()
            }
            return "Public key"
        }
        if walletStore.isImportedKeyWallet {
            return "Watch address"
        }
        switch walletStore.activeScriptType {
        case .bip84NativeSegwit:
            return isTest ? "TPUB, VPUB & Descriptor" : "XPUB, ZPUB & Descriptor"
        case .bip86Taproot:
            return isTest ? "TPUB & Descriptor" : "XPUB & Descriptor"
        case .bip49NestedSegwit:
            return isTest ? "TPUB, UPUB & Descriptor" : "XPUB, YPUB & Descriptor"
        case .bip44Legacy:
            return isTest ? "TPUB & Descriptor" : "XPUB & Descriptor"
        }
    }

    private var labelsSummarySubtitle: String {
        let labelCount = walletStore.walletLabels.totalLabelCount
        let frozenCount = walletStore.walletLabels.frozenOutpoints.count
        var parts: [String] = []
        if labelCount > 0 {
            parts.append(labelCount == 1 ? "1 note" : "\(labelCount) notes")
        }
        if frozenCount > 0 {
            parts.append(frozenCount == 1 ? "1 frozen coin" : "\(frozenCount) frozen coins")
        }
        if parts.isEmpty {
            return "No notes or frozen coins yet"
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    private var isLabelActionBusy: Bool {
        isProcessingLabelImport
            || walletStore.isWipingWallet
            || walletStore.isSwitchingWallet
            || walletStore.isActivatingWallet
            || walletStore.isBroadcasting
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                walletIdentityHeader
                coreActionsCard
                labelsPortabilityCard
                maintenanceCard
            }
            .padding(viewport.screenPadding)
            .padding(.bottom, viewport.isCompact ? 32 : 16)
            .frame(maxWidth: WalletContentWidth.standard)
            .frame(maxWidth: .infinity)
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .measureViewport($viewport)
        .navigationDestination(for: WalletInfoDestination.self) { destination in
            switch destination {
            case .addresses:
                WalletAddressesView()
            case .watchOnlyKeys:
                WatchOnlyKeysView()
            }
        }
        .navigationTitle("Wallet")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    renameDraft = walletStore.activeWalletName
                    showRenameAlert = true
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 15, weight: .semibold))
                }
                .accessibilityLabel("Rename wallet")
                .help("Rename wallet")
            }
        }
        .walletNotification($notification)
        .fileImporter(
            isPresented: $isImportingLabels,
            allowedContentTypes: [.bip329JSONL, .plainText, .json],
            allowsMultipleSelection: false
        ) { result in
            handleBIP329Import(result)
        }
        #if os(macOS)
        .fileExporter(
            isPresented: $isExportingLabels,
            document: exportLabelsDocument,
            contentType: .bip329JSONL,
            defaultFilename: walletStore.exportBIP329SuggestedFilename()
        ) { result in
            exportLabelsDocument = nil
            switch result {
            case .success:
                notification = .success("Exported BIP-329 labels (.jsonl).")
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    notification = .error(UserFacingError.message(for: error))
                }
            }
        }
        #endif
        .task(id: "\(walletStore.activeWalletID?.uuidString ?? "")|\(walletStore.serverConfig.network.rawValue)|\(scenePhase == .active)|\(appLockManager.isLocked)") {
            guard scenePhase == .active, !appLockManager.isLocked else { return }
            await walletStore.ensureAddressesLoaded()
            if walletStore.isTravelLockActive {
                await walletStore.refreshTravelLockState()
            }
        }
        .hideSecretsWhenLeaving {
            showWipeConfirmation = false
            wipeConfirmInput = ""
            showRenameAlert = false
            renameDraft = ""
        }
        .onDisappear {
            showWipeConfirmation = false
            wipeConfirmInput = ""
            showRenameAlert = false
            renameDraft = ""
            notification = nil
            WalletKeyboard.dismiss()
        }
        .sheet(item: $revealedBackupItem) { item in
            SeedBackupSheet(
                payload: item.payload,
                scriptTypeName: walletStore.activeScriptType.shortName,
                derivationPath: walletStore.activeDerivationPath,
                accent: activeAccent
            )
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .sheet(item: $revealedWIFItem) { item in
            WIFBackupSheet(
                payload: item.payload,
                accent: activeAccent
            )
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .sheet(isPresented: $showConsolidateCoins) {
            ConsolidateCoinsSheet()
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
        }
        .alert("Rename Wallet", isPresented: $showRenameAlert) {
            TextField("Wallet name", text: $renameDraft)
            Button("Save") {
                let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if SecretRedactor.containsSecret(trimmed) {
                    ClipboardManager.shared.clearAfterPaste()
                    notification = .error("Cleared because that looked like a private key or recovery phrase.")
                } else if let activeID = walletStore.activeWallet?.id,
                          !trimmed.isEmpty,
                          trimmed != walletStore.activeWalletName {
                    walletStore.renameWallet(id: activeID, to: trimmed)
                    notification = .success("Renamed to \(walletStore.activeWalletName).")
                }
            }
            .disabled(
                renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || renameDraft.trimmingCharacters(in: .whitespacesAndNewlines) == walletStore.activeWalletName
            )
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            wipeConfirmationTitle,
            isPresented: $showWipeConfirmation
        ) {
            if requiresTypedWipeConfirmation {
                TextField("Type \(wipeConfirmationPhrase) to confirm", text: $wipeConfirmInput)
            }
            Button(wipeConfirmationButtonTitle, role: .destructive) {
                wipeWallet()
            }
            .disabled(
                requiresTypedWipeConfirmation
                    && wipeConfirmInput.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(wipeConfirmationPhrase) != .orderedSame
            )
            Button("Cancel", role: .cancel) {
                wipeConfirmInput = ""
            }
        } message: {
            Text(wipeConfirmationMessage)
        }
    }

    // MARK: - Wallet Identity Header

    private var walletIdentityHeader: some View {
        HStack(spacing: 14) {
            WalletKindIcon(
                kind: walletStore.activeWalletKind,
                networkAccent: activeAccent,
                variant: .hero(size: 44)
            )

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(walletStore.activeWalletName)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if !suppressesDuplicateKindPill {
                        walletHeaderKindPill
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(walletStore.activeWalletName)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !suppressesDuplicateKindPill {
                        walletHeaderKindPill
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var walletHeaderKindPill: some View {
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
                networkAccent: activeAccent,
                compact: true
            )
        }
    }

    // MARK: - 1. Core Wallet Navigation & Backup

    private var coreActionsCard: some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                NavigationLink(value: WalletInfoDestination.addresses) {
                    WalletGroupedRow(
                        icon: "list.bullet.rectangle.portrait.fill",
                        outlineColor: activeAccent,
                        title: "Addresses",
                        subtitle: addressSummarySubtitle
                    )
                }
                .buttonStyle(.plain)

                if walletStore.canConsolidateCoins {
                    WalletRowDivider()

                    if isConsolidationBlockedByTravelLock {
                        WalletGroupedRow(
                            icon: "lock.fill",
                            outlineColor: .secondary,
                            glyphColor: .secondary,
                            title: "Consolidate Coins",
                            subtitle: consolidateCoinsSubtitle,
                            showChevron: false
                        )
                        .opacity(0.55)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Consolidate Coins, disabled while Travel Lock is active")
                    } else {
                        Button {
                            notification = nil
                            showConsolidateCoins = true
                        } label: {
                            WalletGroupedRow(
                                icon: "arrow.triangle.merge",
                                outlineColor: isConsolidationActionDisabled ? .secondary : activeAccent,
                                glyphColor: isConsolidationActionDisabled ? .secondary : nil,
                                title: "Consolidate Coins",
                                subtitle: consolidateCoinsSubtitle,
                                showChevron: !isConsolidationActionDisabled
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isConsolidationActionDisabled)
                        .opacity(isConsolidationActionDisabled ? 0.55 : 1)
                        .accessibilityHint("Combine multiple coins into a single output at a new address in this wallet")
                    }
                }

                WalletRowDivider()

                if isWatchOnlyExportBlockedByTravelLock {
                    WalletGroupedRow(
                        icon: "lock.fill",
                        outlineColor: .secondary,
                        glyphColor: .secondary,
                        title: watchOnlyRowTitle,
                        subtitle: "Blocked while Travel Lock is active",
                        showChevron: false
                    )
                    .opacity(0.55)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(watchOnlyRowTitle), disabled while Travel Lock is active")
                } else {
                    NavigationLink(value: WalletInfoDestination.watchOnlyKeys) {
                        WalletGroupedRow(
                            icon: "eye.fill",
                            outlineColor: activeAccent,
                            title: watchOnlyRowTitle,
                            subtitle: watchOnlyRowSubtitle
                        )
                    }
                    .buttonStyle(.plain)
                }

                if walletStore.canExportWIF {
                    WalletRowDivider()

                    Button {
                        authenticateAndRevealWIF()
                    } label: {
                        WalletGroupedRow(
                            icon: walletStore.isTravelLockActive ? "lock.fill" : "key.fill",
                            outlineColor: walletStore.isTravelLockActive ? .secondary : activeAccent,
                            glyphColor: walletStore.isTravelLockActive ? .secondary : nil,
                            title: "Single Private Key",
                            subtitle: walletStore.isTravelLockActive ? "Blocked while Travel Lock is active" : nil,
                            showChevron: !walletStore.isTravelLockActive
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isBackupRevealDisabled)
                    .opacity(walletStore.isTravelLockActive ? 0.55 : 1)
                } else if walletStore.canExportSeed {
                    WalletRowDivider()

                    Button {
                        authenticateAndRevealSeed()
                    } label: {
                        WalletGroupedRow(
                            icon: walletStore.isTravelLockActive ? "lock.fill" : "key.fill",
                            outlineColor: walletStore.isTravelLockActive ? .secondary : activeAccent,
                            glyphColor: walletStore.isTravelLockActive ? .secondary : nil,
                            title: "Recovery Words",
                            subtitle: walletStore.isTravelLockActive ? "Blocked while Travel Lock is active" : nil,
                            showChevron: !walletStore.isTravelLockActive
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isBackupRevealDisabled)
                    .opacity(walletStore.isTravelLockActive ? 0.55 : 1)
                }
            }
        }
    }

    // MARK: - 2. Labels & Notes (BIP-329 Portability)

    private var labelsPortabilityCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            WalletSectionLabel("Labels & Notes (BIP-329)")
                .padding(.horizontal, 4)

            WalletGroupedCard {
                VStack(spacing: 0) {
                    #if os(iOS)
                    if walletStore.walletLabels.isEmpty {
                        WalletGroupedRow(
                            icon: "square.and.arrow.up",
                            outlineColor: activeAccent,
                            title: "Export Labels",
                            subtitle: labelsSummarySubtitle,
                            showChevron: false
                        )
                        .opacity(0.45)
                        .accessibilityLabel("Export Labels, disabled, \(labelsSummarySubtitle)")
                    } else {
                        let filename = walletStore.exportBIP329SuggestedFilename()
                        let file = BIP329TransferableFile(
                            filename: filename,
                            labels: walletStore.walletLabels
                        )
                        ShareLink(
                            item: file,
                            preview: SharePreview(filename, image: Image(systemName: "doc.text"))
                        ) {
                            WalletGroupedRow(
                                icon: "square.and.arrow.up",
                                outlineColor: activeAccent,
                                title: "Export Labels",
                                subtitle: labelsSummarySubtitle,
                                showChevron: false
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isLabelActionBusy)
                        .opacity(isLabelActionBusy ? 0.5 : 1)
                        .accessibilityLabel("Export Labels (.jsonl), \(labelsSummarySubtitle)")
                    }
                    #else
                    Button {
                        exportLabelsDocument = BIP329ExportDocument(
                            content: walletStore.exportBIP329LabelsJSONL()
                        )
                        isExportingLabels = true
                    } label: {
                        WalletGroupedRow(
                            icon: "square.and.arrow.up",
                            outlineColor: activeAccent,
                            title: "Export Labels",
                            subtitle: labelsSummarySubtitle,
                            showChevron: false
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(walletStore.walletLabels.isEmpty || isLabelActionBusy)
                    .opacity((walletStore.walletLabels.isEmpty || isLabelActionBusy) ? 0.45 : 1)
                    .help("Export transaction, UTXO, and address notes plus frozen coins as BIP-329 .jsonl")
                    #endif

                    WalletRowDivider()

                    Button {
                        notification = nil
                        isImportingLabels = true
                    } label: {
                        WalletGroupedRow(
                            icon: "square.and.arrow.down",
                            outlineColor: activeAccent,
                            title: isProcessingLabelImport ? "Importing Labels\u{2026}" : "Import Labels",
                            subtitle: "Merge BIP-329 .jsonl from Sparrow or BlueWallet",
                            showChevron: false
                        ) {
                            if isProcessingLabelImport {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isLabelActionBusy)
                    .opacity(isLabelActionBusy ? 0.5 : 1)
                    #if os(macOS)
                    .help("Import BIP-329 .jsonl notes and frozen coins into this wallet")
                    #endif
                }
            }

            Text("Notes and frozen coins stay on this device only.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    // MARK: - 3. Maintenance & Removal

    private var maintenanceCard: some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                Button {
                    Task {
                        notification = nil
                        let succeeded = await walletStore.syncWallet(fullScan: true)
                        if succeeded {
                            notification = .success("Full rescan finished.")
                        } else if let syncError = walletStore.errorBanner {
                            notification = .error(syncError)
                        }
                    }
                } label: {
                    WalletGroupedRow(
                        icon: "arrow.triangle.2.circlepath",
                        outlineColor: activeAccent,
                        title: walletStore.isFullScanning ? "Scanning\u{2026}" : "Rescan Blockchain",
                        subtitle: nil,
                        showChevron: false
                    ) {
                        if walletStore.isFullScanning {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(walletStore.isSyncing || walletStore.isWipingWallet || walletStore.isSwitchingWallet || walletStore.isBroadcasting)
                .opacity((walletStore.isSyncing || walletStore.isWipingWallet || walletStore.isSwitchingWallet || walletStore.isBroadcasting) ? 0.5 : 1)

                WalletRowDivider()

                Button(role: .destructive) {
                    wipeConfirmInput = ""
                    let hasSensitiveData = walletStore.isTravelLockActive
                        ? (walletStore.wallets.contains { !$0.isWatchOnly } || hasFundsInActiveWallet || walletStore.isTravelLockActive)
                        : (!walletStore.isWatchOnlyWallet && hasFundsInActiveWallet)
                    requiresTypedWipeConfirmation = hasSensitiveData
                        && !appLockManager.canEvaluateDeviceOwnerAuthenticationLive()
                    showWipeConfirmation = true
                } label: {
                    WalletGroupedRow(
                        icon: "trash",
                        outlineColor: WalletTheme.danger,
                        glyphColor: WalletTheme.danger,
                        title: removeActionTitle,
                        titleColor: WalletTheme.danger,
                        subtitle: nil,
                        showChevron: false
                    ) {
                        if walletStore.isWipingWallet {
                            ProgressView()
                                .controlSize(.small)
                                .tint(WalletTheme.danger)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isWipeDisabled)
                .opacity(isWipeDisabled ? 0.45 : 1)
            }
        }
    }

    private var removeActionTitle: String {
        if walletStore.isTravelLockActive {
            return walletStore.isWipingWallet ? "Wiping Device\u{2026}" : "Emergency Wipe Device"
        }
        if walletStore.isWipingWallet {
            return (walletStore.hasMultipleWallets || walletStore.isWatchOnlyWallet)
                ? "Removing Wallet\u{2026}"
                : "Wiping Wallet\u{2026}"
        }
        return (walletStore.hasMultipleWallets || walletStore.isWatchOnlyWallet)
            ? "Remove Wallet"
            : "Wipe Wallet"
    }

    private var wipeConfirmationTitle: String {
        if walletStore.isTravelLockActive {
            return "Emergency Wipe Device?"
        }
        if walletStore.isWatchOnlyWallet {
            return walletStore.hasMultipleWallets
                ? "Remove \"\(walletStore.activeWalletName)\"?"
                : "Remove watch-only wallet?"
        }
        return walletStore.hasMultipleWallets
            ? "Remove \"\(walletStore.activeWalletName)\"?"
            : "Wipe wallet?"
    }

    private var wipeConfirmationButtonTitle: String {
        if walletStore.isTravelLockActive {
            return "Wipe All Wallets & Keys"
        }
        return (walletStore.hasMultipleWallets || walletStore.isWatchOnlyWallet)
            ? "Remove Wallet"
            : "Wipe Wallet"
    }

    private var hasFundsInActiveWallet: Bool {
        walletStore.balance.total.satoshis > 0
            || walletStore.balance.confirmed.satoshis > 0
            || walletStore.balance.spendable.satoshis > 0
            || walletStore.balance.frozen.satoshis > 0
            || walletStore.balance.totalPending.satoshis > 0
            || walletStore.balance.immature.satoshis > 0
    }

    private var wipeConfirmationPhrase: String {
        "WIPE"
    }

    private var activeWalletBalanceSummaryForWipe: String? {
        let confirmed = walletStore.balance.spendable
        let frozen = walletStore.balance.frozen
        let immature = walletStore.balance.immature
        let pending = walletStore.balance.totalPending
        let unconfirmedCount = walletStore.transactions.filter(\.isUnconfirmed).count
        var parts: [String] = []
        if confirmed.satoshis > 0 {
            parts.append("\(confirmed.cleanBTCDisplay) confirmed")
        }
        if frozen.satoshis > 0 {
            parts.append("\(frozen.cleanBTCDisplay) frozen")
        }
        if immature.satoshis > 0 {
            parts.append("\(immature.cleanBTCDisplay) immature")
        }
        if pending.satoshis > 0 {
            let suffix = unconfirmedCount > 0
                ? " pending (\(unconfirmedCount) unconfirmed)"
                : " pending"
            parts.append("\(pending.cleanBTCDisplay)\(suffix)")
        } else if unconfirmedCount > 0 {
            parts.append("\(unconfirmedCount) unconfirmed \(unconfirmedCount == 1 ? "transaction" : "transactions")")
        }
        guard !parts.isEmpty else { return nil }
        return "Current balance: \(parts.joined(separator: " + "))."
    }

    private var wipeConfirmationMessage: String {
        if walletStore.isTravelLockActive {
            var lines: [String] = []
            if let balanceLine = activeWalletBalanceSummaryForWipe {
                lines.append(balanceLine)
            }
            lines.append("Permanently deletes all wallets, private keys, local node settings, Travel Lock settings, and local app data from this device. Without your offline backups, funds cannot be recovered.")
            if requiresTypedWipeConfirmation {
                lines.append("Type \(wipeConfirmationPhrase) below to confirm you have your backups.")
            }
            return lines.joined(separator: "\n\n")
        }
        if walletStore.isWatchOnlyWallet {
            return "Removes this watch-only wallet from this device. Funds remain safe wherever the private keys are stored."
        }
        let secretLabel = walletStore.isImportedKeyWallet ? "imported private key" : "recovery words"
        var lines: [String] = []
        if let balanceLine = activeWalletBalanceSummaryForWipe {
            lines.append(balanceLine)
        }
        if walletStore.hasMultipleWallets {
            lines.append("Removes \"\(walletStore.activeWalletName)\" from this device. Your other wallets stay untouched. Without your \(secretLabel), you can't recover the funds.")
        } else {
            lines.append("Deletes your \(secretLabel) and turns off App Lock on this device. Without your \(secretLabel), you can't recover the funds.")
        }
        if requiresTypedWipeConfirmation {
            lines.append("Type \(wipeConfirmationPhrase) below to confirm you have your backup.")
        }
        return lines.joined(separator: "\n\n")
    }

    // MARK: - Actions

    private func handleBIP329Import(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                notification = .error(UserFacingError.message(for: error))
            }
        case .success(let urls):
            guard let url = urls.first else { return }
            let targetWalletID = walletStore.activeWalletID
            let targetNetwork = walletStore.serverConfig.network
            isProcessingLabelImport = true
            Task {
                defer { isProcessingLabelImport = false }
                do {
                    let decoded = try await Task.detached(priority: .userInitiated) {
                        let data = try BIP329FileReader.readImportData(from: url)
                        return try BIP329Codec.importJSONL(data, expectedNetwork: targetNetwork)
                    }.value
                    guard walletStore.activeWalletID == targetWalletID,
                          walletStore.serverConfig.network == targetNetwork
                    else { return }
                    let merged = try walletStore.mergeDecodedBIP329Labels(decoded)
                    notification = .success(formatImportNotification(decoded: decoded, merged: merged))
                } catch {
                    notification = .error(UserFacingError.message(for: error))
                }
            }
        }
    }

    private func formatImportNotification(
        decoded: BIP329ImportResult,
        merged: WalletLabelMergeSummary
    ) -> String {
        let labelChanges = merged.labelsAdded + merged.labelsUpdated
        var summaryParts: [String] = []
        if labelChanges > 0 {
            summaryParts.append(labelChanges == 1 ? "1 note" : "\(labelChanges) notes")
        }
        if merged.newlyFrozenCount > 0 {
            summaryParts.append(
                merged.newlyFrozenCount == 1
                    ? "1 frozen coin"
                    : "\(merged.newlyFrozenCount) frozen coins"
            )
        }
        let headline: String
        if summaryParts.isEmpty {
            headline = "Labels already up to date."
        } else {
            headline = "Imported \(summaryParts.joined(separator: " and "))."
        }

        var notes: [String] = []
        if decoded.skippedWrongNetworkCount > 0 {
            notes.append("\(decoded.skippedWrongNetworkCount) wrong-network skipped")
        }
        if decoded.skippedSecretCount > 0 {
            notes.append("\(decoded.skippedSecretCount) secret-like entries rejected")
        }
        if decoded.skippedMalformedCount > 0 {
            notes.append("\(decoded.skippedMalformedCount) malformed lines skipped")
        }
        if notes.isEmpty {
            return headline
        }
        return "\(headline) (\(notes.joined(separator: ", ")).)"
    }

    private func wipeWallet() {
        guard !isWipeDisabled, let targetWalletID = walletStore.activeWalletID else { return }
        wipeConfirmInput = ""
        notification = nil
        Task {
            if appLockManager.canEvaluateDeviceOwnerAuthenticationLive() {
                let authReason: String
                if walletStore.isTravelLockActive {
                    authReason = "Authenticate to emergency-wipe all wallets from this device"
                } else if walletStore.isWatchOnlyWallet {
                    authReason = "Authenticate to remove this watch-only wallet from this device"
                } else if walletStore.hasMultipleWallets {
                    authReason = "Authenticate to remove this wallet from this device"
                } else {
                    authReason = "Authenticate to wipe this wallet from this device"
                }
                switch await appLockManager.authenticateAction(reason: authReason) {
                case .succeeded:
                    break
                case .cancelled:
                    return
                case .failed(let message):
                    notification = .error(message)
                    return
                }
            }
            do {
                if walletStore.isTravelLockActive {
                    try await walletStore.wipeDeviceNow()
                    appLockManager.resetForFreshInstall()
                } else {
                    let removedLastWallet = try await walletStore.wipeWallet(expectedWalletID: targetWalletID)
                    if removedLastWallet {
                        appLockManager.resetForFreshInstall()
                    } else {
                        notification = .success("Wallet removed. Switched to \(walletStore.activeWalletName).")
                    }
                }
            } catch {
                if walletStore.hasWallet {
                    notification = .error("The wallet could not be removed. \(UserFacingError.message(for: error))")
                } else {
                    notification = .error(UserFacingError.message(for: error))
                }
            }
        }
    }

    private func authenticateAndRevealSeed() {
        guard !isBackupRevealDisabled, let targetWalletID = walletStore.activeWalletID else { return }
        notification = nil
        Task {
            switch await appLockManager.authenticateAction(
                reason: "Authenticate to view your recovery words"
            ) {
            case .succeeded:
                break
            case .cancelled:
                return
            case .failed(let message):
                notification = .error(message)
                return
            }
            let authGeneration = appLockManager.lockGeneration
            do {
                let payload = try await walletStore.loadSeedForBackupDisplay(expectedWalletID: targetWalletID)
                guard appLockManager.isAuthorizationStillValid(for: authGeneration) else {
                    return
                }
                revealedBackupItem = BackupSheetItem(payload: payload)
            } catch {
                notification = .error(UserFacingError.message(for: error))
            }
        }
    }

    private func authenticateAndRevealWIF() {
        guard !isBackupRevealDisabled, let targetWalletID = walletStore.activeWalletID else { return }
        notification = nil
        Task {
            switch await appLockManager.authenticateAction(
                reason: "Authenticate to view your private key"
            ) {
            case .succeeded:
                break
            case .cancelled:
                return
            case .failed(let message):
                notification = .error(message)
                return
            }
            let authGeneration = appLockManager.lockGeneration
            do {
                let payload = try await walletStore.loadWIFForBackupDisplay(expectedWalletID: targetWalletID)
                guard appLockManager.isAuthorizationStillValid(for: authGeneration) else {
                    return
                }
                revealedWIFItem = WIFBackupSheetItem(payload: payload)
            } catch {
                notification = .error(UserFacingError.message(for: error))
            }
        }
    }
}

// MARK: - Backup Sheets (Authenticated Separate Reveal)

private struct BackupSheetItem: Identifiable {
    let id = UUID()
    let payload: SeedPayload
}

private struct WIFBackupSheetItem: Identifiable {
    let id = UUID()
    let payload: WIFPayload
}

private struct SeedBackupSheet: View {
    let payload: SeedPayload
    let scriptTypeName: String
    let derivationPath: String?
    let accent: Color

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appLockManager: AppLockManager
    @State private var viewport: WalletViewport = .compact
    @State private var isRevealed = false
    @State private var showPassphrase = false

    private var words: [String] {
        payload.mnemonic.split(separator: " ").map(String.init)
    }

    private var gridAvailableWidth: CGFloat {
        switch viewport {
        case .compact: return 340
        case .medium: return 540
        case .wide: return 720
        }
    }

    private var shouldDismiss: Bool {
        appLockManager.shouldHideSensitiveContent
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    InfoCallout(
                        style: .warning,
                        title: "Keep these words secret",
                        message: "Anyone with these words can spend your bitcoin. Write them down and don't take a screenshot."
                    )

                    ZStack {
                        SeedWordGrid(
                            words: words,
                            isRevealed: isRevealed,
                            availableWidth: gridAvailableWidth
                        )
                        if !isRevealed {
                            WalletRevealOverlay(
                                title: "Recovery Words Hidden",
                                subtitle: "Make sure nobody can see your screen.",
                                buttonTitle: "Tap to Show Words",
                                systemImage: "eye.fill",
                                accent: accent
                            ) {
                                isRevealed = true
                            }
                            .padding(12)
                        }
                    }

                    if let passphrase = payload.passphrase {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Passphrase")
                                .font(.title3.weight(.semibold))
                            Text("Required together with the recovery words above.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            HStack {
                                Text(verbatim: showPassphrase ? passphrase : String(repeating: "\u{2022}", count: 10))
                                    .font(.title3.monospaced())
                                    .privacySensitive()
                                    .accessibilityLabel(showPassphrase ? passphrase : "Passphrase hidden")
                                Spacer()
                                Button(showPassphrase ? "Hide" : "Show") {
                                    showPassphrase.toggle()
                                }
                                .buttonStyle(WalletGhostButtonStyle())
                            }
                            .padding(12)
                            .background(WalletTheme.recessedBackground)
                            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                            )
                        }
                    }

                    if let derivationPath {
                        Text("\(scriptTypeName) derivation path: \(derivationPath)")
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(viewport.screenPadding)
                .frame(maxWidth: WalletContentWidth.standard)
                .frame(maxWidth: .infinity)
                .sensitiveContentGuard(secretLabel: "recovery words")
            }
            .background {
                BreakerCanvasBackground(accent: accent)
            }
            .measureViewport($viewport)
            .navigationTitle("Recovery Words")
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
        }
        .onChange(of: shouldDismiss, initial: true) { _, dismissNow in
            if dismissNow {
                dismiss()
            }
        }
        .hideSecretsWhenLeaving {
            isRevealed = false
            showPassphrase = false
        }
        .walletSheetSizing(.wide)
    }
}

private struct WIFBackupSheet: View {
    let payload: WIFPayload
    let accent: Color

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appLockManager: AppLockManager
    @State private var viewport: WalletViewport = .compact
    @State private var isRevealed = false

    private var shouldDismiss: Bool {
        appLockManager.shouldHideSensitiveContent
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    InfoCallout(
                        style: .warning,
                        title: "Single private key",
                        message: "Anyone with this key can spend the bitcoin at its address. Don't screenshot or share it."
                    )

                    ZStack {
                        let revealedWIFLabel: AttributedString = {
                            var str = AttributedString(payload.wif)
                            var attrs = AttributeContainer()
                            attrs[AttributeScopes.AccessibilityAttributes.SpellOutAttribute.self] = true
                            str.mergeAttributes(attrs)
                            return str
                        }()
                        Text(verbatim: isRevealed ? payload.wif : String(repeating: "\u{2022}", count: 24))
                            .font(.title3.monospaced())
                            .privacySensitive()
                            .blur(radius: isRevealed ? 0 : 9)
                            .accessibilityHidden(!isRevealed)
                            .accessibilityLabel(Text(revealedWIFLabel))
                            .padding(14)
                            .frame(maxWidth: .infinity, minHeight: 152, alignment: .leading)
                            .background(WalletTheme.recessedBackground)
                            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                            )
                        if !isRevealed {
                            WalletRevealOverlay(
                                title: "Private Key Hidden",
                                subtitle: "Make sure nobody can see your screen.",
                                buttonTitle: "Tap to Show Private Key",
                                systemImage: "eye.fill",
                                accent: accent
                            ) {
                                isRevealed = true
                            }
                            .padding(12)
                        }
                    }

                    if isRevealed {
                        CopyFeedbackButton(
                            title: "Copy Private Key",
                            copiedTitle: "Copied \u{00B7} clears in 60s",
                            value: payload.wif,
                            copyKind: .sensitive,
                            style: .secondary(height: 46)
                        )
                    }
                }
                .padding(viewport.screenPadding)
                .frame(maxWidth: WalletContentWidth.narrow)
                .frame(maxWidth: .infinity)
                .sensitiveContentGuard(secretLabel: "private key")
            }
            .background {
                BreakerCanvasBackground(accent: accent)
            }
            .measureViewport($viewport)
            .navigationTitle("Single Private Key")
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
        }
        .onChange(of: shouldDismiss, initial: true) { _, dismissNow in
            if dismissNow {
                dismiss()
            }
        }
        .hideSecretsWhenLeaving {
            isRevealed = false
        }
        .walletSheetSizing(.form)
    }
}
