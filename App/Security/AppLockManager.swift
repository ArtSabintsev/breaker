import Combine
import Foundation
import LocalAuthentication
import OSLog
import WalletCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum BiometryKind: Equatable {
    case faceID
    case touchID
    case opticID
    case none

    var displayName: String {
        switch self {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        case .none: return "Biometrics"
        }
    }

    var systemImage: String {
        switch self {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        case .none: return "lock.shield"
        }
    }

    var cacheValue: String {
        switch self {
        case .faceID: return "faceID"
        case .touchID: return "touchID"
        case .opticID: return "opticID"
        case .none: return "none"
        }
    }

    init(cacheValue: String?) {
        switch cacheValue {
        case "faceID": self = .faceID
        case "touchID": self = .touchID
        case "opticID": self = .opticID
        default: self = .none
        }
    }
}

/// Serializes off-main-actor Keychain writes for the authoritative App Lock marker so
/// background deletions (`resetForFreshInstall`) can never race subsequent writes.
private actor LockFlagKeychainWriter {
    private let store: KeychainGenericPasswordStore

    init(store: KeychainGenericPasswordStore) {
        self.store = store
    }

    func write(enabled: Bool) throws {
        if enabled {
            try store.save(Data([1]), overwrite: true)
        } else {
            try store.delete()
        }
    }
}

/// Thread-safe holder for `NotificationCenter` observer tokens so teardown in `deinit`
/// never touches `@MainActor`-isolated mutable state under Swift 6 strict concurrency.
private final class LifecycleObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    func append(_ center: NotificationCenter, _ token: NSObjectProtocol) {
        lock.lock()
        observers.append((center, token))
        lock.unlock()
    }

    deinit {
        lock.lock()
        let snapshot = observers
        observers.removeAll()
        lock.unlock()
        for (center, token) in snapshot {
            center.removeObserver(token)
        }
    }
}

/// Manages native Apple app lock (Face ID, Touch ID, Optic ID, with automatic system
/// passcode/password fallback via `LAContext`) plus explicit re-authentication before
/// sensitive actions (viewing recovery words, sending payments, or wiping the wallet).
///
/// Security invariants:
/// - Keychain (`lockEnabledStore`) is the sole authoritative source of truth for whether
///   App Lock is enabled. Plaintext `UserDefaults` (`breaker.appLockEnabled`) can NEVER
///   override or delete a Keychain-backed lock flag, and Keychain read failures fail closed.
/// - Unlocking the app never loads or displays recovery words on the lock screen.
/// - Viewing recovery words always triggers a separate authenticated reveal.
/// - No-wallet / onboarding states are never locked and never auto-prompt biometrics.
/// - OS lifecycle notifications (`NotificationCenter` / `NSWorkspace`) are the single
///   source of truth for locking and auto-unlocking — never SwiftUI's coalesced `scenePhase`
///   or view `.onAppear` hooks.
/// - Every `LAContext` is freshly created per prompt with zero reuse duration, and a
///   monotonic `lockGeneration` invalidates stale completions if the app locks, backgrounds,
///   sleeps, or loses focus mid-prompt or before signing.
@MainActor
final class AppLockManager: ObservableObject {
    enum WalletPresence: Equatable {
        case unknown
        case noWallet
        case walletExists
    }

    private static let logger = Logger(subsystem: "com.artsabintsev.breaker", category: "AppLock")
    #if os(macOS)
    private static let currentPlatform: AppLockPlatform = .macOS
    #else
    private static let currentPlatform: AppLockPlatform = .iOS
    #endif

    private static let enabledKey = "breaker.appLockEnabled"
    private static let migratedV1Key = "breaker.appLockMigratedV1"
    private static let legacyTimeoutKey = "breaker.appLockTimeout"
    private static let legacyBiometricsEnabledKey = "breaker.appLockBiometricsEnabled"
    private static let cachedBiometryKindKey = "breaker.cachedBiometryKind"
    private static let cachedBiometryAvailableKey = "breaker.cachedBiometryAvailable"
    private static let cachedPasscodeAvailableKey = "breaker.cachedPasscodeAvailable"

    private let lockEnabledStore = KeychainGenericPasswordStore(
        service: "com.artsabintsev.breaker.applock",
        account: "app-lock-enabled-v1"
    )
    private let lockFlagWriter: LockFlagKeychainWriter

    @Published private(set) var isLockEnabled: Bool
    @Published private(set) var isLocked: Bool
    @Published private(set) var walletPresence: WalletPresence
    /// Plain-language reason the last unlock attempt failed, shown on the lock screen.
    @Published private(set) var lastUnlockError: String?
    /// Centralized OS lifecycle state so root views and SwiftUI sheets share a single
    /// source of truth and sheets never get stuck on a stale `@Environment(\.scenePhase)`.
    @Published private(set) var isSceneInactive: Bool
    @Published private(set) var isSceneBackgrounded: Bool = false
    /// Single authoritative state machine for authentication prompts, post-auth unlock
    /// preparation, and bounded OS dismissal handoff.
    @Published private(set) var authPhase: AppLockAuthPhase = .idle
    /// Async hook invoked on `@MainActor` after authentication succeeds (or prewarmed Keychain
    /// re-verification confirms App Lock is off) and before `isLocked` drops, preventing any
    /// post-Face-ID loading interstitial on cold launch.
    var prepareForUnlock: (@MainActor () async -> Void)?
    /// True when the unified Breaker privacy cover should hide balances and secrets in the
    /// iOS App Switcher snapshot, background state, or unfocused macOS windows while unlocked.
    ///
    /// Deduplicated via `recomputeDerivedStates()` so SwiftUI never invalidates on no-op transitions.
    /// Suppressed while `isLocked` (`LockOverlayView` is already shown), during active
    /// authentication prompts or bounded post-auth handoff (`authPhase`), and on macOS while
    /// a system modal/file panel (`NSOpenPanel` / `NSSavePanel`) is open and Breaker is frontmost.
    /// Generic SwiftUI `.sheet` windows (such as recovery word or WIF backup sheets) are NEVER
    /// exempt so switching away from Breaker always hides sensitive content and engages App Lock.
    @Published private(set) var shouldShowPrivacyCover: Bool = false
    /// Canonical sensitive-surface predicate shared across `HideSecretsWhenLeavingModifier`,
    /// `SeedBackupSheet`, `WIFBackupSheet`, and `WatchOnlyKeysView`.
    /// Deduplicated via `recomputeDerivedStates()`.
    @Published private(set) var shouldHideSensitiveContent: Bool = false
    /// Cached biometry and passcode capabilities so SwiftUI renders and unlock transitions
    /// never perform synchronous `LAContext.canEvaluatePolicy` XPC calls on `@MainActor`.
    /// Seeded from `UserDefaults` on launch and refreshed asynchronously off `@MainActor`.
    @Published private(set) var biometryKind: BiometryKind
    @Published private(set) var isBiometryAvailable: Bool
    @Published private(set) var isDevicePasscodeAvailable: Bool

    /// True when returning to active should automatically trigger Face ID / Touch ID once;
    /// false after a manual "Lock Now" tap or after an unlock attempt has already fired.
    private(set) var shouldAutoPromptUnlock: Bool
    /// Prevents showing a privacy cover over the cold-launch crest before the first activation.
    private(set) var hasActivatedAtLeastOnce: Bool
    /// Monotonic generation counter incremented unconditionally whenever the app locks,
    /// backgrounds, sleeps, or (on macOS) loses focus to another app.
    private(set) var lockGeneration: UInt64 = 0

    private var lockPresenceWasUnknown: Bool = false
    private var lockPresenceCheckTask: Task<Void, Never>?
    private var biometryRefreshTask: Task<Void, Never>?
    private var isAutoUnlockScheduled = false
    private var isUnlockInFlight = false
    private var authPhaseTimerTask: Task<Void, Never>?
    private let lifecycleObservers = LifecycleObserverBag()

