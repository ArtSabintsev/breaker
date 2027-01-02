import Network
import SwiftUI
import WalletCore
import WebKit

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Scoped Ephemeral Tor Block Explorer Sheet

/// Modal sheet displaying a transaction or address on `mempool.space` through Breaker's
/// local Tor proxy inside a strictly origin-locked, ephemeral `WKWebView`.
///
/// Security model (honest scope):
/// - Strictly scoped to the active `mempool.space` explorer origin (`.onion` by default, or
///   clearnet `https://mempool.space` over Tor) — NOT a general-purpose Tor Browser.
/// - Always binds a fresh `WKWebsiteDataStore.nonPersistent()` with `allowFailover = false`
///   BEFORE creating `WKWebView`, and rebuilds the `WKWebView` cleanly if Tor rotates ephemeral
///   loopback ports across background/sleep recovery or when switching endpoint modes.
/// - Never falls back to direct clearnet automatically; leaving Tor requires an explicit
///   "Open in Safari (Outside Tor)" confirmation.
/// - Applies `.privacyShielded()` on its root so App Lock and app-switcher covers protect
///   displayed txids, addresses, and amounts.
struct TorExplorerSheet: View {
    let destination: TorExplorerDestination

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var endpointMode: TorExplorerEndpointMode = .onion
    @State private var currentURL: URL?
    @State private var initialLoadURL: URL?
    @State private var canGoBack: Bool = false
    @State private var canGoForward: Bool = false
    @State private var isPageLoading: Bool = false
    @State private var estimatedProgress: Double = 0
    @State private var loadErrorMessage: String?
    @State private var blockedExternalURL: URL?
    @State private var copiedToastMessage: String?
    @State private var copiedToastTask: Task<Void, Never>?
    @State private var isConnectingTor: Bool = false
    @State private var torConnectFailedMessage: String?
    @State private var torConnectAttemptID: Int = 0
    @State private var webViewReloadID: Int = 0
    @State private var pendingCommand: TorExplorerWebViewCommand?
    @State private var confirmOpenOutsideTor: Bool = false

    init(destination: TorExplorerDestination) {
        self.destination = destination
    }

    private var activeProxyEndpoint: TorExplorerProxyEndpoint? {
        walletStore.torExplorerProxyEndpoint
    }

    private var resolvedTargetURL: URL? {
        if let initialLoadURL {
            return initialLoadURL
        }
        return destination.url(for: endpointMode)
    }

    private var clearnetFallbackURL: URL? {
        TorExplorerNavigationPolicy.clearnetFallbackURL(
            currentURL: currentURL,
            destination: destination
        )
    }

    private var onionCopyURL: URL? {
        TorExplorerNavigationPolicy.onionCopyURL(
            currentURL: currentURL,
            destination: destination
        )
    }

    private var alternateEndpointMode: TorExplorerEndpointMode {
        endpointMode == .onion ? .clearnetOverTor : .onion
    }

    /// On iPhone / narrow iPad Slide Over, places browser navigation controls in a dedicated
    /// bottom toolbar so the top bar never truncates `mempool.space`, network badges, or Tor pills.
    private var usesCompactBottomBar: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private var webViewIdentity: String {
        let proxyPart: String
        if let endpoint = activeProxyEndpoint {
            switch endpoint {
            case .httpConnect(let host, let port):
                proxyPart = "http:\(host):\(port)"
            case .socks5(let host, let port):
                proxyPart = "socks:\(host):\(port)"
            }
        } else {
            proxyPart = "none"
        }
        return "\(proxyPart)|\(endpointMode.rawValue)|\(webViewReloadID)"
    }

