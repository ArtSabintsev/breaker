import SwiftUI
import WalletCore

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Privacy shield (unified lock overlay + app-switcher cover)

/// Covers content while App Lock is engaged or the app is genuinely inactive/backgrounded
/// (never during or right after Face ID / Touch ID prompts).
///
/// SwiftUI sheets are presented above the root view, so the root view's lock overlay does not
/// cover them. Apply `.privacyShielded()` to the root of every sheet that can show balances,
/// addresses, or recovery words so they share `AppLockManager`'s centralized lifecycle state
/// without getting stuck on stale per-sheet `@Environment(\.scenePhase)` values.
struct PrivacyShieldModifier: ViewModifier {
    @EnvironmentObject private var appLockManager: AppLockManager

    private var contentHidden: Bool {
        appLockManager.isLocked || appLockManager.shouldShowPrivacyCover
    }

    func body(content: Content) -> some View {
        ZStack {
            content
                .opacity(contentHidden ? 0 : 1)
                .disabled(contentHidden)
                .accessibilityHidden(contentHidden)

            if appLockManager.isLocked {
                LockOverlayView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .zIndex(10)
                    .allowsHitTesting(appLockManager.isLocked)
                    .interactiveDismissDisabled(true)
            } else if appLockManager.shouldShowPrivacyCover {
                PrivacyCurtain()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .zIndex(10)
                    .allowsHitTesting(appLockManager.shouldShowPrivacyCover)
            }
        }
        // Cover and reveal with 0-frame lag: OS app-switcher snapshots never capture faded
        // balances, and post-Face-ID / Touch-ID reveal never stalls behind a second fade.
        .animation(nil, value: contentHidden)
    }
}

extension View {
    func privacyShielded() -> some View {
        modifier(PrivacyShieldModifier())
    }

    /// Hides content while the screen is being recorded or mirrored, and warns after screenshots.
    func sensitiveContentGuard(secretLabel: String = "wallet secrets", isActive: Bool = true) -> some View {
        modifier(SensitiveContentGuard(secretLabel: secretLabel, isActive: isActive))
    }

    /// Hides revealed secrets when the app locks, backgrounds, or engages the privacy cover.
    func hideSecretsWhenLeaving(_ hide: @escaping () -> Void) -> some View {
        modifier(HideSecretsWhenLeavingModifier(hide: hide))
    }
}

private struct HideSecretsWhenLeavingModifier: ViewModifier {
    let hide: () -> Void
    @EnvironmentObject private var appLockManager: AppLockManager

    func body(content: Content) -> some View {
        content
            .onChange(of: appLockManager.shouldHideSensitiveContent, initial: true) { _, shouldHide in
                if shouldHide {
                    hide()
                }
            }
    }
}

/// Shared atmospheric canvas used by both `LockOverlayView` and `PrivacyCurtain` so locked
/// and app-switcher privacy states read as one unified Breaker surface.
struct BreakerPrivacyBackdrop: View {
    var isCompact: Bool = true
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            WalletTheme.canvasBackground
                .ignoresSafeArea()

            RadialGradient(
                colors: [
                    WalletTheme.bitcoinAmber.opacity(colorScheme == .dark ? 0.13 : 0.06),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.58, y: 0.12),
                startRadius: 16,
                endRadius: isCompact ? 360 : 500
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            RadialGradient(
                colors: [
                    WalletTheme.oceanMist.opacity(colorScheme == .dark ? 0.08 : 0.035),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.2, y: 0.82),
                startRadius: 10,
                endRadius: isCompact ? 300 : 440
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }
}

/// Opaque, brand-unified privacy cover shown only while unlocked and inactive/backgrounded
/// (e.g. iOS app switcher or unfocused macOS window). Tapping reconciles active state so the
/// cover can never remain stuck once the app is foreground-active.
struct PrivacyCurtain: View {
    @EnvironmentObject private var appLockManager: AppLockManager

