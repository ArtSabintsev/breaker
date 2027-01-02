import SwiftUI
import WalletCore

/// Imports a watch-only HD wallet from either an extended public key (`xpub`/`ypub`/`zpub` on Mainnet,
/// `tpub`/`upub`/`vpub` on test networks) or a standard single-sig public output descriptor
/// (`tr(...)`, `wpkh(...)`, `sh(wpkh(...))`, `pkh(...)`, including `<0;1>/*` multipath) with live
/// script detection and first-address preview.
struct ImportWatchOnlyView: View {
    let onContinue: () -> Void

    private enum EvaluationState: Equatable {
        case empty
        case validExtendedKey(
            validated: ExtendedPublicKey.Validated,
            firstAddress: String
        )
        case validDescriptor(
            validated: OutputDescriptorValidator.Validated,
            firstAddress: String
        )
        case invalid(String)
    }

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var compactInputFontSize: CGFloat = 15.5
    @ScaledMetric(relativeTo: .body) private var regularInputFontSize: CGFloat = 14.5
    @State private var viewport: WalletViewport = .compact
    @State private var keyInput = ""
    @State private var selectedScriptType: WatchOnlyScriptType = .bip84NativeSegwit
    @State private var evaluation: EvaluationState = .empty
    @State private var rejectedSecretError: String?
    @State private var submissionError: String?
    @State private var pastedClipboardNotice = false
    @State private var showQRScanner = false
    @FocusState private var isInputFocused: Bool

    private let stepTitles = ["Public Key", "Confirm"]
    /// Upper bound on accepted text before running secret detection or parsing (public descriptors
    /// with key origin + multipath + checksum are ~160–220 chars), preventing main-thread freezes.
    private static let maxInputLength = OutputDescriptorValidator.maximumLength