    var body: some View {
        VStack(spacing: 0) {
            TorExplorerHeaderBarView(
                destination: destination,
                endpointMode: endpointMode,
                isReady: activeProxyEndpoint != nil,
                usesCompactBottomBar: usesCompactBottomBar,
                canGoBack: canGoBack,
                canGoForward: canGoForward,
                isPageLoading: isPageLoading,
                clearnetFallbackURL: clearnetFallbackURL,
                onionCopyURL: onionCopyURL,
                onCommand: { cmd in
                    if case .reload = cmd { loadErrorMessage = nil }
                    pendingCommand = cmd
                },
                onSwitchMode: { switchEndpointMode(to: $0) },
                onCopyURL: { copyExplorerURL($0, label: $1) },
                onConfirmOpenOutsideTor: { confirmOpenOutsideTor = true },
                onDismiss: { dismiss() }
            )
            loadingProgressTrack

            if destination.network.isTestNetwork {
                TestNetworkBanner(network: destination.network)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(WalletTheme.canvasBackground)
            }

            if let blockedURL = blockedExternalURL {
                blockedExternalLinkBanner(url: blockedURL)
            }

            ZStack(alignment: .bottom) {
                contentArea

                if let copiedToastMessage {
                    copiedToast(message: copiedToastMessage)
                        .padding(.bottom, 16)
                        .padding(.horizontal, 16)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if usesCompactBottomBar {
                TorExplorerCompactBottomToolbar(
                    endpointMode: endpointMode,
                    isReady: activeProxyEndpoint != nil,
                    canGoBack: canGoBack,
                    canGoForward: canGoForward,
                    isPageLoading: isPageLoading,
                    clearnetFallbackURL: clearnetFallbackURL,
                    onionCopyURL: onionCopyURL,
                    onCommand: { cmd in
                        if case .reload = cmd { loadErrorMessage = nil }
                        pendingCommand = cmd
                    },
                    onSwitchMode: { switchEndpointMode(to: $0) },
                    onCopyURL: { copyExplorerURL($0, label: $1) },
                    onConfirmOpenOutsideTor: { confirmOpenOutsideTor = true }
                )
            }
        }
        .modifier(TorExplorerSheetLifecycleModifier(
            destination: destination,
            torConnectAttemptID: $torConnectAttemptID,
            confirmOpenOutsideTor: $confirmOpenOutsideTor,
            isConnectingTor: isConnectingTor,
            onOpenExternalBrowser: { openInExternalBrowser() },
            onConnectTorIfNeeded: { await connectTorIfNeeded() },
            onProxyEndpointChanged: { newEndpoint in
                if newEndpoint != nil {
                    isConnectingTor = false
                    torConnectFailedMessage = nil
                    loadErrorMessage = nil
                    if let currentURL,
                       let mapped = TorExplorerNavigationPolicy.equivalentURL(from: currentURL, to: endpointMode)
                    {
                        initialLoadURL = mapped
                    }
                } else {
                    canGoBack = false
                    canGoForward = false
                    isPageLoading = false
                    estimatedProgress = 0
                    if !appLockManager.shouldShowPrivacyCover && !appLockManager.isLocked {
                        torConnectAttemptID &+= 1
                    }
                }
            },
            onDisappearCleanup: {
                copiedToastTask?.cancel()
                copiedToastTask = nil
            }
        ))
    }

    // MARK: - Progress & Banners

    @ViewBuilder
    private var loadingProgressTrack: some View {
        if activeProxyEndpoint != nil && isPageLoading {
            ProgressView(value: max(0.05, min(1.0, estimatedProgress)), total: 1.0)
                .progressViewStyle(.linear)
                .tint(WalletTheme.accentColor(for: destination.network))
                .frame(height: 2)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: estimatedProgress)
                .accessibilityLabel("Loading page")
                .accessibilityValue("\(Int(estimatedProgress * 100)) percent")
        } else {
            Color.clear.frame(height: 2)
        }
    }

    private func blockedExternalLinkBanner(url: URL) -> some View {
        let hostText = SecretRedactor.redact(url.host ?? "external site")
        return HStack(spacing: 10) {
            Image(systemName: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("External link blocked to stay inside Tor")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(hostText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            Button("Copy") {
                copyExplorerURL(url, label: "Copied external link")
                blockedExternalURL = nil
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(WalletTheme.accentTextColor(for: destination.network, colorScheme: colorScheme))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
            .accessibilityLabel("Copy blocked link")

            Button {
                blockedExternalURL = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss external link notice")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(WalletTheme.recessedBackground)
        .overlay(alignment: .bottom) {
            Divider().opacity(0.6)
        }
    }

    private func copiedToast(message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(WalletTheme.emerald)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            Capsule(style: .continuous)
                .fill(WalletTheme.cardBackground)
                .shadow(color: WalletTheme.subtleShadow, radius: 10, y: 4)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(WalletTheme.strongBorder, lineWidth: 1)
        )
        .accessibilityAddTraits(.isStaticText)
    }

    // MARK: - Main Content Area

    @ViewBuilder
    private var contentArea: some View {
        if let targetURL = resolvedTargetURL {
            if let proxyEndpoint = activeProxyEndpoint {
                ZStack {
                    TorExplorerWebView(
                        initialURL: targetURL,
                        proxyEndpoint: proxyEndpoint,
                        endpointMode: endpointMode,
                        command: $pendingCommand,
                        onStateChange: { state in
                            canGoBack = state.canGoBack
                            canGoForward = state.canGoForward
                            isPageLoading = state.isLoading
                            estimatedProgress = state.estimatedProgress
                            if let url = state.currentURL {
                                currentURL = url
                            }
                            if state.didCommitMainNavigation {
                                loadErrorMessage = nil
                            }
                        },
                        onLoadError: { message in
                            loadErrorMessage = message
                        },
                        onExternalLinkBlocked: { blockedURL in
                            blockedExternalURL = blockedURL
                        }
                    )
                    .id(webViewIdentity)

                    if let loadErrorMessage {
                        TorExplorerLoadErrorOverlayView(
                            message: loadErrorMessage,
                            alternateEndpointMode: alternateEndpointMode,
                            network: destination.network,
                            hasClearnetFallback: clearnetFallbackURL != nil,
                            onRetry: {
                                self.loadErrorMessage = nil
                                webViewReloadID &+= 1
                            },
                            onSwitchRoute: {
                                switchEndpointMode(to: alternateEndpointMode)
                            },
                            onOpenOutsideTor: {
                                confirmOpenOutsideTor = true
                            }
                        )
                    }
                }
            } else {
                TorExplorerConnectingPlaceholderView(
                    torDaemonObserver: walletStore.torDaemonStateObserver,
                    torConnectFailedMessage: torConnectFailedMessage,
                    network: destination.network,
                    hasClearnetFallback: clearnetFallbackURL != nil,
                    onRetryTor: { retryTorConnection() },
                    onOpenOutsideTor: { confirmOpenOutsideTor = true }
                )
            }
        } else {
            invalidDestinationView
        }
    }

    private var invalidDestinationView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .medium))
                .foregroundStyle(WalletTheme.danger)
                .accessibilityHidden(true)
            Text("Invalid Explorer Link")
                .font(.title3.weight(.semibold))
            Text("This \(destination.title.lowercased()) identifier couldn't be formatted as a safe mempool.space link.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button("Done") {
                dismiss()
            }
            .buttonStyle(WalletPrimaryButtonStyle(height: 44, fullWidth: false, accent: WalletTheme.accentColor(for: destination.network)))
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WalletTheme.canvasBackground)
    }

    // MARK: - Actions & Helpers

    private func connectTorIfNeeded() async {
        guard activeProxyEndpoint == nil else {
            isConnectingTor = false
            torConnectFailedMessage = nil
            return
        }
        isConnectingTor = true
        torConnectFailedMessage = nil
        let resolved = await walletStore.ensureTorReadyForExplorer()
        guard !Task.isCancelled else { return }
        isConnectingTor = false
        if resolved == nil {
            if case .failed(let detail) = walletStore.torDaemonState {
                torConnectFailedMessage = SecretRedactor.redact(detail)
            } else {
                torConnectFailedMessage = "Couldn't establish a Tor circuit right now. Breaker will not load mempool.space outside Tor automatically."
            }
        }
    }

    private func retryTorConnection() {
        torConnectFailedMessage = nil
        torConnectAttemptID &+= 1
    }

    private func switchEndpointMode(to nextMode: TorExplorerEndpointMode) {
        guard nextMode != endpointMode else { return }
        let mappedURL: URL?
        if let currentURL {
            mappedURL = TorExplorerNavigationPolicy.equivalentURL(from: currentURL, to: nextMode)
        } else {
            mappedURL = destination.url(for: nextMode)
        }
        endpointMode = nextMode
        initialLoadURL = mappedURL ?? destination.url(for: nextMode)
        loadErrorMessage = nil
        blockedExternalURL = nil
        canGoBack = false
        canGoForward = false
        estimatedProgress = 0
        isPageLoading = true
    }

    private func copyExplorerURL(_ url: URL, label: String) {
        ClipboardManager.shared.copyAddress(url.absoluteString)
        WalletAccessibility.announce(label)
        showCopiedToast(label)
    }

    private func showCopiedToast(_ message: String) {
        copiedToastTask?.cancel()
        if reduceMotion {
            copiedToastMessage = message
        } else {
            withAnimation(.easeOut(duration: 0.18)) {
                copiedToastMessage = message
            }
        }
        copiedToastTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            if reduceMotion {
                copiedToastMessage = nil
            } else {
                withAnimation(.easeIn(duration: 0.18)) {
                    copiedToastMessage = nil
                }
            }
        }
    }