    var body: some View {
        GeometryReader { proxy in
            let isCompact = proxy.size.width < 520

            ZStack {
                BreakerPrivacyBackdrop(isCompact: isCompact)

                BreakerWordmarkView(
                    height: isCompact ? 58 : 68,
                    motion: .calm,
                    playEntranceSheen: false,
                    showAura: true
                )
                .padding(24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                #if os(macOS)
                NSApp.activate(ignoringOtherApps: true)
                #endif
                appLockManager.reconcileActiveState()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Breaker hidden for privacy")
    }
}

// MARK: - Screen capture / screenshot guard

@MainActor
final class ScreenCaptureMonitor: ObservableObject {
    /// Holds NotificationCenter tokens so `deinit` can remove observers without crossing actor isolation.
    private final class ObserverBag: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [NSObjectProtocol] = []

        func append(_ token: NSObjectProtocol) {
            lock.withLock { tokens.append(token) }
        }

        deinit {
            let current = lock.withLock {
                let copy = tokens
                tokens.removeAll()
                return copy
            }
            for token in current {
                NotificationCenter.default.removeObserver(token)
            }
        }
    }

    @Published private(set) var isCaptured = false
    @Published var didTakeScreenshot = false
    private let observerBag = ObserverBag()

    init() {
        #if os(iOS)
        refresh()
        let center = NotificationCenter.default
        observerBag.append(center.addObserver(
            forName: UIScreen.capturedDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.refresh() }
            } else {
                Task { @MainActor in self?.refresh() }
            }
        })
        observerBag.append(center.addObserver(
            forName: UIApplication.userDidTakeScreenshotNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.didTakeScreenshot = true }
            } else {
                Task { @MainActor in self?.didTakeScreenshot = true }
            }
        })
        #endif
    }

    private func refresh() {
        #if os(iOS)
        let captured = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.isCaptured }
            .contains(true)
        if isCaptured != captured {
            isCaptured = captured
        }
        #endif
    }
}

/// Applied to views that display recovery words, passphrases, WIF keys, or watch-only keys.
///
/// Security invariants:
/// - iOS: When `UIScreen.isCaptured` is true (screen recording, AirPlay, or screen sharing),
///   the protected content is fully hidden (`opacity(0)` + `accessibilityHidden(true)`) behind an
///   **opaque** cover (never translucent material) so underlying secrets cannot bleed through.
///   Local iOS screenshots cannot be blocked by public APIs, so a post-hoc alert warns the user.
/// - macOS: Sets `NSWindow.sharingType = .none` (reference-counted per window) so standard
///   macOS screen recording and screen sharing capture black instead of the window contents.
struct SensitiveContentGuard: ViewModifier {
    var secretLabel: String = "wallet secrets"
    var isActive: Bool = true
    @StateObject private var monitor = ScreenCaptureMonitor()

    private var shouldHideForCapture: Bool {
        isActive && monitor.isCaptured
    }

    func body(content: Content) -> some View {
        content
            .opacity(shouldHideForCapture ? 0 : 1)
            .allowsHitTesting(!shouldHideForCapture)
            .accessibilityHidden(shouldHideForCapture)
            .overlay {
                if shouldHideForCapture {
                    ZStack {
                        WalletTheme.canvasBackground
                        VStack(spacing: 10) {
                            Image(systemName: "record.circle")
                                .font(.largeTitle)
                                .foregroundStyle(.red)
                            Text("Hidden while your screen is being recorded or shared")
                                .font(.title3.weight(.semibold))
                                .multilineTextAlignment(.center)
                            Text("Stop recording or screen mirroring to see your \(secretLabel).")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding()
                    }
                    .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                }
            }
            #if os(macOS)
            .background {
                if isActive {
                    MacWindowSharingGuard()
                }
            }
            #endif
            .alert("Screenshot detected", isPresented: screenshotAlertPresented) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(secretLabel == "watch-only keys"
                     ? "Screenshots of watch-only keys expose your addresses. Delete it from Photos."
                     : "Screenshots can sync to cloud photo libraries. Delete it and keep backups offline.")
            }
            .onChange(of: isActive) { _, _ in
                monitor.didTakeScreenshot = false
            }
            .onChange(of: monitor.didTakeScreenshot) { _, taken in
                if taken && !isActive {
                    monitor.didTakeScreenshot = false
                }
            }
    }

    private var screenshotAlertPresented: Binding<Bool> {
        Binding(
            get: { isActive && monitor.didTakeScreenshot },
            set: { monitor.didTakeScreenshot = $0 }
        )
    }
}

#if os(macOS)
/// Prevents macOS screen sharing / recording from capturing secret screens.
private struct MacWindowSharingGuard: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        SharingGuardView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? SharingGuardView)?.applyProtection()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? SharingGuardView)?.restoreSharing()
    }
}

private final class SharingGuardView: NSView {
    private static var guardsByWindow: [ObjectIdentifier: (count: Int, previous: NSWindow.SharingType)] = [:]
    private weak var protectedWindow: NSWindow?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== protectedWindow {
            restoreSharing()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyProtection()
    }

    func applyProtection() {
        guard let window else { return }
        if protectedWindow === window { return }
        restoreSharing()
        let key = ObjectIdentifier(window)
        if var existing = Self.guardsByWindow[key] {
            existing.count += 1
            Self.guardsByWindow[key] = existing
        } else {
            Self.guardsByWindow[key] = (1, window.sharingType)
        }
        protectedWindow = window
        window.sharingType = .none
    }

