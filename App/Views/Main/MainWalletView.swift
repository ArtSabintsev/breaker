import SwiftUI
import WalletCore

enum WalletSection: String, CaseIterable, Identifiable {
    case home
    case receive
    case send
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Overview"
        case .receive: return "Receive"
        case .send: return "Send"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "house"
        case .receive: return "arrow.down.left"
        case .send: return "arrow.up.right"
        case .settings: return "gearshape"
        }
    }

    var shortcutKey: KeyEquivalent {
        switch self {
        case .home: return "1"
        case .receive: return "2"
        case .send: return "3"
        case .settings: return "4"
        }
    }
}

private enum MainWalletActiveSheet: Identifiable {
    case walletSwitcher
    case addWallet
    case celebration(TransactionCelebrationEvent)

    var id: String {
        switch self {
        case .walletSwitcher: return "walletSwitcher"
        case .addWallet: return "addWallet"
        case .celebration(let event): return "celebration-\(event.id)"
        }
    }
}

private enum MainWalletLifecycleAction {
    case networkChanged(AppNetwork)
    case walletChanged(UUID?)
    case pendingCelebrationCountChanged(Int)
    case scenePhaseChanged(ScenePhase)
    case lockStateChanged(Bool)
    case privacyCoverChanged(Bool)
    case appLockPromptChanged(Bool)
    case activeSheetPresenceChanged(was: Bool, isNow: Bool)
    case sendReviewPresenceChanged(was: Bool, isNow: Bool)
    case pollExternalModalCelebration
    case onDisappear
    case handleAppCommand(BreakerAppCommand)
    case onAppear
    case shouldPromptAppLockChanged(Bool)
    case sendReviewDismissed
    case completeSendAndReturnHome
    case activeSheetDismissed
    case dismissActiveSheet
    case dismissSheetAndOpenTravelLock
}

/// Adaptive root shell:
/// - macOS: desktop `NavigationSplitView` sidebar shell
/// - iPad regular/wide width (>= 760 pt): tablet `NavigationSplitView` sidebar shell
/// - iPhone & compact iPad Split View: bottom `TabView`
struct MainWalletView: View {
    private typealias ActiveSheet = MainWalletActiveSheet

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false
    @StateObject private var sendDraftStore = SendDraftStore()

    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var isWideRegularWidth: Bool?
    #endif
    @State private var selectedSection: WalletSection = .home
    @State private var sectionPaths: [WalletSection: NavigationPath] = [:]
    @State private var pendingSettingsDestination: SettingsView.SettingsDestination?
    @State private var pendingOpenTravelLockAfterSheetDismiss = false
    @State private var showAppLockPrompt = false
    @State private var appLockPromptError: String?
    @State private var activeSheet: ActiveSheet?
    @State private var isDismissingActiveSheet = false
    @State private var isDismissingSendReview = false
    @State private var celebrationScheduleTask: Task<Void, Never>?
    @State private var activeSheetDismissFallbackTask: Task<Void, Never>?
    @State private var sendReviewDismissFallbackTask: Task<Void, Never>?
    @State private var homePostSendRefreshToken: UInt64 = 0
    @State private var homePostSendScrollToken: UInt64 = 0
    @State private var pendingPostSendHomeRefresh = false

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var isWalletActionBusy: Bool {
        walletStore.isSwitchingWallet || walletStore.isWipingWallet || walletStore.isActivatingWallet
    }

    var body: some View {
        Group {
            #if os(macOS)
            macShell
            #else
            adaptiveIOSShell
            #endif
        }
        .modifier(MainWalletModalsModifier(
            sendDraftStore: sendDraftStore,
            activeAccent: activeAccent,
            showAppLockPrompt: $showAppLockPrompt,
            appLockPromptError: $appLockPromptError,
            activeSheet: $activeSheet,
            onAction: handleLifecycleAction
        ))
        .modifier(MainWalletContextSyncModifier(
            sendDraftStore: sendDraftStore,
            showAppLockPrompt: showAppLockPrompt,
            hasActiveSheet: activeSheet != nil,
            shouldWaitForExternalModalDismissal: celebrationPresentationGate(hasExternalModal: false).shouldWaitForExternalModalDismissal,
            onAction: handleLifecycleAction
        ))
        .modifier(MainWalletAppLifecycleModifier(
            onAction: handleLifecycleAction
        ))
        .onChange(of: selectedSection) { _, newSection in
            if newSection != .settings {
                pendingSettingsDestination = nil
            }
        }
    }

