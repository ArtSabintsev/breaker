import SwiftUI
import WalletCore

enum OnboardingRoute: Hashable {
    case createSeed
    case importChooser
    case importSeed
    case importWatchOnly
    case importWIF
    case confirmAddress
}

struct OnboardingFlowView: View {
    var isAddingWallet: Bool = false
    var onCancel: (() -> Void)? = nil
    var onComplete: (() -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var path: [OnboardingRoute] = []

    private var activeNetwork: AppNetwork {
        walletStore.serverConfig.network
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if isAddingWallet {
                    addWalletChooser
                } else {
                    freshLaunchWelcome
                }
            }
            #if os(macOS)
            .frame(
                minWidth: isAddingWallet ? nil : 840,
                minHeight: isAddingWallet ? nil : 580
            )
            #endif
            .toolbar {
                if isAddingWallet, let onCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            walletStore.clearPendingConfirmation()
                            onCancel()
                        }
                        .keyboardShortcut(.cancelAction)
                    }
                }
            }
            .onChange(of: path) { _, newPath in
                if !newPath.contains(.confirmAddress) {
                    walletStore.clearPendingConfirmation()
                }
            }
            .onAppear {
                #if DEBUG
                if !isAddingWallet, ScreenshotLaunch.screen == "create", path.isEmpty {
                    path = [.createSeed]
                }
                #endif
            }
            .navigationDestination(for: OnboardingRoute.self) { route in
                switch route {
                case .createSeed:
                    CreateSeedView {
                        path.append(.confirmAddress)
                    }
                case .importChooser:
                    ImportMethodPickerView(
                        network: activeNetwork,
                        errorBanner: walletStore.errorBanner
                    ) { selectedRoute in
                        path.append(selectedRoute)
                    }
                case .importSeed:
                    ImportSeedView(
                        onContinue: {
                            path.append(.confirmAddress)
                        },
                        onMultiImportComplete: onComplete
                    )
                case .importWatchOnly:
                    ImportWatchOnlyView {
                        path.append(.confirmAddress)
                    }
                case .importWIF:
                    ImportWIFView {
                        path.append(.confirmAddress)
                    }
                case .confirmAddress:
                    ConfirmAddressView(
                        isAddingWallet: isAddingWallet,
                        onComplete: onComplete
                    )
                }
            }
        }
        .onDisappear {
            walletStore.clearPendingConfirmation()
        }
    }

    // MARK: - Add Wallet Unified Chooser (Skips Splash)

    private var addWalletChooser: some View {
        AddWalletChooserView(
            network: activeNetwork,
            errorBanner: walletStore.errorBanner
        ) { route in
            path.append(route)
        }
    }

    // MARK: - Fresh Launch Welcome

    private var freshLaunchWelcome: some View {
        GeometryReader { proxy in
            let isWide = proxy.size.width >= 680
            ZStack {
                atmosphericBackground(size: proxy.size)

                if isWide {
                    wideWelcome(availableHeight: proxy.size.height)
                } else {
                    compactWelcome(availableHeight: proxy.size.height)
                }
            }
        }
    }

    // MARK: - Atmospheric Obsidian Canvas

    private func atmosphericBackground(size: CGSize) -> some View {
        let baseRadius = max(size.width, size.height)
        let isDark = colorScheme == .dark
        return ZStack {
            WalletTheme.canvasBackground
                .ignoresSafeArea()

            RadialGradient(
                colors: [
                    WalletTheme.bitcoinAmber.opacity(isDark ? 0.14 : 0.06),
                    WalletTheme.bitcoinAmberDeep.opacity(isDark ? 0.04 : 0.02),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.68, y: 0.24),
                startRadius: 12,
                endRadius: max(320, baseRadius * 0.56)
            )
            .ignoresSafeArea()

            RadialGradient(
                colors: [
                    WalletTheme.oceanMist.opacity(isDark ? 0.10 : 0.045),
                    WalletTheme.oceanMist.opacity(isDark ? 0.03 : 0.015),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.24, y: 0.72),
                startRadius: 12,
                endRadius: max(280, baseRadius * 0.50)
            )
            .ignoresSafeArea()
        }
        .allowsHitTesting(false)
    }

    // MARK: - Wide Welcome (iPad Regular/Landscape & Mac)

    private func wideWelcome(availableHeight: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                Spacer(minLength: 28)

                VStack(spacing: 40) {
                    brandWordmark(height: 82)

                    HStack(spacing: 14) {
                        Button {
                            path.append(.createSeed)
                        } label: {
                            Text("Create New Wallet")
                        }
                        .buttonStyle(WalletPrimaryButtonStyle(height: 52))
                        .accessibilityHint("Generates a new recovery phrase on this device")

                        Button {
                            path.append(.importChooser)
                        } label: {
                            Text("Import Wallet")
                        }
                        .buttonStyle(WalletSecondaryButtonStyle(height: 52))
                        .accessibilityHint("Restores an existing wallet from recovery words, a private key, or an extended public key or descriptor")
                    }

                    if let banner = walletStore.errorBanner {
                        InfoCallout(style: .warning, message: banner)
                    }
                }
                .frame(maxWidth: WalletContentWidth.narrow)

                Spacer(minLength: 28)
            }
            .padding(.horizontal, 36)
            .frame(maxWidth: .infinity, minHeight: availableHeight)
        }
    }

    // MARK: - Compact Welcome (iPhone & Narrow iPad Split)

    @ViewBuilder
    private func compactWelcome(availableHeight: CGFloat) -> some View {
        let isShortScreen = availableHeight < 640
        if isShortScreen {
            ScrollView(.vertical, showsIndicators: false) {
                compactWelcomeContent(isShortScreen: true)
                    .frame(maxWidth: 440)
                    .frame(maxWidth: .infinity, minHeight: availableHeight)
            }
        } else {
            compactWelcomeContent(isShortScreen: false)
                .frame(maxWidth: 440)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func compactWelcomeContent(isShortScreen: Bool) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: isShortScreen ? 20 : 36)

            brandWordmark(height: isShortScreen ? 60 : 72)

            Spacer(minLength: isShortScreen ? 24 : 44)

            VStack(spacing: 14) {
                if let banner = walletStore.errorBanner {
                    InfoCallout(style: .warning, message: banner)
                        .padding(.bottom, 2)
                }

                VStack(spacing: 12) {
                    Button {
                        path.append(.createSeed)
                    } label: {
                        Text("Create New Wallet")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 54))
                    .accessibilityHint("Generates a new recovery phrase on this device")

                    Button {
                        path.append(.importChooser)
                    } label: {
                        Text("Import Wallet")
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: 54))
                    .accessibilityHint("Restores an existing wallet from recovery words, a private key, or an extended public key or descriptor")
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, isShortScreen ? 20 : 28)
    }

    private func brandWordmark(height: CGFloat) -> some View {
        BreakerWordmarkView(
            height: height,
            motion: .ambient,
            playEntranceSheen: false,
            showAura: true,
            showReflection: true
        )
    }
}

