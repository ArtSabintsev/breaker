import SwiftUI
import WalletCore

/// Shows account extended public keys (network-aware xpub/ypub/zpub or tpub/upub/vpub)
/// or single watch address so another wallet can track balances and transactions.
/// Never displays recovery phrases or private keys.
struct WatchOnlyKeysView: View {
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager

    @State private var viewport: WalletViewport = .compact
    @State private var export: WatchOnlyExport?
    @State private var errorMessage: String?
    @State private var isLoading = false
    @State private var requiresUnlock = false

    private struct KeyDisplayItem: Identifiable {
        let id: String
        let title: String
        let value: String
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var exportTaskID: String {
        "\(walletStore.activeWalletID?.uuidString ?? "")|\(walletStore.serverConfig.network.rawValue)|\(walletStore.activeWalletKind.rawValue)"
    }

    private var navigationTitleText: String {
        walletStore.isWatchOnlyWallet ? "Extended Public Key" : "Watch-Only Keys"
    }

    var body: some View {
        let useTwoColumns = viewport.isWide

        ScrollView {
            VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                if let errorMessage {
                    InfoCallout(style: .danger, message: errorMessage)
                }

                if let export {
                    VStack(alignment: .leading, spacing: 18) {
                        if export.isImportedKey {
                            importedKeyCard(export)
                        } else {
                            let items = keyDisplayItems(for: export)
                            if useTwoColumns && items.count == 2 {
                                HStack(alignment: .top, spacing: 18) {
                                    keyCard(
                                        title: items[0].title,
                                        value: items[0].value,
                                        copyKind: .sensitive
                                    )
                                    keyCard(
                                        title: items[1].title,
                                        value: items[1].value,
                                        copyKind: .sensitive
                                    )
                                }
                            } else {
                                ForEach(items) { item in
                                    keyCard(
                                        title: item.title,
                                        value: item.value,
                                        copyKind: .sensitive
                                    )
                                }
                            }

                            metadataCard(for: export)
                        }
                    }
                    .privacySensitive()
                    .sensitiveContentGuard(secretLabel: "watch-only keys")
                } else if requiresUnlock {
                    unlockPromptCard
                } else if isLoading || errorMessage == nil {
                    ProgressView("Loading watch-only keys\u{2026}")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                }
            }
            .padding(viewport.screenPadding)
            .padding(.bottom, viewport.isCompact ? 36 : 12)
            .frame(maxWidth: useTwoColumns ? 960 : 600)
            .frame(maxWidth: .infinity)
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .measureViewport($viewport)
        .navigationTitle(navigationTitleText)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: exportTaskID) {
            export = nil
            errorMessage = nil
            requiresUnlock = false
            await loadExport()
        }
        .hideSecretsWhenLeaving {
            if export != nil {
                export = nil
            }
            if walletStore.requiresAuthenticationForWatchOnlyExport {
                requiresUnlock = true
            }
        }
        .onChange(of: appLockManager.shouldHideSensitiveContent) { wasHidden, isHidden in
            if wasHidden,
               !isHidden,
               export == nil,
               !requiresUnlock,
               !isLoading,
               errorMessage == nil,
               !walletStore.requiresAuthenticationForWatchOnlyExport {
                Task { await loadExport() }
            }
        }
    }

    private func keyDisplayItems(for export: WatchOnlyExport) -> [KeyDisplayItem] {
        let isTest = export.network.isTestNetwork
        var items: [KeyDisplayItem] = []

        if let xpub = export.xpub {
            let prefix = isTest ? "tpub" : "xpub"
            items.append(
                KeyDisplayItem(
                    id: prefix,
                    title: "Account \(prefix.uppercased())",
                    value: xpub
                )
            )
        }

        if let ypub = export.ypub {
            let prefix = isTest ? "upub" : "ypub"
            items.append(
                KeyDisplayItem(
                    id: prefix,
                    title: "Account \(prefix.uppercased())",
                    value: ypub
                )
            )
        }

        if let zpub = export.zpub {
            let prefix = isTest ? "vpub" : "zpub"
            items.append(
                KeyDisplayItem(
                    id: prefix,
                    title: "Account \(prefix.uppercased())",
                    value: zpub
                )
            )
        }

        if let publicDescriptor = export.publicDescriptor, !publicDescriptor.isEmpty {
            items.append(
                KeyDisplayItem(
                    id: "descriptor",
                    title: "Public Descriptor (\(export.scriptType.bipLabel))",
                    value: publicDescriptor
                )
            )
        }

        return items
    }