    private func openInExternalBrowser() {
        guard let url = clearnetFallbackURL else { return }
        openURL(url)
    }
}

// MARK: - Extracted TorExplorerSheet Subviews & Lifecycle

private struct TorExplorerSheetLifecycleModifier: ViewModifier {
    let destination: TorExplorerDestination
    @Binding var torConnectAttemptID: Int
    @Binding var confirmOpenOutsideTor: Bool
    let isConnectingTor: Bool
    let onOpenExternalBrowser: () -> Void
    let onConnectTorIfNeeded: () async -> Void
    let onProxyEndpointChanged: (TorExplorerProxyEndpoint?) -> Void
    let onDisappearCleanup: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager

    func body(content: Content) -> some View {
        content
            .background(WalletTheme.canvasBackground)
            .walletSheetSizing(.wide)
            .privacyShielded()
            .confirmationDialog(
                "Open outside Tor?",
                isPresented: $confirmOpenOutsideTor,
                titleVisibility: .visible
            ) {
                Button("Open in Safari", action: onOpenExternalBrowser)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Safari does not route through Breaker's Tor connection, so mempool.space and your network provider will see your IP address and this \(destination.title.lowercased()).")
            }
            .task(id: torConnectAttemptID) {
                await onConnectTorIfNeeded()
            }
            .onChange(of: walletStore.torExplorerProxyEndpoint) { _, newEndpoint in
                onProxyEndpointChanged(newEndpoint)
            }
            .onChange(of: appLockManager.isLocked) { _, isLocked in
                if !isLocked && !appLockManager.shouldShowPrivacyCover && walletStore.torExplorerProxyEndpoint == nil && !isConnectingTor {
                    torConnectAttemptID &+= 1
                }
            }
            .onChange(of: appLockManager.shouldShowPrivacyCover) { _, isCovered in
                if !isCovered && !appLockManager.isLocked && walletStore.torExplorerProxyEndpoint == nil && !isConnectingTor {
                    torConnectAttemptID &+= 1
                }
            }
            .onDisappear {
                onDisappearCleanup()
            }
    }
}

