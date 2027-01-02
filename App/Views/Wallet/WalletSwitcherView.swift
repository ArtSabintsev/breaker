import SwiftUI
import WalletCore

/// Lists all Bitcoin wallets stored on this device (recovery phrase, single private key,
/// and watch-only) so the user can switch the active wallet, rename any wallet, or add another.
struct WalletSwitcherView: View {
    var presentedInSheet: Bool = false
    var onOpenTravelLock: (() -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.dismiss) private var dismiss

    @State private var viewport: WalletViewport = .compact
    @State private var showAddWalletSheet = false
    @State private var shouldDismissAfterAddWallet = false
    @State private var renamingWallet: WalletProfile?
    @State private var renameDraft: String = ""
    @State private var switchingTargetID: UUID?
    @State private var notification: WalletNotification?

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var isBusy: Bool {
        walletStore.isSwitchingWallet
            || walletStore.isActivatingWallet
            || walletStore.isWipingWallet
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                WalletGroupedCard {
                    VStack(spacing: 0) {
                        ForEach(Array(walletStore.wallets.enumerated()), id: \.element.id) { idx, wallet in
                            walletRow(wallet)
                            if idx < walletStore.wallets.count - 1 {
                                WalletRowDivider()
                            }
                        }
                    }
                }

                Button {
                    showAddWalletSheet = true
                } label: {
                    Label("Add Wallet", systemImage: "plus")
                }
                .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                .disabled(isBusy || walletStore.isTravelLockActive)

                if walletStore.isTravelLockActive {
                    if presentedInSheet {
                        if let onOpenTravelLock {
                            Button(action: onOpenTravelLock) {
                                TravelLockNoticeCallout(
                                    tone: .subtle,
                                    message: "Adding new wallets is disabled while Travel Lock is active.",
                                    showsChevron: true
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Opens Travel Lock settings")
                        } else {
                            TravelLockNoticeCallout(
                                tone: .subtle,
                                message: "Adding new wallets is disabled while Travel Lock is active."
                            )
                        }
                    } else {
                        NavigationLink(value: SettingsView.SettingsDestination.travelLock) {
                            TravelLockNoticeCallout(
                                tone: .subtle,
                                message: "Adding new wallets is disabled while Travel Lock is active.",
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens Travel Lock settings")
                    }
                }
            }
            .padding(viewport.screenPadding)
            .padding(.bottom, viewport.isCompact ? 32 : 16)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .measureViewport($viewport)
        .navigationTitle("Wallets")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if presentedInSheet {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .sheet(isPresented: $showAddWalletSheet, onDismiss: {
            if shouldDismissAfterAddWallet {
                shouldDismissAfterAddWallet = false
                if presentedInSheet {
                    dismiss()
                }
            }
        }) {
            AddWalletSheet {
                shouldDismissAfterAddWallet = true
            }
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .alert(
            "Rename Wallet",
            isPresented: Binding(
                get: { renamingWallet != nil },
                set: { if !$0 { renamingWallet = nil } }
            )
        ) {
            TextField("Wallet name", text: $renameDraft)
            Button("Save") {
                if let wallet = renamingWallet {
                    let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if SecretRedactor.containsSecret(trimmed) {
                        ClipboardManager.shared.clearAfterPaste()
                        notification = .error("Cleared because that looked like a private key or recovery phrase.")
                    } else if !trimmed.isEmpty && trimmed != wallet.name {
                        walletStore.renameWallet(id: wallet.id, to: trimmed)
                        notification = .success("Renamed to \(WalletProfile.normalizedName(trimmed, fallback: wallet.name)).")
                    }
                }
                renamingWallet = nil
            }
            .disabled(
                renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || renameDraft.trimmingCharacters(in: .whitespacesAndNewlines) == renamingWallet?.name
            )
            Button("Cancel", role: .cancel) {
                renamingWallet = nil
            }
        }
        .walletNotification($notification)
        .onDisappear {
            renamingWallet = nil
            renameDraft = ""
            switchingTargetID = nil
            notification = nil
            WalletKeyboard.dismiss()
        }
    }

    private func walletRow(_ wallet: WalletProfile) -> some View {
        let isActive = wallet.id == walletStore.activeWallet?.id
        let isSwitchingToThis = switchingTargetID == wallet.id && walletStore.isSwitchingWallet
        let presentation = WalletKindPresentation(kind: wallet.kind, networkAccent: activeAccent)

        return HStack(spacing: 4) {
            Button {
                switchTo(wallet)
            } label: {
                WalletRowView(
                    profile: wallet,
                    networkAccent: activeAccent,
                    showKindPill: true,
                    includeKindDetail: false,
                    isActive: isActive,
                    isBusy: isSwitchingToThis,
                    showCheckmarkWhenActive: true,
                    showsHoverHighlight: false
                )
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(isActive ? "\(wallet.name), active wallet" : wallet.name)
            .accessibilityAddTraits(isActive ? .isSelected : [])

            Menu {
                if !isActive {
                    Button {
                        switchTo(wallet)
                    } label: {
                        Label("Switch to Wallet", systemImage: "checkmark.circle")
                    }
                }
                Button {
                    renameDraft = wallet.name
                    renamingWallet = wallet
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    #if os(macOS)
                    .frame(width: 34, height: 34)
                    #else
                    .frame(width: 44, height: 44)
                    #endif
                    .contentShape(Rectangle())
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .padding(.trailing, 10)
            #else
            .padding(.trailing, 6)
            #endif
            .accessibilityLabel("Options for \(wallet.name)")
        }
        .background(isActive ? presentation.tint.opacity(0.08) : Color.clear)
        .walletHoverHighlight()
        .contextMenu {
            if !isActive {
                Button {
                    switchTo(wallet)
                } label: {
                    Label("Switch to Wallet", systemImage: "checkmark.circle")
                }
            }
            Button {
                renameDraft = wallet.name
                renamingWallet = wallet
            } label: {
                Label("Rename", systemImage: "pencil")
            }
        }
    }

    private func switchTo(_ wallet: WalletProfile) {
        guard wallet.id != walletStore.activeWallet?.id, !isBusy else { return }
        switchingTargetID = wallet.id
        Task {
            await walletStore.switchWallet(to: wallet.id)
            switchingTargetID = nil
            if presentedInSheet && walletStore.activeWallet?.id == wallet.id {
                dismiss()
            }
        }
    }
}

/// Sheet wrapper presenting `WalletSwitcherView` with its own navigation bar.
struct WalletSwitcherSheet: View {
    var onOpenTravelLock: (() -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager

    var body: some View {
        NavigationStack {
            WalletSwitcherView(
                presentedInSheet: true,
                onOpenTravelLock: onOpenTravelLock
            )
        }
        .walletSheetSizing(.compact)
    }
}

/// Modal flow for creating or importing an additional Bitcoin wallet while keeping existing wallets intact.
struct AddWalletSheet: View {
    var onComplete: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        OnboardingFlowView(
            isAddingWallet: true,
            onCancel: { dismiss() },
            onComplete: {
                onComplete()
                dismiss()
            }
        )
        .walletSheetSizing(.wide)
    }
}