    private func handleLifecycleAction(_ action: MainWalletLifecycleAction) {
        switch action {
        case .networkChanged(let newNetwork):
            pendingPostSendHomeRefresh = false
            sendDraftStore.syncContext(
                walletID: walletStore.activeWalletID,
                network: newNetwork,
                preferSatsDisplay: preferSatsDisplay
            )
            dismissStaleCelebrationIfNeeded()
        case .walletChanged(let newWalletID):
            pendingPostSendHomeRefresh = false
            sendDraftStore.syncContext(
                walletID: newWalletID,
                network: walletStore.serverConfig.network,
                preferSatsDisplay: preferSatsDisplay
            )
            dismissStaleCelebrationIfNeeded()
        case .pendingCelebrationCountChanged(let newCount):
            if newCount > 0 {
                scheduleCelebrationPresentation(delayNanoseconds: 0)
            } else {
                celebrationScheduleTask?.cancel()
                celebrationScheduleTask = nil
            }
        case .scenePhaseChanged(let newPhase):
            if newPhase == .active {
                scheduleCelebrationPresentation(delayNanoseconds: 150_000_000)
            } else {
                celebrationScheduleTask?.cancel()
                celebrationScheduleTask = nil
            }
        case .lockStateChanged(let isLocked):
            if !isLocked {
                scheduleCelebrationPresentation(delayNanoseconds: 150_000_000)
            } else {
                celebrationScheduleTask?.cancel()
                celebrationScheduleTask = nil
            }
        case .privacyCoverChanged(let isCovered):
            if !isCovered {
                scheduleCelebrationPresentation(delayNanoseconds: 150_000_000)
            } else {
                celebrationScheduleTask?.cancel()
                celebrationScheduleTask = nil
            }
        case .appLockPromptChanged(let isShowing):
            if !isShowing {
                scheduleCelebrationPresentation(delayNanoseconds: 380_000_000)
            }
        case .activeSheetPresenceChanged(let wasPresented, let isPresented):
            if wasPresented && !isPresented {
                beginActiveSheetDismissalGuard()
            } else if isPresented {
                activeSheetDismissFallbackTask?.cancel()
                activeSheetDismissFallbackTask = nil
                isDismissingActiveSheet = false
            }
        case .sendReviewPresenceChanged(let wasPresented, let isPresented):
            if wasPresented && !isPresented {
                beginSendReviewDismissalGuard()
            } else if isPresented {
                sendReviewDismissFallbackTask?.cancel()
                sendReviewDismissFallbackTask = nil
                isDismissingSendReview = false
            }
        case .pollExternalModalCelebration:
            presentNextCelebrationIfEligible()
        case .onDisappear:
            celebrationScheduleTask?.cancel()
            celebrationScheduleTask = nil
            activeSheetDismissFallbackTask?.cancel()
            activeSheetDismissFallbackTask = nil
            sendReviewDismissFallbackTask?.cancel()
            sendReviewDismissFallbackTask = nil
            pendingSettingsDestination = nil
            pendingOpenTravelLockAfterSheetDismiss = false
        case .handleAppCommand(let command):
            handleAppCommand(command)
        case .onAppear:
            #if DEBUG
            if ScreenshotLaunch.screen == "settings"
                || ScreenshotLaunch.screen == "settings-end"
                || ScreenshotLaunch.screen == "wallets"
                || ScreenshotLaunch.screen == "addresses"
                || ScreenshotLaunch.screen == "contacts" {
                selectedSection = .settings
            } else if ScreenshotLaunch.screen == "receive" {
                selectedSection = .receive
            } else if ScreenshotLaunch.screen == "send"
                || ScreenshotLaunch.screen == "send-recipient"
                || ScreenshotLaunch.screen == "send-unsaved"
                || ScreenshotLaunch.screen == "send-recipient-filled"
                || ScreenshotLaunch.screen == "send-amount"
                || ScreenshotLaunch.screen == "send-review"
                || ScreenshotLaunch.screen == "send-contacts" {
                selectedSection = .send
            } else if ScreenshotLaunch.screen == "home" {
                selectedSection = .home
            } else if ScreenshotLaunch.screen == "celebration-received" {
                selectedSection = .home
                presentDemoCelebration(kind: .received)
            } else if ScreenshotLaunch.screen == "celebration-confirmed" {
                selectedSection = .home
                presentDemoCelebration(kind: .confirmed)
            } else if ScreenshotLaunch.screen == "lock" {
                appLockManager.presentLockScreenForScreenshot()
            }
            #endif
            sendDraftStore.syncContext(
                walletID: walletStore.activeWalletID,
                network: walletStore.serverConfig.network,
                preferSatsDisplay: preferSatsDisplay
            )
            evaluateAppLockPromptIfNeeded()
            presentNextCelebrationIfEligible()
            if !appLockManager.isLocked && walletStore.hasWallet {
                Task { @MainActor in
                    await walletStore.refreshTravelLockStateAndChainTipIfNeeded(
                        forceSyncIfMissingTip: walletStore.isTravelLockActive,
                        trigger: .automatic
                    )
                }
            }
        case .shouldPromptAppLockChanged(let shouldPrompt):
            if shouldPrompt {
                evaluateAppLockPromptIfNeeded()
            }
        case .sendReviewDismissed:
            finalizeSendReviewDismissal(
                celebrationDelayNanoseconds: 380_000_000,
                cancelFallbackTask: true
            )
        case .completeSendAndReturnHome:
            completeSendAndReturnHome()
        case .activeSheetDismissed:
            activeSheetDismissFallbackTask?.cancel()
            activeSheetDismissFallbackTask = nil
            isDismissingActiveSheet = false
            if pendingOpenTravelLockAfterSheetDismiss {
                pendingOpenTravelLockAfterSheetDismiss = false
                openTravelLockSettings()
            }
            scheduleCelebrationPresentation(delayNanoseconds: 380_000_000)
        case .dismissActiveSheet:
            dismissActiveSheet()
        case .dismissSheetAndOpenTravelLock:
            pendingOpenTravelLockAfterSheetDismiss = true
            dismissActiveSheet()
        }
    }