private struct TorExplorerHeaderBarView: View {
    let destination: TorExplorerDestination
    let endpointMode: TorExplorerEndpointMode
    let isReady: Bool
    let usesCompactBottomBar: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    let isPageLoading: Bool
    let clearnetFallbackURL: URL?
    let onionCopyURL: URL?
    let onCommand: (TorExplorerWebViewCommand) -> Void
    let onSwitchMode: (TorExplorerEndpointMode) -> Void
    let onCopyURL: (URL, String) -> Void
    let onConfirmOpenOutsideTor: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let pillTint: Color = isReady ? WalletTheme.emerald : WalletTheme.amberText(for: colorScheme)
        let pillLabel = isReady ? endpointMode.badgeTitle : "Tor · Connecting"

        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("mempool.space")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if destination.network.isTestNetwork {
                        Text(destination.network.displayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(WalletTheme.accentTextColor(for: destination.network, colorScheme: colorScheme))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(WalletTheme.accentColor(for: destination.network).opacity(colorScheme == .dark ? 0.18 : 0.12))
                            )
                            .accessibilityLabel("\(destination.network.displayName) network")
                    }
                }

                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: isReady ? "lock.shield.fill" : "network")
                            .font(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                        Text(pillLabel)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(pillTint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(pillTint.opacity(colorScheme == .dark ? 0.16 : 0.12))
                    )
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(isReady ? "Routing through \(endpointMode.badgeTitle)" : "Connecting to Tor")

                    Text(destination.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                if !usesCompactBottomBar {
                    TorExplorerNavButtons(
                        endpointMode: endpointMode,
                        isReady: isReady,
                        canGoBack: canGoBack,
                        canGoForward: canGoForward,
                        isPageLoading: isPageLoading,
                        clearnetFallbackURL: clearnetFallbackURL,
                        onionCopyURL: onionCopyURL,
                        spaced: false,
                        onCommand: onCommand,
                        onSwitchMode: onSwitchMode,
                        onCopyURL: onCopyURL,
                        onConfirmOpenOutsideTor: onConfirmOpenOutsideTor
                    )
                }

                Button("Done", action: onDismiss)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WalletTheme.accentTextColor(for: destination.network, colorScheme: colorScheme))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .walletHoverHighlight(cornerRadius: WalletTheme.smallCornerRadius)
                    .accessibilityLabel("Done")
                    .accessibilityHint("Closes the private Tor explorer and clears its temporary session")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(WalletTheme.cardBackground)
        .overlay(alignment: .bottom) {
            Divider().opacity(0.6)
        }
    }
}

private struct TorExplorerCompactBottomToolbar: View {
    let endpointMode: TorExplorerEndpointMode
    let isReady: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    let isPageLoading: Bool
    let clearnetFallbackURL: URL?
    let onionCopyURL: URL?
    let onCommand: (TorExplorerWebViewCommand) -> Void
    let onSwitchMode: (TorExplorerEndpointMode) -> Void
    let onCopyURL: (URL, String) -> Void
    let onConfirmOpenOutsideTor: () -> Void

    var body: some View {
        HStack {
            TorExplorerNavButtons(
                endpointMode: endpointMode,
                isReady: isReady,
                canGoBack: canGoBack,
                canGoForward: canGoForward,
                isPageLoading: isPageLoading,
                clearnetFallbackURL: clearnetFallbackURL,
                onionCopyURL: onionCopyURL,
                spaced: true,
                onCommand: onCommand,
                onSwitchMode: onSwitchMode,
                onCopyURL: onCopyURL,
                onConfirmOpenOutsideTor: onConfirmOpenOutsideTor
            )
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 4)
        .background(WalletTheme.cardBackground)
        .overlay(alignment: .top) {
            Divider().opacity(0.6)
        }
    }
}

private struct TorExplorerNavButtons: View {
    let endpointMode: TorExplorerEndpointMode
    let isReady: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    let isPageLoading: Bool
    let clearnetFallbackURL: URL?
    let onionCopyURL: URL?
    let spaced: Bool
    let onCommand: (TorExplorerWebViewCommand) -> Void
    let onSwitchMode: (TorExplorerEndpointMode) -> Void
    let onCopyURL: (URL, String) -> Void
    let onConfirmOpenOutsideTor: () -> Void