    init() {
        self.lockFlagWriter = LockFlagKeychainWriter(store: lockEnabledStore)

        #if DEBUG
        if ScreenshotLaunch.isDemo {
            self.isLockEnabled = true
            self.isLocked = false
            self.walletPresence = .walletExists
            self.shouldAutoPromptUnlock = false
            self.isSceneInactive = false
            self.hasActivatedAtLeastOnce = true
            self.biometryKind = Self.screenshotDemoBiometryKind
            self.isBiometryAvailable = true
            self.isDevicePasscodeAvailable = true
            self.shouldShowPrivacyCover = false
            self.shouldHideSensitiveContent = false
            return
        }
        #endif
        let defaults = UserDefaults.standard
        let savedEnabled = defaults.bool(forKey: Self.enabledKey)
        let alreadyMigrated = defaults.bool(forKey: Self.migratedV1Key)

        // Seed capability state from last-known UserDefaults cache so frame 0 shows the
        // right biometry label/icon with zero synchronous LAContext XPC on @MainActor.
        self.biometryKind = BiometryKind(cacheValue: defaults.string(forKey: Self.cachedBiometryKindKey))
        self.isBiometryAvailable = defaults.bool(forKey: Self.cachedBiometryAvailableKey)
        self.isDevicePasscodeAvailable = defaults.object(forKey: Self.cachedPasscodeAvailableKey) == nil
            ? true
            : defaults.bool(forKey: Self.cachedPasscodeAvailableKey)

        let legacyPINStore = KeychainGenericPasswordStore(
            service: "com.artsabintsev.breaker.applock",
            account: "pin-hash-v1"
        )
        // Always consult Keychain authoritatively on launch. Plaintext UserDefaults
        // (editable by any same-user macOS process or via iOS backup) must NEVER be able
        // to downgrade or delete a Keychain-enabled App Lock.
        let lockPresence = lockEnabledStore.itemPresence()
        let legacyPINPresence: KeychainItemPresence = alreadyMigrated
            ? .absent
            : legacyPINStore.itemPresence()

        let hadLegacyPIN = (legacyPINPresence == .present)
        let rawEnabled: Bool
        switch lockPresence {
        case .present:
            rawEnabled = true
        case .unknown:
            // Keychain temporarily unavailable/locked (e.g. iOS prewarm): fail closed until
            // protectedDataDidBecomeAvailable / didBecomeActive re-verifies Keychain.
            rawEnabled = true
        case .absent:
            // Allow upward migration from legacy installs that had a legacy PIN or an
            // unmigrated UserDefaults `true` flag, while never permitting a downgrade.
            rawEnabled = hadLegacyPIN || (!alreadyMigrated && savedEnabled)
        }

        // Decode persisted profiles once: recognizes watch-only-only devices AND avoids a
        // redundant 2nd synchronous cold-launch Keychain IPC when App Lock is confirmed on
        // (on reinstall UserDefaults is empty, so it still falls through to Keychain).
        let persistedProfiles: [WalletProfile] = {
            guard let data = defaults.data(forKey: "breaker.walletProfiles"),
                  let profiles = try? JSONDecoder().decode([WalletProfile].self, from: data)
            else {
                return []
            }
            return profiles
        }()
        let hasPersistedWatchOnlyWallet = persistedProfiles.contains {
            $0.isWatchOnly && $0.watchOnly != nil
        }

        let secretPresence: KeychainSecretStore.StoredSecretPresence
        if hasPersistedWatchOnlyWallet || (lockPresence == .present && !persistedProfiles.isEmpty) {
            secretPresence = .present
        } else if alreadyMigrated && lockPresence == .absent && !rawEnabled {
            secretPresence = .unknown
        } else {
            secretPresence = KeychainSecretStore().storedSecretPresence()
        }
        let initialWalletPresence: WalletPresence
        switch secretPresence {
        case .absent:
            initialWalletPresence = .noWallet
        case .present:
            initialWalletPresence = .walletExists
        case .unknown:
            initialWalletPresence = .unknown
        }

        // Never lock an empty app or (on iOS) a verified fresh reinstall (which auto-wipes surviving
        // Keychain items on launch) behind Face ID. On macOS, Data Protection Keychain persists
        // independently of user-writable Application Support / Preferences files, so never treat
        // missing local files as a fresh reinstall or auto-wipe Keychain without authentication.
        let isVerifiedFreshReinstall: Bool
        #if os(iOS)
        let canCheckFreshReinstall = UIApplication.shared.isProtectedDataAvailable
            && lockPresence != .unknown
            && secretPresence != .unknown
        isVerifiedFreshReinstall = canCheckFreshReinstall && InstallSentinel().isVerifiedFreshInstall()
        #else
        isVerifiedFreshReinstall = false
        #endif
        let confirmedNoWallet = isVerifiedFreshReinstall || ((secretPresence == .absent) && !hasPersistedWatchOnlyWallet)
        let effectiveEnabled = confirmedNoWallet ? false : rawEnabled

        let initiallyActive: Bool
        #if os(iOS)
        initiallyActive = UIApplication.shared.applicationState == .active
        #elseif os(macOS)
        initiallyActive = NSApp?.isActive ?? false
        #else
        initiallyActive = true
        #endif

        self.isLockEnabled = effectiveEnabled
        self.isLocked = effectiveEnabled
        self.walletPresence = initialWalletPresence
        self.shouldAutoPromptUnlock = effectiveEnabled
        self.isSceneInactive = !initiallyActive
        self.hasActivatedAtLeastOnce = initiallyActive
        self.lockPresenceWasUnknown = (lockPresence == .unknown) && !confirmedNoWallet
        self.shouldShowPrivacyCover = false
        self.shouldHideSensitiveContent = effectiveEnabled

        if confirmedNoWallet {
            defaults.set(false, forKey: Self.enabledKey)
            if lockPresence != .absent {
                let writer = lockFlagWriter
                Task.detached(priority: .utility) {
                    try? await writer.write(enabled: false)
                }
            }
            if hadLegacyPIN {
                Task.detached(priority: .utility) {
                    try? legacyPINStore.delete()
                }
            }
        } else if lockPresence == .present {
            // Re-assert mirror in UserDefaults if tampered with externally; never delete Keychain.
            if !savedEnabled {
                defaults.set(true, forKey: Self.enabledKey)
            }
            if hadLegacyPIN {
                Task.detached(priority: .utility) {
                    try? legacyPINStore.delete()
                }
            }
        } else if lockPresence == .absent && effectiveEnabled {
            // Upgrade legacy PIN / unmigrated preference into authoritative Keychain storage.
            let writer = lockFlagWriter
            Task.detached(priority: .userInitiated) {
                try? await writer.write(enabled: true)
            }
            defaults.set(true, forKey: Self.enabledKey)
            if hadLegacyPIN {
                Task.detached(priority: .utility) {
                    try? legacyPINStore.delete()
                }
            }
        }
        if !alreadyMigrated && lockPresence != .unknown {
            if defaults.object(forKey: Self.legacyTimeoutKey) != nil {
                defaults.removeObject(forKey: Self.legacyTimeoutKey)
            }
            if defaults.object(forKey: Self.legacyBiometricsEnabledKey) != nil {
                defaults.removeObject(forKey: Self.legacyBiometricsEnabledKey)
            }
            defaults.set(effectiveEnabled, forKey: Self.enabledKey)
            defaults.set(true, forKey: Self.migratedV1Key)
        }

        recomputeDerivedStates()
        refreshBiometryCapabilities()
        installLifecycleObservers()
    }

    deinit {
        authPhaseTimerTask?.cancel()
        biometryRefreshTask?.cancel()
        lockPresenceCheckTask?.cancel()
    }