    private func celebrationPresentationGate(hasExternalModal: Bool) -> CelebrationPresentationGate {
        CelebrationPresentationGate(
            pendingCount: walletStore.pendingCelebrationCount,
            isSceneActive: scenePhase == .active,
            isLocked: appLockManager.isLocked,
            isAuthenticating: appLockManager.isAuthenticating,
            isPrivacyCovered: appLockManager.shouldShowPrivacyCover,
            isWalletReady: walletStore.loadState == .ready,
            isBroadcasting: walletStore.isBroadcasting,
            isWalletActionBusy: isWalletActionBusy,
            hasActiveSheet: activeSheet != nil,
            isDismissingActiveSheet: isDismissingActiveSheet,
            hasSendReviewPresented: sendDraftStore.preparedPreview != nil,
            isDismissingSendReview: isDismissingSendReview,
            hasAppLockAlert: showAppLockPrompt || appLockPromptError != nil,
            hasExternalModal: hasExternalModal
        )
    }

    private func dismissActiveSheet() {
        guard activeSheet != nil else { return }
        beginActiveSheetDismissalGuard()
        activeSheet = nil
    }

    private func beginActiveSheetDismissalGuard() {
        isDismissingActiveSheet = true
        celebrationScheduleTask?.cancel()
        celebrationScheduleTask = nil
        activeSheetDismissFallbackTask?.cancel()
        activeSheetDismissFallbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            if isDismissingActiveSheet && activeSheet == nil {
                isDismissingActiveSheet = false
                if pendingOpenTravelLockAfterSheetDismiss {
                    pendingOpenTravelLockAfterSheetDismiss = false
                    openTravelLockSettings()
                }
                scheduleCelebrationPresentation(delayNanoseconds: 0)
            }
            activeSheetDismissFallbackTask = nil
        }
    }

    private func beginSendReviewDismissalGuard() {
        isDismissingSendReview = true
        celebrationScheduleTask?.cancel()
        celebrationScheduleTask = nil
        sendReviewDismissFallbackTask?.cancel()
        sendReviewDismissFallbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            if isDismissingSendReview && sendDraftStore.preparedPreview == nil {
                finalizeSendReviewDismissal(
                    celebrationDelayNanoseconds: 0,
                    cancelFallbackTask: false
                )
            } else {
                sendReviewDismissFallbackTask = nil
            }
        }
    }

    private func finalizeSendReviewDismissal(
        celebrationDelayNanoseconds: UInt64,
        cancelFallbackTask: Bool
    ) {
        if cancelFallbackTask {
            sendReviewDismissFallbackTask?.cancel()
        }
        sendReviewDismissFallbackTask = nil
        isDismissingSendReview = false
        if sendDraftStore.didBroadcastCurrentPreview {
            completeSendAndReturnHome()
        }
        if pendingPostSendHomeRefresh {
            pendingPostSendHomeRefresh = false
            homePostSendScrollToken &+= 1
            Task { await walletStore.refreshAfterReturningHomeFromSend() }
        }
        scheduleCelebrationPresentation(delayNanoseconds: celebrationDelayNanoseconds)
    }

    private func scheduleCelebrationPresentation(delayNanoseconds: UInt64) {
        celebrationScheduleTask?.cancel()
        celebrationScheduleTask = nil
        guard walletStore.pendingCelebrationCount > 0 else { return }
        if delayNanoseconds == 0 {
            presentNextCelebrationIfEligible()
            return
        }
        celebrationScheduleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled else { return }
            celebrationScheduleTask = nil
            presentNextCelebrationIfEligible()
        }
    }

    private func presentNextCelebrationIfEligible() {
        let gate = celebrationPresentationGate(hasExternalModal: BreakerAppCommand.hasPresentedModal())
        guard gate.canPresentNow,
              let next = walletStore.dequeueNextCelebration() else {
            return
        }
        activeSheet = .celebration(next)
    }

    private func dismissStaleCelebrationIfNeeded() {
        if case .celebration(let event) = activeSheet,
           event.walletID != walletStore.activeWalletID || event.network != walletStore.serverConfig.network {
            dismissActiveSheet()
        }
    }

    #if DEBUG
    private func presentDemoCelebration(kind: TransactionCelebrationKind) {
        guard ScreenshotLaunch.isDemo else { return }
        let walletID = walletStore.activeWalletID ?? UUID()
        let network = walletStore.serverConfig.network
        let tx: WalletTransactionItem
        switch kind {
        case .received:
            tx = WalletTransactionItem(
                txid: "f8e2a19c4d7b06e31a92c5d8b4e17039a6c8f2b1d4e90537c1a8b6e2d9f40182",
                sentSatoshis: 0,
                receivedSatoshis: 12_500_000,
                balanceDelta: 12_500_000,
                feeSatoshis: 310,
                feeRateSatPerVb: 2,
                vsize: 141,
                isConfirmed: false,
                confirmationHeight: nil,
                confirmations: 0,
                timestamp: Date()
            )
        case .confirmed:
            tx = walletStore.transactions.first ?? WalletTransactionItem(
                txid: "a4b8f19c2e7d06a14f83b2c9e5d10478f2a9c6b3d8e1047a9c2f5b8e1d4a7c03",
                sentSatoshis: 0,
                receivedSatoshis: 50_000_000,
                balanceDelta: 50_000_000,
                feeSatoshis: 423,
                feeRateSatPerVb: 3,
                vsize: 141,
                isConfirmed: true,
                confirmationHeight: 924_810,
                confirmations: 1,
                timestamp: Date()
            )
        }
        let event = TransactionCelebrationEvent(
            kind: kind,
            scope: TransactionCelebrationScope(walletID: walletID, network: network),
            transaction: tx
        )
        activeSheet = .celebration(event)
    }
    #endif

    private func completeSendAndReturnHome() {
        sendDraftStore.reset(preferSatsDisplay: preferSatsDisplay)
        sectionPaths[.home] = NavigationPath()
        selectedSection = .home
        homePostSendRefreshToken &+= 1
        pendingPostSendHomeRefresh = true
    }

    private func openTravelLockSettings() {
        var targetPath = NavigationPath()
        targetPath.append(SettingsView.SettingsDestination.travelLock)

        if selectedSection == .settings {
            if sectionPaths[.settings] == targetPath || pendingSettingsDestination == .travelLock {
                return
            }
            pendingSettingsDestination = nil
            sectionPaths[.settings] = targetPath
        } else if sectionPaths[.settings] == targetPath {
            pendingSettingsDestination = nil
            selectedSection = .settings
        } else {
            sectionPaths[.settings] = NavigationPath()
            pendingSettingsDestination = .travelLock
            selectedSection = .settings
        }
    }

    private func consumePendingSettingsDestination() {
        guard let destination = pendingSettingsDestination else { return }
        pendingSettingsDestination = nil
        guard selectedSection == .settings else { return }
        var targetPath = NavigationPath()
        targetPath.append(destination)
        guard sectionPaths[.settings] != targetPath else { return }
        sectionPaths[.settings] = targetPath
    }

    private func appendSettingsDestination(_ destination: SettingsView.SettingsDestination) {
        var path = sectionPaths[.settings] ?? NavigationPath()
        path.append(destination)
        sectionPaths[.settings] = path
    }

    private func evaluateAppLockPromptIfNeeded() {
        guard walletStore.shouldPromptAppLock else { return }
        if !appLockManager.isLockEnabled && appLockManager.isDevicePasscodeAvailable {
            showAppLockPrompt = true
        } else {
            walletStore.shouldPromptAppLock = false
        }
    }

    private func pathBinding(for section: WalletSection) -> Binding<NavigationPath> {
        Binding(
            get: { sectionPaths[section] ?? NavigationPath() },
            set: { sectionPaths[section] = $0 }
        )
    }

    private func handleAppCommand(_ command: BreakerAppCommand) {
        guard !appLockManager.isLocked,
              !appLockManager.isAuthenticating,
              !appLockManager.shouldShowPrivacyCover,
              walletStore.loadState == .ready,
              activeSheet == nil,
              !isDismissingActiveSheet,
              sendDraftStore.preparedPreview == nil,
              !isDismissingSendReview,
              !showAppLockPrompt,
              appLockPromptError == nil,
              !BreakerAppCommand.hasPresentedModal() else {
            return
        }
        switch command {
        case .selectSection(let section):
            if selectedSection == section {
                sectionPaths[section] = NavigationPath()
            } else {
                selectedSection = section
            }
        case .addWallet:
            guard !isWalletActionBusy else { return }
            activeSheet = .addWallet
        case .switchWallet:
            guard !isWalletActionBusy else { return }
            activeSheet = .walletSwitcher
        }
    }

    // MARK: - macOS Desktop Shell

    #if os(macOS)
    private var macShell: some View {
        NavigationSplitView {
            MainWalletSidebarView(
                selectedSection: $selectedSection,
                sectionPaths: $sectionPaths,
                activeSheet: $activeSheet,
                activeAccent: activeAccent,
                isWalletActionBusy: isWalletActionBusy
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 244, max: 272)
            .safeAreaInset(edge: .bottom) {
                MainWalletSidebarFooter(selectedSection: $selectedSection)
            }
            .background(WalletTheme.sidebarBackground)
        } detail: {
            NavigationStack(path: pathBinding(for: selectedSection)) {
                detailView(for: selectedSection, showsInlineWalletSwitcher: false)
            }
            .background(WalletTheme.canvasBackground)
        }
        .frame(minWidth: 840, minHeight: 580)
    }
    #endif

    // MARK: - iPad Regular Sidebar Shell & iPhone Tab Shell

    #if !os(macOS)
    @ViewBuilder
    private var adaptiveIOSShell: some View {
        let content = Group {
            if horizontalSizeClass != .regular {
                iosTabShell
            } else if let isWideRegularWidth {
                if isWideRegularWidth {
                    ipadSidebarShell
                } else {
                    iosTabShell
                }
            } else {
                // Greedy placeholder so onGeometryChange measures the window width synchronously
                // before the first frame paints, avoiding a 1-frame Split View -> TabView flash.
                WalletTheme.canvasBackground.ignoresSafeArea()
            }
        }

        if #available(iOS 18.0, *) {
            content.onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                guard newWidth > 0 else { return }
                let isWide = newWidth >= 760
                if isWideRegularWidth != isWide {
                    isWideRegularWidth = isWide
                }
            }
        } else {
            content.background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            guard proxy.size.width > 0 else { return }
                            isWideRegularWidth = proxy.size.width >= 760
                        }
                        .onChange(of: proxy.size.width) { _, newWidth in
                            guard newWidth > 0 else { return }
                            let isWide = newWidth >= 760
                            if isWideRegularWidth != isWide {
                                isWideRegularWidth = isWide
                            }
                        }
                }
            }
        }
    }

    private var ipadSidebarShell: some View {
        NavigationSplitView {
            MainWalletSidebarView(
                selectedSection: $selectedSection,
                sectionPaths: $sectionPaths,
                activeSheet: $activeSheet,
                activeAccent: activeAccent,
                isWalletActionBusy: isWalletActionBusy
            )
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                MainWalletSidebarFooter(selectedSection: $selectedSection)
            }
            .background(WalletTheme.sidebarBackground)
            .navigationSplitViewColumnWidth(min: 240, ideal: 264, max: 296)
        } detail: {
            NavigationStack(path: pathBinding(for: selectedSection)) {
                detailView(for: selectedSection, showsInlineWalletSwitcher: false)
            }
            .background(WalletTheme.canvasBackground)
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var iosTabShell: some View {
        TabView(selection: $selectedSection) {
            NavigationStack(path: pathBinding(for: .home)) {
                HomeView(
                    onOpenReceive: { selectedSection = .receive },
                    onOpenSend: { selectedSection = .send },
                    onOpenTravelLock: { openTravelLockSettings() },
                    showsInlineWalletSwitcher: true,
                    postSendRefreshToken: homePostSendRefreshToken,
                    postSendScrollToken: homePostSendScrollToken
                )
            }
            .tabItem { Label(WalletSection.home.title, systemImage: WalletSection.home.systemImage) }
            .tag(WalletSection.home)

            NavigationStack(path: pathBinding(for: .receive)) {
                ReceiveView()
            }
            .tabItem { Label(WalletSection.receive.title, systemImage: WalletSection.receive.systemImage) }
            .tag(WalletSection.receive)

            NavigationStack(path: pathBinding(for: .send)) {
                SendView(onOpenTravelLock: { openTravelLockSettings() })
            }
            .tabItem { Label(WalletSection.send.title, systemImage: WalletSection.send.systemImage) }
            .tag(WalletSection.send)

            NavigationStack(path: pathBinding(for: .settings)) {
                SettingsView(
                    pendingDestination: $pendingSettingsDestination,
                    onConsumePendingDestination: { consumePendingSettingsDestination() },
                    onPushDestination: { appendSettingsDestination($0) }
                )
            }
            .tabItem { Label(WalletSection.settings.title, systemImage: WalletSection.settings.systemImage) }
            .tag(WalletSection.settings)
        }
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarBackground(WalletTheme.sidebarBackground, for: .tabBar)
    }
    #endif

    @ViewBuilder
    private func detailView(for section: WalletSection, showsInlineWalletSwitcher: Bool) -> some View {
        switch section {
        case .home:
            #if os(macOS)
            HomeView(
                onOpenReceive: { selectedSection = .receive },
                onOpenSend: { selectedSection = .send },
                onOpenSettings: { selectedSection = .settings },
                onOpenTravelLock: { openTravelLockSettings() },
                showsInlineWalletSwitcher: showsInlineWalletSwitcher,
                postSendRefreshToken: homePostSendRefreshToken,
                postSendScrollToken: homePostSendScrollToken
            )
            #else
            HomeView(
                onOpenReceive: { selectedSection = .receive },
                onOpenSend: { selectedSection = .send },
                onOpenSettings: nil,
                onOpenTravelLock: { openTravelLockSettings() },
                showsInlineWalletSwitcher: showsInlineWalletSwitcher,
                postSendRefreshToken: homePostSendRefreshToken,
                postSendScrollToken: homePostSendScrollToken
            )
            #endif
        case .receive:
            ReceiveView()
        case .send:
            SendView(onOpenTravelLock: { openTravelLockSettings() })
        case .settings:
            SettingsView(
                pendingDestination: $pendingSettingsDestination,
                onConsumePendingDestination: { consumePendingSettingsDestination() },
                onPushDestination: { appendSettingsDestination($0) }
            )
        }
    }
}