    var body: some View {
        iconButton(systemImage: "chevron.backward", label: "Back", isEnabled: canGoBack && isReady) {
            onCommand(.goBack(UUID()))
        }
        if spaced { Spacer() }

        iconButton(systemImage: "chevron.forward", label: "Forward", isEnabled: canGoForward && isReady) {
            onCommand(.goForward(UUID()))
        }
        if spaced { Spacer() }

        iconButton(
            systemImage: isPageLoading ? "xmark" : "arrow.clockwise",
            label: isPageLoading ? "Stop loading" : "Reload",
            isEnabled: isReady
        ) {
            onCommand(isPageLoading ? .stopLoading(UUID()) : .reload(UUID()))
        }
        if spaced { Spacer() }

        Menu {
            Section("Tor Route") {
                Button {
                    onSwitchMode(.onion)
                } label: {
                    if endpointMode == .onion {
                        Label("Tor · .onion (Recommended)", systemImage: "checkmark")
                    } else {
                        Text("Tor · .onion (Recommended)")
                    }
                }

                Button {
                    onSwitchMode(.clearnetOverTor)
                } label: {
                    if endpointMode == .clearnetOverTor {
                        Label("mempool.space over Tor", systemImage: "checkmark")
                    } else {
                        Text("mempool.space over Tor")
                    }
                }
            }

            Section("Copy Link") {
                if let clearnetURL = clearnetFallbackURL {
                    Button {
                        onCopyURL(clearnetURL, "Copied clearnet URL")
                    } label: {
                        Label("Copy Clearnet URL", systemImage: "doc.on.doc")
                    }
                }

                if let onionURL = onionCopyURL {
                    Button {
                        onCopyURL(onionURL, "Copied .onion URL")
                    } label: {
                        Label("Copy .onion URL", systemImage: "doc.on.doc")
                    }
                }
            }

            if clearnetFallbackURL != nil {
                Section {
                    Button(action: onConfirmOpenOutsideTor) {
                        Label("Open in Safari (Outside Tor)", systemImage: "safari")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .fixedSize()
        #endif
        .accessibilityLabel("Explorer options")
        .accessibilityHint("Switch Tor route, copy explorer URL, or open in Safari outside Tor")
    }

    private func iconButton(
        systemImage: String,
        label: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.medium))
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary.opacity(0.45))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .walletHoverHighlight(cornerRadius: WalletTheme.smallCornerRadius)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(label)
    }
}

private struct TorExplorerLoadErrorOverlayView: View {
    let message: String
    let alternateEndpointMode: TorExplorerEndpointMode
    let network: AppNetwork
    let hasClearnetFallback: Bool
    let onRetry: () -> Void
    let onSwitchRoute: () -> Void
    let onOpenOutsideTor: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let alternateLabel = alternateEndpointMode == .onion
            ? "Switch to .onion Route"
            : "Switch to mempool.space over Tor"

        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "exclamationmark.shield")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    .accessibilityHidden(true)

                VStack(spacing: 6) {
                    Text("Couldn't load mempool.space over Tor")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)

                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }

                VStack(spacing: 10) {
                    Button(action: onRetry) {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .frame(minWidth: 200)
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 46, fullWidth: false, accent: WalletTheme.accentColor(for: network)))

                    Button(action: onSwitchRoute) {
                        Label(alternateLabel, systemImage: "arrow.triangle.2.circlepath")
                            .frame(minWidth: 200)
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: 46, fullWidth: false))

                    if hasClearnetFallback {
                        Button(action: onOpenOutsideTor) {
                            Label("Open in Safari (Outside Tor)", systemImage: "safari")
                                .font(.subheadline.weight(.medium))
                                .frame(minWidth: 200, minHeight: 44)
                        }
                        .buttonStyle(WalletGhostButtonStyle())
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WalletTheme.canvasBackground)
    }
}

// MARK: - WebView Command & State Bridge

private enum TorExplorerWebViewCommand: Equatable {
    case goBack(UUID)
    case goForward(UUID)
    case reload(UUID)
    case stopLoading(UUID)
}

private struct TorExplorerWebViewState: Equatable {
    let canGoBack: Bool
    let canGoForward: Bool
    let isLoading: Bool
    let estimatedProgress: Double
    let currentURL: URL?
    let didCommitMainNavigation: Bool
}

// MARK: - Hardened Cross-Platform Ephemeral WKWebView

/// Scoped, non-persistent, Tor-proxied `WKWebView` wrapper using public Apple APIs only.
///
/// Security invariants:
/// - Always creates a fresh `WKWebsiteDataStore.nonPersistent()` and attaches a fail-closed
///   `Network.ProxyConfiguration` (`allowFailover = false`) BEFORE instantiating `WKWebView`.
/// - Teardown (`dismantleUIView` / `dismantleNSView`) stops loads, strips delegates & scripts,
///   navigates to `about:blank`, and removes all ephemeral website data records.
/// - Enforces strict origin allowlisting through `TorExplorerNavigationPolicy`, disables
///   Safe Browsing lookups, link previews, media autoplay/AirPlay/PiP, downloads, popups,
///   and injects a document-start defense-in-depth script neutralizing WebRTC/WebTransport.
private struct TorExplorerWebView {
    /// Enables WebKit Lockdown Mode (`WKWebpagePreferences.isLockdownModeEnabled`) on every
    /// navigation (disables JIT and high-risk web APIs). Toggle to `false` only if live
    /// verification shows incompatibility with `mempool.space`'s Angular SPA.
    static let enableLockdownMode: Bool = true

    /// Defense-in-depth `.atDocumentStart` script stripping browser APIs known to bypass
    /// application-level proxy configurations (`RTCPeerConnection`, `WebTransport`).
    static let privacyHardeningScriptSource: String = """
    (function() {
        'use strict';
        var blockedGlobals = [
            'RTCPeerConnection',
            'webkitRTCPeerConnection',
            'RTCDataChannel',
            'RTCSessionDescription',
            'RTCIceCandidate',
            'WebTransport'
        ];
        for (var i = 0; i < blockedGlobals.length; i++) {
            var name = blockedGlobals[i];
            try {
                Object.defineProperty(window, name, {
                    value: undefined,
                    configurable: false,
                    writable: false
                });
            } catch (_) {
                try {
                    delete window[name];
                } catch (__) {}
            }
        }
    })();
    """