    func restoreSharing() {
        guard let window = protectedWindow else { return }
        let key = ObjectIdentifier(window)
        if var existing = Self.guardsByWindow[key] {
            existing.count -= 1
            if existing.count <= 0 {
                window.sharingType = existing.previous
                Self.guardsByWindow.removeValue(forKey: key)
            } else {
                Self.guardsByWindow[key] = existing
            }
        }
        protectedWindow = nil
    }
}
#endif

// MARK: - Recovery word grid

/// Numbered grid of recovery words. Words can be blurred until the user chooses to reveal them.
/// Adapts column count by available width (2 on narrow/iPhone, 3 on medium, 4 on wide 24-word layouts).
struct SeedWordGrid: View {
    let words: [String]
    var isRevealed: Bool = true
    var availableWidth: CGFloat? = nil
    /// 1-based display index of the first word in `words` (e.g. `1` for words 1–12, `13` for words 13–24).
    var startingNumber: Int = 1

    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .footnote) private var compactIndexFontSize: CGFloat = 14
    @ScaledMetric(relativeTo: .footnote) private var regularIndexFontSize: CGFloat = 13
    @ScaledMetric(relativeTo: .body) private var compactWordFontSize: CGFloat = 17
    @ScaledMetric(relativeTo: .body) private var regularWordFontSize: CGFloat = 15.5
    @ScaledMetric(relativeTo: .footnote) private var indexColumnWidth: CGFloat = 26

    private var columnCount: Int {
        if dynamicTypeSize.isAccessibilitySize {
            if let width = availableWidth, width >= 540 {
                return 2
            }
            #if os(macOS)
            return 2
            #else
            return horizontalSizeClass == .compact ? 1 : 2
            #endif
        }
        if let width = availableWidth {
            if width < 480 { return 2 }
            if width >= 700 && words.count >= 24 { return 4 }
            return 3
        }
        #if os(macOS)
        return words.count >= 24 ? 4 : 3
        #else
        return horizontalSizeClass == .compact ? 2 : 3
        #endif
    }

    private var isCompact: Bool {
        columnCount <= 2
    }

    private var columns: [GridItem] {
        let spacing: CGFloat = isCompact ? 10 : 8
        return Array(repeating: GridItem(.flexible(), spacing: spacing), count: columnCount)
    }

    var body: some View {
        let resolvedIndexSize = min(isCompact ? compactIndexFontSize : regularIndexFontSize, 22)
        let resolvedWordSize = min(isCompact ? compactWordFontSize : regularWordFontSize, 28)
        let resolvedIndexWidth = min(indexColumnWidth, 40)

        LazyVGrid(columns: columns, spacing: isCompact ? 10 : 8) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                let position = startingNumber + index
                HStack(spacing: isCompact ? 8 : 6) {
                    Text("\(position)")
                        .font(.system(size: resolvedIndexSize, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: resolvedIndexWidth, alignment: .trailing)
                    Text(verbatim: word)
                        .font(.system(size: resolvedWordSize, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, isCompact ? 12 : 10)
                .padding(.horizontal, isCompact ? 12 : 10)
                .background(WalletTheme.recessedBackground)
                .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                )
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Word \(position), \(word)")
            }
        }
        .blur(radius: isRevealed ? 0 : 9)
        .privacySensitive()
        .accessibilityHidden(!isRevealed)
    }
}

// MARK: - Callouts & Notifications

/// Consistent bordered explanation callout used across onboarding, send, and settings.
struct InfoCallout: View {
    enum Style: Equatable {
        case info
        case warning
        case danger
        case success

        /// Primary semantic accent color for this style.
        var color: Color {
            switch self {
            case .info: return WalletTheme.oceanMist
            case .warning: return WalletTheme.bitcoinAmber
            case .danger: return WalletTheme.danger
            case .success: return WalletTheme.emerald
            }
        }

        /// High-contrast foreground color for icons and badges on both Light and Dark surfaces.
        func foregroundColor(for colorScheme: ColorScheme) -> Color {
            WalletTheme.textColor(for: color, colorScheme: colorScheme)
        }

        var badgeSymbol: String {
            switch self {
            case .info: return "info"
            case .warning: return "exclamationmark.triangle.fill"
            case .danger: return "exclamationmark"
            case .success: return "checkmark"
            }
        }

        var usesFilledBadge: Bool {
            switch self {
            case .success, .info: return true
            case .warning, .danger: return false
            }
        }
    }

