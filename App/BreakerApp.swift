import SwiftUI
import WalletCore
#if os(macOS)
import AppKit
#if DEBUG
import ImageIO
import UniformTypeIdentifiers
#endif
#endif

#if os(iOS)
import UIKit

/// Blocks third-party keyboards app-wide. Custom keyboards can have network access and could
/// record recovery words or passphrases as they are typed; the system keyboard is always used.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        shouldAllowExtensionPointIdentifier extensionPointIdentifier: UIApplication.ExtensionPointIdentifier
    ) -> Bool {
        extensionPointIdentifier != .keyboard
    }
}
#endif

#if DEBUG
/// Launch-argument helper for capturing screens without Simulator.app taps.
/// Usage: `simctl launch <udid> com.artsabintsev.breaker -ScreenshotDemo -ScreenshotScreen settings`
enum ScreenshotLaunch {
    static var isDemo: Bool {
        ProcessInfo.processInfo.arguments.contains("-ScreenshotDemo")
    }

    static var screen: String? {
        argumentValue(after: "-ScreenshotScreen")
    }

    /// Optional color scheme override (`light` or `dark`) passed via `-ScreenshotColorScheme <scheme>`.
    static var colorSchemeOverride: ColorScheme? {
        guard let raw = argumentValue(after: "-ScreenshotColorScheme")?.lowercased() else {
            return nil
        }
        switch raw {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    /// Effective color scheme when running in `-ScreenshotDemo` mode (defaults to `.dark`).
    static var demoColorScheme: ColorScheme {
        colorSchemeOverride ?? .dark
    }

    #if os(macOS)
    static var outputPath: String? {
        argumentValue(after: "-ScreenshotOutput")
    }

    static var macAppearanceName: NSAppearance.Name {
        demoColorScheme == .light ? .aqua : .darkAqua
    }

    static let macWindowSize = CGSize(width: 1280, height: 800)
    #endif

    private static func argumentValue(after flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: flag),
              args.indices.contains(index + 1) else {
            return nil
        }
        return args[index + 1]
    }
}
#endif

enum BreakerAppCommand {
    case selectSection(WalletSection)
    case addWallet
    case switchWallet

    static let notificationName = Notification.Name("com.artsabintsev.breaker.appCommand")
    private static let payloadKey = "command"

    @MainActor
    static func post(_ command: BreakerAppCommand) {
        NotificationCenter.default.post(
            name: notificationName,
            object: nil,
            userInfo: [payloadKey: command]
        )
    }

    static func decode(from notification: Notification) -> BreakerAppCommand? {
        notification.userInfo?[payloadKey] as? BreakerAppCommand
    }

    @MainActor
    static func hasPresentedModal() -> Bool {
        #if os(macOS)
        return NSApp?.modalWindow != nil
            || (NSApp?.windows.contains { window in
                window.attachedSheet != nil || (window.isVisible && window.sheetParent != nil)
            } ?? false)
        #else
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var visited = Set<ObjectIdentifier>()
        for scene in scenes where scene.activationState == .foregroundActive || scene.activationState == .foregroundInactive {
            for window in scene.windows where !window.isHidden && window.alpha > 0 {
                if let root = window.rootViewController,
                   hasPresentedOrTransitioningModal(in: root, visited: &visited) {
                    return true
                }
            }
        }
        return false
        #endif
    }

    #if os(iOS)
    @MainActor
    private static func hasPresentedOrTransitioningModal(
        in controller: UIViewController,
        visited: inout Set<ObjectIdentifier>
    ) -> Bool {
        let id = ObjectIdentifier(controller)
        guard visited.insert(id).inserted else { return false }

        if controller.presentedViewController != nil
            || controller.isBeingPresented
            || controller.isBeingDismissed {
            return true
        }

        if let tabController = controller as? UITabBarController,
           let viewControllers = tabController.viewControllers {
            for child in viewControllers {
                if hasPresentedOrTransitioningModal(in: child, visited: &visited) {
                    return true
                }
            }
        }

        if let navController = controller as? UINavigationController {
            for child in navController.viewControllers {
                if hasPresentedOrTransitioningModal(in: child, visited: &visited) {
                    return true
                }
            }
        }

        if let splitController = controller as? UISplitViewController {
            for child in splitController.viewControllers {
                if hasPresentedOrTransitioningModal(in: child, visited: &visited) {
                    return true
                }
            }
        }

        for child in controller.children {
            if hasPresentedOrTransitioningModal(in: child, visited: &visited) {
                return true
            }
        }

        return false
    }
    #endif
}

private struct BreakerAppCommands: Commands {
    @ObservedObject var walletStore: WalletStore
    @ObservedObject var appLockManager: AppLockManager