// MARK: - Extracted MainWalletView Modifiers & Sidebar Subviews

private struct MainWalletModalsModifier: ViewModifier {
    @ObservedObject var sendDraftStore: SendDraftStore
    let activeAccent: Color
    @Binding var showAppLockPrompt: Bool
    @Binding var appLockPromptError: String?
    @Binding var activeSheet: MainWalletActiveSheet?
    let onAction: (MainWalletLifecycleAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager

    func body(content: Content) -> some View {
        content
            // Hoist SendReviewView above adaptiveIOSShell so resizing iPad Split View across the
            // 760pt breakpoint never unmounts an in-flight broadcast or SendSuccessView receipt.
            .sheet(item: $sendDraftStore.preparedPreview, onDismiss: {
                onAction(.sendReviewDismissed)
            }) { preview in
                SendReviewView(
                    preview: preview,
                    displayUnit: sendDraftStore.amountUnit,
                    paymentRequestLabel: sendDraftStore.parsedLabel,
                    paymentRequestMessage: sendDraftStore.parsedMessage,
                    onBroadcastSucceeded: {
                        sendDraftStore.markCurrentPreviewBroadcasted()
                    }
                ) {
                    onAction(.completeSendAndReturnHome)
                }
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if walletStore.serverConfig.network.isTestNetwork {
                    TestNetworkBanner(network: walletStore.serverConfig.network)
                }
            }
            .tint(WalletTheme.tintColor(for: walletStore.serverConfig.network))
            .environmentObject(sendDraftStore)
            .alert("Lock this wallet?", isPresented: $showAppLockPrompt) {
                Button(appLockManager.lockToggleTitle) {
                    Task {
                        let result = await appLockManager.setLockEnabled(true)
                        walletStore.shouldPromptAppLock = false
                        if !result.ok, let message = result.message {
                            appLockPromptError = message
                        }
                    }
                }
                Button("Not Now", role: .cancel) {
                    walletStore.shouldPromptAppLock = false
                }
            } message: {
                Text("Require \(appLockManager.unlockMethodPhrase) to open Breaker.")
            }
            .alert(
                "Lock wasn't turned on",
                isPresented: Binding(
                    get: { appLockPromptError != nil },
                    set: { if !$0 { appLockPromptError = nil } }
                )
            ) {
                Button("OK", role: .cancel) { appLockPromptError = nil }
            } message: {
                Text(appLockPromptError ?? "")
            }
            .sheet(item: $activeSheet, onDismiss: {
                onAction(.activeSheetDismissed)
            }) { sheet in
                switch sheet {
                case .walletSwitcher:
                    WalletSwitcherSheet(
                        onOpenTravelLock: {
                            onAction(.dismissSheetAndOpenTravelLock)
                        }
                    )
                    .privacyShielded()
                    .environmentObject(walletStore)
                    .environmentObject(appLockManager)
                case .addWallet:
                    AddWalletSheet {
                        onAction(.dismissActiveSheet)
                    }
                    .privacyShielded()
                    .environmentObject(walletStore)
                    .environmentObject(appLockManager)
                case .celebration(let event):
                    TransactionCelebrationView(event: event) {
                        onAction(.dismissActiveSheet)
                    }
                    .privacyShielded()
                    .environmentObject(walletStore)
                    .environmentObject(appLockManager)
                }
            }
    }
}

private struct MainWalletContextSyncModifier: ViewModifier {
    @ObservedObject var sendDraftStore: SendDraftStore
    let showAppLockPrompt: Bool
    let hasActiveSheet: Bool
    let shouldWaitForExternalModalDismissal: Bool
    let onAction: (MainWalletLifecycleAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: walletStore.serverConfig.network) { _, newNetwork in
                onAction(.networkChanged(newNetwork))
            }
            .onChange(of: walletStore.activeWalletID) { _, newWalletID in
                onAction(.walletChanged(newWalletID))
            }
            .onChange(of: walletStore.pendingCelebrationCount) { _, newCount in
                onAction(.pendingCelebrationCountChanged(newCount))
            }
            .onChange(of: scenePhase) { _, newPhase in
                onAction(.scenePhaseChanged(newPhase))
            }
            .onChange(of: appLockManager.isLocked) { _, isLocked in
                onAction(.lockStateChanged(isLocked))
            }
            .onChange(of: appLockManager.shouldShowPrivacyCover) { _, isCovered in
                onAction(.privacyCoverChanged(isCovered))
            }
            .onChange(of: showAppLockPrompt) { _, isShowing in
                onAction(.appLockPromptChanged(isShowing))
            }
            .onChange(of: hasActiveSheet) { wasPresented, isPresented in
                onAction(.activeSheetPresenceChanged(was: wasPresented, isNow: isPresented))
            }
            .onChange(of: sendDraftStore.preparedPreview != nil) { wasPresented, isPresented in
                onAction(.sendReviewPresenceChanged(was: wasPresented, isNow: isPresented))
            }
            .task(id: shouldWaitForExternalModalDismissal) {
                guard shouldWaitForExternalModalDismissal else {
                    return
                }
                while !Task.isCancelled && shouldWaitForExternalModalDismissal {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled else { break }
                    onAction(.pollExternalModalCelebration)
                }
            }
    }
}

