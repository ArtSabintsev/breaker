import SwiftUI
import WalletCore

/// Imports a single compressed WIF private key for the active network.
struct ImportWIFView: View {
    let onContinue: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var compactInputFontSize: CGFloat = 17
    @ScaledMetric(relativeTo: .body) private var regularInputFontSize: CGFloat = 15.5
    @State private var viewport: WalletViewport = .compact
    @State private var wifInput: String = ""
    @State private var showWIF = false
    @State private var validationError: String?
    @State private var pastedClipboardNotice = false
    @State private var showQRScanner = false
    @FocusState private var isInputFocused: Bool

    private let stepTitles = ["Private Key", "Confirm"]

    private var activeNetwork: AppNetwork {
        walletStore.serverConfig.network
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: activeNetwork)
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(spacing: viewport.sectionSpacing) {
                WalletCard(padding: viewport.isCompact ? 18 : 28) {
                    VStack(alignment: .leading, spacing: viewport.isCompact ? 18 : 20) {
                        WizardStepBar(steps: stepTitles, currentIndex: 0, accent: activeAccent)
                        Divider().opacity(0.5)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Import private key (WIF)")
                                .font(.title2.weight(.bold))
                            Text("Imports compressed WIF keys as Native SegWit (\(activeNetwork.isTestNetwork ? "tb1q\u{2026}" : "bc1q\u{2026}")) addresses only.")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            WalletSectionLabel("Private Key (\(activeNetwork.wifPrefixHint))")

                            WalletInputContainer(
                                isFocused: isInputFocused,
                                hasError: validationError != nil,
                                minHeight: viewport.isCompact ? 50 : 46,
                                horizontalPadding: 12,
                                verticalPadding: 0,
                                accentColor: activeAccent
                            ) {
                                HStack(spacing: 10) {
                                    Group {
                                        if showWIF {
                                            TextField(activeNetwork.wifPrefixHint, text: $wifInput)
                                                .focused($isInputFocused)
                                        } else {
                                            SecureField(activeNetwork.wifPrefixHint, text: $wifInput)
                                                #if os(iOS)
                                                .textContentType(.oneTimeCode)
                                                #endif
                                                .focused($isInputFocused)
                                        }
                                    }
                                    .textFieldStyle(.plain)
                                    .font(.system(size: min(viewport.isCompact ? compactInputFontSize : regularInputFontSize, 26), design: .monospaced))
                                    .autocorrectionDisabled(true)
                                    .submitLabel(.done)
                                    .onSubmit {
                                        isInputFocused = false
                                        WalletKeyboard.dismiss()
                                    }
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    .keyboardType(.asciiCapable)
                                    #endif
                                    .privacySensitive()
                                    .accessibilityLabel("Private key")

                                    Button {
                                        let wasFocused = isInputFocused
                                        showWIF.toggle()
                                        if wasFocused {
                                            Task { @MainActor in
                                                isInputFocused = true
                                            }
                                        }
                                    } label: {
                                        Image(systemName: showWIF ? "eye.slash" : "eye")
                                            .foregroundStyle(.secondary)
                                            #if os(iOS)
                                            .frame(minWidth: 44, minHeight: 44)
                                            #endif
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(showWIF ? "Hide private key" : "Show private key")
                                }
                            }
                            .id("wif-input")
                            .contentShape(Rectangle())
                            .onTapGesture {
                                isInputFocused = true
                            }

                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    PasteButton(payloadType: String.self) { strings in
                                        Task { @MainActor in
                                            handlePastedStrings(strings)
                                        }
                                    }
                                    .buttonBorderShape(.capsule)
                                    .labelStyle(.titleAndIcon)
                                    .controlSize(viewport.isCompact ? .regular : .small)
                                    .tint(WalletTheme.pasteButtonTint)
                                    .foregroundStyle(.white)
                                    .accessibilityLabel("Paste private key")

                                    Button {
                                        isInputFocused = false
                                        WalletKeyboard.dismiss()
                                        showQRScanner = true
                                    } label: {
                                        Label("Scan QR", systemImage: "qrcode.viewfinder")
                                    }
                                    .buttonStyle(WalletGhostButtonStyle())

                                    if !wifInput.isEmpty {
                                        Spacer(minLength: 4)
                                        Button {
                                            wifInput = ""
                                            validationError = nil
                                            pastedClipboardNotice = false
                                        } label: {
                                            Label("Clear", systemImage: "xmark.circle")
                                        }
                                        .buttonStyle(WalletGhostButtonStyle())
                                    }
                                }

                                VStack(alignment: .leading, spacing: 8) {
                                    PasteButton(payloadType: String.self) { strings in
                                        Task { @MainActor in
                                            handlePastedStrings(strings)
                                        }
                                    }
                                    .buttonBorderShape(.capsule)
                                    .labelStyle(.titleAndIcon)
                                    .controlSize(viewport.isCompact ? .regular : .small)
                                    .tint(WalletTheme.pasteButtonTint)
                                    .foregroundStyle(.white)
                                    .accessibilityLabel("Paste private key")

                                    HStack(spacing: 8) {
                                        Button {
                                            isInputFocused = false
                                            WalletKeyboard.dismiss()
                                            showQRScanner = true
                                        } label: {
                                            Label("Scan QR", systemImage: "qrcode.viewfinder")
                                        }
                                        .buttonStyle(WalletGhostButtonStyle())

                                        if !wifInput.isEmpty {
                                            Button {
                                                wifInput = ""
                                                validationError = nil
                                                pastedClipboardNotice = false
                                            } label: {
                                                Label("Clear", systemImage: "xmark.circle")
                                            }
                                            .buttonStyle(WalletGhostButtonStyle())
                                        }
                                    }
                                }
                            }

                            if pastedClipboardNotice {
                                Label("Pasted and cleared clipboard.", systemImage: "checkmark.shield")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let validationError {
                            InfoCallout(style: .danger, message: validationError)
                        }

                        if viewport.isCompact {
                            Button {
                                validateAndContinue()
                            } label: {
                                HStack(spacing: 6) {
                                    Text("Continue")
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 15, weight: .semibold))
                                }
                            }
                            .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                            .disabled(wifInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        } else {
                            HStack {
                                Spacer()
                                Button {
                                    validateAndContinue()
                                } label: {
                                    HStack(spacing: 6) {
                                        Text("Continue")
                                        Image(systemName: "arrow.right")
                                            .font(.system(size: 14, weight: .semibold))
                                    }
                                }
                                .buttonStyle(WalletPrimaryButtonStyle(fullWidth: false, accent: activeAccent))
                                .frame(minWidth: 160)
                                .disabled(wifInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }
                }
            }
            .padding(viewport.screenPadding)
            .frame(maxWidth: WalletContentWidth.standard)
            .frame(maxWidth: .infinity)
            .sensitiveContentGuard(secretLabel: "private key")
            }
            .onChange(of: isInputFocused) { _, focused in
                guard focused else { return }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        scrollProxy.scrollTo("wif-input", anchor: .center)
                    }
                }
            }
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .measureViewport($viewport)
        .keyboardDismissible {
            isInputFocused = false
        }
        .navigationTitle("Import Private Key")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: $showQRScanner) {
            QRScannerSheet(
                title: "Scan Private Key",
                subtitle: "\(activeNetwork.displayName) WIF (\(activeNetwork.wifPrefixHint))"
            ) { scanned in
                validationError = nil
                pastedClipboardNotice = false
                wifInput = scanned.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .onChange(of: walletStore.hasWallet) { _, hasWallet in
            if hasWallet {
                clearSecrets()
            }
        }
        .onChange(of: walletStore.activeWalletID) { _, _ in
            // Ensures secrets are scrubbed when adding a 2nd+ wallet via AddWalletSheet
            // (where `walletStore.hasWallet` is already `true`).
            clearSecrets()
        }
        .hideSecretsWhenLeaving {
            showWIF = false
        }
        .onDisappear {
            isInputFocused = false
            showWIF = false
            if walletStore.pendingConfirmation == nil {
                clearSecrets()
            }
        }
    }

    private func clearSecrets() {
        wifInput = ""
        showWIF = false
        pastedClipboardNotice = false
    }

    private func handlePastedStrings(_ strings: [String]) {
        validationError = nil
        let trimmed = (strings.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            validationError = "Clipboard is empty."
            return
        }
        wifInput = trimmed
        ClipboardManager.shared.clearAfterPaste()
        pastedClipboardNotice = true
    }

    private func validateAndContinue() {
        isInputFocused = false
        WalletKeyboard.dismiss()
        validationError = nil
        do {
            let validated = try WIFKey.validate(wifInput, for: activeNetwork)
            let firstAddress = try walletStore.previewFirstAddress(wif: validated)
            try walletStore.stagePendingWIFConfirmation(wif: validated, firstAddress: firstAddress)
            onContinue()
        } catch {
            validationError = UserFacingError.message(for: error)
        }
    }
}
