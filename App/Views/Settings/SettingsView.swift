import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
import Darwin
#endif

/// Top-level Settings view separating the Bitcoin Wallet drill-down section from App Settings.
struct SettingsView: View {
    @Binding var pendingDestination: SettingsDestination?
    var onConsumePendingDestination: (() -> Void)? = nil
    var onPushDestination: ((SettingsDestination) -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase

    init(
        pendingDestination: Binding<SettingsDestination?> = .constant(nil),
        onConsumePendingDestination: (() -> Void)? = nil,
        onPushDestination: ((SettingsDestination) -> Void)? = nil
    ) {
        self._pendingDestination = pendingDestination
        self.onConsumePendingDestination = onConsumePendingDestination
        self.onPushDestination = onPushDestination
    }
    @AppStorage("breaker.colorScheme") private var colorSchemePreference: String = "system"
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay: Bool = false
    @State private var viewport: WalletViewport = .compact
    @State private var notification: WalletNotification?
    @State private var isUpdatingAppLock = false
    @State private var showEmergencyWipeConfirmation = false
    @State private var requiresTypedWipeConfirmation = false
    @State private var wipeConfirmInput = ""
    @State private var isWipingDevice = false
    enum SettingsDestination: Hashable {
        case walletInfo
        case allWallets
        case savedAddresses
        case fiatCurrency
        case travelLock
    }
    #if DEBUG
    private enum DemoDestination: Hashable {
        case wallets
        case addresses
        case contacts
    }
    @State private var demoDestination: DemoDestination?
    #endif

    #if os(macOS)
    private enum RPCFocusField: Hashable {
        case host
        case port
        case username
        case password
    }

    @State private var showManualRPCForm = false
    @State private var rpcHostDraft = "127.0.0.1"
    @State private var rpcPortDraft = "8332"
    @State private var rpcUserDraft = ""
    @State private var rpcPasswordDraft = ""
    @FocusState private var rpcFocusedField: RPCFocusField?
    #endif

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var settingsLifecycleTaskID: String {
        "\(scenePhase == .active)|\(appLockManager.isLocked)|\(walletStore.serverConfig.network.rawValue)|\(walletStore.activeWalletID?.uuidString ?? "")"
    }

    private var activeWalletRowSubtitle: String {
        walletStore.isWatchOnlyWallet
            ? "Addresses & public key"
            : "Addresses, keys & backup"
    }

    #if os(macOS)
    private var shouldShowLocalNodeCard: Bool {
        walletStore.isLocalCoreConnected
            || walletStore.detectedCorePortForActiveNetwork != nil
            || walletStore.detectedEsploraURLForActiveNetwork != nil
            || !walletStore.serverConfig.isAutomaticServer()
    }
    #endif

    private var appVersionLabel: String? {
        let info = Bundle.main.infoDictionary
        let shortVersion = info?["CFBundleShortVersionString"] as? String
        let buildNumber = info?["CFBundleVersion"] as? String
        switch (shortVersion, buildNumber) {
        case let (v?, b?) where !v.isEmpty && !b.isEmpty:
            return "Breaker \(v) (\(b))"
        case let (v?, _) where !v.isEmpty:
            return "Breaker \(v)"
        default:
            return nil
        }
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                    bitcoinWalletCard
                    safetyCard
                    appearanceCard
                    displayCard

                    #if os(macOS)
                    if shouldShowLocalNodeCard {
                        localBitcoinNodeCard
                    }
                    #endif

                    if let appVersionLabel {
                        Text(appVersionLabel)
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 4)
                    }
                }
                .padding(viewport.screenPadding)
                .padding(.bottom, viewport.isCompact ? 36 : 12)
                .frame(maxWidth: WalletContentWidth.standard)
                .frame(maxWidth: .infinity)