private struct MainWalletAppLifecycleModifier: ViewModifier {
    let onAction: (MainWalletLifecycleAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onDisappear {
                onAction(.onDisappear)
            }
            .onReceive(NotificationCenter.default.publisher(for: BreakerAppCommand.notificationName)) { notification in
                guard let command = BreakerAppCommand.decode(from: notification) else { return }
                onAction(.handleAppCommand(command))
            }
            .task(id: "\(walletStore.serverConfig.network.rawValue)|\(scenePhase == .active)|\(appLockManager.isLocked)|\(walletStore.hasWallet)") {
                guard scenePhase == .active, !appLockManager.isLocked, walletStore.hasWallet else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard !Task.isCancelled else { break }
                    guard scenePhase == .active, !appLockManager.isLocked, walletStore.hasWallet else { break }
                    if !walletStore.isSyncing
                        && !walletStore.isAwaitingInitialSync
                        && !walletStore.isSwitchingWallet
                        && !walletStore.isWipingWallet
                        && !walletStore.isBroadcasting
                    {
                        await walletStore.syncWallet(
                            fullScan: false,
                            trigger: walletStore.preferredForegroundResumeSyncTrigger
                        )
                    }
                }
            }
            .task(id: "\(walletStore.serverConfig.network.rawValue)|\(walletStore.fiatCurrency.rawValue)|\(scenePhase == .active)|\(appLockManager.isLocked)|\(walletStore.hasWallet)") {
                #if DEBUG
                if ScreenshotLaunch.isDemo { return }
                #endif
                guard walletStore.serverConfig.network == .mainnet,
                      scenePhase == .active,
                      !appLockManager.isLocked,
                      walletStore.hasWallet
                else {
                    return
                }
                if !walletStore.isSwitchingWallet
                    && !walletStore.isWipingWallet
                    && !walletStore.isBroadcasting
                {
                    await walletStore.refreshBTCPrice(force: false)
                }
                while !Task.isCancelled {
                    let delaySeconds = walletStore.nextBTCPricePollDelaySeconds
                    let sleepNanos = UInt64(max(1.0, delaySeconds) * 1_000_000_000)
                    do {
                        try await Task.sleep(nanoseconds: sleepNanos)
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }
                    guard walletStore.serverConfig.network == .mainnet,
                          scenePhase == .active,
                          !appLockManager.isLocked,
                          walletStore.hasWallet
                    else {
                        break
                    }
                    if !walletStore.isSwitchingWallet
                        && !walletStore.isWipingWallet
                        && !walletStore.isBroadcasting
                    {
                        await walletStore.refreshBTCPrice(force: false)
                    }
                }
            }
            .onAppear {
                onAction(.onAppear)
            }
            .onChange(of: walletStore.shouldPromptAppLock) { _, shouldPrompt in
                onAction(.shouldPromptAppLockChanged(shouldPrompt))
            }
    }
}