    private var canRunWalletCommands: Bool {
        walletStore.loadState == .ready
            && !appLockManager.isLocked
            && !appLockManager.isAuthenticating
            && !appLockManager.shouldShowPrivacyCover
            && !walletStore.isBroadcasting
    }

    private var canManageWallets: Bool {
        canRunWalletCommands
            && !walletStore.isSwitchingWallet
            && !walletStore.isWipingWallet
            && !walletStore.isActivatingWallet
    }

    private var canSyncWallets: Bool {
        canManageWallets && !walletStore.isSyncing
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}

        CommandGroup(replacing: .appSettings) {
            Button("Settings\u{2026}") {
                guard canRunWalletCommands, !BreakerAppCommand.hasPresentedModal() else { return }
                BreakerAppCommand.post(.selectSection(.settings))
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(!canRunWalletCommands)
        }

        CommandMenu("Wallet") {
            Button("Add Wallet\u{2026}") {
                guard canManageWallets, !walletStore.isTravelLockActive, !BreakerAppCommand.hasPresentedModal() else { return }
                BreakerAppCommand.post(.addWallet)
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(!canManageWallets || walletStore.isTravelLockActive)

            Button("Switch Wallet\u{2026}") {
                guard canManageWallets, !BreakerAppCommand.hasPresentedModal() else { return }
                BreakerAppCommand.post(.switchWallet)
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(!canManageWallets)

            Divider()

            Button("Refresh") {
                guard canSyncWallets, !BreakerAppCommand.hasPresentedModal() else { return }
                Task { await walletStore.syncWallet(fullScan: false, trigger: .userInitiated) }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!canSyncWallets)

            Button("Rescan Blockchain") {
                guard canSyncWallets, !BreakerAppCommand.hasPresentedModal() else { return }
                Task { await walletStore.syncWallet(fullScan: true, trigger: .userInitiated) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!canSyncWallets)

            if appLockManager.isLockEnabled {
                Divider()

                Button("Lock Wallet") {
                    guard canRunWalletCommands, appLockManager.isLockEnabled else { return }
                    appLockManager.lockNow()
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!canRunWalletCommands)
            }
        }

        CommandGroup(before: .sidebar) {
            ForEach(WalletSection.allCases) { section in
                Button(section.title) {
                    guard canRunWalletCommands, !BreakerAppCommand.hasPresentedModal() else { return }
                    BreakerAppCommand.post(.selectSection(section))
                }
                .keyboardShortcut(section.shortcutKey, modifiers: .command)
                .disabled(!canRunWalletCommands)
            }

            Divider()
        }
    }
}

@MainActor
private final class BreakerAppState: ObservableObject {
    let walletStore: WalletStore
    let appLockManager: AppLockManager

    init() {
        let walletStore = WalletStore()
        let appLockManager = AppLockManager()
        // Wire cold-launch wallet bootstrap at app-level initialization so Face ID / Touch ID
        // opens the wallet behind the existing lock overlay (overlapping system auth dismissal)
        // and reveals MainWalletView on frame 0 with zero interstitial, while keeping
        // BreakerSceneRootView.init completely side-effect-free.
        appLockManager.prepareForUnlock = { [weak walletStore] in
            guard let walletStore, walletStore.loadState == .loading else { return }
            await walletStore.bootstrapOnLaunch()
        }
        self.walletStore = walletStore
        self.appLockManager = appLockManager
    }
}

#if DEBUG && os(macOS)
@MainActor
final class MacDebugAppDelegate: NSObject, NSApplicationDelegate {
    private var fallbackWindow: NSWindow?

    func applicationWillFinishLaunching(_ notification: Notification) {
        if ScreenshotLaunch.isDemo {
            NSApp.appearance = NSAppearance(named: ScreenshotLaunch.macAppearanceName)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ScreenshotLaunch.isDemo else { return }
        NSApp.appearance = NSAppearance(named: ScreenshotLaunch.macAppearanceName)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()

        // On macOS 15+/27, SwiftUI's single-instance `Window("Breaker", id: "main")` may not
        // auto-present on subsequent CLI launches. If no main window opened, host the exact
        // same root view in a 1280×800 NSWindow so `-ScreenshotDemo` / `-ScreenshotOutput`
        // works deterministically every time.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            let hasMainWindow = NSApp.windows.contains { window in
                window.isVisible && window.contentView != nil && window.frame.height > 100
            }
            guard !hasMainWindow else { return }
            let controller = NSHostingController(rootView: MacScreenshotFallbackRootView())
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: ScreenshotLaunch.macWindowSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = "Breaker"
            window.toolbarStyle = .unified
            window.appearance = NSAppearance(named: ScreenshotLaunch.macAppearanceName)
            window.contentViewController = controller
            window.setContentSize(ScreenshotLaunch.macWindowSize)
            window.center()
            NSRunningApplication.current.activate(options: .activateAllWindows)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            self.fallbackWindow = window
        }
    }
}

private struct MacScreenshotFallbackRootView: View {
    @StateObject private var appState = BreakerAppState()

    var body: some View {
        BreakerSceneRootView(
            walletStore: appState.walletStore,
            appLockManager: appState.appLockManager
        )
    }
}
#endif

@main
struct BreakerApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #elseif DEBUG && os(macOS)
    @NSApplicationDelegateAdaptor(MacDebugAppDelegate.self) private var macDebugAppDelegate
    #endif
    @StateObject private var appState = BreakerAppState()

    #if os(macOS)
    private var macDefaultWindowSize: CGSize {
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            return ScreenshotLaunch.macWindowSize
        }
        #endif
        return CGSize(width: 1200, height: 760)
    }
    #endif

