import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

private enum ImportSeedFocusField: Hashable {
    case word(Int)
    case passphrase
}

private enum ImportSeedScrollTarget: Hashable {
    case word(Int)
    case passphraseSection
    case passphraseField
    case advancedFormatSection
}

private struct MultiFormatSelectionPrompt: Identifiable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let id = UUID()
    let normalizedMnemonic: String
    let passphrase: String?
    let accountIndex: UInt32
    let report: SeedScriptProbeReport

    var description: String {
        "MultiFormatSelectionPrompt(accountIndex: \(accountIndex), activeCount: \(report.activeResults.count), secret: [REDACTED])"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [
            "accountIndex": accountIndex,
            "activeCount": report.activeResults.count,
            "secret": "[REDACTED]",
        ])
    }
}

/// Streamlined 2-step recovery phrase import with automatic multi-script detection:
/// 1. Enter or paste 12, 15, 18, 21, or 24 BIP39 words (with optional passphrase & collapsed Advanced format/account override)
/// 2. Auto-probe BIP84 / BIP86 / BIP49 / BIP44 in parallel (auto-import on 0–1 match, multi-select sheet on 2+ matches)
/// 3. Confirm first address and open wallet
struct ImportSeedView: View {
    let onContinue: () -> Void
    var onMultiImportComplete: (() -> Void)? = nil

    private typealias FocusField = ImportSeedFocusField
    private typealias ScrollTarget = ImportSeedScrollTarget

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @State private var measuredWidth: CGFloat = 820
    #else
    @State private var measuredWidth: CGFloat = 390
    #endif
    @State private var wordCount: Int = 24
    @State private var words: [String] = Array(repeating: "", count: 24)
    @FocusState private var focusedField: FocusField?

    @State private var wordsHidden = false
    @State private var pastedClipboardNotice = false
    @State private var showPassphraseSection = false
    @State private var passphraseInput = ""
    @State private var showPassphrase = false
    @State private var showAdvancedFormatSection = false
    @State private var manualScriptType: WatchOnlyScriptType? = nil
    @State private var accountIndex: UInt32 = 0
    @State private var isProbingFormats = false
    @State private var probeTask: Task<Void, Never>?
    @State private var offlineFallbackPrompt: String?
    @State private var multiFormatPrompt: MultiFormatSelectionPrompt?
    @State private var isImportingMultipleFormats = false
    @State private var validationError: String?
    @State private var highlightedSuggestionIndex: Int = 0
    @State private var dismissedDropdownSlot: Int? = nil
    #if os(iOS)
    @State private var keyboardHeight: CGFloat = 0
    #endif
    @State private var passphraseScrollTask: Task<Void, Never>?

    private let stepTitles = ["Words", "Confirm"]
    private let supportedWordCounts: [Int] = [12, 15, 18, 21, 24]

    private var focusedSlot: Int? {
        if case .word(let index) = focusedField {
            return index
        }
        return nil
    }

    private var isPassphraseFocused: Bool {
        focusedField == .passphrase
    }

    private var keyboardBottomClearance: CGFloat {
        #if os(iOS)
        if isPassphraseFocused {
            return max(300, keyboardHeight * 0.9)
        }
        if focusedSlot != nil {
            return max(200, keyboardHeight * 0.65)
        }
        return 0
        #else
        return 0
        #endif
    }