    let initialURL: URL
    let proxyEndpoint: TorExplorerProxyEndpoint
    let endpointMode: TorExplorerEndpointMode
    @Binding var command: TorExplorerWebViewCommand?
    let onStateChange: (TorExplorerWebViewState) -> Void
    let onLoadError: (String) -> Void
    let onExternalLinkBlocked: (URL) -> Void

    /// Builds a fail-closed `Network.ProxyConfiguration` for `proxyEndpoint`, or returns `nil`
    /// if the port is invalid (e.g. `0`). Callers MUST refuse to load any URL when `nil`.
    static func makeProxyConfiguration(for proxyEndpoint: TorExplorerProxyEndpoint) -> ProxyConfiguration? {
        guard proxyEndpoint.port > 0,
              let nwPort = NWEndpoint.Port(rawValue: proxyEndpoint.port)
        else {
            return nil
        }
        let nwEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(proxyEndpoint.host),
            port: nwPort
        )
        var proxyConfig: ProxyConfiguration
        switch proxyEndpoint {
        case .httpConnect:
            proxyConfig = ProxyConfiguration(httpCONNECTProxy: nwEndpoint)
        case .socks5:
            proxyConfig = ProxyConfiguration(socksv5Proxy: nwEndpoint)
        }
        proxyConfig.allowFailover = false
        return proxyConfig
    }

    @MainActor
    static func buildHardenedWebView(
        proxyEndpoint: TorExplorerProxyEndpoint,
        mode: TorExplorerEndpointMode,
        coordinator: Coordinator
    ) -> (webView: WKWebView, proxyConfigured: Bool) {
        let dataStore = WKWebsiteDataStore.nonPersistent()
        let proxyConfigured: Bool
        if let proxyConfig = makeProxyConfiguration(for: proxyEndpoint) {
            dataStore.proxyConfigurations = [proxyConfig]
            proxyConfigured = !(dataStore.proxyConfigurations.isEmpty)
        } else {
            proxyConfigured = false
        }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.defaultWebpagePreferences.isLockdownModeEnabled = Self.enableLockdownMode
        configuration.upgradeKnownHostsToHTTPS = !mode.allowsHTTP
        if #available(iOS 18.2, macOS 15.2, *) {
            configuration.defaultWebpagePreferences.preferredHTTPSNavigationPolicy = mode.allowsHTTP
                ? .keepAsRequested
                : .errorOnFailure
        }
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsInlinePredictions = false

        #if os(iOS)
        configuration.allowsInlineMediaPlayback = false
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.dataDetectorTypes = []
        if #available(iOS 18.0, *) {
            configuration.writingToolsBehavior = .none
        }
        #endif

        let script = WKUserScript(
            source: Self.privacyHardeningScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        configuration.userContentController.addUserScript(script)

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = true
        webView.isInspectable = false

        coordinator.hasConfiguredProxy = proxyConfigured
        coordinator.attachObservers(to: webView)
        return (webView, proxyConfigured)
    }

    @MainActor
    static func startInitialLoadIfProxyConfigured(
        _ initialURL: URL,
        in webView: WKWebView,
        proxyConfigured: Bool,
        coordinator: Coordinator
    ) {
        guard proxyConfigured,
              !webView.configuration.websiteDataStore.proxyConfigurations.isEmpty
        else {
            Task { @MainActor in
                coordinator.onLoadError(
                    "Invalid local Tor proxy configuration. Breaker refused to load mempool.space outside Tor."
                )
            }
            return
        }
        webView.load(URLRequest(url: initialURL))
    }

    @MainActor
    static func teardownWebView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.detachObservers()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllUserScripts()
        if let blankURL = URL(string: "about:blank") {
            webView.load(URLRequest(url: blankURL))
        }
        let store = webView.configuration.websiteDataStore
        store.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast
        ) {}
    }

    @MainActor
    static func applyCommand(
        _ command: TorExplorerWebViewCommand?,
        to webView: WKWebView,
        coordinator: Coordinator,
        clearCommand: @escaping @MainActor () -> Void
    ) {
        guard let command, command != coordinator.lastHandledCommand else { return }
        coordinator.lastHandledCommand = command
        switch command {
        case .goBack:
            if webView.canGoBack {
                webView.goBack()
            }
        case .goForward:
            if webView.canGoForward {
                webView.goForward()
            }
        case .reload:
            guard coordinator.hasConfiguredProxy,
                  !webView.configuration.websiteDataStore.proxyConfigurations.isEmpty
            else {
                coordinator.onLoadError(
                    "Invalid local Tor proxy configuration. Breaker refused to load mempool.space outside Tor."
                )
                break
            }
            if webView.url != nil {
                webView.reload()
            } else if let initial = coordinator.initialURL {
                webView.load(URLRequest(url: initial))
            }
        case .stopLoading:
            webView.stopLoading()
        }
        Task { @MainActor in
            clearCommand()
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let endpointMode: TorExplorerEndpointMode
        var initialURL: URL?
        var hasConfiguredProxy: Bool = false
        var lastHandledCommand: TorExplorerWebViewCommand?
        var onStateChange: (TorExplorerWebViewState) -> Void
        var onLoadError: (String) -> Void
        var onExternalLinkBlocked: (URL) -> Void

        private var observations: [NSKeyValueObservation] = []

        init(
            endpointMode: TorExplorerEndpointMode,
            initialURL: URL,
            onStateChange: @escaping (TorExplorerWebViewState) -> Void,
            onLoadError: @escaping (String) -> Void,
            onExternalLinkBlocked: @escaping (URL) -> Void
        ) {
            self.endpointMode = endpointMode
            self.initialURL = initialURL
            self.onStateChange = onStateChange
            self.onLoadError = onLoadError
            self.onExternalLinkBlocked = onExternalLinkBlocked
        }

        func attachObservers(to webView: WKWebView) {
            detachObservers()
            let publish: @Sendable (WKWebView) -> Void = { [weak self] wv in
                Task { @MainActor [weak self, weak wv] in
                    guard let self, let wv else { return }
                    self.publishState(from: wv, didCommitMainNavigation: false)
                }
            }

            observations = [
                webView.observe(\.canGoBack, options: [.new]) { wv, _ in publish(wv) },
                webView.observe(\.canGoForward, options: [.new]) { wv, _ in publish(wv) },
                webView.observe(\.isLoading, options: [.new]) { wv, _ in publish(wv) },
                webView.observe(\.estimatedProgress, options: [.new]) { wv, _ in publish(wv) },
                webView.observe(\.url, options: [.new]) { wv, _ in publish(wv) },
            ]
        }

        func detachObservers() {
            for observation in observations {
                observation.invalidate()
            }
            observations.removeAll()
        }

        private func publishState(from webView: WKWebView, didCommitMainNavigation: Bool) {
            let safeURL: URL?
            if let current = webView.url,
               TorExplorerNavigationPolicy.evaluateNavigation(
                   url: current,
                   mode: endpointMode,
                   isMainFrame: true
               ) == .allow
            {
                safeURL = current
            } else {
                safeURL = nil
            }
            onStateChange(
                TorExplorerWebViewState(
                    canGoBack: webView.canGoBack,
                    canGoForward: webView.canGoForward,
                    isLoading: webView.isLoading,
                    estimatedProgress: webView.estimatedProgress,
                    currentURL: safeURL,
                    didCommitMainNavigation: didCommitMainNavigation
                )
            )
        }

        // MARK: WKNavigationDelegate

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            preferences: WKWebpagePreferences,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
        ) {
            guard hasConfiguredProxy,
                  !webView.configuration.websiteDataStore.proxyConfigurations.isEmpty
            else {
                decisionHandler(.cancel, preferences)
                return
            }
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            let decision = TorExplorerNavigationPolicy.evaluateNavigation(
                url: navigationAction.request.url,
                mode: endpointMode,
                isMainFrame: isMainFrame
            )
            switch decision {
            case .allow:
                preferences.allowsContentJavaScript = true
                preferences.isLockdownModeEnabled = TorExplorerWebView.enableLockdownMode
                if #available(iOS 18.2, macOS 15.2, *) {
                    preferences.preferredHTTPSNavigationPolicy = endpointMode.allowsHTTP
                        ? .keepAsRequested
                        : .errorOnFailure
                }
                decisionHandler(.allow, preferences)
            case .blockExternal(let externalURL):
                if let externalURL {
                    onExternalLinkBlocked(externalURL)
                }
                decisionHandler(.cancel, preferences)
            case .blockDisallowed:
                decisionHandler(.cancel, preferences)
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
        ) {
            // Block all file downloads; only allow inline displayable content.
            decisionHandler(navigationResponse.canShowMIMEType ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            publishState(from: webView, didCommitMainNavigation: true)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            publishState(from: webView, didCommitMainNavigation: false)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleNavigationError(error, in: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleNavigationError(error, in: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            publishState(from: webView, didCommitMainNavigation: false)
            onLoadError(
                "The page process was closed by the system to free memory. Tap Retry to reload mempool.space over Tor."
            )
        }

        private func handleNavigationError(_ error: Error, in webView: WKWebView) {
            let nsError = error as NSError
            // Ignore expected cancellations (user reload/stop or policy-blocked external links).
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
                return
            }
            publishState(from: webView, didCommitMainNavigation: false)
            onLoadError(Self.friendlyErrorMessage(for: nsError, mode: endpointMode))
        }

        private static func friendlyErrorMessage(for error: NSError, mode: TorExplorerEndpointMode) -> String {
            let detail = SecretRedactor.redact(error.localizedDescription)
            if error.domain == NSURLErrorDomain {
                switch error.code {
                case NSURLErrorTimedOut:
                    return mode == .onion
                        ? "The .onion hidden service took too long to respond over Tor. You can retry or switch to mempool.space over Tor."
                        : "mempool.space took too long to respond over Tor. You can retry or switch to the .onion route."
                case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet:
                    return "The Tor circuit couldn't reach \(mode.allowedHost). Check your network or try the alternate Tor route."
                default:
                    break
                }
            }
            return "Tor couldn't finish loading this page (\(detail))."
        }

        // MARK: WKUIDelegate

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard hasConfiguredProxy,
                  !webView.configuration.websiteDataStore.proxyConfigurations.isEmpty
            else {
                return nil
            }
            let decision = TorExplorerNavigationPolicy.evaluateNavigation(
                url: navigationAction.request.url,
                mode: endpointMode,
                isMainFrame: true
            )
            switch decision {
            case .allow:
                webView.load(navigationAction.request)
            case .blockExternal(let externalURL):
                if let externalURL {
                    onExternalLinkBlocked(externalURL)
                }
            case .blockDisallowed:
                break
            }
            return nil
        }

        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
        ) {
            decisionHandler(.deny)
        }

        #if os(iOS)
        func webView(
            _ webView: WKWebView,
            contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
            completionHandler: @escaping @MainActor (UIContextMenuConfiguration?) -> Void
        ) {
            // Returning nil disables iOS Link Presentation peek previews, which can otherwise
            // issue auxiliary clearnet metadata requests outside WKWebsiteDataStore proxies.
            completionHandler(nil)
        }
        #endif
    }
}