                Color.clear
                    .frame(height: 1)
                    .id("settings-end")
            }
            .background {
                BreakerCanvasBackground(accent: activeAccent)
            }
            .onAppear {
                if pendingDestination != nil {
                    onConsumePendingDestination?()
                }
                if !appLockManager.isLocked {
                    if !appLockManager.isAuthenticating {
                        appLockManager.refreshBiometryCapabilities()
                    }
                    Task { @MainActor in
                        await walletStore.refreshTravelLockStateAndChainTipIfNeeded(
                            forceSyncIfMissingTip: walletStore.isTravelLockActive,
                            trigger: .automatic
                        )
                    }
                }
                #if DEBUG
                if ScreenshotLaunch.screen == "settings-end" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                        scrollProxy.scrollTo("settings-end", anchor: .bottom)
                    }
                } else if ScreenshotLaunch.screen == "wallets", demoDestination == nil {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        demoDestination = .wallets
                    }
                } else if ScreenshotLaunch.screen == "addresses", demoDestination == nil {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        demoDestination = .addresses
                    }
                } else if ScreenshotLaunch.screen == "contacts", demoDestination == nil {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        demoDestination = .contacts
                    }
                }
                #endif
            }
            #if DEBUG
            .navigationDestination(item: $demoDestination) { destination in
                switch destination {
                case .wallets:
                    WalletSwitcherView()
                case .addresses:
                    WalletAddressesView()
                case .contacts:
                    SavedAddressesView(
                        onOpenTravelLock: onPushDestination.map { push in { push(.travelLock) } }
                    )
                }
            }
            #endif
        }
        .onChange(of: pendingDestination) { _, newDestination in
            if newDestination != nil {
                onConsumePendingDestination?()
            }
        }
        .navigationDestination(for: SettingsDestination.self) { destination in
            switch destination {
            case .walletInfo:
                WalletInfoView()
            case .allWallets:
                WalletSwitcherView()
            case .savedAddresses:
                SavedAddressesView(
                    onOpenTravelLock: onPushDestination.map { push in { push(.travelLock) } }
                )
            case .fiatCurrency:
                FiatCurrencySettingsView()
            case .travelLock:
                TravelLockView()
            }
        }
        .measureViewport($viewport)
        .navigationTitle("Settings")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .walletNotification($notification)
        .task(id: settingsLifecycleTaskID) {
            guard scenePhase == .active, !appLockManager.isLocked else { return }
            if !appLockManager.isAuthenticating {
                appLockManager.refreshBiometryCapabilities()
            }
            await walletStore.refreshTravelLockStateAndChainTipIfNeeded(
                forceSyncIfMissingTip: walletStore.isTravelLockActive,
                trigger: .automatic
            )
            #if os(macOS)
            await walletStore.refreshLocalCoreStatusIfConfigured()
            #endif
        }
        .hideSecretsWhenLeaving {
            showEmergencyWipeConfirmation = false
            wipeConfirmInput = ""
        }
        .alert(
            "Emergency Wipe Device?",
            isPresented: $showEmergencyWipeConfirmation
        ) {
            if requiresTypedWipeConfirmation {
                TextField("Type \(wipeConfirmationPhrase) to confirm", text: $wipeConfirmInput)
            }
            Button("Wipe All Wallets & Keys", role: .destructive) {
                wipeDeviceNow()
            }
            .disabled(
                requiresTypedWipeConfirmation
                    && wipeConfirmInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        .caseInsensitiveCompare(wipeConfirmationPhrase) != .orderedSame
            )
            Button("Cancel", role: .cancel) {
                wipeConfirmInput = ""
            }
        } message: {
            Text(emergencyWipeConfirmationMessage)
        }
        .onDisappear {
            pendingDestination = nil
            showEmergencyWipeConfirmation = false
            wipeConfirmInput = ""
            notification = nil
            WalletKeyboard.dismiss()
            #if os(macOS)
            rpcPasswordDraft = ""
            rpcFocusedField = nil
            #endif
        }
    }

    // MARK: - Section Container

    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            WalletSectionLabel(title)
                .padding(.horizontal, 4)

            content()
        }
    }

    // MARK: - 1. Wallet Section

    private var bitcoinWalletCard: some View {
        settingsSection("Wallet") {
            WalletGroupedCard {
                VStack(spacing: 0) {
                    NavigationLink(value: SettingsDestination.walletInfo) {
                        if let activeWallet = walletStore.activeWallet {
                            WalletRowView(
                                profile: activeWallet,
                                networkAccent: activeAccent,
                                subtitle: activeWalletRowSubtitle,
                                showKindPill: true,
                                includeKindDetail: false,
                                isActive: true,
                                showChevron: true
                            )
                        } else {
                            WalletGroupedRow(
                                bitcoinColor: activeAccent,
                                title: walletStore.activeWalletName,
                                subtitle: activeWalletRowSubtitle,
                                subtitleLineLimit: 2
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(walletStore.activeWalletName), \(activeWalletRowSubtitle)")

                    WalletRowDivider()

                    NavigationLink(value: SettingsDestination.allWallets) {
                        WalletGroupedRow(
                            icon: "rectangle.stack.fill",
                            outlineColor: activeAccent,
                            title: "All Wallets",
                            subtitle: "Switch, add, or manage wallets",
                            subtitleLineLimit: 2
                        ) {
                            WalletStatusBadge(
                                "\(walletStore.wallets.count)",
                                tone: .neutral,
                                size: .compact
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("All Wallets, \(walletStore.wallets.count) \(walletStore.wallets.count == 1 ? "wallet" : "wallets")")

                    WalletRowDivider()

                    NavigationLink(value: SettingsDestination.savedAddresses) {
                        WalletGroupedRow(
                            icon: "person.2.fill",
                            outlineColor: activeAccent,
                            title: "Saved Addresses",
                            subtitle: "Manage saved Bitcoin addresses",
                            subtitleLineLimit: 2
                        ) {
                            WalletStatusBadge(
                                "\(walletStore.savedAddressesForActiveNetwork.count)",
                                tone: .neutral,
                                size: .compact
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        "Saved Addresses, \(walletStore.savedAddressesForActiveNetwork.count) \(walletStore.savedAddressesForActiveNetwork.count == 1 ? "address" : "addresses")"
                    )
                }
            }
        }
    }

    // MARK: - 2. Safety Section

    private var wipeConfirmationPhrase: String {
        "WIPE"
    }

    private var isSafetyActionBusy: Bool {
        isWipingDevice
            || walletStore.isWipingWallet
            || walletStore.isSwitchingWallet
            || walletStore.isActivatingWallet
            || walletStore.isBroadcasting
            || appLockManager.isAuthenticating
    }

    private var hasFundsInActiveWallet: Bool {
        walletStore.balance.total.satoshis > 0
            || walletStore.balance.confirmed.satoshis > 0
            || walletStore.balance.spendable.satoshis > 0
            || walletStore.balance.frozen.satoshis > 0
            || walletStore.balance.totalPending.satoshis > 0
            || walletStore.balance.immature.satoshis > 0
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

    private var emergencyWipeConfirmationMessage: String {
        var lines: [String] = []
        if let balanceLine = activeWalletBalanceSummaryForWipe {
            lines.append(balanceLine)
        }
        if walletStore.hasMultipleWallets {
            lines.append("This device currently holds \(walletStore.wallets.count) wallets.")
        }
        lines.append("Permanently deletes all wallets, private keys, local node settings, Travel Lock settings, and local app data from this device. Without your offline backups, funds cannot be recovered.")
        if requiresTypedWipeConfirmation {
            lines.append("Type \(wipeConfirmationPhrase) below to confirm you have your backups.")
        }
        return lines.joined(separator: "\n\n")
    }

    private var travelLockRowSubtitle: String {
        if walletStore.travelLockLoadFailed {
            return "Verification failed \u{00B7} signing paused"
        }
        guard let policy = walletStore.travelLockPolicy else {
            return "Time-lock sends to up to 3 saved addresses"
        }
        if policy.isTimeLockSatisfied(currentTipHeight: walletStore.travelLockSyncedTipHeight) {
            return "Time lock reached \u{00B7} ready to unlock"
        }
        if let remaining = policy.remainingBlocks(currentTipHeight: walletStore.travelLockSyncedTipHeight) {
            return "\(BitcoinAmount.groupDigits(UInt64(remaining))) \(remaining == 1 ? "block" : "blocks") remaining"
        }
        return "Active \u{00B7} sync to check block height"
    }

    private var travelLockStatusBadgeLabel: String {
        if walletStore.travelLockLoadFailed {
            return "Error"
        } else if walletStore.isTravelLockTimeLockSatisfied {
            return "Unlock"
        } else if walletStore.isTravelLockActive {
            return "Active"
        } else {
            return "Off"
        }
    }

    private var travelLockStatusBadgeTone: WalletStatusBadge.Tone {
        if walletStore.travelLockLoadFailed {
            return .danger
        } else if walletStore.isTravelLockTimeLockSatisfied {
            return .emerald
        } else if walletStore.isTravelLockActive {
            return .amber
        } else {
            return .neutral
        }
    }

    private var safetyCard: some View {
        let iconColor = appLockManager.isLockEnabled ? activeAccent : Color.secondary
        let lockMethodName = appLockManager.isBiometryAvailable
            ? appLockManager.biometryDisplayName
            : appLockManager.devicePasscodeName.capitalized
        let lockToggleBlockedByTravelLock = walletStore.isTravelLockActive && appLockManager.isLockEnabled
        let wiping = isWipingDevice || walletStore.isWipingWallet

        return settingsSection("Safety") {
            WalletGroupedCard {
                VStack(spacing: 0) {
                    WalletGroupedRow(
                        icon: appLockManager.isBiometryAvailable
                            ? appLockManager.biometrySystemImage
                            : "lock.shield.fill",
                        outlineColor: iconColor,
                        title: "App Lock",
                        subtitle: lockToggleBlockedByTravelLock
                            ? "\(lockMethodName) \u{00B7} required during Travel Lock"
                            : "Require \(lockMethodName) to open Breaker",
                        subtitleLineLimit: 2,
                        showChevron: false
                    ) {
                        Toggle(
                            "App Lock",
                            isOn: Binding(
                                get: { appLockManager.isLockEnabled },
                                set: { newValue in
                                    guard !isUpdatingAppLock, !appLockManager.isAuthenticating else { return }
                                    guard newValue || !walletStore.isTravelLockActive else { return }
                                    isUpdatingAppLock = true
                                    Task {
                                        defer { isUpdatingAppLock = false }
                                        let result = await appLockManager.setLockEnabled(newValue)
                                        if result.ok {
                                            notification = .success(newValue ? "App Lock is on." : "App Lock is off.")
                                        } else if let msg = result.message {
                                            notification = .error(msg)
                                        }
                                    }
                                }
                            )
                        )
                        .labelsHidden()
                        .disabled(isUpdatingAppLock || appLockManager.isAuthenticating || lockToggleBlockedByTravelLock)
                        .accessibilityLabel("App Lock with \(lockMethodName)")
                    }
                    .accessibilityElement(children: .combine)

                    if appLockManager.isLockEnabled {
                        WalletRowDivider()

                        Button {
                            appLockManager.lockNow()
                        } label: {
                            WalletGroupedRow(
                                icon: "lock.fill",
                                outlineColor: .secondary,
                                glyphColor: .secondary,
                                title: "Lock Now",
                                subtitle: "Immediately lock Breaker",
                                subtitleLineLimit: 2,
                                showChevron: false
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Lock Now, immediately lock Breaker")
                    }

                    WalletRowDivider()

                    NavigationLink(value: SettingsDestination.travelLock) {
                        WalletGroupedRow(
                            icon: walletStore.isTravelLockActive ? "lock.shield.fill" : "airplane.circle.fill",
                            outlineColor: walletStore.isTravelLockActive ? WalletTheme.bitcoinAmber : activeAccent,
                            title: "Travel Lock",
                            subtitle: travelLockRowSubtitle,
                            subtitleLineLimit: 2
                        ) {
                            WalletStatusBadge(
                                travelLockStatusBadgeLabel,
                                tone: travelLockStatusBadgeTone,
                                size: .compact
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Travel Lock, \(travelLockStatusBadgeLabel), \(travelLockRowSubtitle)")

                    WalletRowDivider()

                    Button(role: .destructive) {
                        wipeConfirmInput = ""
                        let hasSensitiveData = walletStore.wallets.contains { !$0.isWatchOnly }
                            || hasFundsInActiveWallet
                            || walletStore.isTravelLockActive
                        requiresTypedWipeConfirmation = hasSensitiveData
                            && !appLockManager.canEvaluateDeviceOwnerAuthenticationLive()
                        showEmergencyWipeConfirmation = true
                    } label: {
                        WalletGroupedRow(
                            icon: "trash.fill",
                            outlineColor: WalletTheme.danger,
                            glyphColor: WalletTheme.danger,
                            title: wiping ? "Wiping Device\u{2026}" : "Emergency Wipe Device",
                            titleColor: WalletTheme.danger,
                            subtitle: "Erase all wallets, keys, and local data",
                            subtitleLineLimit: 2,
                            showChevron: false
                        ) {
                            if wiping {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(WalletTheme.danger)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isSafetyActionBusy)
                    .opacity(isSafetyActionBusy ? 0.45 : 1)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Emergency Wipe Device, erase all wallets, keys, and local data")
                }
            }
        }
    }

    private func wipeDeviceNow() {
        guard !isSafetyActionBusy else { return }
        notification = nil
        isWipingDevice = true
        Task {
            defer { isWipingDevice = false }
            let authGeneration: UInt64?
            if appLockManager.canEvaluateDeviceOwnerAuthenticationLive() {
                switch await appLockManager.authenticateAction(
                    reason: "Authenticate to wipe all wallets and keys from this device"
                ) {
                case .succeeded:
                    authGeneration = appLockManager.lockGeneration
                case .cancelled:
                    return
                case .failed(let message):
                    notification = .error(message)
                    return
                }
            } else {
                authGeneration = nil
            }
            if let authGeneration, !appLockManager.isAuthorizationStillValid(for: authGeneration) {
                return
            }
            do {
                try await walletStore.wipeDeviceNow()
                appLockManager.resetForFreshInstall()
            } catch {
                notification = .error(UserFacingError.message(for: error))
            }
        }
    }

    // MARK: - 3. Appearance Section

    private var appearanceSelectionBinding: Binding<String> {
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            return .constant("dark")
        }
        #endif
        return $colorSchemePreference
    }

    private var appearanceCard: some View {
        settingsSection("Appearance") {
            WalletCard(padding: viewport.cardPadding) {
                BreakerSegmentedPill(
                    options: [
                        ("dark", "Dark"),
                        ("system", "System"),
                        ("light", "Light"),
                    ],
                    selection: appearanceSelectionBinding
                )
            }
        }
    }

    // MARK: - 4. Display Section (Display Unit + Fiat Currency)

    private var displayedFiatCurrency: FiatCurrency {
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            return .usd
        }
        #endif
        return walletStore.fiatCurrency
    }

    private var displayUnitSelectionBinding: Binding<Bool> {
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            return .constant(false)
        }
        #endif
        return Binding(
            get: { preferSatsDisplay },
            set: { newValue in
                guard newValue != preferSatsDisplay else { return }
                #if os(iOS)
                UISelectionFeedbackGenerator().selectionChanged()
                #endif
                preferSatsDisplay = newValue
            }
        )
    }

    private var displayCard: some View {
        settingsSection("Display") {
            WalletGroupedCard {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Display Unit")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)

                        BreakerSegmentedPill(
                            options: [
                                (false, "BTC"),
                                (true, "sats"),
                            ],
                            selection: displayUnitSelectionBinding
                        )
                    }
                    .padding(viewport.cardPadding)

                    Divider()
                        .opacity(0.45)

                    NavigationLink(value: SettingsDestination.fiatCurrency) {
                        WalletGroupedRow(
                            icon: "banknote.fill",
                            outlineColor: activeAccent,
                            title: "Fiat Currency",
                            subtitle: "Mainnet valuations, charts & send previews",
                            subtitleLineLimit: 2
                        ) {
                            Text(displayedFiatCurrency.pickerSummary)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        "Fiat Currency, \(displayedFiatCurrency.displayName), \(displayedFiatCurrency.code)"
                    )
                    .accessibilityHint("Choose currency for Mainnet valuations, charts, and send previews")
                }
            }
        }
    }

    // MARK: - 5. Local Bitcoin Node Card (macOS — Shown Only When Detected or Connected)

    #if os(macOS)
    private var localBitcoinNodeCard: some View {
        settingsSection("Local Bitcoin Node") {
            WalletCard(padding: viewport.cardPadding) {
                VStack(alignment: .leading, spacing: 14) {
                    if walletStore.isTravelLockActive {
                        NavigationLink(value: SettingsDestination.travelLock) {
                            TravelLockNoticeCallout(
                                tone: .subtle,
                                message: "Server and local Bitcoin Core connections are locked while Travel Lock is active.",
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens Travel Lock settings")
                    }

                if let status = walletStore.localCoreStatus, walletStore.isLocalCoreConnected {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Connected to local Bitcoin Core at \(status.endpointLabel)\(status.isPruned ? " (Pruned)" : "") \u{00B7} Block #\(status.blocks).")
                            .font(.body.weight(.medium))

                        HStack(spacing: 10) {
                            Button("Refresh Status") {
                                Task { await walletStore.refreshLocalCoreStatusIfConfigured() }
                            }
                            .buttonStyle(WalletSecondaryButtonStyle(height: 42, fullWidth: false))

                            Button("Disconnect", role: .destructive) {
                                walletStore.disconnectLocalBitcoinCore()
                                notification = .success("Disconnected from local Bitcoin Core.")
                            }
                            .buttonStyle(WalletDestructiveButtonStyle(height: 42, fullWidth: false))
                            .disabled(walletStore.isTravelLockActive)
                        }
                    }
                } else if let port = walletStore.detectedCorePortForActiveNetwork {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("Bitcoin Core detected on port \(port). Load bitcoin.conf or .cookie to connect.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 8)

                            Button {
                                Task { await walletStore.scanLocalNodesAndAutoConnect() }
                            } label: {
                                if walletStore.isScanningLocalNode {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("Rescan")
                                }
                            }
                            .buttonStyle(WalletSecondaryButtonStyle(height: 42, fullWidth: false))
                            .disabled(walletStore.isScanningLocalNode)
                        }

                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                Button {
                                    pickBitcoinConfigFile()
                                } label: {
                                    Label("Load bitcoin.conf / .cookie\u{2026}", systemImage: "doc.badge.gearshape")
                                }
                                .buttonStyle(WalletPrimaryButtonStyle(height: 42, fullWidth: false, accent: activeAccent))
                                .disabled(walletStore.isConnectingLocalCore || walletStore.isTravelLockActive)

                                Button(showManualRPCForm ? "Cancel" : "Manual RPC") {
                                    toggleManualRPCForm(defaultPort: port)
                                }
                                .buttonStyle(WalletSecondaryButtonStyle(height: 42, fullWidth: false))
                                .disabled(walletStore.isTravelLockActive)
                            }

                            VStack(spacing: 8) {
                                Button {
                                    pickBitcoinConfigFile()
                                } label: {
                                    Label("Load bitcoin.conf / .cookie\u{2026}", systemImage: "doc.badge.gearshape")
                                }
                                .buttonStyle(WalletPrimaryButtonStyle(height: 42, accent: activeAccent))
                                .disabled(walletStore.isConnectingLocalCore || walletStore.isTravelLockActive)

                                Button(showManualRPCForm ? "Cancel" : "Manual RPC") {
                                    toggleManualRPCForm(defaultPort: port)
                                }
                                .buttonStyle(WalletSecondaryButtonStyle(height: 42))
                                .disabled(walletStore.isTravelLockActive)
                            }
                        }

                        if showManualRPCForm {
                            VStack(spacing: 10) {
                                HStack(spacing: 8) {
                                    WalletInputContainer(isFocused: rpcFocusedField == .host, accentColor: activeAccent) {
                                        TextField("Host", text: $rpcHostDraft)
                                            .font(.body.monospaced())
                                            .textFieldStyle(.plain)
                                            .focused($rpcFocusedField, equals: .host)
                                    }

                                    WalletInputContainer(isFocused: rpcFocusedField == .port, accentColor: activeAccent) {
                                        TextField("Port", text: $rpcPortDraft)
                                            .font(.body.monospaced())
                                            .textFieldStyle(.plain)
                                            .focused($rpcFocusedField, equals: .port)
                                    }
                                    .frame(width: 104)
                                }

                                WalletInputContainer(isFocused: rpcFocusedField == .username, accentColor: activeAccent) {
                                    TextField("RPC Username", text: $rpcUserDraft)
                                        .font(.body.monospaced())
                                        .textFieldStyle(.plain)
                                        .focused($rpcFocusedField, equals: .username)
                                }

                                WalletInputContainer(isFocused: rpcFocusedField == .password, accentColor: activeAccent) {
                                    SecureField("RPC Password", text: $rpcPasswordDraft)
                                        .font(.body.monospaced())
                                        .textFieldStyle(.plain)
                                        .autocorrectionDisabled(true)
                                        .privacySensitive()
                                        .focused($rpcFocusedField, equals: .password)
                                }

                                Button {
                                    connectManualLocalCore()
                                } label: {
                                    if walletStore.isConnectingLocalCore {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Text("Connect to Local Bitcoin Core")
                                    }
                                }
                                .buttonStyle(WalletPrimaryButtonStyle(height: 42, accent: activeAccent))
                                .disabled(
                                    walletStore.isConnectingLocalCore
                                        || rpcHostDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        || rpcUserDraft.isEmpty
                                        || rpcPasswordDraft.isEmpty
                                )
                            }
                            .padding(.top, 2)
                        }
                    }
                }

                if !walletStore.serverConfig.isAutomaticServer() {
                    if walletStore.isLocalCoreConnected || walletStore.detectedCorePortForActiveNetwork != nil {
                        Divider().opacity(0.5)
                    }
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Using local Esplora")
                                .font(.subheadline.weight(.semibold))
                            Text(walletStore.serverConfig.activeEsploraURL)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Use Automatic") {
                            Task {
                                await walletStore.resetToAutomaticServer()
                                notification = .success("Switched back to automatic routing.")
                                await walletStore.syncWallet(fullScan: false)
                            }
                        }
                        .buttonStyle(WalletSecondaryButtonStyle(height: 42, fullWidth: false))
                        .disabled(walletStore.isBroadcasting || walletStore.isSwitchingWallet || walletStore.isWipingWallet || walletStore.isTravelLockActive)
                    }
                } else if let localEsplora = walletStore.detectedEsploraURLForActiveNetwork {
                    if walletStore.isLocalCoreConnected || walletStore.detectedCorePortForActiveNetwork != nil {
                        Divider().opacity(0.5)
                    }
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Local Esplora detected")
                                .font(.subheadline.weight(.semibold))
                            Text(localEsplora)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Use Local Esplora") {
                            Task {
                                do {
                                    try await walletStore.useDetectedLocalEsplora()
                                    notification = .success("Switched wallet server to \(localEsplora).")
                                    await walletStore.syncWallet(fullScan: false)
                                } catch {
                                    notification = .error(UserFacingError.message(for: error))
                                }
                            }
                        }
                        .buttonStyle(WalletSecondaryButtonStyle(height: 42, fullWidth: false))
                        .disabled(walletStore.isBroadcasting || walletStore.isSwitchingWallet || walletStore.isWipingWallet || walletStore.isTravelLockActive)
                    }
                }
            }
        }
        }
    }

    private func toggleManualRPCForm(defaultPort: UInt16) {
        if showManualRPCForm {
            showManualRPCForm = false
            rpcPasswordDraft = ""
            rpcFocusedField = nil
        } else {
            rpcPortDraft = String(defaultPort)
            showManualRPCForm = true
        }
    }

    private func realHomeDirectoryURL() -> URL {
        if let pw = getpwuid(getuid()), let homeDir = pw.pointee.pw_dir {
            let path = String(cString: homeDir)
            if !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private func pickBitcoinConfigFile() {
        let panel = NSOpenPanel()
        panel.title = "Select bitcoin.conf or .cookie"
        panel.message = "Choose your Bitcoin Core bitcoin.conf or .cookie file (usually inside ~/.bitcoin) to connect locally."
        panel.showsHiddenFiles = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = realHomeDirectoryURL().appendingPathComponent(".bitcoin", isDirectory: true)

        let handleSelection: (NSApplication.ModalResponse) -> Void = { response in
            Task { @MainActor in
                // Reconcile active/inactive state after NSOpenPanel closes (even on Cancel)
                // so AppLockManager never leaves a stale privacy cover on macOS.
                appLockManager.reconcileActiveState()
                guard response == .OK, let url = panel.url else { return }
                notification = nil
                do {
                    try await walletStore.connectLocalBitcoinCore(fromConfigFile: url)
                    notification = .success("Connected to local Bitcoin Core (\(walletStore.localCoreStatus?.endpointLabel ?? "127.0.0.1")). Fees and broadcasts now use your node.")
                } catch {
                    notification = .error(UserFacingError.message(for: error))
                }
            }
        }

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handleSelection)
        } else {
            panel.begin(completionHandler: handleSelection)
        }
    }

    private func connectManualLocalCore() {
        notification = nil
        guard let port = UInt16(rpcPortDraft.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            notification = .error("Enter a valid RPC port (e.g. 8332).")
            return
        }
        let host = rpcHostDraft
        let username = rpcUserDraft
        let password = rpcPasswordDraft
        Task {
            do {
                try await walletStore.connectLocalBitcoinCore(
                    host: host,
                    port: port,
                    username: username,
                    password: password
                )
                rpcPasswordDraft = ""
                rpcFocusedField = nil
                showManualRPCForm = false
                notification = .success("Connected to local Bitcoin Core (\(host):\(port)).")
            } catch {
                notification = .error(UserFacingError.message(for: error))
            }
        }
    }
    #endif
}

/// Lightweight picker screen for selecting Breaker's Mainnet fiat display currency.
private struct FiatCurrencySettingsView: View {
    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var viewport: WalletViewport = .compact

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: walletStore.serverConfig.network, colorScheme: colorScheme)
    }

    private var selectedCurrency: FiatCurrency {
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            return .usd
        }
        #endif
        return walletStore.fiatCurrency
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                WalletGroupedCard {
                    VStack(spacing: 0) {
                        ForEach(Array(FiatCurrency.allCases.enumerated()), id: \.element.id) { index, currency in
                            let isSelected = currency == selectedCurrency
                            Button {
                                guard currency != selectedCurrency else { return }
                                #if os(iOS)
                                UISelectionFeedbackGenerator().selectionChanged()
                                #endif
                                walletStore.setFiatCurrency(currency)
                            } label: {
                                HStack(spacing: 12) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                                            .fill(WalletTheme.recessedBackground)
                                            .frame(width: 36, height: 36)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                                                    .strokeBorder(
                                                        isSelected ? activeAccent.opacity(0.55) : WalletTheme.cardBorder,
                                                        lineWidth: 1
                                                    )
                                            )
                                        Text(currency.symbol)
                                            .font(.system(size: currency.symbol.count > 2 ? 11.5 : 15, weight: .bold, design: .rounded))
                                            .foregroundStyle(isSelected ? accentTextColor : .primary)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.7)
                                    }
                                    .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(currency.displayName)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(currency.code)
                                            .font(.footnote.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 8)

                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(accentTextColor)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .frame(minHeight: 52)
                                .walletHoverHighlight()
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("\(currency.displayName), \(currency.code)")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])

                            if index < FiatCurrency.allCases.count - 1 {
                                WalletRowDivider()
                            }
                        }
                    }
                }

                Text("Mainnet valuations, charts, and send previews use live public market rates. Pricing is optional and never shares wallet keys or addresses.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            .padding(viewport.screenPadding)
            .padding(.bottom, viewport.isCompact ? 36 : 12)
            .frame(maxWidth: WalletContentWidth.standard)
            .frame(maxWidth: .infinity)
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .measureViewport($viewport)
        .navigationTitle("Fiat Currency")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