    private var activeNetwork: AppNetwork {
        walletStore.serverConfig.network
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: activeNetwork)
    }

    private var cleanedWords: [String] {
        words.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    }

    private var validWordCount: Int {
        cleanedWords.filter { BIP39Validator.isValidWord($0) }.count
    }

    private var allSlotsFilled: Bool {
        cleanedWords.allSatisfy { !$0.isEmpty }
    }

    private var phraseValidationResult: Result<String, Error>? {
        guard allSlotsFilled else { return nil }
        let joined = cleanedWords.joined(separator: " ")
        do {
            return .success(try BIP39Validator.validate(joined))
        } catch {
            return .failure(error)
        }
    }

    private var isPhraseValid: Bool {
        if case .success = phraseValidationResult { return true }
        return false
    }

    private var activeSuggestions: [String] {
        guard let slot = focusedSlot,
              slot >= 0,
              slot < words.count,
              !wordsHidden,
              dismissedDropdownSlot != slot
        else { return [] }
        let current = words[slot].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !current.isEmpty else { return [] }
        let matches = BIP39Validator.suggestions(for: current, limit: 5)
        if matches.count == 1 && matches[0] == current { return [] }
        return matches
    }

    var body: some View {
        let viewport = WalletViewport(width: measuredWidth)
        let isCompact = viewport.isCompact
        let maxCardWidth: CGFloat = wordCount >= 18 ? WalletContentWidth.wide : WalletContentWidth.standard

        ZStack {
            BreakerCanvasBackground(accent: activeAccent)

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(spacing: viewport.sectionSpacing) {
                        WalletCard(padding: isCompact ? 18 : 28) {
                            VStack(alignment: .leading, spacing: isCompact ? 16 : 22) {
                                WizardStepBar(steps: stepTitles, currentIndex: 0, accent: activeAccent)

                                Divider().opacity(0.5)

                                ImportSeedWordsStepView(
                                    availableWidth: min(measuredWidth, maxCardWidth) - (isCompact ? 68 : 112),
                                    isCompact: isCompact,
                                    activeNetwork: activeNetwork,
                                    activeAccent: activeAccent,
                                    wordCount: wordCount,
                                    validWordCount: validWordCount,
                                    isPhraseValid: isPhraseValid,
                                    isProbingFormats: isProbingFormats,
                                    offlineFallbackPrompt: offlineFallbackPrompt,
                                    activeSuggestions: activeSuggestions,
                                    highlightedSuggestionIndex: highlightedSuggestionIndex,
                                    phraseValidationResult: phraseValidationResult,
                                    words: words,
                                    wordsHidden: $wordsHidden,
                                    pastedClipboardNotice: pastedClipboardNotice,
                                    showPassphraseSection: $showPassphraseSection,
                                    passphraseInput: $passphraseInput,
                                    showPassphrase: $showPassphrase,
                                    showAdvancedFormatSection: $showAdvancedFormatSection,
                                    manualScriptType: $manualScriptType,
                                    accountIndex: $accountIndex,
                                    focusedField: $focusedField,
                                    onSelectWordCount: { selectWordCount($0) },
                                    onPasteStrings: { pasteFromClipboard($0) },
                                    onClearAllWords: {
                                        cancelProbe()
                                        words = Array(repeating: "", count: wordCount)
                                        wordsHidden = false
                                        validationError = nil
                                        offlineFallbackPrompt = nil
                                        pastedClipboardNotice = false
                                        highlightedSuggestionIndex = 0
                                        dismissedDropdownSlot = nil
                                        focusedField = .word(0)
                                    },
                                    onSlotEdit: { handleSlotEdit(index: $0, newValue: $1) },
                                    onSlotSubmit: { handleSlotSubmit(index: $0) },
                                    onApplySuggestion: { applySuggestion(at: $0, word: $1) },
                                    onMoveSuggestionHighlight: { moveSuggestionHighlight(delta: $0) },
                                    onDismissDropdown: { dismissDropdown() },
                                    onValidateAndContinue: { validateAndContinue() },
                                    onContinueOfflineDefault: { continueWithFallbackFormat() }
                                )

                                if let validationError {
                                    InfoCallout(style: .danger, message: validationError)
                                }
                            }
                        }
                    }
                    .padding(viewport.screenPadding)
                    .padding(.bottom, keyboardBottomClearance)
                    .frame(maxWidth: maxCardWidth)
                    .frame(maxWidth: .infinity)
                    .sensitiveContentGuard(
                        secretLabel: "recovery words",
                        isActive: true
                    )
                }
                #if os(iOS)
                .modifier(ImportSeedScrollModifier(
                    focusedField: $focusedField,
                    showPassphraseSection: showPassphraseSection,
                    keyboardHeight: $keyboardHeight,
                    onFocusSlotChanged: {
                        highlightedSuggestionIndex = 0
                        dismissedDropdownSlot = nil
                    },
                    onScheduleScroll: { target, anchor, delay in
                        schedulePassphraseScroll(
                            to: target,
                            anchor: anchor,
                            using: scrollProxy,
                            delayNanoseconds: delay
                        )
                    },
                    onCancelScrollTask: {
                        passphraseScrollTask?.cancel()
                        passphraseScrollTask = nil
                    }
                ))
                #else
                .modifier(ImportSeedScrollModifier(
                    focusedField: $focusedField,
                    showPassphraseSection: showPassphraseSection,
                    onFocusSlotChanged: {
                        highlightedSuggestionIndex = 0
                        dismissedDropdownSlot = nil
                    },
                    onScheduleScroll: { target, anchor, delay in
                        schedulePassphraseScroll(
                            to: target,
                            anchor: anchor,
                            using: scrollProxy,
                            delayNanoseconds: delay
                        )
                    },
                    onCancelScrollTask: {
                        passphraseScrollTask?.cancel()
                        passphraseScrollTask = nil
                    }
                ))
                #endif
            }
        }
        .modifier(ImportSeedLifecycleModifier(
            measuredWidth: $measuredWidth,
            focusedField: $focusedField,
            activeAccent: activeAccent,
            focusedSlot: focusedSlot,
            activeSuggestions: activeSuggestions,
            onApplySuggestion: { applySuggestion(at: $0, word: $1) },
            onClearAllSecrets: {
                if !isImportingMultipleFormats {
                    clearAllSecrets()
                }
            },
            onHideSecrets: {
                showPassphrase = false
                if words.contains(where: { !$0.isEmpty }) {
                    wordsHidden = true
                }
            },
            onDisappearCleanup: {
                cancelProbe()
                multiFormatPrompt = nil
                passphraseScrollTask?.cancel()
                passphraseScrollTask = nil
                focusedField = nil
                #if os(iOS)
                keyboardHeight = 0
                #endif
                showPassphrase = false
                if walletStore.pendingConfirmation == nil {
                    clearAllSecrets()
                }
            }
        ))
        .onChange(of: manualScriptType) { _, _ in
            if offlineFallbackPrompt != nil {
                offlineFallbackPrompt = nil
            }
        }
        .sheet(item: $multiFormatPrompt) { prompt in
            MultiFormatSeedImportSheet(
                prompt: prompt,
                activeAccent: activeAccent,
                onSelectSingle: { scriptType in
                    multiFormatPrompt = nil
                    stageAndContinue(
                        mnemonic: prompt.normalizedMnemonic,
                        passphrase: prompt.passphrase,
                        scriptType: scriptType,
                        accountIndex: prompt.accountIndex
                    )
                },
                onImportMultiple: { selectedTypes in
                    isImportingMultipleFormats = true
                    defer { isImportingMultipleFormats = false }
                    try await walletStore.importMultipleSeedFormats(
                        mnemonic: prompt.normalizedMnemonic,
                        passphrase: prompt.passphrase,
                        scriptTypes: selectedTypes,
                        accountIndex: prompt.accountIndex
                    )
                    clearAllSecrets()
                    multiFormatPrompt = nil
                    onMultiImportComplete?()
                }
            )
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
    }

    // MARK: - Slot Editing & Smart Paste

    private func selectWordCount(_ count: Int) {
        guard count != wordCount else { return }
        let existing = words
        wordCount = count
        words = (0..<count).map { $0 < existing.count ? existing[$0] : "" }
    }

    private func handleSlotEdit(index: Int, newValue: String) {
        guard words.indices.contains(index) else { return }
        validationError = nil
        highlightedSuggestionIndex = 0
        dismissedDropdownSlot = nil
        let parsed = BIP39Validator.parsePastedWords(newValue)
        if parsed.count >= 2 {
            applyPastedWords(parsed, startingAt: parsed.count >= 12 ? 0 : index)
            return
        }

        if newValue.hasSuffix(" ") || newValue.hasSuffix("\t") {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            words[index] = clean
            if !clean.isEmpty {
                moveFocusToNextSlot(after: index)
            }
            return
        }

        words[index] = newValue.lowercased()
    }

    private func handleSlotSubmit(index: Int) {
        guard words.indices.contains(index) else { return }
        let current = words[index].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suggestions = activeSuggestions
        if !suggestions.isEmpty, focusedSlot == index {
            let safeIndex = min(max(0, highlightedSuggestionIndex), suggestions.count - 1)
            if safeIndex > 0 || !BIP39Validator.isValidWord(current) {
                words[index] = suggestions[safeIndex]
            }
        } else if !current.isEmpty, !BIP39Validator.isValidWord(current) {
            let matches = BIP39Validator.suggestions(for: current, limit: 2)
            if let first = matches.first {
                words[index] = first
            }
        }
        highlightedSuggestionIndex = 0
        dismissedDropdownSlot = nil
        moveFocusToNextSlot(after: index)
    }

    private func applySuggestion(at slot: Int, word suggestion: String) {
        guard words.indices.contains(slot) else { return }
        validationError = nil
        words[slot] = suggestion
        highlightedSuggestionIndex = 0
        dismissedDropdownSlot = nil
        moveFocusToNextSlot(after: slot)
    }

    private func moveSuggestionHighlight(delta: Int) {
        let count = activeSuggestions.count
        guard count > 0 else { return }
        highlightedSuggestionIndex = (highlightedSuggestionIndex + delta + count) % count
    }

    private func dismissDropdown() {
        dismissedDropdownSlot = focusedSlot
    }

    private func moveFocusToNextSlot(after index: Int) {
        if index + 1 < wordCount {
            let next: FocusField = .word(index + 1)
            focusedField = next
            // Re-assert focus on the next main-actor turn so tapping/clicking a dropdown
            // button on macOS or iPadOS never leaves focus resigned between slots.
            Task { @MainActor in
                if focusedField == nil {
                    focusedField = next
                }
            }
        } else {
            focusedField = nil
            WalletKeyboard.dismiss()
        }
    }

    private func pasteFromClipboard(_ strings: [String]) {
        validationError = nil
        let pasted = strings.joined(separator: " ")
        guard !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            validationError = "Clipboard is empty."
            return
        }
        let parsed = BIP39Validator.parsePastedWords(pasted)
        guard !parsed.isEmpty else {
            validationError = "Couldn't read recovery words from the clipboard."
            return
        }
        applyPastedWords(parsed, startingAt: 0)
    }

    private func applyPastedWords(_ parsed: [String], startingAt startIndex: Int) {
        if startIndex == 0 && BIP39Validator.supportedWordCounts.contains(parsed.count) {
            wordCount = parsed.count
            words = Array(repeating: "", count: parsed.count)
        }
        for (offset, word) in parsed.enumerated() {
            let target = startIndex + offset
            guard target < wordCount else { break }
            words[target] = word
        }
        ClipboardManager.shared.clearAfterPaste()
        pastedClipboardNotice = true
        wordsHidden = false
        if let firstEmpty = words.firstIndex(where: { $0.isEmpty }) {
            focusedField = .word(firstEmpty)
        } else {
            focusedField = nil
        }
    }

    private func schedulePassphraseScroll(
        to target: ScrollTarget,
        anchor: UnitPoint,
        using scrollProxy: ScrollViewProxy,
        delayNanoseconds: UInt64 = 60_000_000
    ) {
        passphraseScrollTask?.cancel()
        passphraseScrollTask = Task { @MainActor in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                scrollProxy.scrollTo(target, anchor: anchor)
            }
        }
    }

    private func validateAndContinue() {
        focusedField = nil
        WalletKeyboard.dismiss()
        validationError = nil
        offlineFallbackPrompt = nil
        cancelProbe()

        let joined = cleanedWords.joined(separator: " ")
        let normalized: String
        do {
            normalized = try BIP39Validator.validate(joined)
        } catch {
            validationError = UserFacingError.message(for: error)
            return
        }
        let optionalPassphrase = passphraseInput.isEmpty ? nil : passphraseInput
        let targetAccountIndex = accountIndex

        // Manual override in Advanced skips network probing (works 100% offline).
        if let manualScriptType {
            stageAndContinue(
                mnemonic: normalized,
                passphrase: optionalPassphrase,
                scriptType: manualScriptType,
                accountIndex: targetAccountIndex
            )
            return
        }

        // Auto-detect across BIP84, BIP86, BIP49, and BIP44 in parallel.
        isProbingFormats = true
        probeTask = Task { @MainActor in
            defer {
                isProbingFormats = false
                probeTask = nil
            }
            do {
                let report = try await walletStore.probeSeedScriptTypes(
                    mnemonic: normalized,
                    passphrase: optionalPassphrase,
                    accountIndex: targetAccountIndex
                )
                guard !Task.isCancelled else { return }

                guard report.didReachNetwork else {
                    offlineFallbackPrompt = "Couldn't reach the Bitcoin network to auto-detect your address format. Continue with Native SegWit (BIP84) or choose a format manually under Advanced."
                    return
                }

                let active = report.activeResults
                if active.isEmpty && !report.failedScriptTypes.isEmpty {
                    let unchecked = report.failedScriptTypes.map(\.bipLabel).joined(separator: ", ")
                    offlineFallbackPrompt = "Couldn't check \(unchecked) due to a network error, so no balance may appear yet. Retry, continue with Native SegWit (BIP84), or choose a format manually under Advanced."
                    return
                }

                if active.isEmpty {
                    // Empty wallet -> default seamlessly to BIP84 Native SegWit (zero extra prompt).
                    stageAndContinue(
                        mnemonic: normalized,
                        passphrase: optionalPassphrase,
                        scriptType: .bip84NativeSegwit,
                        accountIndex: targetAccountIndex
                    )
                } else if active.count == 1 {
                    // Single funded format -> import automatically with zero extra prompt.
                    stageAndContinue(
                        mnemonic: normalized,
                        passphrase: optionalPassphrase,
                        scriptType: active[0].scriptType,
                        accountIndex: targetAccountIndex
                    )
                } else {
                    // 2+ formats have on-chain history -> present clean multi-select sheet.
                    multiFormatPrompt = MultiFormatSelectionPrompt(
                        normalizedMnemonic: normalized,
                        passphrase: optionalPassphrase,
                        accountIndex: targetAccountIndex,
                        report: report
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                offlineFallbackPrompt = "Couldn't check address formats right now. Continue with Native SegWit (BIP84) or choose a format manually under Advanced."
            }
        }
    }

    private func continueWithFallbackFormat() {
        cancelProbe()
        offlineFallbackPrompt = nil
        validationError = nil
        let joined = cleanedWords.joined(separator: " ")
        do {
            let normalized = try BIP39Validator.validate(joined)
            let optionalPassphrase = passphraseInput.isEmpty ? nil : passphraseInput
            stageAndContinue(
                mnemonic: normalized,
                passphrase: optionalPassphrase,
                scriptType: manualScriptType ?? .bip84NativeSegwit,
                accountIndex: accountIndex
            )
        } catch {
            validationError = UserFacingError.message(for: error)
        }
    }

    private func stageAndContinue(
        mnemonic: String,
        passphrase: String?,
        scriptType: WatchOnlyScriptType,
        accountIndex: UInt32
    ) {
        do {
            let firstAddress = try walletStore.previewFirstAddress(
                mnemonic: mnemonic,
                passphrase: passphrase,
                scriptType: scriptType,
                accountIndex: accountIndex
            )
            try walletStore.stagePendingConfirmation(
                mnemonic: mnemonic,
                passphrase: passphrase,
                scriptType: scriptType,
                accountIndex: accountIndex,
                firstAddress: firstAddress,
                isNewWallet: false
            )
            onContinue()
        } catch {
            validationError = UserFacingError.message(for: error)
        }
    }

    private func cancelProbe() {
        probeTask?.cancel()
        probeTask = nil
        isProbingFormats = false
    }

    private func clearAllSecrets() {
        cancelProbe()
        multiFormatPrompt = nil
        offlineFallbackPrompt = nil
        words = Array(repeating: "", count: wordCount)
        passphraseInput = ""
        wordsHidden = false
        showPassphrase = false
        pastedClipboardNotice = false
        manualScriptType = nil
        accountIndex = 0
    }
}

// MARK: - Extracted ImportSeedView Subviews & Modifiers

private struct ImportSeedScrollModifier: ViewModifier {
    var focusedField: FocusState<ImportSeedFocusField?>.Binding
    let showPassphraseSection: Bool
    #if os(iOS)
    @Binding var keyboardHeight: CGFloat
    #endif
    let onFocusSlotChanged: () -> Void
    let onScheduleScroll: (ImportSeedScrollTarget, UnitPoint, UInt64) -> Void
    let onCancelScrollTask: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: focusedField.wrappedValue) { _, newField in
                onFocusSlotChanged()
                if newField == .passphrase {
                    #if os(iOS)
                    if keyboardHeight > 0 {
                        onScheduleScroll(.passphraseField, UnitPoint(x: 0.5, y: 0.18), 60_000_000)
                    }
                    #else
                    onScheduleScroll(.passphraseField, UnitPoint(x: 0.5, y: 0.18), 60_000_000)
                    #endif
                } else if case .word(let index) = newField {
                    #if os(iOS)
                    onScheduleScroll(.word(index), UnitPoint(x: 0.5, y: 0.34), 45_000_000)
                    #else
                    onScheduleScroll(.word(index), .center, 45_000_000)
                    #endif
                } else {
                    onCancelScrollTask()
                }
            }
            .onChange(of: showPassphraseSection) { _, expanded in
                if expanded {
                    onScheduleScroll(.passphraseSection, .center, 60_000_000)
                } else if focusedField.wrappedValue == .passphrase {
                    focusedField.wrappedValue = nil
                }
            }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { notification in
                if let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                   abs(keyboardHeight - frame.height) > 1 {
                    keyboardHeight = frame.height
                }
                onCancelScrollTask()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { notification in
                if let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                   abs(keyboardHeight - frame.height) > 1 {
                    keyboardHeight = frame.height
                }
                if focusedField.wrappedValue == .passphrase {
                    onScheduleScroll(.passphraseField, UnitPoint(x: 0.5, y: 0.18), 20_000_000)
                } else if case .word(let index) = focusedField.wrappedValue {
                    onScheduleScroll(.word(index), UnitPoint(x: 0.5, y: 0.34), 20_000_000)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                if keyboardHeight != 0 {
                    keyboardHeight = 0
                }
                onCancelScrollTask()
            }
            #endif
    }
}

private struct ImportSeedLifecycleModifier: ViewModifier {
    @Binding var measuredWidth: CGFloat
    var focusedField: FocusState<ImportSeedFocusField?>.Binding
    let activeAccent: Color
    let focusedSlot: Int?
    let activeSuggestions: [String]
    let onApplySuggestion: (Int, String) -> Void
    let onClearAllSecrets: () -> Void
    let onHideSecrets: () -> Void
    let onDisappearCleanup: () -> Void

    @EnvironmentObject private var walletStore: WalletStore

    func body(content: Content) -> some View {
        content
            .modifier(OnboardingWidthMeasureModifier(measuredWidth: $measuredWidth))
            .scrollDismissesKeyboard(.interactively)
            #if os(iOS)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    if let slot = focusedSlot, !activeSuggestions.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(activeSuggestions, id: \.self) { suggestion in
                                    Button {
                                        onApplySuggestion(slot, suggestion)
                                    } label: {
                                        Text(verbatim: suggestion)
                                            .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(WalletTheme.recessedBackground)
                                            .clipShape(Capsule())
                                            .overlay(
                                                Capsule()
                                                    .strokeBorder(activeAccent.opacity(0.42), lineWidth: 1)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Insert \(suggestion)")
                                    .accessibilityHint("Inserts word \(slot + 1) and moves to the next field")
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .privacySensitive()
                    } else {
                        Spacer()
                    }

                    Button("Done") {
                        focusedField.wrappedValue = nil
                        WalletKeyboard.dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            #endif
            .navigationTitle("Recovery Phrase")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .onChange(of: walletStore.hasWallet) { _, hasWallet in
                if hasWallet { onClearAllSecrets() }
            }
            .onChange(of: walletStore.activeWalletID) { _, _ in
                onClearAllSecrets()
            }
            .hideSecretsWhenLeaving {
                onHideSecrets()
            }
            .onDisappear {
                WalletKeyboard.dismiss()
                onDisappearCleanup()
            }
    }
}

private struct ImportSeedWordsStepView: View {
    private static let supportedWordCounts: [Int] = [12, 15, 18, 21, 24]

    let availableWidth: CGFloat
    let isCompact: Bool
    let activeNetwork: AppNetwork
    let activeAccent: Color
    let wordCount: Int
    let validWordCount: Int
    let isPhraseValid: Bool
    let isProbingFormats: Bool
    let offlineFallbackPrompt: String?
    let activeSuggestions: [String]
    let highlightedSuggestionIndex: Int
    let phraseValidationResult: Result<String, Error>?
    let words: [String]
    @Binding var wordsHidden: Bool
    let pastedClipboardNotice: Bool
    @Binding var showPassphraseSection: Bool
    @Binding var passphraseInput: String
    @Binding var showPassphrase: Bool
    @Binding var showAdvancedFormatSection: Bool
    @Binding var manualScriptType: WatchOnlyScriptType?
    @Binding var accountIndex: UInt32
    var focusedField: FocusState<ImportSeedFocusField?>.Binding
    let onSelectWordCount: (Int) -> Void
    let onPasteStrings: ([String]) -> Void
    let onClearAllWords: () -> Void
    let onSlotEdit: (Int, String) -> Void
    let onSlotSubmit: (Int) -> Void
    let onApplySuggestion: (Int, String) -> Void
    let onMoveSuggestionHighlight: (Int) -> Void
    let onDismissDropdown: () -> Void
    let onValidateAndContinue: () -> Void
    let onContinueOfflineDefault: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .footnote) private var wordIndexFontSize: CGFloat = 13.5
    @ScaledMetric(relativeTo: .footnote) private var wordIndexWidth: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var compactWordFontSize: CGFloat = 16.5
    @ScaledMetric(relativeTo: .body) private var regularWordFontSize: CGFloat = 15
    @ScaledMetric(relativeTo: .body) private var compactPassphraseFontSize: CGFloat = 17
    @ScaledMetric(relativeTo: .body) private var regularPassphraseFontSize: CGFloat = 15.5

    private var advancedBadgeLabel: String? {
        var parts: [String] = []
        if let manualScriptType {
            parts.append(manualScriptType.shortName)
        }
        if accountIndex > 0 {
            parts.append("Account #\(accountIndex)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    private var focusedSlot: Int? {
        if case .word(let index) = focusedField.wrappedValue {
            return index
        }
        return nil
    }

    private var isPassphraseFocused: Bool {
        focusedField.wrappedValue == .passphrase
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recovery phrase")
                        .font(.title2.weight(.bold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Enter words in order or paste. Automatically detects Native SegWit, Taproot, Nested SegWit, and Legacy.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                WalletStatusBadge(
                    "\(validWordCount)/\(wordCount)",
                    tone: isPhraseValid ? .emerald : .neutral,
                    size: .regular
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                WalletSectionLabel("Phrase Length (Words)")
                BreakerSegmentedPill(
                    options: Self.supportedWordCounts.map { count in
                        (count, "\(count)")
                    },
                    selection: Binding(
                        get: { wordCount },
                        set: { onSelectWordCount($0) }
                    )
                )
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in
                            onPasteStrings(strings)
                        }
                    }
                    .buttonBorderShape(.capsule)
                    .labelStyle(.titleAndIcon)
                    .controlSize(isCompact ? .regular : .small)
                    .tint(WalletTheme.pasteButtonTint)
                    .foregroundStyle(.white)
                    .accessibilityLabel("Paste recovery phrase")

                    Button {
                        wordsHidden.toggle()
                    } label: {
                        Label(
                            isCompact
                                ? (wordsHidden ? "Show" : "Hide")
                                : (wordsHidden ? "Show Words" : "Hide Words"),
                            systemImage: wordsHidden ? "eye" : "eye.slash"
                        )
                    }
                    .buttonStyle(WalletGhostButtonStyle())

                    if words.contains(where: { !$0.isEmpty }) {
                        Spacer(minLength: 4)
                        Button(action: onClearAllWords) {
                            Label(isCompact ? "Clear" : "Clear All", systemImage: "xmark.circle")
                        }
                        .buttonStyle(WalletGhostButtonStyle())
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in
                            onPasteStrings(strings)
                        }
                    }
                    .buttonBorderShape(.capsule)
                    .labelStyle(.titleAndIcon)
                    .controlSize(isCompact ? .regular : .small)
                    .tint(WalletTheme.pasteButtonTint)
                    .foregroundStyle(.white)
                    .accessibilityLabel("Paste recovery phrase")

                    HStack(spacing: 8) {
                        Button {
                            wordsHidden.toggle()
                        } label: {
                            Label(
                                wordsHidden ? "Show" : "Hide",
                                systemImage: wordsHidden ? "eye" : "eye.slash"
                            )
                        }
                        .buttonStyle(WalletGhostButtonStyle())

                        if words.contains(where: { !$0.isEmpty }) {
                            Button(action: onClearAllWords) {
                                Label("Clear", systemImage: "xmark.circle")
                            }
                            .buttonStyle(WalletGhostButtonStyle())
                        }
                    }
                }
            }

            wordGrid
                .privacySensitive()
                .zIndex(50)

            if pastedClipboardNotice {
                Label("Pasted and cleared clipboard.", systemImage: "checkmark.shield")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let result = phraseValidationResult {
                switch result {
                case .success:
                    InfoCallout(
                        style: .success,
                        message: "Valid \(wordCount)-word recovery phrase"
                    )
                case .failure(let error):
                    InfoCallout(style: .warning, message: UserFacingError.message(for: error))
                }
            }

            DisclosureGroup(isExpanded: $showPassphraseSection) {
                VStack(alignment: .leading, spacing: 8) {
                    WalletInputContainer(
                        isFocused: isPassphraseFocused,
                        minHeight: isCompact ? 48 : 44,
                        horizontalPadding: 12,
                        verticalPadding: 0,
                        accentColor: activeAccent
                    ) {
                        HStack(spacing: 10) {
                            Group {
                                if showPassphrase {
                                    TextField("Optional passphrase", text: $passphraseInput)
                                        .focused(focusedField, equals: .passphrase)
                                } else {
                                    SecureField("Optional passphrase", text: $passphraseInput)
                                        #if os(iOS)
                                        .textContentType(.oneTimeCode)
                                        #endif
                                        .focused(focusedField, equals: .passphrase)
                                }
                            }
                            .textFieldStyle(.plain)
                            .font(.system(size: min(isCompact ? compactPassphraseFontSize : regularPassphraseFontSize, 26), design: .monospaced))
                            .autocorrectionDisabled(true)
                            .submitLabel(.done)
                            .onSubmit {
                                focusedField.wrappedValue = nil
                                WalletKeyboard.dismiss()
                            }
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .privacySensitive()

                            Button {
                                let wasFocused = isPassphraseFocused
                                showPassphrase.toggle()
                                if wasFocused {
                                    Task { @MainActor in
                                        focusedField.wrappedValue = .passphrase
                                    }
                                }
                            } label: {
                                Image(systemName: showPassphrase ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                                    #if os(iOS)
                                    .frame(minWidth: 44, minHeight: 44)
                                    #endif
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(showPassphrase ? "Hide passphrase" : "Show passphrase")
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        focusedField.wrappedValue = .passphrase
                    }
                    .id(ImportSeedScrollTarget.passphraseField)

                    if BIP39Validator.passphraseHasEdgeWhitespace(passphraseInput) {
                        Label("Starts or ends with a space. Spaces change the derived wallet.", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    }
                }
                .padding(.top, 10)
            } label: {
                HStack(spacing: 6) {
                    Text("Passphrase (optional)")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    if !passphraseInput.isEmpty {
                        WalletStatusBadge("Added", tone: .custom(activeAccent), size: .compact)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(WalletTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
            )
            .id(ImportSeedScrollTarget.passphraseSection)

            DisclosureGroup(isExpanded: $showAdvancedFormatSection) {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Address format")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)

                        let modeOptions: [(value: WatchOnlyScriptType?, title: String, subtitle: String)] = [
                            (nil, "Automatic (Recommended)", "Checks BIP84, BIP86, BIP49 & BIP44"),
                            (.bip84NativeSegwit, "Native SegWit (BIP84)", WatchOnlyScriptType.bip84NativeSegwit.addressPrefixHint(for: activeNetwork)),
                            (.bip86Taproot, "Taproot (BIP86)", WatchOnlyScriptType.bip86Taproot.addressPrefixHint(for: activeNetwork)),
                            (.bip49NestedSegwit, "Nested SegWit (BIP49)", WatchOnlyScriptType.bip49NestedSegwit.addressPrefixHint(for: activeNetwork)),
                            (.bip44Legacy, "Legacy (BIP44)", WatchOnlyScriptType.bip44Legacy.addressPrefixHint(for: activeNetwork)),
                        ]

                        VStack(spacing: 6) {
                            ForEach(Array(modeOptions.enumerated()), id: \.offset) { _, option in
                                let isSelected = manualScriptType == option.value
                                Button {
                                    manualScriptType = option.value
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(isSelected ? WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme) : Color.secondary)
                                            .accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(option.title)
                                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                                .foregroundStyle(.primary)
                                            Text(option.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .frame(minHeight: 44, alignment: .leading)
                                    .background(isSelected ? activeAccent.opacity(0.10) : WalletTheme.recessedBackground)
                                    .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                                            .strokeBorder(isSelected ? activeAccent.opacity(0.55) : WalletTheme.cardBorder, lineWidth: 1)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Account index")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(
                                    (manualScriptType ?? .bip84NativeSegwit)
                                        .accountDerivationPath(for: activeNetwork, account: accountIndex)
                                )
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Stepper(
                                value: Binding(
                                    get: { Int(accountIndex) },
                                    set: { accountIndex = UInt32(max(0, min(99, $0))) }
                                ),
                                in: 0...99
                            ) {
                                Text("#\(accountIndex)")
                                    .font(.body.weight(.semibold).monospacedDigit())
                            }
                            .fixedSize()
                            .accessibilityLabel("Account index")
                            .accessibilityValue("#\(accountIndex)")
                        }
                    }
                }
                .padding(.top, 12)
            } label: {
                HStack(spacing: 6) {
                    Text("Advanced: Format & Account")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    if let advancedBadgeLabel {
                        WalletStatusBadge(advancedBadgeLabel, tone: .custom(activeAccent), size: .compact)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(WalletTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
            )
            .id(ImportSeedScrollTarget.advancedFormatSection)

            if let offlineFallbackPrompt {
                VStack(alignment: .leading, spacing: 10) {
                    InfoCallout(style: .warning, message: offlineFallbackPrompt)
                    Button(action: onContinueOfflineDefault) {
                        Text("Continue with Native SegWit (BIP84)")
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: isCompact ? 48 : 44))
                }
            }

            if isProbingFormats {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Checking address formats (BIP84, BIP86, BIP49, BIP44)\u{2026}")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button(action: onContinueOfflineDefault) {
                        Text("Skip & Use Native SegWit")
                    }
                    .buttonStyle(WalletGhostButtonStyle())
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if isCompact {
                Button(action: onValidateAndContinue) {
                    HStack(spacing: 6) {
                        if isProbingFormats {
                            ProgressView()
                                .controlSize(.small)
                                .tint(activeAccent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white)
                            Text("Detecting Format\u{2026}")
                        } else {
                            Text("Continue")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                }
                .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                .disabled(!isPhraseValid || isProbingFormats)
                .padding(.top, 2)
            } else {
                HStack {
                    Spacer()
                    Button(action: onValidateAndContinue) {
                        HStack(spacing: 6) {
                            if isProbingFormats {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(activeAccent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white)
                                Text("Detecting Format\u{2026}")
                            } else {
                                Text("Continue")
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(fullWidth: false, accent: activeAccent))
                    .frame(minWidth: 160)
                    .disabled(!isPhraseValid || isProbingFormats)
                }
                .padding(.top, 2)
            }
        }
    }

    private var wordGrid: some View {
        let columnCount: Int
        if dynamicTypeSize.isAccessibilitySize {
            columnCount = availableWidth >= 520 ? 2 : 1
        } else if availableWidth < 460 {
            columnCount = 2
        } else if availableWidth >= 660 && wordCount >= 18 {
            columnCount = 4
        } else {
            columnCount = 3
        }
        let totalRows = (wordCount + columnCount - 1) / columnCount

        // Use an eager VStack of HStack rows (max 24 slots) so `.zIndex` on the focused row
        // and cell deterministically floats the BIP39 autocomplete dropdown above sibling rows.
        return VStack(spacing: 10) {
            ForEach(0..<totalRows, id: \.self) { row in
                let rowStart = row * columnCount
                let rowEnd = min(rowStart + columnCount, wordCount)
                let rowContainsFocus: Bool = {
                    guard let focusedSlot else { return false }
                    return focusedSlot >= rowStart && focusedSlot < rowEnd
                }()

                HStack(spacing: 10) {
                    ForEach(0..<columnCount, id: \.self) { col in
                        let index = rowStart + col
                        if index < wordCount {
                            wordCell(
                                index: index,
                                row: row,
                                totalRows: totalRows,
                                col: col,
                                columnCount: columnCount
                            )
                            .frame(maxWidth: .infinity)
                            .zIndex(focusedSlot == index ? 100 : 0)
                            .id(ImportSeedScrollTarget.word(index))
                        } else {
                            Color.clear
                                .frame(maxWidth: .infinity, minHeight: 1, maxHeight: 1)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .zIndex(rowContainsFocus ? 100 : 0)
            }
        }
    }

    private func wordCell(
        index: Int,
        row: Int,
        totalRows: Int,
        col: Int,
        columnCount: Int
    ) -> some View {
        let raw = index < words.count ? words[index] : ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isFocused = focusedSlot == index
        let isValid = BIP39Validator.isValidWord(trimmed)
        let isPrefix = !trimmed.isEmpty && !isValid && !BIP39Validator.suggestions(for: trimmed, limit: 1).isEmpty
        let isInvalid = !trimmed.isEmpty && !isValid && (!isFocused || !isPrefix)
        let showDropdown = isFocused && !wordsHidden && !activeSuggestions.isEmpty
        let openUpward = totalRows >= 3 && row >= totalRows - 2
        let alignTrailing = columnCount > 1 && col == columnCount - 1

        let borderColor: Color = {
            if isFocused { return activeAccent }
            if isInvalid { return WalletTheme.danger.opacity(0.75) }
            if isValid { return WalletTheme.emerald.opacity(0.45) }
            return WalletTheme.cardBorder
        }()

        let resolvedIndexSize = min(wordIndexFontSize, 20)
        let resolvedIndexWidth = min(wordIndexWidth, 38)
        let resolvedWordSize = min(isCompact ? compactWordFontSize : regularWordFontSize, 26)
        let dropdownAlignment: Alignment = {
            switch (openUpward, alignTrailing) {
            case (false, false): return .bottomLeading
            case (false, true): return .bottomTrailing
            case (true, false): return .topLeading
            case (true, true): return .topTrailing
            }
        }()

        return HStack(spacing: 6) {
            Text("\(index + 1)")
                .font(.system(size: resolvedIndexSize, weight: .medium).monospacedDigit())
                .foregroundStyle(isFocused ? WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme) : .secondary)
                .frame(width: resolvedIndexWidth, alignment: .trailing)

            if wordsHidden {
                Text(trimmed.isEmpty ? "" : "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}")
                    .font(.system(size: resolvedWordSize, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Word \(index + 1), \(trimmed.isEmpty ? "empty" : "hidden")")
            } else {
                TextField(
                    "",
                    text: Binding(
                        get: { index < words.count ? words[index] : "" },
                        set: { newValue in onSlotEdit(index, newValue) }
                    )
                )
                .textFieldStyle(.plain)
                .font(.system(size: resolvedWordSize, weight: .medium, design: .monospaced))
                .autocorrectionDisabled(true)
                .submitLabel(index + 1 < wordCount ? .next : .done)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.asciiCapable)
                #endif
                .focused(focusedField, equals: .word(index))
                .onSubmit {
                    onSlotSubmit(index)
                }
                .onKeyPress(.downArrow) {
                    guard showDropdown else { return .ignored }
                    onMoveSuggestionHighlight(1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard showDropdown else { return .ignored }
                    onMoveSuggestionHighlight(-1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard showDropdown else { return .ignored }
                    onDismissDropdown()
                    return .handled
                }
                .accessibilityLabel("Word \(index + 1)")
                .accessibilityValue(isValid ? "\(trimmed), valid" : (isInvalid ? "\(trimmed), invalid word" : trimmed))
            }

            if isValid {
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(WalletTheme.emerald)
                    .accessibilityHidden(true)
            } else if isInvalid {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(WalletTheme.danger)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: isCompact ? 48 : 44)
        .background(WalletTheme.recessedBackground)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isFocused ? 1.5 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if !wordsHidden {
                focusedField.wrappedValue = .word(index)
            }
        }
        .overlay(alignment: dropdownAlignment) {
            if showDropdown {
                wordSuggestionDropdown(
                    slotIndex: index,
                    typedPrefix: trimmed,
                    suggestions: activeSuggestions,
                    wordFontSize: resolvedWordSize
                )
                .alignmentGuide(openUpward ? .top : .bottom) { dim in
                    openUpward ? dim[.bottom] + 6 : dim[.top] - 6
                }
                .transition(.opacity)
            }
        }
    }

    private func wordSuggestionDropdown(
        slotIndex: Int,
        typedPrefix: String,
        suggestions: [String],
        wordFontSize: CGFloat
    ) -> some View {
        let safeHighlight = min(max(0, highlightedSuggestionIndex), max(0, suggestions.count - 1))
        let accentText = WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme)
        let dropdownBackground = colorScheme == .dark
            ? Color(red: 0.11, green: 0.125, blue: 0.155)
            : WalletTheme.cardBackground

        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element) { idx, suggestion in
                let isHighlighted = idx == safeHighlight
                let isExact = suggestion == typedPrefix

                Button {
                    onApplySuggestion(slotIndex, suggestion)
                } label: {
                    HStack(spacing: 8) {
                        highlightedWordText(
                            word: suggestion,
                            prefix: typedPrefix,
                            accentColor: accentText
                        )
                        .font(.system(size: min(wordFontSize, 20), design: .monospaced))
                        .lineLimit(1)

                        Spacer(minLength: 6)

                        if isExact {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(WalletTheme.emerald)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, isCompact ? 10 : 7)
                    .frame(maxWidth: .infinity, minHeight: isCompact ? 44 : 34, alignment: .leading)
                    .background(
                        isHighlighted
                            ? activeAccent.opacity(colorScheme == .dark ? 0.18 : 0.12)
                            : Color.clear
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(suggestion), suggestion \(idx + 1) of \(suggestions.count)")
                .accessibilityHint("Inserts word \(slotIndex + 1) and moves to the next field")

                if idx < suggestions.count - 1 {
                    Divider()
                        .opacity(0.45)
                        .padding(.horizontal, 8)
                }
            }
        }
        .frame(minWidth: 168, maxWidth: 230)
        .background(dropdownBackground)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                .strokeBorder(activeAccent.opacity(colorScheme == .dark ? 0.45 : 0.38), lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.50 : 0.16),
            radius: 14,
            y: 6
        )
        .privacySensitive()
    }

    private func highlightedWordText(word: String, prefix: String, accentColor: Color) -> Text {
        guard !prefix.isEmpty, word.hasPrefix(prefix) else {
            return Text(verbatim: word).foregroundStyle(.primary).fontWeight(.medium)
        }
        let splitIndex = word.index(word.startIndex, offsetBy: prefix.count)
        let matched = String(word[..<splitIndex])
        let remainder = String(word[splitIndex...])
        return Text(verbatim: matched)
            .foregroundStyle(accentColor)
            .fontWeight(.bold)
            + Text(verbatim: remainder)
                .foregroundStyle(.primary)
                .fontWeight(.medium)
    }
}

// MARK: - Multi-Funded Script Format Selection Sheet

private struct MultiFormatSeedImportSheet: View {
    let prompt: MultiFormatSelectionPrompt
    let activeAccent: Color
    let onSelectSingle: (WatchOnlyScriptType) -> Void
    let onImportMultiple: ([WatchOnlyScriptType]) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedTypes: Set<WatchOnlyScriptType>
    @State private var isImporting = false
    @State private var errorMessage: String?

    init(
        prompt: MultiFormatSelectionPrompt,
        activeAccent: Color,
        onSelectSingle: @escaping (WatchOnlyScriptType) -> Void,
        onImportMultiple: @escaping ([WatchOnlyScriptType]) async throws -> Void
    ) {
        self.prompt = prompt
        self.activeAccent = activeAccent
        self.onSelectSingle = onSelectSingle
        self.onImportMultiple = onImportMultiple
        _selectedTypes = State(initialValue: Set(prompt.report.activeResults.map(\.scriptType)))
    }

    private var orderedSelectedTypes: [WatchOnlyScriptType] {
        prompt.report.results
            .map(\.scriptType)
            .filter { selectedTypes.contains($0) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Found Funds in Multiple Formats")
                            .font(.title2.weight(.bold))
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Your recovery phrase has activity on more than one Bitcoin address format. Choose which wallets to import:")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(spacing: 10) {
                        ForEach(prompt.report.results) { result in
                            formatRow(result)
                        }
                    }

                    Text("Each selected format opens as its own wallet in the Wallet Switcher.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let errorMessage {
                        InfoCallout(style: .danger, message: errorMessage)
                    }

                    Button {
                        confirmSelection()
                    } label: {
                        if isImporting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(activeAccent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white)
                        } else {
                            Text("Import Selected (\(orderedSelectedTypes.count))")
                                .font(.headline.weight(.bold))
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(orderedSelectedTypes.isEmpty || isImporting)
                }
                .padding(20)
                .frame(maxWidth: WalletContentWidth.standard)
                .frame(maxWidth: .infinity)
                .privacySensitive()
            }
            .background {
                BreakerCanvasBackground(accent: activeAccent)
            }
            .navigationTitle("Multiple Formats Found")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isImporting)
                }
            }
        }
        .interactiveDismissDisabled(isImporting)
        .walletSheetSizing(.form)
    }

    private func formatRow(_ result: SeedScriptProbeResult) -> some View {
        let isSelected = selectedTypes.contains(result.scriptType)
        let prefix = result.scriptType.addressPrefixHint(for: prompt.report.network)
        let balanceText = result.balance.formattedBTC
        let activityLabel: String = {
            if result.balanceSatoshis > 0 {
                return balanceText
            }
            if result.transactionCount > 0 {
                let txWord = result.transactionCount == 1 ? "tx" : "txs"
                return "\(balanceText) \u{00B7} \(result.transactionCount) \(txWord)"
            }
            return balanceText
        }()

        return Button {
            if isSelected {
                selectedTypes.remove(result.scriptType)
            } else {
                selectedTypes.insert(result.scriptType)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isSelected ? WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme) : Color.secondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(result.scriptType.shortName)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("(\(prefix))")
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Text(activityLabel)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(result.hasActivity ? .primary : .secondary)
                }

                Spacer(minLength: 8)

                if result.hasActivity {
                    WalletStatusBadge("Active", tone: .emerald, size: .compact)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 56, alignment: .leading)
            .background(isSelected ? activeAccent.opacity(0.09) : WalletTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                    .strokeBorder(isSelected ? activeAccent.opacity(0.55) : WalletTheme.cardBorder, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isImporting)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(result.scriptType.displayName), \(prefix), \(activityLabel)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func confirmSelection() {
        let chosen = orderedSelectedTypes
        guard !chosen.isEmpty, !isImporting else { return }
        if chosen.count == 1 {
            onSelectSingle(chosen[0])
            return
        }
        isImporting = true
        errorMessage = nil
        Task {
            do {
                try await onImportMultiple(chosen)
            } catch {
                errorMessage = UserFacingError.message(for: error)
            }
            isImporting = false
        }
    }
}