#if os(iOS)
extension TorExplorerWebView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator(
            endpointMode: endpointMode,
            initialURL: initialURL,
            onStateChange: onStateChange,
            onLoadError: onLoadError,
            onExternalLinkBlocked: onExternalLinkBlocked
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let (webView, proxyConfigured) = Self.buildHardenedWebView(
            proxyEndpoint: proxyEndpoint,
            mode: endpointMode,
            coordinator: context.coordinator
        )
        Self.startInitialLoadIfProxyConfigured(
            initialURL,
            in: webView,
            proxyConfigured: proxyConfigured,
            coordinator: context.coordinator
        )
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onStateChange = onStateChange
        context.coordinator.onLoadError = onLoadError
        context.coordinator.onExternalLinkBlocked = onExternalLinkBlocked
        Self.applyCommand(command, to: webView, coordinator: context.coordinator) {
            command = nil
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        teardownWebView(webView, coordinator: coordinator)
    }
}
#elseif os(macOS)
extension TorExplorerWebView: NSViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator(
            endpointMode: endpointMode,
            initialURL: initialURL,
            onStateChange: onStateChange,
            onLoadError: onLoadError,
            onExternalLinkBlocked: onExternalLinkBlocked
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let (webView, proxyConfigured) = Self.buildHardenedWebView(
            proxyEndpoint: proxyEndpoint,
            mode: endpointMode,
            coordinator: context.coordinator
        )
        Self.startInitialLoadIfProxyConfigured(
            initialURL,
            in: webView,
            proxyConfigured: proxyConfigured,
            coordinator: context.coordinator
        )
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onStateChange = onStateChange
        context.coordinator.onLoadError = onLoadError
        context.coordinator.onExternalLinkBlocked = onExternalLinkBlocked
        Self.applyCommand(command, to: webView, coordinator: context.coordinator) {
            command = nil
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        teardownWebView(webView, coordinator: coordinator)
    }
}
#endif