private struct MainWalletSidebarView: View {
    @Binding var selectedSection: WalletSection
    @Binding var sectionPaths: [WalletSection: NavigationPath]
    @Binding var activeSheet: MainWalletActiveSheet?
    let activeAccent: Color
    let isWalletActionBusy: Bool

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme

    private var sidebarWordmarkHeight: CGFloat {
        #if os(macOS)
        28
        #else
        30
        #endif
    }

    private var sidebarTopPadding: CGFloat {
        #if os(macOS)
        18
        #else
        12
        #endif
    }

    private var sidebarBrandToSwitcherSpacing: CGFloat {
        #if os(macOS)
        20
        #else
        24
        #endif
    }

    private var sidebarDividerToListSpacing: CGFloat {
        #if os(macOS)
        14
        #else
        10
        #endif
    }

    private var sidebarSwitcherCornerRadius: CGFloat {
        WalletTheme.insetCornerRadius
    }

    private var sidebarSwitcherVerticalPadding: CGFloat {
        #if os(macOS)
        9
        #else
        10
        #endif
    }

    private var sidebarSwitcherMinHeight: CGFloat {
        #if os(macOS)
        40
        #else
        44
        #endif
    }

    private var sidebarSwitcherTitleFont: Font {
        #if os(macOS)
        .body.weight(.semibold)
        #else
        .subheadline.weight(.semibold)
        #endif
    }