    let style: Style
    var title: String?
    let message: String
    var systemImage: String?
    var dismissAccessibilityLabel: String = "Dismiss message"
    var onDismiss: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(style.color.opacity(0.16))
                    .frame(width: 26, height: 26)
                    .overlay(
                        Circle()
                            .strokeBorder(style.color.opacity(0.28), lineWidth: 0.75)
                    )
                Image(systemName: systemImage ?? (style == .warning ? "exclamationmark" : style.badgeSymbol))
                    .font(.system(size: systemImage == nil ? 12 : 12.5, weight: .bold))
                    .foregroundStyle(style.foregroundColor(for: colorScheme))
            }
            .padding(.top, 1)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(title == nil ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            if let onDismiss {
                Button(action: onDismiss) {
                    ZStack {
                        Circle()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                            .frame(width: 26, height: 26)
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #else
                    .frame(width: 30, height: 30)
                    #endif
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(dismissAccessibilityLabel)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, onDismiss == nil ? 14 : 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.color.opacity(colorScheme == .dark ? 0.09 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.calloutCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.calloutCornerRadius, style: .continuous)
                .strokeBorder(style.color.opacity(0.24), lineWidth: 1)
        )
        .accessibilityElement(children: onDismiss == nil ? .combine : .contain)
    }
}

// MARK: - Travel Lock Callouts & Status Banners

/// Visual tone shared across Travel Lock status banners and contextual restriction callouts.
private enum TravelLockCalloutTone: Equatable {
    case locked
    case ready
    case danger
    case subtle

    var accentColor: Color {
        switch self {
        case .locked, .subtle: return WalletTheme.bitcoinAmber
        case .ready: return WalletTheme.emerald
        case .danger: return WalletTheme.danger
        }
    }

    /// High-contrast WCAG AA foreground for text, badges, and glyphs on both Light and Dark surfaces.
    func foregroundColor(for colorScheme: ColorScheme) -> Color {
        switch self {
        case .locked, .subtle:
            return WalletTheme.amberText(for: colorScheme)
        case .ready:
            return WalletTheme.emerald
        case .danger:
            // Lightened crimson in dark mode ensures >= 5.5:1 contrast inside tinted capsules.
            return colorScheme == .dark
                ? Color(red: 1.0, green: 0.46, blue: 0.46)
                : WalletTheme.danger
        }
    }
}

/// Squircle shield emblem used on Travel Lock status banners and contextual callouts.
private struct TravelLockIconTile: View {
    let systemImage: String
    let tone: TravelLockCalloutTone
    var size: CGFloat = 36

    @Environment(\.colorScheme) private var colorScheme

    private var cornerRadius: CGFloat {
        max(8, (size * 0.28).rounded())
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(WalletTheme.recessedBackground)
                .frame(width: size, height: size)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(tone.accentColor.opacity(0.42), lineWidth: 1)
                )

            Image(systemName: systemImage)
                .font(.system(size: (size * 0.44).rounded(), weight: .semibold))
                .foregroundStyle(tone.foregroundColor(for: colorScheme))
        }
        .accessibilityHidden(true)
    }
}

/// Compact high-contrast capsule badge for Travel Lock time estimates and state labels.
private struct TravelLockPillBadge: View {
    let text: String
    let tone: TravelLockCalloutTone
    var systemImage: String? = nil

    @Environment(\.colorScheme) private var colorScheme

    private var foreground: Color {
        tone.foregroundColor(for: colorScheme)
    }

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(tone.accentColor.opacity(colorScheme == .dark ? 0.15 : 0.11))
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    tone.accentColor.opacity(colorScheme == .dark ? 0.30 : 0.24),
                    lineWidth: 0.75
                )
        )
    }
}

private struct TravelLockInteractiveHoverModifier: ViewModifier {
    let isInteractive: Bool
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        if isInteractive {
            content
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .walletHoverHighlight(cornerRadius: cornerRadius)
        } else {
            content
        }
    }
}

/// Flat surface styling for Travel Lock status banners (Tier-1 canvas cards) and inline callouts
/// (Tier-2 embedded surfaces with zero drop shadow).
private struct TravelLockSurfaceModifier: ViewModifier {
    enum Elevation {
        case banner
        case callout
    }

    let tone: TravelLockCalloutTone
    let elevation: Elevation
    let cornerRadius: CGFloat
    let isInteractive: Bool

    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    private var backgroundFill: some View {
        switch elevation {
        case .banner:
            WalletTheme.cardBackground
        case .callout:
            switch tone {
            case .subtle:
                WalletTheme.recessedBackground
            case .locked, .ready, .danger:
                tone.accentColor.opacity(colorScheme == .dark ? 0.09 : 0.07)
            }
        }
    }