    var body: some Scene {
        #if os(macOS)
        Window("Breaker", id: "main") {
            BreakerSceneRootView(
                walletStore: appState.walletStore,
                appLockManager: appState.appLockManager
            )
        }
        .defaultSize(width: macDefaultWindowSize.width, height: macDefaultWindowSize.height)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            BreakerAppCommands(
                walletStore: appState.walletStore,
                appLockManager: appState.appLockManager
            )
        }
        #else
        WindowGroup {
            BreakerSceneRootView(
                walletStore: appState.walletStore,
                appLockManager: appState.appLockManager
            )
        }
        .commands {
            BreakerAppCommands(
                walletStore: appState.walletStore,
                appLockManager: appState.appLockManager
            )
        }
        #endif
    }
}

private struct BreakerSceneRootView: View {
    @ObservedObject var walletStore: WalletStore
    @ObservedObject var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("breaker.colorScheme") private var colorSchemePreference: String = "system"
    @State private var showLaunchCrest: Bool
    @State private var showLaunchStatusLabel: Bool = false
    @State private var isDismissingLaunchCrest: Bool = false
    @State private var hasCompletedInitialLoad: Bool = false
    @State private var needsForegroundRecovery: Bool = false
    @State private var activeTorRecoveryTask: Task<Void, Never>?
    @State private var torRecoveryGeneration: UInt64 = 0
    @State private var lastForegroundRefreshAt: Date?

    init(walletStore: WalletStore, appLockManager: AppLockManager) {
        self.walletStore = walletStore
        self.appLockManager = appLockManager
        #if DEBUG
        let shouldShowCrest = AppLockPolicy.shouldShowColdLaunchCrest(
            isLockedOnLaunch: appLockManager.isLocked
        ) && ScreenshotLaunch.screen == nil && !ScreenshotLaunch.isDemo
        #else
        let shouldShowCrest = AppLockPolicy.shouldShowColdLaunchCrest(
            isLockedOnLaunch: appLockManager.isLocked
        )
        #endif
        _showLaunchCrest = State(initialValue: shouldShowCrest)
    }