    private var activeNetwork: AppNetwork {
        walletStore.serverConfig.network
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: activeNetwork)
    }

    private var keyPlaceholder: String {
        activeNetwork.isTestNetwork
            ? "tpub\u{2026}, upub\u{2026}, vpub\u{2026}, or tr(\u{2026}) / wpkh(\u{2026})"
            : "xpub\u{2026}, ypub\u{2026}, zpub\u{2026}, or tr(\u{2026}) / wpkh(\u{2026})"
    }

    private var supportedKeyExamples: String {
        activeNetwork.isTestNetwork
            ? "tpub, upub, vpub, or public descriptor"
            : "xpub, ypub, zpub, or public descriptor"
    }

    private var hasValidPreview: Bool {
        switch evaluation {
        case .validExtendedKey, .validDescriptor:
            return true
        case .empty, .invalid:
            return false
        }
    }

    private var parseError: String? {
        if let rejectedSecretError {
            return rejectedSecretError
        }
        if case .invalid(let message) = evaluation {
            return message
        }
        return nil
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(spacing: viewport.sectionSpacing) {
                WalletCard(padding: viewport.isCompact ? 18 : 28) {
                    VStack(alignment: .leading, spacing: viewport.isCompact ? 18 : 20) {
                        WizardStepBar(steps: stepTitles, currentIndex: 0, accent: activeAccent)
                        Divider().opacity(0.5)

                        Text("Watch-only wallet")
                            .font(.title2.weight(.bold))

                        inputSection

                        switch evaluation {
                        case .validExtendedKey(let validated, let firstAddress):
                            if validated.parsed.requiresScriptTypeChoice {
                                scriptTypeSection(for: validated)
                            }
                            firstAddressPreviewSection(
                                config: validated.watchOnlyConfig(),
                                firstAddress: firstAddress
                            )
                        case .validDescriptor(let validated, let firstAddress):
                            descriptorDetectedSection(for: validated)
                            firstAddressPreviewSection(
                                config: validated.watchOnlyConfig(),
                                firstAddress: firstAddress
                            )
                        case .empty, .invalid:
                            if let parseError {
                                InfoCallout(style: .danger, message: parseError)
                            }
                        }

                        if let submissionError {
                            InfoCallout(style: .danger, message: submissionError)
                        }

                        continueButton
                    }
                }
            }
            .padding(viewport.screenPadding)
            .frame(maxWidth: WalletContentWidth.standard)
            .frame(maxWidth: .infinity)
            .sensitiveContentGuard(secretLabel: "watch-only keys")
            }
            .onChange(of: isInputFocused) { _, focused in
                guard focused else { return }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        scrollProxy.scrollTo("watch-only-key-input", anchor: .center)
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
        .navigationTitle("Watch-Only Wallet")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: $showQRScanner) {
            QRScannerSheet(
                title: "Scan Public Key or Descriptor",
                subtitle: supportedKeyExamples
            ) { scanned in
                applyImportedText(scanned, fromClipboard: false)
            }
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .onAppear {
            reevaluate()
        }
        .onChange(of: keyInput) { _, newValue in
            submissionError = nil
            if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rejectedSecretError = nil
            }
            reevaluate()
        }
        .onChange(of: selectedScriptType) { _, _ in
            submissionError = nil
            reevaluate()
        }
        .onChange(of: walletStore.serverConfig.network) { _, _ in
            submissionError = nil
            reevaluate()
        }
        .onChange(of: walletStore.hasWallet) { _, hasWallet in
            if hasWallet { clearInputState() }
        }
        .onChange(of: walletStore.activeWalletID) { _, _ in
            clearInputState()
        }
        .onDisappear {
            isInputFocused = false
            if walletStore.pendingConfirmation == nil {
                clearInputState()
            }
        }
    }

    // MARK: - Input Section

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            WalletSectionLabel("Extended Public Key or Public Descriptor")

            WalletInputContainer(
                isFocused: isInputFocused,
                hasError: parseError != nil,
                minHeight: viewport.isCompact ? 96 : 88,
                horizontalPadding: 12,
                verticalPadding: 10,
                accentColor: activeAccent
            ) {
                TextField(keyPlaceholder, text: $keyInput, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: min(viewport.isCompact ? compactInputFontSize : regularInputFontSize, 24), design: .monospaced))
                    .lineLimit(3...6)
                    .autocorrectionDisabled(true)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.asciiCapable)
                    #endif
                    .focused($isInputFocused)
                    .privacySensitive()
                    .accessibilityLabel("Extended public key or public output descriptor")
            }
            .id("watch-only-key-input")
            .contentShape(Rectangle())
            .onTapGesture {
                isInputFocused = true
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in
                            let joined = strings.joined(separator: " ")
                            applyImportedText(joined, fromClipboard: true)
                        }
                    }
                    .buttonBorderShape(.capsule)
                    .labelStyle(.titleAndIcon)
                    .controlSize(viewport.isCompact ? .regular : .small)
                    .tint(WalletTheme.pasteButtonTint)
                    .foregroundStyle(.white)
                    .accessibilityLabel("Paste extended public key or public output descriptor")

                    Button {
                        isInputFocused = false
                        WalletKeyboard.dismiss()
                        showQRScanner = true
                    } label: {
                        Label("Scan QR", systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(WalletGhostButtonStyle())

                    if !keyInput.isEmpty || rejectedSecretError != nil {
                        Spacer(minLength: 4)
                        Button {
                            clearInputState()
                        } label: {
                            Label("Clear", systemImage: "xmark.circle")
                        }
                        .buttonStyle(WalletGhostButtonStyle())
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in
                            let joined = strings.joined(separator: " ")
                            applyImportedText(joined, fromClipboard: true)
                        }
                    }
                    .buttonBorderShape(.capsule)
                    .labelStyle(.titleAndIcon)
                    .controlSize(viewport.isCompact ? .regular : .small)
                    .tint(WalletTheme.pasteButtonTint)
                    .foregroundStyle(.white)
                    .accessibilityLabel("Paste extended public key or public output descriptor")

                    HStack(spacing: 8) {
                        Button {
                            isInputFocused = false
                            WalletKeyboard.dismiss()
                            showQRScanner = true
                        } label: {
                            Label("Scan QR", systemImage: "qrcode.viewfinder")
                        }
                        .buttonStyle(WalletGhostButtonStyle())

                        if !keyInput.isEmpty || rejectedSecretError != nil {
                            Button {
                                clearInputState()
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
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Script Type Selection

    private func scriptTypeSection(for validated: ExtendedPublicKey.Validated) -> some View {
        let columns = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible(), spacing: 8)]
            : [
                GridItem(.flexible(), spacing: 8),
                GridItem(.flexible(), spacing: 8),
            ]

        return VStack(alignment: .leading, spacing: 8) {
            WalletSectionLabel("Address Type")

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(WatchOnlyScriptType.seedRecoveryProbeOrder) { scriptType in
                    let isSelected = selectedScriptType == scriptType
                    Button {
                        selectedScriptType = scriptType
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(scriptType.shortName)
                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Text("\(scriptType.bipLabel) \u{00B7} \(scriptType.addressPrefixHint(for: activeNetwork))")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .background(isSelected ? activeAccent.opacity(0.14) : WalletTheme.recessedBackground)
                        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                                .strokeBorder(isSelected ? activeAccent.opacity(0.65) : WalletTheme.cardBorder, lineWidth: isSelected ? 1.5 : 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(scriptType.displayName), \(scriptType.addressPrefixHint(for: activeNetwork))")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }

            Text("\(validated.scriptType.displayName) \u{00B7} \(validated.scriptType.addressPrefixHint(for: activeNetwork)) addresses")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func descriptorDetectedSection(for validated: OutputDescriptorValidator.Validated) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                WalletStatusBadge(
                    "\(validated.scriptType.displayName) \u{00B7} Public Descriptor",
                    tone: .emerald,
                    size: .regular
                )
                if validated.wasMultipath {
                    WalletStatusBadge("Multipath", tone: .neutral, size: .compact)
                }
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 6) {
                WalletStatusBadge(
                    "\(validated.scriptType.displayName) \u{00B7} Public Descriptor",
                    tone: .emerald,
                    size: .regular
                )
                if validated.wasMultipath {
                    WalletStatusBadge("Multipath", tone: .neutral, size: .compact)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Live First Address Preview

    private func firstAddressPreviewSection(
        config: WatchOnlyWalletConfig,
        firstAddress: String
    ) -> some View {
        let pathLabel = config.derivationPathLabel(for: activeNetwork)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                WalletSectionLabel("First Receive Address")
                Spacer(minLength: 8)
                Text(pathLabel)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            WalletAddressWell(
                address: firstAddress,
                centered: false,
                fontSize: viewport.isCompact ? 17.5 : 19,
                accentColor: activeAccent,
                accessibilityPrefix: "First receive address",
                padding: 14
            )
            .privacySensitive()

            Text("Verify this matches the first receive address in your signing wallet.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Continue Button

    @ViewBuilder
    private var continueButton: some View {
        if viewport.isCompact {
            Button {
                stageAndContinue()
            } label: {
                HStack(spacing: 6) {
                    Text("Continue")
                    Image(systemName: "arrow.right")
                        .font(.system(size: 15, weight: .semibold))
                }
            }
            .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
            .disabled(!hasValidPreview)
        } else {
            HStack {
                Spacer()
                Button {
                    stageAndContinue()
                } label: {
                    HStack(spacing: 6) {
                        Text("Continue")
                        Image(systemName: "arrow.right")
                            .font(.system(size: 14, weight: .semibold))
                    }
                }
                .buttonStyle(WalletPrimaryButtonStyle(fullWidth: false, accent: activeAccent))
                .frame(minWidth: 160)
                .disabled(!hasValidPreview)
            }
        }
    }

    // MARK: - Parsing, Validation & Staging

    private func applyImportedText(_ raw: String, fromClipboard: Bool) {
        submissionError = nil
        rejectedSecretError = nil
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            submissionError = fromClipboard ? "Clipboard is empty." : "QR code was empty."
            return
        }
        guard trimmed.count <= Self.maxInputLength else {
            let prefixSample = String(trimmed.prefix(Self.maxInputLength))
            if let secretError = rejectPrivateMaterialIfDetected(prefixSample) {
                rejectedSecretError = secretError
            } else {
                submissionError = "Input is too long to be an extended public key or public descriptor."
            }
            keyInput = ""
            evaluation = .empty
            isInputFocused = false
            WalletKeyboard.dismiss()
            return
        }
        if let secretError = rejectPrivateMaterialIfDetected(trimmed) {
            rejectedSecretError = secretError
            keyInput = ""
            evaluation = .empty
            isInputFocused = false
            WalletKeyboard.dismiss()
            return
        }
        keyInput = trimmed
        if fromClipboard {
            ClipboardManager.shared.clearAfterPaste()
            pastedClipboardNotice = true
        } else {
            pastedClipboardNotice = false
        }
        isInputFocused = false
        WalletKeyboard.dismiss()
        reevaluate()
    }

    private func clearInputState() {
        keyInput = ""
        rejectedSecretError = nil
        submissionError = nil
        pastedClipboardNotice = false
        evaluation = .empty
    }

    private func reevaluate() {
        let trimmed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            evaluation = .empty
            return
        }

        if trimmed.count > Self.maxInputLength {
            let prefixSample = String(trimmed.prefix(Self.maxInputLength))
            if let secretError = rejectPrivateMaterialIfDetected(prefixSample) {
                rejectedSecretError = secretError
                keyInput = ""
                evaluation = .empty
                return
            }
            evaluation = .invalid("Input is too long to be an extended public key or public descriptor.")
            return
        }

        if let secretError = rejectPrivateMaterialIfDetected(trimmed) {
            rejectedSecretError = secretError
            keyInput = ""
            evaluation = .empty
            return
        }

        if OutputDescriptorValidator.looksLikeDescriptor(trimmed) {
            do {
                let validated = try OutputDescriptorValidator.validate(trimmed, for: activeNetwork)
                let firstAddress = try walletStore.previewFirstAddress(publicDescriptor: trimmed)
                evaluation = .validDescriptor(validated: validated, firstAddress: firstAddress)
            } catch let descriptorError as OutputDescriptorValidator.ValidationError
                where descriptorError == .privateKeyRejected
            {
                ClipboardManager.shared.clearAfterPaste()
                rejectedSecretError = UserFacingError.message(for: descriptorError)
                keyInput = ""
                evaluation = .empty
            } catch {
                evaluation = .invalid(UserFacingError.message(for: error))
            }
            return
        }

        do {
            let parsed = try ExtendedPublicKey.parse(trimmed)
            let effectiveScriptType = parsed.impliedScriptType ?? selectedScriptType
            let validated = try ExtendedPublicKey.validate(
                trimmed,
                for: activeNetwork,
                scriptType: effectiveScriptType
            )
            let firstAddress = try walletStore.previewFirstAddress(
                extendedPublicKey: validated.original,
                scriptType: validated.scriptType
            )
            evaluation = .validExtendedKey(validated: validated, firstAddress: firstAddress)
        } catch let validationError as ExtendedPublicKey.ValidationError
            where validationError == .privateKeyRejected
        {
            ClipboardManager.shared.clearAfterPaste()
            rejectedSecretError = UserFacingError.message(for: validationError)
            keyInput = ""
            evaluation = .empty
        } catch {
            evaluation = .invalid(UserFacingError.message(for: error))
        }
    }

    private func stageAndContinue() {
        isInputFocused = false
        WalletKeyboard.dismiss()
        submissionError = nil
        do {
            switch evaluation {
            case .validExtendedKey(let validated, let firstAddress):
                try walletStore.stagePendingWatchOnlyConfirmation(
                    extendedPublicKey: validated.original,
                    scriptType: validated.scriptType,
                    firstAddress: firstAddress
                )
                onContinue()
            case .validDescriptor(let validated, let firstAddress):
                try walletStore.stagePendingWatchOnlyDescriptorConfirmation(
                    publicDescriptor: validated.canonicalMultipathDescriptor,
                    firstAddress: firstAddress
                )
                onContinue()
            case .empty, .invalid:
                return
            }
        } catch {
            submissionError = UserFacingError.message(for: error)
        }
    }

    private func rejectPrivateMaterialIfDetected(_ text: String) -> String? {
        let lowered = text.lowercased()
        let privatePrefixes = ["xprv", "tprv", "yprv", "uprv", "zprv", "vprv"]
        for prefix in privatePrefixes {
            var searchStart = lowered.startIndex
            while let range = lowered.range(of: prefix, range: searchStart..<lowered.endIndex) {
                let validStart: Bool
                if range.lowerBound == lowered.startIndex {
                    validStart = true
                } else {
                    let prev = lowered[lowered.index(before: range.lowerBound)]
                    validStart = !(prev.isASCII && (prev.isLetter || prev.isNumber))
                }
                if validStart {
                    ClipboardManager.shared.clearAfterPaste()
                    return "Private key cleared. Watch-only wallets only accept public keys or public descriptors (\(supportedKeyExamples))."
                }
                searchStart = range.upperBound
            }
        }
        if looksLikeSeedPhrase(text) {
            ClipboardManager.shared.clearAfterPaste()
            return "Recovery phrase cleared. Watch-only wallets only accept public keys or public descriptors (\(supportedKeyExamples)). Use Recovery Phrase import instead."
        }
        if (try? WIFKey.decode(text)) != nil || SecretRedactor.containsSecret(text) {
            ClipboardManager.shared.clearAfterPaste()
            return "Private key cleared. Watch-only wallets only accept public keys or public descriptors (\(supportedKeyExamples))."
        }
        return nil
    }

    private func looksLikeSeedPhrase(_ text: String) -> Bool {
        let parsedWords = BIP39Validator.parsePastedWords(text)
        guard parsedWords.count >= 12 else { return false }
        let validCount = parsedWords.filter { BIP39Validator.isValidWord($0) }.count
        return validCount >= 8
    }
}
