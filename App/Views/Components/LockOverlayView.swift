import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Native App Lock Overlay

/// Full-screen lock overlay shown while `AppLockManager.isLocked` is true.
/// Never reads or loads wallet secrets, recovery words, balances, or addresses.
/// Auto-unlock is orchestrated centrally by `AppLockManager` on OS activation,
/// so mounting multiple overlays (root + sheets) or SwiftUI view rebuilds never
/// trigger duplicate or spontaneous Face ID prompts.
struct LockOverlayView: View {
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { proxy in
            let isCompactPhone = proxy.size.width < 520
            let isShortScreen = proxy.size.height < 680

            ZStack {
                BreakerPrivacyBackdrop(isCompact: isCompactPhone)

                if isCompactPhone {
                    compactPhoneLayout(availableHeight: proxy.size.height, isShortScreen: isShortScreen)
                } else {
                    cardLayout(availableHeight: proxy.size.height)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .accessibilityAddTraits(.isModal)
    }

    private func compactPhoneLayout(availableHeight: CGFloat, isShortScreen: Bool) -> some View {
        ScrollView {
            VStack(spacing: isShortScreen ? 14 : 22) {
                Spacer(minLength: isShortScreen ? 24 : 56)

                lockHeader(short: isShortScreen)
                errorSlot(maxWidth: 300)

                unlockButton(fullWidth: true)
                    .frame(maxWidth: 300)

                Spacer(minLength: isShortScreen ? 24 : 56)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, minHeight: availableHeight)
        }
    }

    private func cardLayout(availableHeight: CGFloat) -> some View {
        let compactHeight = availableHeight < 660
        return ScrollView {
            VStack {
                Spacer(minLength: compactHeight ? 12 : 28)

                WalletCard(padding: compactHeight ? 24 : 32) {
                    VStack(spacing: compactHeight ? 16 : 22) {
                        lockHeader(short: compactHeight)
                        errorSlot(maxWidth: 320)
                        unlockButton(fullWidth: true)
                            .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: 400)

                Spacer(minLength: compactHeight ? 12 : 28)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, minHeight: availableHeight)
        }
    }

    private func lockHeader(short: Bool) -> some View {
        BreakerWordmarkView(
            height: short ? 54 : 66,
            motion: .calm,
            playEntranceSheen: false,
            showAura: true
        )
        .padding(.vertical, short ? 8 : 12)
    }

    @ViewBuilder
    private func errorSlot(maxWidth: CGFloat) -> some View {
        if let message = appLockManager.lastUnlockError {
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                .multilineTextAlignment(.center)
                .frame(maxWidth: maxWidth)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
        } else {
            Text(" ")
                .font(.subheadline)
                .accessibilityHidden(true)
        }
    }

    private func unlockButton(fullWidth: Bool) -> some View {
        let isBusy = appLockManager.isAuthenticating || appLockManager.isUnlocking
        return Button {
            Task { _ = await appLockManager.unlock() }
        } label: {
            if isBusy {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(WalletTheme.activePillInk)
                    Text("Unlocking\u{2026}")
                }
            } else {
                Label(
                    appLockManager.isBiometryAvailable
                        ? "Unlock with \(appLockManager.biometryDisplayName)"
                        : "Unlock Wallet",
                    systemImage: appLockManager.isBiometryAvailable
                        ? appLockManager.biometrySystemImage
                        : "lock.open.fill"
                )
            }
        }
        .buttonStyle(WalletPrimaryButtonStyle(fullWidth: fullWidth))
        .keyboardShortcut(.defaultAction)
        .disabled(isBusy)
        .accessibilityLabel(
            isBusy
                ? "Unlocking wallet"
                : (appLockManager.isBiometryAvailable
                    ? "Unlock with \(appLockManager.biometryDisplayName)"
                    : "Unlock Wallet")
        )
    }
}