// MARK: - Unified Import Method Picker

private struct ImportMethodPickerView: View {
    let network: AppNetwork
    let errorBanner: String?
    let onSelect: (OnboardingRoute) -> Void

    @State private var viewport: WalletViewport = .compact

    private var activeAccent: Color {
        WalletTheme.accentColor(for: network)
    }

    private var sectionTitle: String {
        network.isTestNetwork ? "Import Method \u{00B7} \(network.displayName)" : "Import Method"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                if let errorBanner {
                    InfoCallout(style: .warning, message: errorBanner)
                }

                VStack(alignment: .leading, spacing: 8) {
                    WalletSectionLabel(sectionTitle)
                        .padding(.horizontal, 4)

                    ImportMethodsCard(
                        network: network,
                        accent: activeAccent,
                        onSelect: onSelect
                    )
                }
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
        .navigationTitle("Import Wallet")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

// MARK: - Unified Add Wallet Chooser

private struct AddWalletChooserView: View {
    let network: AppNetwork
    let errorBanner: String?
    let onSelect: (OnboardingRoute) -> Void

    @State private var viewport: WalletViewport = .compact

    private var activeAccent: Color {
        WalletTheme.accentColor(for: network)
    }

    private var createSectionTitle: String {
        network.isTestNetwork ? "Create \u{00B7} \(network.displayName)" : "Create"
    }

    private var importSectionTitle: String {
        network.isTestNetwork ? "Import \u{00B7} \(network.displayName)" : "Import"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                if let errorBanner {
                    InfoCallout(style: .warning, message: errorBanner)
                }

                VStack(alignment: .leading, spacing: 8) {
                    WalletSectionLabel(createSectionTitle)
                        .padding(.horizontal, 4)

                    WalletGroupedCard {
                        Button {
                            onSelect(.createSeed)
                        } label: {
                            WalletGroupedRow(
                                icon: "plus",
                                outlineColor: activeAccent,
                                title: "New Recovery Phrase",
                                titleLineLimit: nil,
                                subtitle: "12 or 24 words",
                                subtitleLineLimit: nil
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityHint("Creates a new Bitcoin wallet with a fresh recovery phrase")
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    WalletSectionLabel(importSectionTitle)
                        .padding(.horizontal, 4)

                    ImportMethodsCard(
                        network: network,
                        accent: activeAccent,
                        onSelect: onSelect
                    )
                }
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
        .navigationTitle("Add Wallet")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

// MARK: - Shared Import Methods Group & Width Measurement

private struct ImportMethodsCard: View {
    let network: AppNetwork
    let accent: Color
    let onSelect: (OnboardingRoute) -> Void

    private var watchOnlySubtitle: String {
        network.isTestNetwork
            ? "tpub, upub, vpub, or public descriptor"
            : "xpub, ypub, zpub, or public descriptor"
    }

    var body: some View {
        WalletGroupedCard {
            VStack(spacing: 0) {
                Button {
                    onSelect(.importSeed)
                } label: {
                    WalletGroupedRow(
                        icon: "doc.text.fill",
                        outlineColor: accent,
                        title: "Recovery Phrase",
                        titleLineLimit: nil,
                        subtitle: "12–24 words",
                        subtitleLineLimit: nil
                    )
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Import a 12 to 24 word BIP39 recovery phrase")

                WalletRowDivider()

                Button {
                    onSelect(.importWIF)
                } label: {
                    WalletGroupedRow(
                        icon: "key.fill",
                        outlineColor: accent,
                        title: "Single Private Key",
                        titleLineLimit: nil,
                        subtitle: "Compressed WIF",
                        subtitleLineLimit: nil
                    )
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Import a single compressed WIF private key")

                WalletRowDivider()

                Button {
                    onSelect(.importWatchOnly)
                } label: {
                    WalletGroupedRow(
                        icon: "eye.fill",
                        outlineColor: accent,
                        title: "Watch-Only Wallet",
                        titleLineLimit: nil,
                        subtitle: watchOnlySubtitle,
                        subtitleLineLimit: nil
                    )
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Import an extended public key or public descriptor to track balances without spending")
            }
        }
    }
}

/// Shared 8pt-bucketed width observer used by `CreateSeedView` and `ImportSeedView`
/// to size responsive word grids without introducing a root `GeometryReader`.
struct OnboardingWidthMeasureModifier: ViewModifier {
    @Binding var measuredWidth: CGFloat

    nonisolated private static func bucketedWidth(_ raw: CGFloat) -> CGFloat {
        guard raw > 0 else { return 390 }
        return (raw / 8).rounded() * 8
    }

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onGeometryChange(for: CGFloat.self) { proxy in
                Self.bucketedWidth(proxy.size.width)
            } action: { next in
                if measuredWidth != next {
                    measuredWidth = next
                }
            }
        } else {
            content.background {
                GeometryReader { proxy in
                    Color.clear.task(id: Self.bucketedWidth(proxy.size.width)) {
                        let next = Self.bucketedWidth(proxy.size.width)
                        if measuredWidth != next {
                            measuredWidth = next
                        }
                    }
                }
            }
        }
    }
}
