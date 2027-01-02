import SwiftUI
import WalletCore

/// Final verification step before saving the wallet on this device.
struct ConfirmAddressView: View {
    var isAddingWallet: Bool = false
    var onComplete: (() -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var viewport: WalletViewport = .compact
    @State private var isActivating = false
    @State private var errorMessage: String?
    @State private var secretWarning: String?
    @State private var walletNameDraft = ""
    @FocusState private var isNameFieldFocused: Bool

    private var activeNetwork: AppNetwork {
        walletStore.serverConfig.network
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: activeNetwork)
    }

    private var pending: PendingWalletConfirmation? {
        walletStore.pendingConfirmation
    }

    private var defaultWalletName: String {
        WalletProfile.defaultName(
            existingNames: walletStore.wallets.map(\.name),
            kind: pending?.kind ?? .seed
        )
    }

    private var wizardSteps: [String] {
        guard let pending else { return ["Confirm"] }
        if pending.isNewWallet {
            return ["Setup", "Backup", "Verify", "Confirm"]
        }
        switch pending.kind {
        case .seed:
            return ["Words", "Confirm"]
        case .watchOnly:
            return ["Public Key", "Confirm"]
        case .singleKey:
            return ["Private Key", "Confirm"]
        }
    }

    private var wizardStepIndex: Int {
        max(0, wizardSteps.count - 1)
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(spacing: viewport.sectionSpacing) {
                    WalletCard(padding: viewport.isCompact ? 18 : 28) {
                        VStack(alignment: .leading, spacing: viewport.isCompact ? 18 : 22) {
                            WizardStepBar(steps: wizardSteps, currentIndex: wizardStepIndex, accent: activeAccent)
                            Divider().opacity(0.5)

                            if let secretWarning {
                                InfoCallout(
                                    style: .danger,
                                    title: "Private key cleared",
                                    message: secretWarning,
                                    systemImage: "hand.raised.fill"
                                )
                            }

                            if let pending {
                                VStack(alignment: .leading, spacing: viewport.isCompact ? 18 : 20) {
                                    confirmHero(pending)

                                    addressSection(pending.firstAddress)

                                    walletNameSection
                                        .id("confirm-wallet-name")

                                    if pending.isSingleKey {
                                        InfoCallout(
                                            style: .warning,
                                            title: "Single private key",
                                            message: "Back up this key separately. It controls only this address, and deleting Breaker permanently removes it from this device."
                                        )
                                    } else if !pending.isWatchOnly {
                                        InfoCallout(
                                            style: .info,
                                            title: "Device-only storage",
                                            message: "Keys stay on this device only and are never backed up to the cloud. Deleting Breaker permanently removes this wallet from this device."
                                        )
                                    }
                                }
                            } else {
                                InfoCallout(
                                    style: .warning,
                                    message: "Go back and try again. Nothing was saved."
                                )
                            }

                            if let errorMessage {
                                InfoCallout(style: .danger, message: errorMessage)
                            }

                            Button {
                                primaryAction()
                            } label: {
                                if isActivating {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(activeAccent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white)
                                } else {
                                    Text(isAddingWallet ? "Add Wallet" : "Open Wallet")
                                        .font(.headline.weight(.bold))
                                }
                            }
                            .buttonStyle(WalletPrimaryButtonStyle(height: viewport.isCompact ? 54 : 50, accent: activeAccent))
                            .disabled(isActivating || pending == nil)
                            .padding(.top, 2)
                            .accessibilityLabel(isActivating ? "Saving wallet" : (isAddingWallet ? "Add Wallet" : "Open Wallet"))
                        }
                    }
                }
                .padding(viewport.screenPadding)
                .frame(maxWidth: WalletContentWidth.standard)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: isNameFieldFocused) { _, focused in
                guard focused else { return }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        scrollProxy.scrollTo("confirm-wallet-name", anchor: .center)
                    }
                }
            }
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .measureViewport($viewport)
        .navigationTitle("Confirm Wallet")
        .navigationBarBackButtonHidden(isActivating)
        .interactiveDismissDisabled(isActivating)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .keyboardDismissible {
            isNameFieldFocused = false
        }
        .onAppear {
            if walletNameDraft.isEmpty {
                walletNameDraft = defaultWalletName
            }
            let needsFullScan = pending?.isNewWallet != true
            walletStore.prewarmSyncConnection(preferHighThroughput: needsFullScan)
        }
        .onChange(of: pending?.firstAddress) { _, _ in
            if walletNameDraft.isEmpty {
                walletNameDraft = defaultWalletName
            }
        }
    }

    // MARK: - Hero Header

    private func confirmHero(_ pending: PendingWalletConfirmation) -> some View {
        VStack(spacing: 12) {
            WalletKindIcon(
                kind: pending.kind,
                networkAccent: activeAccent,
                variant: .hero(size: 52),
                isActive: true
            )

            VStack(spacing: 6) {
                Text("Confirm wallet")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)

                Text("Verify your first receive address.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 420)
            }

            if pending.kind != .seed {
                WalletKindPill(
                    kind: pending.kind,
                    detail: pending.isWatchOnly ? pending.scriptType.shortName : nil,
                    networkAccent: activeAccent
                )
            } else {
                let showScriptBadge = pending.scriptType != .bip84NativeSegwit || pending.accountIndex > 0
                if showScriptBadge || pending.hasPassphrase {
                    VStack(spacing: 6) {
                        if showScriptBadge {
                            let path = pending.scriptType.accountDerivationPath(
                                for: activeNetwork,
                                account: pending.accountIndex
                            )
                            WalletStatusBadge(
                                "\(pending.scriptType.displayName) \u{00B7} \(path)",
                                tone: .custom(activeAccent),
                                size: .regular
                            )
                        }
                        if pending.hasPassphrase {
                            WalletStatusBadge(
                                "Passphrase enabled",
                                tone: .custom(activeAccent),
                                size: .compact,
                                systemImage: "lock.fill"
                            )
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 2)
    }

    // MARK: - Sections

    private var walletNameSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            WalletSectionLabel("Wallet Name")

            WalletInputContainer(
                isFocused: isNameFieldFocused,
                horizontalPadding: 14,
                verticalPadding: 12,
                accentColor: activeAccent
            ) {
                TextField(defaultWalletName, text: $walletNameDraft)
                    .font(.body.weight(.medium))
                    .textFieldStyle(.plain)
                    .submitLabel(.done)
                    .focused($isNameFieldFocused)
                    .onSubmit {
                        isNameFieldFocused = false
                        WalletKeyboard.dismiss()
                    }
                    .onChange(of: walletNameDraft) { _, newValue in
                        if SecretRedactor.containsSecret(newValue) {
                            walletNameDraft = defaultWalletName
                            ClipboardManager.shared.clearAfterPaste()
                            secretWarning = "Cleared because that looked like a private key or recovery phrase. Never paste secrets into a wallet name."
                        } else if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            secretWarning = nil
                        }
                    }
                    .accessibilityLabel("Wallet name")
            }
        }
    }

    private func addressSection(_ address: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                WalletSectionLabel("First Receive Address")
                Spacer(minLength: 8)
                CopyFeedbackButton(
                    title: "Copy",
                    copiedTitle: "Copied \u{00B7} clears in 60s",
                    value: address,
                    copyKind: .address,
                    style: .ghost
                )
                .padding(.trailing, -6)
            }

            WalletAddressWell(
                address: address,
                centered: false,
                fontSize: viewport.isCompact ? 18 : 20,
                accentColor: activeAccent,
                accessibilityPrefix: "First receive address",
                padding: 14
            )
        }
    }

    // MARK: - Activation

    private func primaryAction() {
        guard !isActivating else { return }
        isNameFieldFocused = false
        WalletKeyboard.dismiss()
        let trimmedName = walletNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if SecretRedactor.containsSecret(trimmedName) {
            walletNameDraft = defaultWalletName
            ClipboardManager.shared.clearAfterPaste()
            secretWarning = "Cleared because that looked like a private key or recovery phrase. Never paste secrets into a wallet name."
            return
        }

        isActivating = true
        errorMessage = nil
        Task {
            do {
                try await walletStore.confirmPendingWallet(
                    walletName: trimmedName.isEmpty ? nil : trimmedName
                )
                onComplete?()
            } catch {
                errorMessage = UserFacingError.message(for: error)
            }
            isActivating = false
        }
    }
}