    private var borderColor: Color {
        switch elevation {
        case .banner:
            return tone.accentColor.opacity(colorScheme == .dark ? 0.36 : 0.28)
        case .callout:
            return tone.accentColor.opacity(colorScheme == .dark ? 0.30 : 0.24)
        }
    }

    func body(content: Content) -> some View {
        let surfaced = content
            .modifier(TravelLockInteractiveHoverModifier(
                isInteractive: isInteractive,
                cornerRadius: cornerRadius
            ))
            .background(backgroundFill)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )

        switch elevation {
        case .banner:
            surfaced
                .shadow(color: WalletTheme.subtleShadow, radius: 10, y: 4)
        case .callout:
            surfaced
        }
    }
}

/// Unified, high-craft status banner displayed on Overview and Send while Travel Lock is active.
/// Presents the live block countdown, estimated remaining duration pill, block-height progress track,
/// and direct tap-to-manage affordance in one consistent obsidian/alabaster surface.
struct TravelLockStatusBanner: View {
    enum Context: Equatable {
        case overview
        case send
    }

    var context: Context = .overview
    var onTap: (() -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tone: TravelLockCalloutTone {
        if walletStore.travelLockLoadFailed {
            return .danger
        }
        if walletStore.isTravelLockTimeLockSatisfied {
            return .ready
        }
        return .locked
    }

    private var iconName: String {
        if walletStore.travelLockLoadFailed {
            return "exclamationmark.shield.fill"
        }
        if walletStore.isTravelLockTimeLockSatisfied {
            return "lock.open.fill"
        }
        return "lock.shield.fill"
    }

    private var remainingBlocks: UInt32? {
        guard !walletStore.travelLockLoadFailed,
              let policy = walletStore.travelLockPolicy else {
            return nil
        }
        return policy.remainingBlocks(currentTipHeight: walletStore.travelLockSyncedTipHeight)
    }

    private var progressFraction: Double? {
        guard !walletStore.travelLockLoadFailed,
              let policy = walletStore.travelLockPolicy,
              walletStore.travelLockSyncedTipHeight != nil else {
            return nil
        }
        return policy.progressFraction(currentTipHeight: walletStore.travelLockSyncedTipHeight)
    }

    private var pillLabel: String {
        if walletStore.travelLockLoadFailed {
            return "Blocked"
        }
        if walletStore.isTravelLockTimeLockSatisfied {
            return "Ready"
        }
        if let remaining = remainingBlocks, remaining > 0 {
            return Self.formattedApproximateRemaining(blocks: remaining)
        }
        return "Active"
    }

    private var pillSystemImage: String? {
        if walletStore.travelLockLoadFailed {
            return "exclamationmark.triangle.fill"
        }
        if walletStore.isTravelLockTimeLockSatisfied {
            return "checkmark"
        }
        if let remaining = remainingBlocks, remaining > 0 {
            return "clock.fill"
        }
        return nil
    }

    private var subtitleText: String {
        if walletStore.travelLockLoadFailed {
            switch context {
            case .overview:
                return "Verification required \u{00B7} Signing paused"
            case .send:
                return "Verification required \u{00B7} Sends paused"
            }
        }
        guard let policy = walletStore.travelLockPolicy else {
            return "Active on this device"
        }
        if policy.isTimeLockSatisfied(currentTipHeight: walletStore.travelLockSyncedTipHeight) {
            let heightText = BitcoinAmount.groupDigits(UInt64(policy.unlockBlockHeight))
            if onTap != nil {
                return "Block #\(heightText) reached \u{00B7} Tap to unlock"
            }
            return "Block #\(heightText) reached \u{00B7} Unlock in Settings"
        }
        if let remaining = remainingBlocks {
            let blockWord = remaining == 1 ? "block" : "blocks"
            return "\(BitcoinAmount.groupDigits(UInt64(remaining))) \(blockWord) remaining"
        }
        return "Sync to check block height"
    }

    private var accessibilitySummary: String {
        if walletStore.travelLockLoadFailed {
            return "Travel Lock verification failed. \(subtitleText)."
        }
        if walletStore.isTravelLockTimeLockSatisfied {
            return "Travel Lock ready to unlock. \(subtitleText)."
        }
        if let remaining = remainingBlocks, remaining > 0 {
            let approx = Self.formattedSpokenApproximateRemaining(blocks: remaining)
            let percent = Int(((progressFraction ?? 0) * 100).rounded())
            return "Travel Lock active, \(approx) remaining. \(subtitleText). \(percent) percent complete."
        }
        return "Travel Lock active. \(subtitleText)."
    }

    private static func formattedApproximateRemaining(blocks: UInt32) -> String {
        let minutes = max(1, Int((TimeInterval(blocks) * TravelLockPolicy.secondsPerBlockEstimate / 60).rounded()))
        if minutes >= 1_440 {
            let days = minutes / 1_440
            let hours = (minutes % 1_440) / 60
            return hours > 0 ? "~\(days)d \(hours)h" : "~\(days)d"
        }
        if minutes >= 60 {
            let hours = minutes / 60
            let remMinutes = minutes % 60
            return remMinutes > 0 ? "~\(hours)h \(remMinutes)m" : "~\(hours)h"
        }
        return "~\(minutes)m"
    }

    private static func formattedSpokenApproximateRemaining(blocks: UInt32) -> String {
        let minutes = max(1, Int((TimeInterval(blocks) * TravelLockPolicy.secondsPerBlockEstimate / 60).rounded()))
        if minutes >= 1_440 {
            let days = minutes / 1_440
            let hours = (minutes % 1_440) / 60
            let dayUnit = days == 1 ? "day" : "days"
            if hours > 0 {
                let hourUnit = hours == 1 ? "hour" : "hours"
                return "about \(days) \(dayUnit) \(hours) \(hourUnit)"
            }
            return "about \(days) \(dayUnit)"
        }
        if minutes >= 60 {
            let hours = minutes / 60
            let remMinutes = minutes % 60
            let hourUnit = hours == 1 ? "hour" : "hours"
            if remMinutes > 0 {
                let minuteUnit = remMinutes == 1 ? "minute" : "minutes"
                return "about \(hours) \(hourUnit) \(remMinutes) \(minuteUnit)"
            }
            return "about \(hours) \(hourUnit)"
        }
        let minuteUnit = minutes == 1 ? "minute" : "minutes"
        return "about \(minutes) \(minuteUnit)"
    }

    var body: some View {
        let cardContent = VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                TravelLockIconTile(systemImage: iconName, tone: tone, size: 36)

                VStack(alignment: .leading, spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 8) {
                            Text("Travel Lock")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer(minLength: 6)

                            TravelLockPillBadge(
                                text: pillLabel,
                                tone: tone,
                                systemImage: pillSystemImage
                            )
                            .fixedSize(horizontal: true, vertical: false)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Travel Lock")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)

                            TravelLockPillBadge(
                                text: pillLabel,
                                tone: tone,
                                systemImage: pillSystemImage
                            )
                        }
                    }

                    Text(subtitleText)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Color.primary.opacity(colorScheme == .dark ? 0.70 : 0.66))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if onTap != nil {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }

            if let progress = progressFraction {
                GeometryReader { geo in
                    let clamped = min(1.0, max(0.0, progress))
                    let fillWidth: CGFloat = clamped > 0
                        ? min(geo.size.width, max(4, geo.size.width * CGFloat(clamped)))
                        : 0
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(WalletTheme.recessedBackground)
                            .overlay(
                                Capsule()
                                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 0.5)
                            )

                        Capsule()
                            .fill(tone.accentColor)
                            .frame(width: fillWidth)
                    }
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.88),
                        value: clamped
                    )
                }
                .frame(height: 4)
                .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .modifier(
            TravelLockSurfaceModifier(
                tone: tone,
                elevation: .banner,
                cornerRadius: WalletTheme.floatingCornerRadius,
                isInteractive: onTap != nil
            )
        )

        if let onTap {
            Button(action: onTap) {
                cardContent
                    .contentShape(
                        RoundedRectangle(cornerRadius: WalletTheme.floatingCornerRadius, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary)
            .accessibilityHint("Opens Travel Lock settings")
            .accessibilityAddTraits(.isButton)
        } else {
            cardContent
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilitySummary)
        }
    }
}

/// Unified contextual Travel Lock callout used on Send Review, Acceleration, Saved Addresses,
/// Wallets, Settings, and Travel Lock offline/verification states.
struct TravelLockNoticeCallout: View {
    enum Tone: Equatable {
        case locked
        case danger
        case subtle

        fileprivate var internalTone: TravelLockCalloutTone {
            switch self {
            case .locked: return .locked
            case .danger: return .danger
            case .subtle: return .subtle
            }
        }
    }

    var tone: Tone = .locked
    var title: String? = nil
    var badge: String? = nil
    let message: String
    var systemImage: String? = nil
    var showsChevron: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    private var resolvedIcon: String {
        if let systemImage {
            return systemImage
        }
        switch tone {
        case .danger:
            return "exclamationmark.shield.fill"
        case .locked, .subtle:
            return "lock.shield.fill"
        }
    }