    private func sidebarNavFont(isSelected: Bool = false) -> Font {
        let weight: Font.Weight = isSelected ? .semibold : .medium
        #if os(macOS)
        return .body.weight(weight)
        #else
        return .callout.weight(weight)
        #endif
    }

    private var sidebarNavRowVerticalPadding: CGFloat {
        #if os(macOS)
        4.5
        #else
        7
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                BreakerWordmarkView(
                    height: sidebarWordmarkHeight,
                    motion: .calm,
                    playEntranceSheen: false
                )
                .padding(.bottom, sidebarBrandToSwitcherSpacing)

                sidebarWalletSwitcher
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, sidebarTopPadding)
            .padding(.bottom, 16)

            Divider()
                .opacity(0.45)
                .padding(.horizontal, 16)

            #if DEBUG && os(macOS)
            if ScreenshotLaunch.isDemo {
                demoSidebarNavigationList
            } else {
                standardSidebarNavigationList
            }
            #else
            standardSidebarNavigationList
            #endif
        }
        .background(WalletTheme.sidebarBackground)
    }

    private var standardSidebarNavigationList: some View {
        List(WalletSection.allCases, selection: Binding(
            get: { selectedSection },
            set: { newSection in
                guard let section = newSection else { return }
                if selectedSection == section {
                    sectionPaths[section] = NavigationPath()
                } else {
                    selectedSection = section
                }
            }
        )) { section in
            let isWatchOnlySend = section == .send && walletStore.isWatchOnlyWallet
            HStack(spacing: 6) {
                Label(section.title, systemImage: section.systemImage)
                    .font(sidebarNavFont())
                    .foregroundStyle(isWatchOnlySend ? .secondary : .primary)
                Spacer(minLength: 4)
                if isWatchOnlySend {
                    Image(systemName: "eye.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(WalletTheme.textColor(for: WalletTheme.oceanMist, colorScheme: colorScheme))
                        .accessibilityLabel("Watch-only")
                }
            }
            .padding(.vertical, sidebarNavRowVerticalPadding)
            .opacity(isWatchOnlySend ? 0.65 : 1.0)
            .tag(section)
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .padding(.top, sidebarDividerToListSpacing)
    }

    #if DEBUG && os(macOS)
    private var demoSidebarNavigationList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(WalletSection.allCases) { section in
                let isSelected = selectedSection == section
                let isWatchOnlySend = section == .send && walletStore.isWatchOnlyWallet
                let selectedInk = WalletTheme.onFilledAccentInk(for: activeAccent, colorScheme: colorScheme)
                let unselectedTextColor: Color = colorScheme == .dark
                    ? (isWatchOnlySend ? Color.white.opacity(0.55) : Color.white.opacity(0.92))
                    : (isWatchOnlySend ? Color.secondary : Color.primary)
                Button {
                    selectedSection = section
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: section.systemImage)
                            .font(sidebarNavFont(isSelected: isSelected))
                            .foregroundStyle(
                                isSelected
                                    ? selectedInk
                                    : (isWatchOnlySend ? Color.secondary : WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme))
                            )
                            .frame(width: 18, alignment: .center)

                        Text(section.title)
                            .font(sidebarNavFont(isSelected: isSelected))
                            .foregroundStyle(
                                isSelected
                                    ? selectedInk
                                    : unselectedTextColor
                            )

                        Spacer(minLength: 4)

                        if isWatchOnlySend {
                            Image(systemName: "eye.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(WalletTheme.textColor(for: WalletTheme.oceanMist, colorScheme: colorScheme))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: WalletTheme.chipCornerRadius, style: .continuous)
                            .fill(isSelected ? activeAccent : Color.clear)
                    )
                    .opacity(isWatchOnlySend ? 0.65 : 1.0)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, sidebarDividerToListSpacing)
    }
    #endif

    private var sidebarWalletSwitcher: some View {
        Menu {
            ForEach(walletStore.wallets) { wallet in
                let needsWatchOnlySuffix = wallet.isWatchOnly
                    && !wallet.name.localizedCaseInsensitiveContains("watch-only")
                Button {
                    Task { await walletStore.switchWallet(to: wallet.id) }
                } label: {
                    HStack {
                        Text(needsWatchOnlySuffix ? "\(wallet.name) (Watch-Only)" : wallet.name)
                        if wallet.id == walletStore.activeWallet?.id {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .disabled(wallet.id == walletStore.activeWallet?.id || isWalletActionBusy)
            }

            Divider()

            Button {
                activeSheet = .addWallet
            } label: {
                Label("Add Wallet\u{2026}", systemImage: "plus.circle")
            }
            .disabled(isWalletActionBusy || walletStore.isTravelLockActive)

            Button {
                activeSheet = .walletSwitcher
            } label: {
                Label("Switch Wallet\u{2026}", systemImage: "rectangle.stack")
            }
            .disabled(isWalletActionBusy)
        } label: {
            HStack(spacing: 10) {
                WalletKindIcon(
                    kind: walletStore.activeWalletKind,
                    networkAccent: activeAccent,
                    variant: .inline(size: 18)
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(walletStore.activeWalletName)
                        .font(sidebarSwitcherTitleFont)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if walletStore.isWatchOnlyWallet {
                        if !walletStore.activeWalletName.localizedCaseInsensitiveContains("watch-only") {
                            WalletKindPill(
                                kind: .watchOnly,
                                detail: nil,
                                networkAccent: activeAccent,
                                compact: true
                            )
                        }
                    } else if walletStore.isImportedKeyWallet {
                        Text("Single Key")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if walletStore.isSwitchingWallet {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, sidebarSwitcherVerticalPadding)
            .frame(maxWidth: .infinity, minHeight: sidebarSwitcherMinHeight, alignment: .leading)
            .walletHoverHighlight(cornerRadius: sidebarSwitcherCornerRadius)
            .background(WalletTheme.recessedBackground)
            .clipShape(RoundedRectangle(cornerRadius: sidebarSwitcherCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: sidebarSwitcherCornerRadius, style: .continuous)
                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
            )
        }
        .accessibilityLabel(
            walletStore.isWatchOnlyWallet
                ? "Active watch-only wallet: \(walletStore.activeWalletName)"
                : (walletStore.isImportedKeyWallet
                    ? "Active single-key wallet: \(walletStore.activeWalletName)"
                    : "Active wallet: \(walletStore.activeWalletName)")
        )
        .accessibilityHint("Opens wallet switcher menu")
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("Switch or add Bitcoin wallet")
        #endif
    }
}

private struct MainWalletSidebarFooter: View {
    @Binding var selectedSection: WalletSection

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isSidebarSyncActive: Bool {
        walletStore.isSyncing || walletStore.isAwaitingInitialSync
    }

    private var showSidebarSyncStatus: Bool {
        selectedSection != .home && (isSidebarSyncActive || walletStore.lastSyncedAt != nil)
    }

    private var hasSidebarStatusRow: Bool {
        if showSidebarSyncStatus {
            return true
        }
        #if os(macOS)
        if (walletStore.localCoreStatus != nil && walletStore.isLocalCoreConnected)
            || walletStore.detectedCorePortForActiveNetwork != nil {
            return true
        }
        #endif
        return false
    }

    var body: some View {
        Group {
            if hasSidebarStatusRow {
                VStack(alignment: .leading, spacing: 10) {
                    Divider()
                        .opacity(0.45)

                    HStack(spacing: 6) {
                        #if os(macOS)
                        if let status = walletStore.localCoreStatus, walletStore.isLocalCoreConnected {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(WalletTheme.emerald)
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                                Text("Core #\(status.blocks)")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(WalletTheme.emerald)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Connected to local Bitcoin Core at block \(status.blocks)")
                            .help("Connected to local Bitcoin Core at \(status.endpointLabel)")
                        } else if let port = walletStore.detectedCorePortForActiveNetwork {
                            Button {
                                selectedSection = .settings
                            } label: {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(WalletTheme.bitcoinAmber)
                                        .frame(width: 6, height: 6)
                                        .accessibilityHidden(true)
                                    Text("Local node :\(String(port))")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                                }
                            }
                            .buttonStyle(.plain)
                            .walletHoverHighlight(cornerRadius: WalletTheme.chipCornerRadius)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Local Bitcoin Core detected on port \(port)")
                            .accessibilityHint("Opens Settings to connect")
                            .help("Bitcoin Core detected on 127.0.0.1:\(port)")
                        }
                        #endif

                        Spacer(minLength: 0)
                        if showSidebarSyncStatus {
                            if isSidebarSyncActive {
                                HStack(spacing: 5) {
                                    BreakerSyncPulseDot()
                                    Text("Syncing")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel("Syncing wallet")
                                .transition(.opacity)
                            } else if let syncedAt = walletStore.lastSyncedAt {
                                #if DEBUG && os(macOS)
                                let syncedColor: Color = ScreenshotLaunch.isDemo ? Color.white.opacity(0.52) : .secondary
                                #else
                                let syncedColor: Color = .secondary
                                #endif
                                Text("Updated \(syncedAt.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(syncedColor)
                                    .transition(.opacity)
                            }
                        }
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: showSidebarSyncStatus)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isSidebarSyncActive)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
                .background(WalletTheme.sidebarBackground)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: hasSidebarStatusRow)
    }
}