/// Dedicated subview observing `TorDaemonStateObserver` so live `0% -> 100%` Tor bootstrap
/// progress ticks re-render only this connecting placeholder without invalidating the entire app.
private struct TorExplorerConnectingPlaceholderView: View {
    @ObservedObject var torDaemonObserver: TorDaemonStateObserver
    let torConnectFailedMessage: String?
    let network: AppNetwork
    let hasClearnetFallback: Bool
    let onRetryTor: () -> Void
    let onOpenOutsideTor: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var isTorDaemonFailed: Bool {
        if case .failed = torDaemonObserver.state {
            return true
        }
        return false
    }

    private var statusDetail: String {
        if let torConnectFailedMessage {
            return torConnectFailedMessage
        }
        switch torDaemonObserver.state {
        case .idle:
            return "Starting Breaker's built-in Tor connection so mempool.space never sees your IP address."
        case .starting(let progress, let summary):
            let cleanSummary = SecretRedactor.redact(summary)
            if progress > 0 {
                return "\(cleanSummary) (\(progress)%)"
            }
            return cleanSummary
        case .ready:
            return "Establishing private route\u{2026}"
        case .failed(let detail):
            return SecretRedactor.redact(detail)
        }
    }

    var body: some View {
        let hasFailure = (torConnectFailedMessage != nil) || isTorDaemonFailed

        ScrollView {
            VStack(spacing: 18) {
                if hasFailure {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .accessibilityHidden(true)
                } else {
                    ProgressView()
                        .controlSize(.large)
                        .tint(WalletTheme.tintColor(for: network))
                }

                VStack(spacing: 6) {
                    Text(hasFailure ? "Tor isn't ready yet" : "Connecting to Tor\u{2026}")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)

                    Text(statusDetail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }

                VStack(spacing: 10) {
                    if hasFailure {
                        Button {
                            onRetryTor()
                        } label: {
                            Label("Retry Tor Connection", systemImage: "arrow.clockwise")
                                .frame(minWidth: 200)
                        }
                        .buttonStyle(WalletPrimaryButtonStyle(height: 46, fullWidth: false, accent: WalletTheme.accentColor(for: network)))
                    }

                    if hasClearnetFallback {
                        Button {
                            onOpenOutsideTor()
                        } label: {
                            Label("Open in Safari (Outside Tor)", systemImage: "safari")
                                .frame(minWidth: 200)
                        }
                        .buttonStyle(WalletSecondaryButtonStyle(height: 46, fullWidth: false))
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WalletTheme.canvasBackground)
    }
}