    var body: some View {
        let internalTone = tone.internalTone

        HStack(alignment: title == nil ? .center : .top, spacing: 12) {
            TravelLockIconTile(
                systemImage: resolvedIcon,
                tone: internalTone,
                size: title == nil ? 30 : 34
            )
            .padding(.top, title == nil ? 0 : 1)

            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)

                            if let badge {
                                Spacer(minLength: 6)
                                TravelLockPillBadge(text: badge, tone: internalTone)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)

                            if let badge {
                                TravelLockPillBadge(text: badge, tone: internalTone)
                            }
                        }
                    }
                }

                Text(message)
                    .font(title == nil ? .subheadline : .footnote)
                    .foregroundStyle(
                        title == nil
                            ? Color.primary.opacity(colorScheme == .dark ? 0.88 : 0.84)
                            : Color.primary.opacity(colorScheme == .dark ? 0.72 : 0.68)
                    )
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(
            TravelLockSurfaceModifier(
                tone: internalTone,
                elevation: .callout,
                cornerRadius: WalletTheme.calloutCornerRadius,
                isInteractive: showsChevron
            )
        )
        .contentShape(
            RoundedRectangle(cornerRadius: WalletTheme.calloutCornerRadius, style: .continuous)
        )
        .accessibilityElement(children: .combine)
    }
}

/// Ephemeral confirmation or persistent error notification presented as a floating banner.
struct WalletNotification: Equatable, Identifiable {
    let id: UUID
    let style: InfoCallout.Style
    let message: String
    let autoDismissAfter: TimeInterval?

    init(
        id: UUID = UUID(),
        style: InfoCallout.Style,
        message: String,
        autoDismissAfter: TimeInterval? = nil
    ) {
        self.id = id
        self.style = style
        self.message = message
        self.autoDismissAfter = autoDismissAfter
    }

    static func success(_ message: String, autoDismissAfter: TimeInterval = 3.5) -> WalletNotification {
        WalletNotification(style: .success, message: message, autoDismissAfter: autoDismissAfter)
    }

    static func info(_ message: String, autoDismissAfter: TimeInterval = 4.0) -> WalletNotification {
        WalletNotification(style: .info, message: message, autoDismissAfter: autoDismissAfter)
    }

    static func error(_ message: String) -> WalletNotification {
        WalletNotification(style: .danger, message: message, autoDismissAfter: nil)
    }

    var dismissAccessibilityLabel: String {
        switch style {
        case .danger: return "Dismiss error message"
        case .warning: return "Dismiss warning message"
        case .info, .success: return "Dismiss status message"
        }
    }
}

/// Crisp, Apple-native floating notification toast with a subtle linear progress rule for
/// auto-dismissing confirmations and zero ornamental glow.
struct WalletNotificationBanner: View {
    let notification: WalletNotification
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progressFraction: CGFloat = 1.0

    private var style: InfoCallout.Style { notification.style }
    private var primary: Color { style.color }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            badgeView