    /// Derived from `authPhase`: true while a Face ID / Touch ID / passcode prompt is presented.
    var isAuthenticating: Bool { authPhase.isAuthenticating }
    /// Derived from `authPhase`: true while `prepareForUnlock()` finishes behind the lock overlay.
    var isUnlocking: Bool { authPhase.isUnlocking }
    /// Derived from `authPhase`: true while bridging bounded post-auth dismissal handoff.
    var isResumingFromAuth: Bool { authPhase.isResumingFromAuth }

    /// Live OS foreground-active status consulted when transitioning out of auth phases.
    private var isOSCurrentlyActive: Bool {
        #if os(iOS)
        return UIApplication.shared.applicationState == .active
        #elseif os(macOS)
        return NSApp?.isActive ?? false
        #else
        return true
        #endif
    }

    /// True when the app is foreground-active and ready for normal interaction.
    var isAppActive: Bool {
        !isSceneInactive && !isSceneBackgrounded
    }

    /// Returns true while an authorization captured at `generation` has not been invalidated
    /// by locking, backgrounding, device sleep/lock, or leaving the app.
    func isAuthorizationStillValid(for generation: UInt64) -> Bool {
        AppLockPolicy.isAuthorizationStillValid(
            capturedGeneration: generation,
            currentGeneration: lockGeneration,
            isLocked: isLocked,
            authPhase: authPhase,
            isSceneBackgrounded: isSceneBackgrounded,
            isSceneInactive: isSceneInactive
        )
    }

    private var hasActiveSystemPanel: Bool {
        #if os(macOS)
        return hasPresentedMacSystemPanel
        #else
        return false
        #endif
    }

    private func recomputeDerivedStates() {
        let systemPanelPresented = hasActiveSystemPanel
        let nextPrivacyCover = AppLockPolicy.shouldShowPrivacyCover(
            isLocked: isLocked,
            authPhase: authPhase,
            isSceneBackgrounded: isSceneBackgrounded,
            isSceneInactive: isSceneInactive,
            hasActivatedAtLeastOnce: hasActivatedAtLeastOnce,
            hasPresentedSystemPanel: systemPanelPresented
        )
        if shouldShowPrivacyCover != nextPrivacyCover {
            Self.logger.notice(
                "PrivacyCover: \(self.shouldShowPrivacyCover, privacy: .public) -> \(nextPrivacyCover, privacy: .public) (phase=\(self.authPhase.logDescription, privacy: .public), locked=\(self.isLocked, privacy: .public), inactive=\(self.isSceneInactive, privacy: .public), bg=\(self.isSceneBackgrounded, privacy: .public))"
            )
            shouldShowPrivacyCover = nextPrivacyCover
        }

        let nextHideSensitive = AppLockPolicy.shouldHideSensitiveContent(
            isLocked: isLocked,
            authPhase: authPhase,
            isSceneBackgrounded: isSceneBackgrounded,
            isSceneInactive: isSceneInactive,
            hasPresentedSystemPanel: systemPanelPresented
        )
        if shouldHideSensitiveContent != nextHideSensitive {
            shouldHideSensitiveContent = nextHideSensitive
        }
    }