    private var resolvedColorScheme: ColorScheme? {
        #if DEBUG
        if let override = ScreenshotLaunch.colorSchemeOverride { return override }
        if ScreenshotLaunch.isDemo { return .dark }
        #endif
        switch colorSchemePreference {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    var body: some View {
        ZStack {
            rootContent
                .animation(
                    (reduceMotion || !hasCompletedInitialLoad) ? nil : .easeOut(duration: 0.18),
                    value: walletStore.loadState
                )

            if showLaunchCrest && !appLockManager.isLocked {
                BreakerLaunchView(
                    showStatusLabel: showLaunchStatusLabel && walletStore.loadState == .loading,
                    isDismissing: isDismissingLaunchCrest
                )
                .zIndex(5)
                .allowsHitTesting(walletStore.loadState == .loading && !isDismissingLaunchCrest)
            }
        }
        .privacyShielded()
        .preferredColorScheme(resolvedColorScheme)
        .environmentObject(walletStore)
        .environmentObject(appLockManager)
        .tint(WalletTheme.tintColor(for: .mainnet))
        .task {
            #if DEBUG
            if ScreenshotLaunch.isDemo {
                appLockManager.configureDemoStateForScreenshot()
            }
            #endif
            appLockManager.syncWalletLoadState(walletStore.loadState)
            appLockManager.handleInitialSceneReady()
            if appLockManager.isLocked {
                showLaunchCrest = false
                walletStore.prewarmEmbeddedTorInBackground()
            } else {
                Task { @MainActor in
                    await walletStore.bootstrapOnLaunch()
                }
                if showLaunchCrest {
                    dismissLaunchCrestIfReady()
                    if walletStore.loadState == .loading {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        if walletStore.loadState == .loading {
                            showLaunchStatusLabel = true
                        }
                    }
                }
            }
        }
        .onChange(of: appLockManager.isLocked) { wasLocked, isLocked in
            guard wasLocked, !isLocked else { return }
            // Defensive fallback if unlock occurred outside `prepareForUnlock`.
            if walletStore.loadState == .loading {
                Task { @MainActor in
                    await walletStore.bootstrapOnLaunch()
                }
            }
            let recoveryTask: Task<Void, Never>?
            if needsForegroundRecovery {
                // Genuine background/sleep resume hasn't started Tor recovery yet;
                // start it synchronously before syncing so unlock never races recovery.
                needsForegroundRecovery = false
                recoveryTask = startTorForegroundRecoveryTask()
            } else {
                recoveryTask = activeTorRecoveryTask
            }
            Task { @MainActor in
                if let recoveryTask {
                    await recoveryTask.value
                }
                guard !appLockManager.isLocked else { return }
                await syncAfterResumeIfEligible()
            }
        }
        .onChange(of: walletStore.loadState) { _, newState in
            appLockManager.syncWalletLoadState(newState)
            if newState != .loading {
                hasCompletedInitialLoad = true
            }
            dismissLaunchCrestIfReady()
        }
        .onChange(of: scenePhase) { _, newPhase in
            // AppLockManager observes OS lifecycle notifications directly; never drive
            // locking or background Tor pauses from SwiftUI's coalesced scenePhase.
            // Foreground recovery is gated on `needsForegroundRecovery` (set only on genuine
            // background/sleep/hide notifications) so Face ID / Touch ID dismissals and
            // macOS window focus switches never cause spurious Tor recovery or sync churn.
            if newPhase == .active {
                handleForegroundActivation()
            }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            markEnteredBackgroundOrSleep()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            handleForegroundActivation()
        }
        #endif
        #if os(macOS)
        #if DEBUG
        .background {
            if ScreenshotLaunch.isDemo {
                MacScreenshotWindowBridge(
                    outputPath: ScreenshotLaunch.outputPath,
                    isContentReady: walletStore.loadState != .loading
                )
            }
        }
        #endif
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            markEnteredBackgroundOrSleep()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            handleForegroundActivation()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            markEnteredBackgroundOrSleep()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in
            handleForegroundActivation()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            handleForegroundActivation()
        }
        #endif
    }

    @MainActor
    private func markEnteredBackgroundOrSleep() {
        needsForegroundRecovery = true
        walletStore.handleAppDidEnterBackground()
    }

    @MainActor
    private func handleForegroundActivation() {
        if needsForegroundRecovery {
            handleForegroundRecoveryIfNeeded()
            return
        }
        guard !appLockManager.isLocked,
              !appLockManager.isAuthenticating,
              walletStore.hasWallet,
              !walletStore.isLaunchSyncPending
        else {
            return
        }
        let now = Date()
        if let last = lastForegroundRefreshAt, now.timeIntervalSince(last) < 1.5 {
            return
        }
        lastForegroundRefreshAt = now
        Task { @MainActor in
            guard !appLockManager.isLocked else { return }
            await walletStore.refreshTravelLockStateAndChainTipIfNeeded(
                forceSyncIfMissingTip: true,
                trigger: walletStore.preferredForegroundResumeSyncTrigger
            )
            guard !appLockManager.isLocked else { return }
            if !walletStore.isSyncing,
               !walletStore.isLaunchSyncPending,
               !walletStore.isSwitchingWallet,
               !walletStore.isWipingWallet,
               !walletStore.isBroadcasting {
                await walletStore.syncWallet(
                    fullScan: false,
                    trigger: walletStore.preferredForegroundResumeSyncTrigger
                )
            }
        }
    }

    @MainActor
    private func handleForegroundRecoveryIfNeeded() {
        guard needsForegroundRecovery else { return }
        needsForegroundRecovery = false
        let startedWhileLocked = appLockManager.isLocked
        let recoveryTask = startTorForegroundRecoveryTask()
        // If recovery started while locked, `.onChange(of: appLockManager.isLocked)`
        // awaits `activeTorRecoveryTask` and owns the single post-unlock sync.
        guard !startedWhileLocked else { return }
        Task { @MainActor in
            await recoveryTask.value
            guard !appLockManager.isLocked else { return }
            await syncAfterResumeIfEligible()
        }
    }

    @MainActor
    private func startTorForegroundRecoveryTask() -> Task<Void, Never> {
        torRecoveryGeneration &+= 1
        let generation = torRecoveryGeneration
        let recoveryTask = Task { @MainActor in
            await walletStore.handleTorAppDidBecomeActive()
            if torRecoveryGeneration == generation {
                activeTorRecoveryTask = nil
            }
        }
        activeTorRecoveryTask = recoveryTask
        return recoveryTask
    }

    @MainActor
    private func syncAfterResumeIfEligible() async {
        guard !appLockManager.isLocked else { return }
        if case .failed = walletStore.loadState {
            await walletStore.retryBootstrap()
        } else if walletStore.hasWallet {
            lastForegroundRefreshAt = Date()
            await walletStore.refreshTravelLockState()
            if !walletStore.isSyncing,
               !walletStore.isLaunchSyncPending,
               !walletStore.isSwitchingWallet,
               !walletStore.isWipingWallet,
               !walletStore.isBroadcasting {
                await walletStore.syncWallet(
                    fullScan: false,
                    trigger: walletStore.preferredForegroundResumeSyncTrigger
                )
            }
        }
    }

    private func dismissLaunchCrestIfReady() {
        guard showLaunchCrest,
              !isDismissingLaunchCrest,
              walletStore.loadState != .loading else {
            return
        }
        isDismissingLaunchCrest = true
        let fadeNanoseconds: UInt64 = reduceMotion ? 120_000_000 : 200_000_000
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: fadeNanoseconds)
            showLaunchCrest = false
        }
    }

    @ViewBuilder
    private var rootContent: some View {
        switch walletStore.loadState {
        case .loading:
            WalletTheme.canvasBackground
                .ignoresSafeArea()
        case .noWallet:
            OnboardingFlowView()
        case .ready:
            MainWalletView()
        case .failed(let message):
            WalletLoadErrorView(message: message) {
                Task { await walletStore.retryBootstrap() }
            }
        }
    }
}