            Text(notification.message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onDismiss) {
                ZStack {
                    Circle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                        .frame(width: 24, height: 24)
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                #else
                .frame(width: 30, height: 30)
                #endif
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(notification.dismissAccessibilityLabel)
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.top, 11)
        .padding(.bottom, notification.autoDismissAfter != nil ? 13 : 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(colorScheme == .dark ? WalletTheme.recessedBackground : WalletTheme.cardBackground)
        .overlay(alignment: .bottomLeading) {
            if notification.autoDismissAfter != nil {
                Rectangle()
                    .fill(primary.opacity(0.75))
                    .frame(height: 2)
                    .scaleEffect(x: max(0, progressFraction), y: 1, anchor: .leading)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.floatingCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.floatingCornerRadius, style: .continuous)
                .strokeBorder(
                    primary.opacity(colorScheme == .dark ? 0.34 : 0.24),
                    lineWidth: 1
                )
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.48 : 0.10),
            radius: 14,
            y: 6
        )
        .onAppear {
            progressFraction = 1.0
            guard let duration = notification.autoDismissAfter, duration > 0, !reduceMotion else {
                return
            }
            withAnimation(.linear(duration: duration)) {
                progressFraction = 0.0
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var badgeView: some View {
        let filledBackground: Color = {
            if style == .info && colorScheme == .light {
                return WalletTheme.oceanMistDeep
            }
            return primary
        }()
        let filledInk = WalletTheme.onFilledAccentInk(for: filledBackground, colorScheme: colorScheme)

        return ZStack {
            if style.usesFilledBadge {
                Circle()
                    .fill(filledBackground)
                    .frame(width: 26, height: 26)
                Image(systemName: style.badgeSymbol)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(filledInk)
            } else {
                Circle()
                    .fill(primary.opacity(0.16))
                    .frame(width: 26, height: 26)
                    .overlay(
                        Circle()
                            .strokeBorder(primary.opacity(0.32), lineWidth: 0.75)
                    )
                Image(systemName: style.badgeSymbol)
                    .font(.system(size: style == .warning ? 11.5 : 12, weight: .bold))
                    .foregroundStyle(style.foregroundColor(for: colorScheme))
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }
}

private struct WalletNotificationOverlayModifier: ViewModifier {
    @Binding var notification: WalletNotification?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffset: CGFloat = 0

    private var transitionAnimation: Animation {
        reduceMotion
            ? .easeOut(duration: 0.18)
            : .spring(response: 0.42, dampingFraction: 0.80)
    }

    private var bannerTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .move(edge: .top)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.94, anchor: .top))
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let current = notification {
                    WalletNotificationBanner(notification: current) {
                        dismiss(id: current.id)
                    }
                    .frame(maxWidth: 520)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .offset(y: min(0, dragOffset))
                    .gesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { value in
                                if value.translation.height < 0 {
                                    dragOffset = value.translation.height
                                }
                            }
                            .onEnded { value in
                                if value.translation.height < -22 || value.predictedEndTranslation.height < -60 {
                                    dismiss(id: current.id)
                                } else {
                                    withAnimation(transitionAnimation) {
                                        dragOffset = 0
                                    }
                                }
                            }
                    )
                    .transition(bannerTransition)
                    .zIndex(1)
                    .id(current.id)
                }
            }
            .animation(transitionAnimation, value: notification?.id)
            .task(id: notification?.id) {
                dragOffset = 0
                guard let current = notification else { return }
                #if os(iOS)
                switch current.style {
                case .success, .info:
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                case .warning:
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                case .danger:
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
                UIAccessibility.post(notification: .announcement, argument: current.message)
                #endif

                guard let delay = current.autoDismissAfter else { return }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                dismiss(id: current.id)
            }
    }

    private func dismiss(id: UUID) {
        guard notification?.id == id else { return }
        withAnimation(transitionAnimation) {
            notification = nil
            dragOffset = 0
        }
    }
}

extension View {
    /// Presents a non-disruptive floating notification banner at the top of the screen
    /// with zero layout shift, swipe-up dismissal, and auto-dismiss for transient messages.
    func walletNotification(_ notification: Binding<WalletNotification?>) -> some View {
        modifier(WalletNotificationOverlayModifier(notification: notification))
    }
}

// MARK: - Block explorer link

/// Opens a transaction on `mempool.space` inside Breaker's scoped ephemeral Tor explorer sheet.
struct ExplorerLinkButton: View {
    let txid: String
    let network: AppNetwork
    var title: String = "View on mempool.space"

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @State private var explorerDestination: TorExplorerDestination?

    private var destination: TorExplorerDestination {
        .transaction(txid: txid, network: network)
    }

    private var accessibilityHintText: String {
        walletStore.isTorRoutingActive
            ? "Opens transaction on mempool.space privately over Tor"
            : "Opens transaction in Breaker's Tor explorer"
    }

    var body: some View {
        Button {
            explorerDestination = destination
        } label: {
            Label(title, systemImage: "globe")
        }
        .disabled(destination.clearnetURL == nil)
        .accessibilityHint(accessibilityHintText)
        .sheet(item: $explorerDestination) { target in
            TorExplorerSheet(destination: target)
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
        }
    }
}

/// Opens an address on `mempool.space` inside Breaker's scoped ephemeral Tor explorer sheet.
struct AddressExplorerLinkButton: View {
    let address: String
    let network: AppNetwork
    var title: String = "View on mempool.space"

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @State private var explorerDestination: TorExplorerDestination?

    private var destination: TorExplorerDestination {
        .address(address: address, network: network)
    }

    private var accessibilityHintText: String {
        walletStore.isTorRoutingActive
            ? "Opens address on mempool.space privately over Tor"
            : "Opens address in Breaker's Tor explorer"
    }

    var body: some View {
        Button {
            explorerDestination = destination
        } label: {
            Label(title, systemImage: "globe")
        }
        .disabled(destination.clearnetURL == nil)
        .accessibilityHint(accessibilityHintText)
        .sheet(item: $explorerDestination) { target in
            TorExplorerSheet(destination: target)
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
        }
    }
}