    /// Transitions `authPhase` through the single state machine, managing the single
    /// post-auth handoff timer and recomputing derived UI predicates.
    ///
    /// No-op when `nextPhase == authPhase` so a late `willResignActive` during
    /// `.awaitingLateResign` or `.awaitingPostAuthActivation` can never reset or extend
    /// an already-running bounded timer.
    private func transitionAuthPhase(to nextPhase: AppLockAuthPhase, reason: String) {
        guard authPhase != nextPhase else { return }
        let previous = authPhase
        authPhaseTimerTask?.cancel()
        authPhaseTimerTask = nil
        authPhase = nextPhase
        Self.logger.notice(
            "AuthPhase: \(previous.logDescription, privacy: .public) -> \(nextPhase.logDescription, privacy: .public) (reason=\(reason, privacy: .public))"
        )
        if let duration = AppLockPolicy.postAuthTimerNanoseconds(
            for: nextPhase,
            platform: Self.currentPlatform
        ) {
            authPhaseTimerTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: duration)
                guard !Task.isCancelled, let self else { return }
                self.handleAuthPhaseTimerExpired(expectedPhase: nextPhase)
            }
        }
        recomputeDerivedStates()
    }

    private func handleAuthPhaseTimerExpired(expectedPhase: AppLockAuthPhase) {
        authPhaseTimerTask = nil
        guard authPhase == expectedPhase else { return }
        Self.logger.notice(
            "AuthPhase timer expired: \(expectedPhase.logDescription, privacy: .public) (liveActive=\(self.isOSCurrentlyActive, privacy: .public))"
        )
        if isOSCurrentlyActive {
            handleAppDidBecomeActive()
            return
        }
        setIsSceneInactive(true)
        transitionAuthPhase(to: .idle, reason: "timerExpired(\(expectedPhase.logDescription))")
        #if os(macOS)
        if isSceneInactive
            && !authPhase.isAuthenticating
            && !authPhase.isUnlocking
            && !authPhase.isResumingFromAuth
            && !hasPresentedMacSystemPanel {
            lockGeneration &+= 1
            if hasActivatedAtLeastOnce {
                setIsSceneBackgrounded(true)
            }
            if AppLockPolicy.shouldLockOnBackground(
                isLockEnabled: isLockEnabled,
                hasWallet: walletPresence != .noWallet
            ) {
                lockIfEnabled()
            }
            recomputeDerivedStates()
        }
        #endif
    }

    #if os(macOS)
    /// Strictly matches macOS file pickers (`NSOpenPanel` / `NSSavePanel`) while Breaker is
    /// still the frontmost application — NEVER generic `NSApp.modalWindow` alerts or SwiftUI
    /// sheets, and NEVER when the user has switched to another application.
    private var hasPresentedMacSystemPanel: Bool {
        guard NSWorkspace.shared.frontmostApplication == NSRunningApplication.current,
              let app = NSApp else {
            return false
        }
        if app.modalWindow is NSOpenPanel || app.modalWindow is NSSavePanel {
            return true
        }
        return app.windows.contains { window in
            window.attachedSheet is NSOpenPanel || window.attachedSheet is NSSavePanel
        }
    }
    #endif

    // MARK: - Deduplicated @Published Setters

    private func setIsLockEnabled(_ value: Bool) {
        if isLockEnabled != value { isLockEnabled = value }
    }

    private func setIsLocked(_ value: Bool) {
        if isLocked != value { isLocked = value }
    }

    private func setWalletPresence(_ value: WalletPresence) {
        if walletPresence != value { walletPresence = value }
    }

    private func setLastUnlockError(_ value: String?) {
        if lastUnlockError != value { lastUnlockError = value }
    }

    private func setIsSceneInactive(_ value: Bool) {
        if isSceneInactive != value { isSceneInactive = value }
    }

    private func setIsSceneBackgrounded(_ value: Bool) {
        if isSceneBackgrounded != value { isSceneBackgrounded = value }
    }

    private func setBiometryKind(_ value: BiometryKind) {
        if biometryKind != value { biometryKind = value }
    }

    private func setIsBiometryAvailable(_ value: Bool) {
        if isBiometryAvailable != value { isBiometryAvailable = value }
    }

    private func setIsDevicePasscodeAvailable(_ value: Bool) {
        if isDevicePasscodeAvailable != value { isDevicePasscodeAvailable = value }
    }

    /// Keeps `AppLockManager` synchronized with `WalletStore.loadState` so no-wallet
    /// states can never lock, auto-prompt biometrics, or flash the inactive privacy cover.
    func syncWalletLoadState(_ loadState: WalletLoadState) {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return }
        #endif
        switch loadState {
        case .loading:
            break
        case .noWallet:
            setWalletPresence(.noWallet)
            if isLockEnabled || isLocked || shouldAutoPromptUnlock {
                resetForFreshInstall()
            }
        case .ready:
            setWalletPresence(.walletExists)
            if isLockEnabled && !lockPresenceWasUnknown {
                UserDefaults.standard.set(true, forKey: Self.enabledKey)
            }
        case .failed:
            setWalletPresence(.walletExists)
        }
    }

    /// Called once on initial scene mount to handle the rare case where the app was
    /// already foreground-active before `init()` registered `didBecomeActive` observers.
    func handleInitialSceneReady() {
        if isAppActive {
            if lockPresenceWasUnknown {
                reverifyUnknownLockPresenceIfNeeded()
            } else {
                triggerAutoUnlockIfNeeded()
            }
        }
    }

    // MARK: - App Lifecycle Synchronization

    private func installLifecycleObservers() {
        let defaultCenter = NotificationCenter.default
        #if os(iOS)
        addObserver(on: defaultCenter, name: UIApplication.willResignActiveNotification) { manager in
            manager.handleAppWillResignActive()
        }
        addObserver(on: defaultCenter, name: UIApplication.didBecomeActiveNotification) { manager in
            manager.handleAppDidBecomeActive()
        }
        addObserver(on: defaultCenter, name: UIApplication.didEnterBackgroundNotification) { manager in
            manager.handleAppDidEnterBackground()
        }
        addObserver(on: defaultCenter, name: UIApplication.willEnterForegroundNotification) { manager in
            manager.handleAppWillEnterForeground()
        }
        addObserver(on: defaultCenter, name: UIApplication.protectedDataWillBecomeUnavailableNotification) { manager in
            manager.handleProtectedDataWillBecomeUnavailable()
        }
        addObserver(on: defaultCenter, name: UIApplication.protectedDataDidBecomeAvailableNotification) { manager in
            manager.handleProtectedDataDidBecomeAvailable()
        }
        #elseif os(macOS)
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        addObserver(on: defaultCenter, name: NSApplication.didResignActiveNotification) { manager in
            manager.handleAppWillResignActive()
        }
        addObserver(on: defaultCenter, name: NSApplication.didBecomeActiveNotification) { manager in
            manager.handleAppDidBecomeActive()
        }
        addObserver(on: defaultCenter, name: NSApplication.didHideNotification) { manager in
            manager.handleAppDidEnterBackground()
        }
        addObserver(on: defaultCenter, name: NSApplication.didUnhideNotification) { manager in
            manager.reconcileActiveState()
        }
        addObserver(on: workspaceCenter, name: NSWorkspace.didDeactivateApplicationNotification) { manager in
            // Covers switching to another app while an NSOpenPanel/NSSavePanel is open
            // (where NSApp may already have resigned active to the Powerbox panel service).
            if NSWorkspace.shared.frontmostApplication != NSRunningApplication.current {
                manager.handleAppWillResignActive()
            }
        }
        addObserver(on: workspaceCenter, name: NSWorkspace.didActivateApplicationNotification) { manager in
            if NSWorkspace.shared.frontmostApplication == NSRunningApplication.current {
                manager.reconcileActiveState()
            }
        }
        addObserver(on: workspaceCenter, name: NSWorkspace.willSleepNotification) { manager in
            manager.handleDeviceLockedOrSlept()
        }
        addObserver(on: workspaceCenter, name: NSWorkspace.screensDidSleepNotification) { manager in
            manager.handleDeviceLockedOrSlept()
        }
        addObserver(on: workspaceCenter, name: NSWorkspace.screensDidWakeNotification) { manager in
            manager.reconcileActiveState()
        }
        addObserver(on: workspaceCenter, name: NSWorkspace.sessionDidResignActiveNotification) { manager in
            manager.handleDeviceLockedOrSlept()
        }
        addObserver(on: workspaceCenter, name: NSWorkspace.sessionDidBecomeActiveNotification) { manager in
            manager.reconcileActiveState()
        }
        #endif
    }

    private func addObserver(
        on center: NotificationCenter,
        name: Notification.Name,
        handler: @escaping @MainActor @Sendable (AppLockManager) -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    handler(self)
                }
            }
        }
        lifecycleObservers.append(center, token)
    }

    func handleAppWillResignActive() {
        Self.logger.notice("Lifecycle: willResignActive (phase=\(self.authPhase.logDescription, privacy: .public))")
        setIsSceneInactive(true)
        transitionAuthPhase(
            to: AppLockPolicy.phaseOnWillResignActive(authPhase),
            reason: "willResignActive"
        )
        if authPhase.isAuthenticating {
            recomputeDerivedStates()
            return
        }
        #if os(macOS)
        if authPhase.isResumingFromAuth || authPhase.isPreparingAuthHandoff {
            recomputeDerivedStates()
            return
        }
        // Ignore system modal / file panels (NSOpenPanel / NSSavePanel) while Breaker is still
        // frontmost — never SwiftUI sheets, and never when another app takes focus.
        if hasPresentedMacSystemPanel {
            recomputeDerivedStates()
            return
        }
        // Switching away from Breaker on macOS invalidates any in-flight authorization
        // (including unattended signing/broadcast when App Lock is OFF).
        lockGeneration &+= 1
        if hasActivatedAtLeastOnce {
            setIsSceneBackgrounded(true)
        }
        if AppLockPolicy.shouldLockOnBackground(
            isLockEnabled: isLockEnabled,
            hasWallet: walletPresence != .noWallet
        ) {
            lockIfEnabled()
        }
        #endif
        recomputeDerivedStates()
        // On iOS, `willResignActive` sets `isSceneInactive = true` so `PrivacyCurtain` immediately
        // covers balances in the App Switcher snapshot (except while `authPhase` is actively
        // authenticating or in its bounded post-auth dismissal handoff). App Lock itself engages on
        // `didEnterBackground` and `protectedDataWillBecomeUnavailable` so transient overlays
        // (Control Center, permission alerts, paste sheets) do not force re-authentication.
    }

    func handleAppDidBecomeActive() {
        Self.logger.notice("Lifecycle: didBecomeActive (phase=\(self.authPhase.logDescription, privacy: .public), locked=\(self.isLocked, privacy: .public), bg=\(self.isSceneBackgrounded, privacy: .public))")
        hasActivatedAtLeastOnce = true
        if isSceneBackgrounded,
           !isLocked,
           AppLockPolicy.shouldLockAfterBackground(
               isLockEnabled: isLockEnabled,
               hasWallet: walletPresence != .noWallet
           ) {
            lockIfEnabled(force: true)
        }
        setIsSceneBackgrounded(false)
        setIsSceneInactive(false)
        transitionAuthPhase(
            to: AppLockPolicy.phaseOnDidBecomeActive(authPhase),
            reason: "didBecomeActive"
        )
        recomputeDerivedStates()
        if lockPresenceWasUnknown {
            reverifyUnknownLockPresenceIfNeeded()
        } else {
            triggerAutoUnlockIfNeeded()
        }
        if !isAutoUnlockScheduled && !isUnlockInFlight && !isAuthenticating {
            refreshBiometryCapabilities()
        }
    }

    func handleAppWillEnterForeground() {
        // Ensure App Lock is engaged BEFORE clearing `isSceneBackgrounded` so balances never
        // flash for even a single frame when returning from background.
        if isSceneBackgrounded,
           !isLocked,
           AppLockPolicy.shouldLockAfterBackground(
               isLockEnabled: isLockEnabled,
               hasWallet: walletPresence != .noWallet
           ) {
            lockIfEnabled(force: true)
        }
        setIsSceneBackgrounded(false)
        recomputeDerivedStates()
    }

    func handleProtectedDataWillBecomeUnavailable() {
        handleDeviceLockedOrSlept()
    }

    private func handleProtectedDataDidBecomeAvailable() {
        reverifyUnknownLockPresenceIfNeeded()
    }

    /// Re-queries Keychain off `@MainActor` if cold launch happened while protected data was
    /// unavailable (e.g. iOS prewarming before first unlock). Users with App Lock OFF are
    /// unlocked cleanly once Keychain confirms `.absent`, while fail-closed safety is preserved.
    private func reverifyUnknownLockPresenceIfNeeded() {
        guard lockPresenceWasUnknown, lockPresenceCheckTask == nil else { return }
        let store = lockEnabledStore
        let writer = lockFlagWriter
        let alreadyMigrated = UserDefaults.standard.bool(forKey: Self.migratedV1Key)
        let savedEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        let legacyPINStore = KeychainGenericPasswordStore(
            service: "com.artsabintsev.breaker.applock",
            account: "pin-hash-v1"
        )

        lockPresenceCheckTask = Task.detached(priority: .userInitiated) { [weak self] in
            let lockPresence = store.itemPresence()
            guard lockPresence != .unknown else {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.lockPresenceCheckTask = nil
                    if self.isLocked && self.isAppActive {
                        self.triggerAutoUnlockIfNeeded()
                    }
                }
                return
            }

            let legacyPINPresence: KeychainItemPresence = alreadyMigrated
                ? .absent
                : legacyPINStore.itemPresence()
            guard legacyPINPresence != .unknown else {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.lockPresenceCheckTask = nil
                    if self.isLocked && self.isAppActive {
                        self.triggerAutoUnlockIfNeeded()
                    }
                }
                return
            }

            let hadLegacyPIN = (legacyPINPresence == .present)
            let shouldBeEnabled: Bool
            switch lockPresence {
            case .present:
                shouldBeEnabled = true
            case .absent:
                shouldBeEnabled = hadLegacyPIN || (!alreadyMigrated && savedEnabled)
            case .unknown:
                shouldBeEnabled = true
            }

            if lockPresence == .absent && shouldBeEnabled {
                try? await writer.write(enabled: true)
            }
            if hadLegacyPIN {
                try? legacyPINStore.delete()
            }

            await self?.finishUnknownLockPresenceReverification(
                alreadyMigrated: alreadyMigrated,
                shouldBeEnabled: shouldBeEnabled
            )
        }
    }

    private func finishUnknownLockPresenceReverification(
        alreadyMigrated: Bool,
        shouldBeEnabled: Bool
    ) async {
        lockPresenceCheckTask = nil
        guard lockPresenceWasUnknown else { return }
        lockPresenceWasUnknown = false

        let defaults = UserDefaults.standard
        if !alreadyMigrated {
            if defaults.object(forKey: Self.legacyTimeoutKey) != nil {
                defaults.removeObject(forKey: Self.legacyTimeoutKey)
            }
            if defaults.object(forKey: Self.legacyBiometricsEnabledKey) != nil {
                defaults.removeObject(forKey: Self.legacyBiometricsEnabledKey)
            }
            defaults.set(shouldBeEnabled, forKey: Self.enabledKey)
            defaults.set(true, forKey: Self.migratedV1Key)
        }

        if !shouldBeEnabled {
            defaults.set(false, forKey: Self.enabledKey)
            setIsLockEnabled(false)
            shouldAutoPromptUnlock = false
            setLastUnlockError(nil)
            if isLocked {
                await runStandalonePrepareForUnlock()
            }
            if !isLockEnabled {
                setIsLocked(false)
            }
            recomputeDerivedStates()
        } else {
            defaults.set(true, forKey: Self.enabledKey)
            if isLocked && isAppActive {
                triggerAutoUnlockIfNeeded()
            }
        }
    }

    private func handleDeviceLockedOrSlept() {
        Self.logger.notice("Lifecycle: deviceLockedOrSlept (phase=\(self.authPhase.logDescription, privacy: .public), locked=\(self.isLocked, privacy: .public))")
        hasActivatedAtLeastOnce = true
        lockGeneration &+= 1
        setIsSceneBackgrounded(true)
        setIsSceneInactive(true)
        transitionAuthPhase(
            to: AppLockPolicy.phaseOnBackgroundOrForceLock(authPhase),
            reason: "deviceLockedOrSlept"
        )
        purgeEphemeralSensitiveCaches(clearClipboard: true)
        if AppLockPolicy.shouldLockOnBackground(
            isLockEnabled: isLockEnabled,
            hasWallet: walletPresence != .noWallet
        ) {
            lockIfEnabled(force: true)
        }
        recomputeDerivedStates()
    }

    func handleAppDidEnterBackground() {
        #if os(iOS)
        // Guard against any stale or misordered background call when already active.
        guard UIApplication.shared.applicationState != .active else { return }
        #endif
        Self.logger.notice("Lifecycle: didEnterBackground (phase=\(self.authPhase.logDescription, privacy: .public), locked=\(self.isLocked, privacy: .public))")
        hasActivatedAtLeastOnce = true
        lockGeneration &+= 1
        setIsSceneBackgrounded(true)
        setIsSceneInactive(true)
        transitionAuthPhase(
            to: AppLockPolicy.phaseOnBackgroundOrForceLock(authPhase),
            reason: "didEnterBackground"
        )
        if AppLockPolicy.shouldLockOnBackground(
            isLockEnabled: isLockEnabled,
            hasWallet: walletPresence != .noWallet
        ) {
            if isLocked {
                // Returning from background to an already-locked app should offer one automatic unlock
                // with a clean lock screen (no stale prior failure banner).
                shouldAutoPromptUnlock = true
                setLastUnlockError(nil)
            } else {
                lockIfEnabled(force: true)
            }
        }
        recomputeDerivedStates()
    }

    /// Reconciles cached lifecycle state with the actual OS application state so a
    /// privacy cover can never stay stuck once the app is foreground-active.
    func reconcileActiveState() {
        if isOSCurrentlyActive {
            if isSceneInactive || isSceneBackgrounded || !hasActivatedAtLeastOnce || authPhase.isResumingFromAuth {
                handleAppDidBecomeActive()
            } else {
                recomputeDerivedStates()
            }
        } else {
            setIsSceneInactive(true)
            recomputeDerivedStates()
        }
    }

    // MARK: - Device Biometry Inspection

    /// Coalesced off-main-actor refresh of biometry and device-passcode availability.
    /// Never blocks `@MainActor` with synchronous `LAContext.canEvaluatePolicy` XPC calls.
    func refreshBiometryCapabilities() {
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            setBiometryKind(Self.screenshotDemoBiometryKind)
            setIsBiometryAvailable(true)
            setIsDevicePasscodeAvailable(true)
            return
        }
        #endif
        guard biometryRefreshTask == nil else { return }
        biometryRefreshTask = Task.detached(priority: .utility) { [weak self] in
            let context = LAContext()
            var bioError: NSError?
            let available = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &bioError)
            let kind: BiometryKind
            switch context.biometryType {
            case .faceID:
                kind = .faceID
            case .touchID:
                kind = .touchID
            case .opticID:
                kind = .opticID
            default:
                kind = .none
            }
            var passcodeError: NSError?
            let passcodeAvailable = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &passcodeError)

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.biometryRefreshTask = nil
                self.setBiometryKind(kind)
                self.setIsBiometryAvailable(available)
                self.setIsDevicePasscodeAvailable(passcodeAvailable)

                let defaults = UserDefaults.standard
                if defaults.string(forKey: Self.cachedBiometryKindKey) != kind.cacheValue {
                    defaults.set(kind.cacheValue, forKey: Self.cachedBiometryKindKey)
                }
                if defaults.object(forKey: Self.cachedBiometryAvailableKey) == nil
                    || defaults.bool(forKey: Self.cachedBiometryAvailableKey) != available {
                    defaults.set(available, forKey: Self.cachedBiometryAvailableKey)
                }
                if defaults.object(forKey: Self.cachedPasscodeAvailableKey) == nil
                    || defaults.bool(forKey: Self.cachedPasscodeAvailableKey) != passcodeAvailable {
                    defaults.set(passcodeAvailable, forKey: Self.cachedPasscodeAvailableKey)
                }
            }
        }
    }

    /// Evaluates live device passcode/biometric availability directly via `LAContext`,
    /// never trusting the `UserDefaults` cache. Use this to gate security-sensitive actions.
    func canEvaluateDeviceOwnerAuthenticationLive() -> Bool {
        #if DEBUG
        if ScreenshotLaunch.isDemo {
            setIsDevicePasscodeAvailable(true)
            return true
        }
        #endif
        let context = LAContext()
        var error: NSError?
        let available = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
        setIsDevicePasscodeAvailable(available)
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.cachedPasscodeAvailableKey) == nil
            || defaults.bool(forKey: Self.cachedPasscodeAvailableKey) != available {
            defaults.set(available, forKey: Self.cachedPasscodeAvailableKey)
        }
        return available
    }

    var biometryDisplayName: String {
        biometryKind.displayName
    }

    var biometrySystemImage: String {
        biometryKind.systemImage
    }

    var devicePasscodeName: String {
        #if os(macOS)
        return "Mac password"
        #else
        return "device passcode"
        #endif
    }

    var activeLockSummary: String {
        guard isLockEnabled else { return "Off" }
        if isBiometryAvailable {
            return biometryDisplayName
        }
        #if os(macOS)
        return "Mac Password"
        #else
        return "Device Passcode"
        #endif
    }

    var lockToggleTitle: String {
        if isBiometryAvailable {
            return "Require \(biometryDisplayName)"
        }
        #if os(macOS)
        return "Require Mac Password"
        #else
        return "Require Device Passcode"
        #endif
    }

    var unlockMethodPhrase: String {
        if isBiometryAvailable {
            return "\(biometryDisplayName) or your \(devicePasscodeName)"
        }
        return "your \(devicePasscodeName)"
    }

    // MARK: - Lock / Unlock Lifecycle

    func lockIfEnabled(force: Bool = false) {
        guard isLockEnabled && walletPresence != .noWallet else {
            if force {
                if authPhase.isAuthenticating {
                    lockGeneration &+= 1
                }
                transitionAuthPhase(
                    to: AppLockPolicy.phaseOnBackgroundOrForceLock(authPhase),
                    reason: "lockIfEnabled(force:noLock)"
                )
                recomputeDerivedStates()
            }
            return
        }
        if force {
            lockGeneration &+= 1
            setIsLocked(true)
            shouldAutoPromptUnlock = true
            setLastUnlockError(nil)
            transitionAuthPhase(
                to: AppLockPolicy.phaseOnBackgroundOrForceLock(authPhase),
                reason: "lockIfEnabled(force)"
            )
            recomputeDerivedStates()
            // Keep receive addresses on their 60s expiry timer across immediate app switches,
            // while scrubbing QR caches and clearing sensitive secret copies (WIF/xpub) immediately.
            purgeEphemeralSensitiveCaches(clearClipboard: false)
            return
        }
        if authPhase.isAuthenticating || authPhase.isResumingFromAuth {
            return
        }
        let wasLocked = isLocked
        setIsLocked(true)
        shouldAutoPromptUnlock = true
        setLastUnlockError(nil)
        recomputeDerivedStates()
        if !wasLocked {
            purgeEphemeralSensitiveCaches(clearClipboard: false)
        }
    }

    func lockNow() {
        guard isLockEnabled && walletPresence != .noWallet else { return }
        Self.logger.notice("Action: lockNow (phase=\(self.authPhase.logDescription, privacy: .public))")
        lockGeneration &+= 1
        shouldAutoPromptUnlock = false
        setIsLocked(true)
        setLastUnlockError(nil)
        transitionAuthPhase(
            to: AppLockPolicy.phaseOnBackgroundOrForceLock(authPhase),
            reason: "lockNow"
        )
        recomputeDerivedStates()
        purgeEphemeralSensitiveCaches(clearClipboard: true)
    }

    /// Clears cached QR images immediately; clears all pending sensitive clipboard entries on
    /// explicit Lock Now / device lock / Mac sleep, and clears secret-key clipboard entries
    /// (`isSensitive: true`) immediately on automatic background lock while leaving receive
    /// addresses on their 60-second expiry timer.
    private func purgeEphemeralSensitiveCaches(clearClipboard: Bool) {
        QRCodeGenerator.clearCache()
        if clearClipboard {
            ClipboardManager.clearSensitiveIfPending()
        } else {
            ClipboardManager.shared.clearIfSensitive()
        }
    }

    /// Triggers a single automatic unlock attempt centrally from OS foreground activation,
    /// never from SwiftUI view lifecycle hooks.
    private func triggerAutoUnlockIfNeeded() {
        guard isAppActive,
              isLockEnabled,
              walletPresence != .noWallet,
              isLocked,
              shouldAutoPromptUnlock,
              !isAutoUnlockScheduled,
              !isUnlockInFlight,
              !isAuthenticating else {
            return
        }
        #if os(macOS)
        guard NSApp?.isActive == true else { return }
        #endif
        isAutoUnlockScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isAutoUnlockScheduled = false
            guard self.isAppActive,
                  self.isLockEnabled,
                  self.walletPresence != .noWallet,
                  self.isLocked,
                  self.shouldAutoPromptUnlock,
                  !self.isUnlockInFlight,
                  !self.isAuthenticating else {
                return
            }
            #if os(macOS)
            guard NSApp?.isActive == true else { return }
            #endif
            _ = await self.unlock()
        }
    }

    /// Runs `prepareForUnlock` outside biometric authentication (e.g. prewarm reverification
    /// confirming App Lock is off) with reentrancy-safe `authPhase` depth tracking.
    /// Never mutates `authPhase` if an `LAContext.evaluatePolicy` prompt is already active.
    private func runStandalonePrepareForUnlock() async {
        guard let prepareForUnlock else { return }
        let shouldTrackPhase = !authPhase.isAuthenticating
        if shouldTrackPhase {
            let enteredPhase = AppLockPolicy.phaseOnBeginPreparingUnlock(
                from: authPhase,
                isAppCurrentlyActive: isOSCurrentlyActive,
                isSceneBackgrounded: isSceneBackgrounded,
                wasInvalidated: false
            )
            transitionAuthPhase(to: enteredPhase, reason: "standalonePrepareStart")
        }
        Self.logger.notice("prepareForUnlock start (standalone, trackPhase=\(shouldTrackPhase, privacy: .public))")
        defer {
            if shouldTrackPhase {
                let liveIsActive = isOSCurrentlyActive
                let exitPhase = AppLockPolicy.phaseOnFinishPreparingUnlock(
                    from: authPhase,
                    isAppCurrentlyActive: liveIsActive,
                    isSceneBackgrounded: isSceneBackgrounded,
                    wasInvalidated: false
                )
                if liveIsActive && exitPhase == .idle && isSceneInactive && !isSceneBackgrounded {
                    setIsSceneInactive(false)
                }
                transitionAuthPhase(to: exitPhase, reason: "standalonePrepareEnd")
                Self.logger.notice("prepareForUnlock end (standalone, liveActive=\(liveIsActive, privacy: .public), phase=\(self.authPhase.logDescription, privacy: .public))")
            } else {
                Self.logger.notice("prepareForUnlock end (standalone, untracked, phase=\(self.authPhase.logDescription, privacy: .public))")
            }
        }
        await prepareForUnlock()
    }

    /// Runs `prepareForUnlock` after `evaluate` atomically transitioned `.authenticating`
    /// into `.preparingUnlock` with zero post-auth timer ticking during preparation.
    private func runEnteredPrepareForUnlock(
        _ prepareHook: @escaping @MainActor () async -> Void,
        generation: UInt64
    ) async {
        Self.logger.notice("prepareForUnlock start (postAuth)")
        defer {
            let liveIsActive = isOSCurrentlyActive
            let wasInvalidated = (generation != lockGeneration)
            let exitPhase = AppLockPolicy.phaseOnFinishPreparingUnlock(
                from: authPhase,
                isAppCurrentlyActive: liveIsActive,
                isSceneBackgrounded: isSceneBackgrounded,
                wasInvalidated: wasInvalidated
            )
            if liveIsActive && exitPhase == .idle && isSceneInactive && !isSceneBackgrounded {
                setIsSceneInactive(false)
            }
            transitionAuthPhase(to: exitPhase, reason: "postAuthPrepareEnd")
            Self.logger.notice("prepareForUnlock end (postAuth, liveActive=\(liveIsActive, privacy: .public), invalidated=\(wasInvalidated, privacy: .public), phase=\(self.authPhase.logDescription, privacy: .public))")
        }
        await prepareHook()
    }

    /// Prompts Face ID / Touch ID with automatic system passcode fallback to unlock the app.
    func unlock() async -> Bool {
        guard isLockEnabled && walletPresence != .noWallet else {
            if isLocked {
                await runStandalonePrepareForUnlock()
            }
            if !isLockEnabled || walletPresence == .noWallet {
                setIsLocked(false)
            }
            shouldAutoPromptUnlock = false
            setLastUnlockError(nil)
            recomputeDerivedStates()
            return !isLocked
        }
        guard !isUnlockInFlight, !isAuthenticating else {
            return false
        }
        isUnlockInFlight = true
        shouldAutoPromptUnlock = false
        setLastUnlockError(nil)
        defer { isUnlockInFlight = false }

        let prepareHook = prepareForUnlock
        let generation = lockGeneration
        let evaluation = await evaluate(
            policy: .deviceOwnerAuthentication,
            reason: "Unlock Breaker",
            beginUnlockPreparationOnSuccess: prepareHook != nil
        )
        switch evaluation.outcome {
        case .success:
            if evaluation.enteredPreparingUnlock, let prepareHook {
                await runEnteredPrepareForUnlock(prepareHook, generation: generation)
            }
            if generation != lockGeneration {
                setIsLocked(isLockEnabled && walletPresence != .noWallet)
                setLastUnlockError(nil)
                recomputeDerivedStates()
                return !isLocked
            }
            #if os(macOS)
            if AppLockPolicy.shouldAbortMacUnlockWhenInactive(
                authPhase: authPhase,
                isSceneInactive: isSceneInactive,
                hasPresentedSystemPanel: hasPresentedMacSystemPanel
            ) {
                reconcileActiveState()
                if AppLockPolicy.shouldAbortMacUnlockWhenInactive(
                    authPhase: authPhase,
                    isSceneInactive: isSceneInactive,
                    hasPresentedSystemPanel: hasPresentedMacSystemPanel
                ) {
                    lockGeneration &+= 1
                    if hasActivatedAtLeastOnce {
                        setIsSceneBackgrounded(true)
                    }
                    setIsLocked(isLockEnabled && walletPresence != .noWallet)
                    setLastUnlockError(nil)
                    recomputeDerivedStates()
                    return !isLocked
                }
            }
            #endif
            setIsLocked(false)
            setLastUnlockError(nil)
            recomputeDerivedStates()
            return true
        case .cancelled, .busy:
            setLastUnlockError(nil)
            return false
        case .failed(let message):
            if generation == lockGeneration {
                setLastUnlockError(message)
            }
            return false
        }
    }

    #if DEBUG
    /// Shows the lock overlay for screenshots without persisting App Lock state.
    func presentLockScreenForScreenshot() {
        setIsLockEnabled(true)
        shouldAutoPromptUnlock = false
        setIsLocked(true)
        setLastUnlockError(nil)
        recomputeDerivedStates()
    }

    private static var screenshotDemoBiometryKind: BiometryKind {
        #if os(macOS)
        return .touchID
        #else
        return .faceID
        #endif
    }

    /// Configures unlocked biometric App Lock demo state in memory for App Store screenshots.
    func configureDemoStateForScreenshot() {
        setIsLockEnabled(true)
        setBiometryKind(Self.screenshotDemoBiometryKind)
        setIsBiometryAvailable(true)
        setIsDevicePasscodeAvailable(true)
        shouldAutoPromptUnlock = false
        setIsLocked(false)
        setWalletPresence(.walletExists)
        setLastUnlockError(nil)
        recomputeDerivedStates()
    }
    #endif

    // MARK: - Settings Configuration

    /// Enables or disables App Lock. Both enabling and disabling require authenticating
    /// with Face ID, Touch ID, or the device passcode.
    func setLockEnabled(_ newValue: Bool) async -> (ok: Bool, message: String?) {
        guard newValue != isLockEnabled else { return (true, nil) }
        guard !isAuthenticating else { return (false, nil) }

        if newValue {
            guard walletPresence != .noWallet else {
                return (false, nil)
            }
            guard canEvaluateDeviceOwnerAuthenticationLive() else {
                #if os(macOS)
                return (
                    false,
                    "Turn on Touch ID or a Mac password in System Settings first."
                )
                #else
                return (
                    false,
                    "Set a passcode in iOS Settings first."
                )
                #endif
            }
            let generation = lockGeneration
            switch await evaluate(
                policy: .deviceOwnerAuthentication,
                reason: "Turn on App Lock"
            ).outcome {
            case .success:
                guard generation == lockGeneration else {
                    return (false, "Breaker locked before this saved. Try again.")
                }
                do {
                    try await persistLockEnabled(true)
                } catch {
                    return (false, "Couldn't save App Lock. Try again.")
                }
                lockPresenceWasUnknown = false
                lockPresenceCheckTask?.cancel()
                lockPresenceCheckTask = nil
                setIsLockEnabled(true)
                return (true, nil)
            case .cancelled, .busy:
                return (false, nil)
            case .failed(let message):
                return (false, message)
            }
        } else {
            // Never allow turning off App Lock while Travel Lock is active (or unreadable in Keychain).
            let travelLockPresence = await Task.detached(priority: .userInitiated) {
                KeychainTravelLockStore().policyPresence()
            }.value
            if travelLockPresence != .absent {
                return (false, "App Lock cannot be turned off while Travel Lock is active.")
            }

            let generation = lockGeneration
            switch await evaluate(
                policy: .deviceOwnerAuthentication,
                reason: "Turn off App Lock"
            ).outcome {
            case .success:
                guard generation == lockGeneration else {
                    return (false, "Breaker locked before this saved. Try again.")
                }
                do {
                    try await persistLockEnabled(false)
                } catch {
                    return (false, "Couldn't update App Lock. Try again.")
                }
                lockPresenceWasUnknown = false
                lockPresenceCheckTask?.cancel()
                lockPresenceCheckTask = nil
                setIsLockEnabled(false)
                setIsLocked(false)
                shouldAutoPromptUnlock = false
                setLastUnlockError(nil)
                recomputeDerivedStates()
                return (true, nil)
            case .cancelled, .busy:
                return (false, nil)
            case .failed(let message):
                return (false, message)
            }
        }
    }

    // MARK: - Re-Authentication for High-Trust Actions

    enum AuthActionOutcome: Equatable {
        case succeeded
        case cancelled
        case failed(String)
    }

    /// Re-authenticates the user before high-trust actions (viewing recovery words
    /// or wiping the wallet), distinguishing cancellation from failure.
    func authenticateAction(reason: String) async -> AuthActionOutcome {
        let generation = lockGeneration
        switch await evaluate(
            policy: .deviceOwnerAuthentication,
            reason: reason
        ).outcome {
        case .success:
            if generation == lockGeneration {
                return .succeeded
            }
            return .cancelled
        case .cancelled, .busy:
            return .cancelled
        case .failed(let message):
            return .failed(message)
        }
    }

    /// Sending always requires Face ID, Touch ID, or the device passcode.
    func authenticateForSend(reason: String, isRetry: Bool = false) async -> (ok: Bool, message: String?) {
        let generation = lockGeneration
        let again = isRetry ? " again" : ""

        switch await evaluate(
            policy: .deviceOwnerAuthentication,
            reason: reason
        ).outcome {
        case .success:
            if generation != lockGeneration {
                return (false, lockInterruptedMessage(again: again))
            }
            return (true, nil)
        case .cancelled:
            return (false, "Cancelled. Payment wasn't sent\(again).")
        case .busy:
            return (false, "Finish the current prompt, then try again.")
        case .failed(let message):
            return (false, message)
        }
    }

    /// Runs an external Keychain biometric operation (such as `.biometryCurrentSet` Travel Lock
    /// unlock) inside `AppLockManager`'s authentication phase state machine so transient system
    /// Face ID / Touch ID sheet resignation never flashes `PrivacyCurtain` on iOS or triggers a
    /// spurious macOS background lock mid-prompt.
    func performExternalBiometricOperation<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        guard !authPhase.isAuthenticating else {
            throw TravelLockStoreError.authenticationFailed
        }
        let startGeneration = lockGeneration
        transitionAuthPhase(
            to: AppLockPolicy.phaseOnBeginAuthentication(
                from: authPhase,
                isAppCurrentlyActive: isOSCurrentlyActive
            ),
            reason: "externalBiometricStart"
        )

        let result: Result<T, Error> = await Task.detached(priority: .userInitiated) {
            do {
                return .success(try operation())
            } catch {
                return .failure(error)
            }
        }.value

        let wasInvalidated = (lockGeneration != startGeneration)
        let liveIsActive = isOSCurrentlyActive
        let nextPhase = AppLockPolicy.phaseOnFinishAuthentication(
            from: authPhase,
            promptMayHavePresented: true,
            isAppCurrentlyActive: liveIsActive,
            isSceneBackgrounded: isSceneBackgrounded,
            wasInvalidated: wasInvalidated
        )
        if liveIsActive && nextPhase == .idle && isSceneInactive && !isSceneBackgrounded {
            setIsSceneInactive(false)
        }
        transitionAuthPhase(to: nextPhase, reason: "externalBiometricEnd")

        switch result {
        case .success(let value):
            return value
        case .failure(let error):
            refreshBiometryCapabilities()
            throw error
        }
    }

    // MARK: - Private Helpers

    private func lockInterruptedMessage(again: String) -> String {
        isLockEnabled
            ? "Breaker locked before sending\(again). Unlock and try again."
            : "You left Breaker before sending\(again). Try again."
    }

    /// Resets App Lock state when the wallet is wiped or no wallet exists on this device.
    func resetForFreshInstall() {
        lockGeneration &+= 1
        lockPresenceWasUnknown = false
        lockPresenceCheckTask?.cancel()
        lockPresenceCheckTask = nil
        isAutoUnlockScheduled = false
        setWalletPresence(.noWallet)
        setIsLockEnabled(false)
        setIsLocked(false)
        shouldAutoPromptUnlock = false
        setLastUnlockError(nil)
        transitionAuthPhase(
            to: AppLockPolicy.phaseOnBackgroundOrForceLock(authPhase),
            reason: "resetForFreshInstall"
        )
        recomputeDerivedStates()
        purgeEphemeralSensitiveCaches(clearClipboard: true)
        UserDefaults.standard.removeObject(forKey: Self.legacyTimeoutKey)
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        UserDefaults.standard.set(true, forKey: Self.migratedV1Key)
        let writer = lockFlagWriter
        Task.detached(priority: .userInitiated) {
            try? await writer.write(enabled: false)
        }
    }

    /// Writes the authoritative Keychain lock marker off `@MainActor` first and mirrors it
    /// to `UserDefaults` only after Keychain succeeds, so failed Keychain updates can never
    /// silently desync state.
    private func persistLockEnabled(_ enabled: Bool) async throws {
        let writer = lockFlagWriter
        try await Task.detached(priority: .userInitiated) {
            try await writer.write(enabled: enabled)
        }.value
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        UserDefaults.standard.set(true, forKey: Self.migratedV1Key)
    }

    private enum Outcome {
        case success
        case cancelled
        case busy
        case failed(String)

        var logTag: String {
            switch self {
            case .success: return "success"
            case .cancelled: return "cancelled"
            case .busy: return "busy"
            case .failed: return "failed"
            }
        }
    }

    private struct EvaluationResult {
        let outcome: Outcome
        let enteredPreparingUnlock: Bool
    }

    private func evaluate(
        policy: LAPolicy,
        reason: String,
        beginUnlockPreparationOnSuccess: Bool = false
    ) async -> EvaluationResult {
        guard !authPhase.isAuthenticating else {
            return EvaluationResult(outcome: .busy, enteredPreparingUnlock: false)
        }
        let startGeneration = lockGeneration
        transitionAuthPhase(
            to: AppLockPolicy.phaseOnBeginAuthentication(
                from: authPhase,
                isAppCurrentlyActive: isOSCurrentlyActive
            ),
            reason: "evaluateStart"
        )
        Self.logger.notice("evaluatePolicy start (prepareOnSuccess=\(beginUnlockPreparationOnSuccess, privacy: .public))")

        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        context.touchIDAuthenticationAllowableReuseDuration = 0

        let outcome: Outcome
        var promptMayHavePresented = true
        do {
            let ok = try await context.evaluatePolicy(policy, localizedReason: reason)
            outcome = ok ? .success : .failed("Authentication failed. Try again.")
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel:
                outcome = .cancelled
            case .passcodeNotSet:
                promptMayHavePresented = false
                #if os(macOS)
                outcome = .failed("Set a Mac password in System Settings first.")
                #else
                outcome = .failed("Set a passcode in iOS Settings to continue.")
                #endif
            case .biometryNotAvailable:
                promptMayHavePresented = false
                outcome = .failed("Authentication isn't available right now. Check your device settings.")
            default:
                outcome = .failed("Authentication failed. Try again.")
            }
        } catch {
            outcome = .failed("Authentication failed. Try again.")
        }

        let wasInvalidated = (lockGeneration != startGeneration)
        let liveIsActive = isOSCurrentlyActive
        let enteredPreparingUnlock: Bool
        if beginUnlockPreparationOnSuccess,
           case .success = outcome,
           !wasInvalidated,
           !isSceneBackgrounded {
            enteredPreparingUnlock = true
            let nextPhase = AppLockPolicy.phaseOnBeginPreparingUnlock(
                from: authPhase,
                isAppCurrentlyActive: liveIsActive,
                isSceneBackgrounded: isSceneBackgrounded,
                wasInvalidated: false
            )
            transitionAuthPhase(to: nextPhase, reason: "evaluateSuccess->preparingUnlock")
        } else {
            enteredPreparingUnlock = false
            let nextPhase = AppLockPolicy.phaseOnFinishAuthentication(
                from: authPhase,
                promptMayHavePresented: promptMayHavePresented,
                isAppCurrentlyActive: liveIsActive,
                isSceneBackgrounded: isSceneBackgrounded,
                wasInvalidated: wasInvalidated
            )
            if liveIsActive && nextPhase == .idle && isSceneInactive && !isSceneBackgrounded {
                setIsSceneInactive(false)
            }
            transitionAuthPhase(to: nextPhase, reason: "evaluateEnd(\(outcome.logTag))")
        }
        Self.logger.notice(
            "evaluatePolicy end (outcome=\(outcome.logTag, privacy: .public), liveActive=\(liveIsActive, privacy: .public), invalidated=\(wasInvalidated, privacy: .public), phase=\(self.authPhase.logDescription, privacy: .public))"
        )
        // Skip biometry capability probing on the hot unlock success path; capabilities
        // refresh asynchronously after foreground activation or on failed/cancelled attempts.
        if case .success = outcome {
            // No-op on success.
        } else {
            refreshBiometryCapabilities()
        }

        return EvaluationResult(
            outcome: outcome,
            enteredPreparingUnlock: enteredPreparingUnlock
        )
    }
}