/// Shown when the stored wallet couldn't be opened. Deliberately offers no way to create or
/// import a wallet here: the existing wallet may still hold funds.
private struct WalletLoadErrorView: View {
    let message: String
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "exclamationmark.lock.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    .accessibilityHidden(true)

                Text("Your wallet couldn't be opened")
                    .font(.title.weight(.bold))
                    .multilineTextAlignment(.center)

                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)

                InfoCallout(
                    style: .info,
                    message: "Your wallet is still safe. Don't delete the app. Unlock your device and restart Breaker to try again."
                )
                .frame(maxWidth: 460)

                Button {
                    onRetry()
                } label: {
                    Label("Try Again", systemImage: "arrow.clockwise")
                        .frame(minWidth: 180)
                }
                .buttonStyle(WalletPrimaryButtonStyle(height: 52, fullWidth: false))
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .background(WalletTheme.canvasBackground.ignoresSafeArea())
    }
}

#if DEBUG && os(macOS)
/// Sizes the macOS demo window to `1280×800` and optionally captures a crisp 2× Retina
/// (`2560×1600`) opaque PNG when `-ScreenshotOutput <path>` is passed, then terminates cleanly.
private struct MacScreenshotWindowBridge: NSViewRepresentable {
    let outputPath: String?
    let isContentReady: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WindowObserverView {
        let view = WindowObserverView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(window: window, outputPath: outputPath, isContentReady: isContentReady)
        }
        return view
    }

    func updateNSView(_ nsView: WindowObserverView, context: Context) {
        nsView.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(window: window, outputPath: outputPath, isContentReady: isContentReady)
        }
        context.coordinator.attach(
            window: nsView.window,
            outputPath: outputPath,
            isContentReady: isContentReady
        )
    }

    final class WindowObserverView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }

    @MainActor
    final class Coordinator {
        private weak var configuredWindow: NSWindow?
        private var captureTask: Task<Void, Never>?
        private var hasCaptured = false

        func attach(window: NSWindow?, outputPath: String?, isContentReady: Bool) {
            guard let window else { return }

            if configuredWindow !== window {
                configuredWindow = window
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, let window else { return }
                    self.configureDemoWindow(window)
                }
            }

            if isContentReady,
               let outputPath,
               !outputPath.isEmpty,
               !hasCaptured,
               captureTask == nil {
                captureTask = Task { @MainActor [weak self, weak window] in
                    guard let self, let window else { return }
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled else { return }
                    self.configureDemoWindow(window)
                    window.layoutIfNeeded()
                    window.displayIfNeeded()
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard !Task.isCancelled else { return }
                    self.hasCaptured = true
                    _ = Self.captureRetinaPNG(from: window, to: outputPath)
                    NSApp.terminate(nil)
                }
            }
        }

        private func configureDemoWindow(_ window: NSWindow) {
            let targetAppearanceName = ScreenshotLaunch.macAppearanceName
            if let targetAppearance = NSAppearance(named: targetAppearanceName) {
                if NSApp.appearance?.name != targetAppearanceName {
                    NSApp.appearance = targetAppearance
                }
                if window.appearance?.name != targetAppearanceName {
                    window.appearance = targetAppearance
                }
            }
            let targetSize = ScreenshotLaunch.macWindowSize
            if window.contentView?.bounds.size != targetSize {
                window.setContentSize(targetSize)
            }
            window.center()
            NSRunningApplication.current.activate(options: .activateAllWindows)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }

        private static func captureRetinaPNG(from window: NSWindow, to outputPath: String) -> Bool {
            guard let contentView = window.contentView else { return false }
            let targetView = contentView.superview ?? contentView
            let pointBounds = targetView.bounds
            guard pointBounds.width > 0, pointBounds.height > 0 else { return false }

            let scale: CGFloat = 2.0
            let pixelWidth = Int((pointBounds.width * scale).rounded())
            let pixelHeight = Int((pointBounds.height * scale).rounded())

            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelWidth,
                pixelsHigh: pixelHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                return false
            }
            bitmap.size = pointBounds.size
            if let targetAppearance = NSAppearance(named: ScreenshotLaunch.macAppearanceName) {
                targetAppearance.performAsCurrentDrawingAppearance {
                    targetView.cacheDisplay(in: pointBounds, to: bitmap)
                }
            } else {
                targetView.cacheDisplay(in: pointBounds, to: bitmap)
            }

            guard let renderedImage = bitmap.cgImage,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let opaqueContext = CGContext(
                    data: nil,
                    width: pixelWidth,
                    height: pixelHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else {
                return false
            }

            // Fill with active canvas color behind rounded window corners so the PNG is 100% opaque.
            if ScreenshotLaunch.demoColorScheme == .light {
                opaqueContext.setFillColor(red: 0.973, green: 0.976, blue: 0.984, alpha: 1.0)
            } else {
                opaqueContext.setFillColor(red: 0.031, green: 0.039, blue: 0.055, alpha: 1.0)
            }
            opaqueContext.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
            opaqueContext.interpolationQuality = .high
            opaqueContext.draw(renderedImage, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

            guard let opaqueImage = opaqueContext.makeImage() else { return false }

            let outputURL = URL(fileURLWithPath: outputPath)
            let parentDir = outputURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

            guard let destination = CGImageDestinationCreateWithURL(
                outputURL as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                return false
            }
            CGImageDestinationAddImage(destination, opaqueImage, nil)
            return CGImageDestinationFinalize(destination)
        }
    }
}
#endif