    private func metadataCard(for export: WatchOnlyExport) -> some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 10) {
                SettingsDetailRow(
                    label: "Script type",
                    value: export.scriptType.displayName
                )

                if let path = export.derivationPath {
                    Divider().opacity(0.45)
                    SettingsDetailRow(
                        label: "Derivation path",
                        value: path,
                        monospaced: true
                    )
                }

                if export.network.isTestNetwork {
                    Divider().opacity(0.45)
                    SettingsDetailRow(
                        label: "Network",
                        value: export.network.displayName
                    )
                }
            }
        }
    }

    private var unlockPromptCard: some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(spacing: 14) {
                SettingsIconBadge(
                    icon: appLockManager.isBiometryAvailable
                        ? appLockManager.biometrySystemImage
                        : "lock.fill",
                    color: activeAccent
                )

                Text("Authentication required")
                    .font(.headline)
                    .foregroundStyle(.primary)

                Button {
                    Task { await loadExport() }
                } label: {
                    Label("Unlock Public Keys", systemImage: appLockManager.isBiometryAvailable ? appLockManager.biometrySystemImage : "lock.open.fill")
                }
                .buttonStyle(WalletPrimaryButtonStyle(height: 46, fullWidth: false, accent: activeAccent))
                .disabled(isLoading || appLockManager.isAuthenticating)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
    }

    private func importedKeyCard(_ export: WatchOnlyExport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            InfoCallout(
                style: .warning,
                message: "Single-key wallets have no extended public key."
            )
            if let address = export.singleAddress {
                keyCard(
                    title: "Watch address",
                    value: address,
                    copyKind: .address
                )
            }
        }
    }

    private func keyCard(
        title: String,
        value: String,
        copyKind: CopyFeedbackButton.CopyKind
    ) -> some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 14) {
                WalletSectionLabel(title)

                // Security invariant: disable NSCache for extended public keys so xpub/ypub/zpub
                // strings and rendered bitmaps are never retained in process-wide memory caches.
                QRCodeView(
                    payload: value,
                    cornerRadius: WalletTheme.insetCornerRadius,
                    cacheable: false
                )
                .equatable()
                .frame(width: 204, height: 204)
                .frame(maxWidth: .infinity)
                .accessibilityLabel("QR code of \(title)")

                if copyKind == .address {
                    WalletAddressWell(
                        address: value,
                        centered: false,
                        fontSize: 18,
                        accentColor: activeAccent,
                        accessibilityPrefix: title,
                        padding: 14
                    )
                    .privacySensitive()
                } else {
                    WalletAddressWell(padding: 14) {
                        Text(AddressValidator.chunkedForDisplay(value))
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .privacySensitive()
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(
                                WalletAccessibility.spelledOutIdentifier(prefix: title, identifier: value)
                            )
                    }
                }

                CopyFeedbackButton(
                    title: "Copy",
                    copiedTitle: "Copied \u{00B7} clears in 60s",
                    value: value,
                    copyKind: copyKind,
                    style: .primary(height: 48),
                    accent: activeAccent
                )
                .accessibilityLabel("Copy \(title)")
            }
        }
    }

    private func loadExport() async {
        guard !isLoading else { return }
        let expectedTaskID = exportTaskID
        errorMessage = nil
        requiresUnlock = false

        let authGeneration: UInt64?
        if walletStore.requiresAuthenticationForWatchOnlyExport && appLockManager.canEvaluateDeviceOwnerAuthenticationLive() {
            switch await appLockManager.authenticateAction(
                reason: "Authenticate to view watch-only public keys"
            ) {
            case .succeeded:
                authGeneration = appLockManager.lockGeneration
            case .cancelled:
                guard !Task.isCancelled, expectedTaskID == exportTaskID else { return }
                requiresUnlock = true
                return
            case .failed(let message):
                guard !Task.isCancelled, expectedTaskID == exportTaskID else { return }
                errorMessage = message
                requiresUnlock = true
                return
            }
        } else {
            authGeneration = nil
        }

        guard !Task.isCancelled, expectedTaskID == exportTaskID else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            let result = try await walletStore.exportWatchOnlyKeysAsync()
            guard !Task.isCancelled, expectedTaskID == exportTaskID else { return }
            if let authGeneration {
                guard appLockManager.isAuthorizationStillValid(for: authGeneration) else {
                    requiresUnlock = true
                    return
                }
            } else if appLockManager.shouldHideSensitiveContent {
                if walletStore.requiresAuthenticationForWatchOnlyExport {
                    requiresUnlock = true
                }
                return
            }
            export = result
        } catch {
            guard !Task.isCancelled, expectedTaskID == exportTaskID else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }
}
