import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private enum CreateSeedStage: Int {
    case setup = 0
    case backup = 1
    case verify = 2
}

private enum CreateSeedPassphraseField: Hashable {
    case primary
    case confirm
    case verify
}

private enum CreateSeedScrollTarget: Hashable {
    case top
    case advancedOptions
    case passphraseSection
    case passphrasePrimary
    case passphraseConfirm
    case verifyPassphrase
}

/// Guided 4-step wallet creation:
/// 1. Setup — choose recovery phrase length (24 or 12 words) with optional Address Format (Native SegWit / Taproot) and BIP39 passphrase tucked cleanly under Advanced options before generating words
/// 2. Backup — reveal and write down words on paper (paginated 1–12 / 13–24 on compact widths for 24-word phrases)
/// 3. Verify — focused one-at-a-time backup quiz (plus passphrase confirmation when enabled) before anything is saved
/// 4. Confirm — verify first receive address, name the wallet, and open it (`ConfirmAddressView`)
struct CreateSeedView: View {
    let onContinue: () -> Void

    private typealias Stage = CreateSeedStage
    private typealias PassphraseField = CreateSeedPassphraseField
    private typealias ScrollTarget = CreateSeedScrollTarget

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @State private var measuredWidth: CGFloat = 820
    #else
    @State private var measuredWidth: CGFloat = 390
    #endif
    @State private var stage: Stage = .setup
    @State private var stepTransitionForward = true
    @State private var wordCount: Int = 24
    @State private var generatedWords: [String] = []
    @State private var isRevealed = false
    @State private var hasRevealedWords = false
    @State private var needsBackupReview = false
    @State private var activeWordPage: Int = 0
    @State private var hasViewedSecondHalf = false
    @State private var showRegenerateConfirmation = false

    @State private var showAdvancedOptions = false
    @State private var selectedScriptType: WatchOnlyScriptType = .bip84NativeSegwit
    @State private var usePassphrase = false
    @State private var passphraseInput = ""
    @State private var confirmPassphraseInput = ""
    @State private var showPassphrase = false

    @State private var quiz: BackupQuiz?
    @State private var verifyIndex: Int = 0
    @State private var verifyTransitionForward = true
    @State private var answers: [Int: String] = [:]
    @State private var quizFailed = false
    @State private var quizFailures = 0
    @State private var passphraseRecheck = ""
    @State private var showPassphraseRecheck = false
    @State private var errorMessage: String?
    @State private var errorRevision: Int = 0
    @FocusState private var focusedPassphraseField: PassphraseField?
    #if os(iOS)
    @State private var keyboardHeight: CGFloat = 0
    #endif
    @State private var passphraseScrollTask: Task<Void, Never>?
    @State private var autoAdvanceTask: Task<Void, Never>?

    private let stepTitles = ["Setup", "Backup", "Verify", "Confirm"]

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: walletStore.serverConfig.network, colorScheme: colorScheme)
    }

    private var isVoiceOverRunning: Bool {
        #if os(iOS)
        UIAccessibility.isVoiceOverRunning
        #elseif os(macOS)
        NSWorkspace.shared.isVoiceOverEnabled
        #else
        false
        #endif
    }

    private var isSoftwareKeyboardOpen: Bool {
        #if os(iOS)
        keyboardHeight > 0
        #else
        false
        #endif
    }

    private var passphraseBottomClearance: CGFloat {
        #if os(iOS)
        guard focusedPassphraseField != nil else { return 0 }
        return max(300, keyboardHeight * 0.9)
        #else
        return 0
        #endif
    }

    private var isPassphraseValid: Bool {
        guard usePassphrase else { return true }
        guard !passphraseInput.isEmpty else { return false }
        guard !passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return BIP39Validator.normalizePassphrase(passphraseInput)
            == BIP39Validator.normalizePassphrase(confirmPassphraseInput)
    }

    /// Inline validation error shown only after the user enters invalid input (never before typing).
    private var visiblePassphraseWarning: String? {
        guard usePassphrase else { return nil }
        if !passphraseInput.isEmpty && passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "A passphrase can't be only spaces."
        }
        if !confirmPassphraseInput.isEmpty
            && BIP39Validator.normalizePassphrase(passphraseInput) != BIP39Validator.normalizePassphrase(confirmPassphraseInput)
        {
            return "The two passphrases don't match yet."
        }
        return nil
    }

    private var canStartVerification: Bool {
        hasRevealedWords && !needsBackupReview && hasViewedSecondHalf && !generatedWords.isEmpty
    }

    private var totalVerifyChecks: Int {
        guard let quiz else { return 0 }
        return quiz.questions.count + (usePassphrase ? 1 : 0)
    }

    private var currentVerifyCheckAnswered: Bool {
        guard let quiz, totalVerifyChecks > 0 else { return false }
        if quiz.questions.indices.contains(verifyIndex) {
            let position = quiz.questions[verifyIndex].position
            return answers[position] != nil
        }
        return !passphraseRecheck.isEmpty
    }

    private var canSubmitVerification: Bool {
        guard let quiz, !quiz.questions.isEmpty else { return false }
        return quiz.questions.allSatisfy { answers[$0.position] != nil }
            && (!usePassphrase || !passphraseRecheck.isEmpty)
    }

    private var stageTransition: AnyTransition {
        if reduceMotion {
            return .identity
        }
        if stepTransitionForward {
            return .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            )
        }
        return .asymmetric(
            insertion: .move(edge: .leading).combined(with: .opacity),
            removal: .move(edge: .trailing).combined(with: .opacity)
        )
    }

    private var leadingBackTitle: String? {
        switch stage {
        case .setup: return nil
        case .backup: return "Setup"
        case .verify: return "Backup"
        }
    }

    var body: some View {
        let viewport = WalletViewport(width: measuredWidth)
        let isCompact = viewport.isCompact
        let needsWordPagination = isCompact && generatedWords.count == 24
        let maxCardWidth: CGFloat = (stage == .backup && isRevealed && generatedWords.count >= 24 && measuredWidth >= 780)
            ? WalletContentWidth.wide
            : WalletContentWidth.standard
        let showCompactStickyFooter = isCompact
            && !isSoftwareKeyboardOpen
            && shouldShowBottomCTA

        ZStack {
            BreakerCanvasBackground(accent: activeAccent)

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(spacing: viewport.sectionSpacing) {
                        WalletCard(padding: isCompact ? 18 : 28) {
                            VStack(alignment: .leading, spacing: isCompact ? 18 : 22) {
                                WizardStepBar(
                                    steps: stepTitles,
                                    currentIndex: stage.rawValue,
                                    accent: activeAccent
                                )
                                Divider().opacity(0.5)

                                if let errorMessage {
                                    InfoCallout(style: .danger, message: errorMessage)
                                }

                                Group {
                                    switch stage {
                                    case .setup:
                                        CreateSeedSetupStageView(
                                            isCompact: isCompact,
                                            activeNetwork: walletStore.serverConfig.network,
                                            activeAccent: activeAccent,
                                            isPassphraseValid: isPassphraseValid,
                                            visiblePassphraseWarning: visiblePassphraseWarning,
                                            existingViewedWordCount: (hasRevealedWords && !generatedWords.isEmpty && generatedWords.count != wordCount) ? generatedWords.count : nil,
                                            wordCount: $wordCount,
                                            showAdvancedOptions: $showAdvancedOptions,
                                            selectedScriptType: $selectedScriptType,
                                            usePassphrase: $usePassphrase,
                                            passphraseInput: $passphraseInput,
                                            confirmPassphraseInput: $confirmPassphraseInput,
                                            showPassphrase: $showPassphrase,
                                            focusedPassphraseField: $focusedPassphraseField,
                                            onContinue: { advanceToBackup() }
                                        )
                                        .transition(stageTransition)

                                    case .backup:
                                        CreateSeedBackupStageView(
                                            availableWidth: min(measuredWidth, maxCardWidth) - (isCompact ? 68 : 112),
                                            isCompact: isCompact,
                                            needsWordPagination: needsWordPagination,
                                            activeAccent: activeAccent,
                                            wordCount: wordCount,
                                            selectedScriptType: selectedScriptType,
                                            generatedWords: generatedWords,
                                            usePassphrase: usePassphrase,
                                            hasRevealedWords: hasRevealedWords,
                                            canStartVerification: canStartVerification,
                                            isRevealed: $isRevealed,
                                            activeWordPage: $activeWordPage,
                                            hasViewedSecondHalf: $hasViewedSecondHalf,
                                            onReveal: { revealWords(needsWordPagination: needsWordPagination) },
                                            onRequestRegenerate: { requestRegenerate() },
                                            onStartVerification: { startVerification() }
                                        )
                                        .transition(stageTransition)

                                    case .verify:
                                        CreateSeedVerifyStageView(
                                            isCompact: isCompact,
                                            activeAccent: activeAccent,
                                            quiz: quiz,
                                            usePassphrase: usePassphrase,
                                            verifyIndex: verifyIndex,
                                            totalChecks: totalVerifyChecks,
                                            transitionForward: verifyTransitionForward,
                                            currentCheckAnswered: currentVerifyCheckAnswered,
                                            canSubmit: canSubmitVerification,
                                            answers: answers,
                                            quizFailed: quizFailed,
                                            quizFailures: quizFailures,
                                            passphraseRecheck: $passphraseRecheck,
                                            showPassphraseRecheck: $showPassphraseRecheck,
                                            focusedPassphraseField: $focusedPassphraseField,
                                            onSelectOption: { position, option in
                                                selectQuizOption(position: position, option: option)
                                            },
                                            onPreviousCheck: { stepVerifyBackward() },
                                            onNextCheck: { stepVerifyForward() },
                                            onFinishVerification: {
                                                if let quiz {
                                                    finishVerification(quiz: quiz)
                                                }
                                            }
                                        )
                                        .transition(stageTransition)
                                    }
                                }
                            }
                        }
                    }
                    .id(CreateSeedScrollTarget.top)
                    .padding(viewport.screenPadding)
                    .padding(.bottom, passphraseBottomClearance)
                    .frame(maxWidth: maxCardWidth)
                    .frame(maxWidth: .infinity)
                    .sensitiveContentGuard(
                        secretLabel: "recovery words",
                        isActive: true
                    )
                }
                #if os(iOS)
                .modifier(CreateSeedScrollModifier(
                    stage: stage,
                    isRevealed: isRevealed,
                    activeWordPage: activeWordPage,
                    verifyIndex: verifyIndex,
                    quizFailures: quizFailures,
                    errorMessage: errorMessage,
                    errorRevision: errorRevision,
                    showAdvancedOptions: showAdvancedOptions,
                    focusedPassphraseField: $focusedPassphraseField,
                    usePassphrase: usePassphrase,
                    keyboardHeight: $keyboardHeight,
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
                .modifier(CreateSeedScrollModifier(
                    stage: stage,
                    isRevealed: isRevealed,
                    activeWordPage: activeWordPage,
                    verifyIndex: verifyIndex,
                    quizFailures: quizFailures,
                    errorMessage: errorMessage,
                    errorRevision: errorRevision,
                    showAdvancedOptions: showAdvancedOptions,
                    focusedPassphraseField: $focusedPassphraseField,
                    usePassphrase: usePassphrase,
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
        .safeAreaInset(edge: .bottom) {
            if showCompactStickyFooter {
                compactStickyFooter(needsWordPagination: needsWordPagination)
            }
        }
        .navigationBarBackButtonHidden(stage != .setup)
        .toolbar {
            if let backTitle = leadingBackTitle {
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        handleLeadingBack()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.body.weight(.semibold))
                            Text(backTitle)
                                .font(.body.weight(.medium))
                        }
                        .foregroundStyle(accentTextColor)
                    }
                    .accessibilityLabel("Back to \(backTitle)")
                }
                #elseif os(macOS)
                ToolbarItem(placement: .navigation) {
                    Button {
                        handleLeadingBack()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                            Text(backTitle)
                        }
                    }
                    .accessibilityLabel("Back to \(backTitle)")
                }
                #endif
            }
        }
        .alert("Generate new recovery words?", isPresented: $showRegenerateConfirmation) {
            Button("Generate New Words", role: .destructive) {
                regenerate()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your current \(wordCount) words will be replaced. Only do this if you haven't finished writing them down.")
        }
        .onChange(of: isCompact) { _, nowCompact in
            if !nowCompact && isRevealed {
                hasViewedSecondHalf = true
            }
        }
        .onChange(of: passphraseRecheck) { _, _ in
            if stage == .verify && errorMessage != nil {
                errorMessage = nil
            }
        }
        .modifier(CreateSeedLifecycleModifier(
            measuredWidth: $measuredWidth,
            stage: $stage,
            focusedPassphraseField: $focusedPassphraseField,
            onClearSecrets: { clearSecrets() },
            onResetVerifyToBackup: {
                autoAdvanceTask?.cancel()
                autoAdvanceTask = nil
                quiz = nil
                answers = [:]
                verifyIndex = 0
                passphraseRecheck = ""
                showPassphraseRecheck = false
                quizFailed = false
                quizFailures = 0
                needsBackupReview = false
                errorMessage = nil
                isRevealed = false
                activeWordPage = 0
                stepTransitionForward = false
                stage = .backup
            },
            onHideSecrets: {
                isRevealed = false
                showPassphrase = false
                showPassphraseRecheck = false
            },
            onDisappearCleanup: {
                passphraseScrollTask?.cancel()
                passphraseScrollTask = nil
                autoAdvanceTask?.cancel()
                autoAdvanceTask = nil
                focusedPassphraseField = nil
                #if os(iOS)
                keyboardHeight = 0
                #endif
                isRevealed = false
                showPassphrase = false
                showPassphraseRecheck = false
                if walletStore.pendingConfirmation == nil {
                    clearSecrets()
                }
            }
        ))
    }

    // MARK: Compact Sticky Footer

    private var shouldShowBottomCTA: Bool {
        switch stage {
        case .setup:
            return true
        case .backup:
            return isRevealed || canStartVerification
        case .verify:
            return quiz != nil && totalVerifyChecks > 0
        }
    }

    @ViewBuilder
    private func compactStickyFooter(needsWordPagination: Bool) -> some View {
        WalletStickyFooterBar(
            maxWidth: WalletContentWidth.standard,
            horizontalPadding: 16,
            topPadding: 10,
            bottomPadding: 10
        ) {
            switch stage {
            case .setup:
                Button {
                    advanceToBackup()
                } label: {
                    HStack(spacing: 6) {
                        Text("Continue")
                        Image(systemName: "arrow.right")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
                .buttonStyle(WalletPrimaryButtonStyle(height: 52, accent: activeAccent))
                .disabled(!isPassphraseValid)

            case .backup:
                if isRevealed && needsWordPagination && activeWordPage == 0 && !hasViewedSecondHalf {
                    Button {
                        advanceToSecondWordPage()
                    } label: {
                        HStack(spacing: 6) {
                            Text("Next: Words 13\u{2013}24")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 52, accent: activeAccent))
                } else {
                    Button {
                        startVerification()
                    } label: {
                        HStack(spacing: 6) {
                            Text("I've Written Them Down")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 52, accent: activeAccent))
                    .disabled(!canStartVerification)
                }

            case .verify:
                if verifyIndex < totalVerifyChecks - 1 {
                    Button {
                        stepVerifyForward()
                    } label: {
                        HStack(spacing: 6) {
                            Text("Next")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 52, accent: activeAccent))
                    .disabled(!currentVerifyCheckAnswered)
                } else {
                    Button {
                        if let quiz {
                            finishVerification(quiz: quiz)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("Verify Backup")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 52, accent: activeAccent))
                    .disabled(!canSubmitVerification)
                }
            }
        }
    }

    // MARK: Actions & Transitions

    private func handleLeadingBack() {
        switch stage {
        case .setup:
            break
        case .backup:
            returnToSetup()
        case .verify:
            returnToBackup()
        }
    }

    private func advanceToBackup() {
        guard isPassphraseValid else { return }
        focusedPassphraseField = nil
        WalletKeyboard.dismiss()
        errorMessage = nil
        if generatedWords.count != wordCount {
            regenerate()
        } else {
            isRevealed = false
            activeWordPage = 0
        }
        stepTransitionForward = true
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            stage = .backup
        }
    }

    private func returnToSetup() {
        focusedPassphraseField = nil
        WalletKeyboard.dismiss()
        errorMessage = nil
        isRevealed = false
        stepTransitionForward = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            stage = .setup
        }
    }

    private func revealWords(needsWordPagination: Bool) {
        if generatedWords.count != wordCount {
            regenerate()
        }
        errorMessage = nil
        isRevealed = true
        hasRevealedWords = true
        needsBackupReview = false
        if !needsWordPagination {
            hasViewedSecondHalf = true
        }
    }

    private func advanceToSecondWordPage() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            activeWordPage = 1
            hasViewedSecondHalf = true
        }
        triggerLightHaptic()
    }

    private func requestRegenerate() {
        if hasRevealedWords {
            showRegenerateConfirmation = true
        } else {
            regenerate()
        }
    }

    private func regenerate() {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        let phrase = walletStore.generateNewMnemonic(wordCount: wordCount)
        generatedWords = phrase.split(separator: " ").map(String.init)
        isRevealed = false
        hasRevealedWords = false
        needsBackupReview = false
        activeWordPage = 0
        hasViewedSecondHalf = false
        quiz = nil
        verifyIndex = 0
        answers = [:]
        quizFailed = false
        quizFailures = 0
        errorMessage = nil
    }

    private func startVerification() {
        guard canStartVerification else { return }
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        focusedPassphraseField = nil
        WalletKeyboard.dismiss()
        quiz = BackupQuiz(words: generatedWords)
        verifyIndex = 0
        verifyTransitionForward = true
        answers = [:]
        quizFailed = false
        quizFailures = 0
        needsBackupReview = false
        errorMessage = nil
        passphraseRecheck = ""
        showPassphraseRecheck = false
        isRevealed = false
        stepTransitionForward = true
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            stage = .verify
        }
    }

    private func returnToBackup() {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        focusedPassphraseField = nil
        WalletKeyboard.dismiss()
        answers = [:]
        verifyIndex = 0
        passphraseRecheck = ""
        showPassphraseRecheck = false
        quizFailed = false
        errorMessage = nil
        isRevealed = false
        activeWordPage = 0
        stepTransitionForward = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            stage = .backup
        }
    }

    private func selectQuizOption(position: Int, option: String) {
        guard stage == .verify,
              let quiz,
              quiz.questions.indices.contains(verifyIndex),
              quiz.questions[verifyIndex].position == position
        else {
            return
        }
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        answers[position] = option
        quizFailed = false
        errorMessage = nil
        triggerLightHaptic()

        let currentIndex = verifyIndex
        let currentFailures = quizFailures
        guard currentIndex < totalVerifyChecks - 1, !isVoiceOverRunning else { return }
        let delay: UInt64 = reduceMotion ? 140_000_000 : 280_000_000
        autoAdvanceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled,
                  stage == .verify,
                  verifyIndex == currentIndex,
                  quizFailures == currentFailures,
                  self.quiz?.questions.indices.contains(currentIndex) == true,
                  self.quiz?.questions[currentIndex].position == position
            else {
                return
            }
            verifyTransitionForward = true
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                verifyIndex = currentIndex + 1
            }
        }
    }

    private func stepVerifyForward() {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        guard verifyIndex < totalVerifyChecks - 1, currentVerifyCheckAnswered else { return }
        verifyTransitionForward = true
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            verifyIndex += 1
        }
    }

    private func stepVerifyBackward() {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        guard verifyIndex > 0 else { return }
        focusedPassphraseField = nil
        WalletKeyboard.dismiss()
        verifyTransitionForward = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            verifyIndex -= 1
        }
    }

    private func presentError(_ message: String) {
        errorMessage = message
        errorRevision &+= 1
    }

    private func finishVerification(quiz: BackupQuiz) {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        focusedPassphraseField = nil
        WalletKeyboard.dismiss()
        errorMessage = nil
        if usePassphrase {
            let expected = BIP39Validator.normalizePassphrase(passphraseInput)
            let typed = BIP39Validator.normalizePassphrase(passphraseRecheck)
            guard expected == typed else {
                presentError("That passphrase doesn't match the one you set in Step 1.")
                return
            }
        }
        guard quiz.isPassed(answers: answers) else {
            quizFailed = true
            quizFailures += 1
            answers = [:]
            passphraseRecheck = ""
            showPassphraseRecheck = false
            verifyTransitionForward = false
            if quizFailures >= 2 {
                verifyIndex = 0
                isRevealed = false
                needsBackupReview = true
                hasViewedSecondHalf = false
                activeWordPage = 0
                stepTransitionForward = false
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                    stage = .backup
                }
                presentError("Review your written recovery words before trying verification again.")
            } else {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    verifyIndex = 0
                    self.quiz = BackupQuiz(words: generatedWords)
                }
            }
            return
        }
        let joined = generatedWords.joined(separator: " ")
        let optionalPassphrase = (usePassphrase && !passphraseInput.isEmpty) ? passphraseInput : nil
        do {
            let firstAddress = try walletStore.previewFirstAddress(
                mnemonic: joined,
                passphrase: optionalPassphrase,
                scriptType: selectedScriptType
            )
            try walletStore.stagePendingConfirmation(
                mnemonic: joined,
                passphrase: optionalPassphrase,
                scriptType: selectedScriptType,
                firstAddress: firstAddress,
                isNewWallet: true
            )
            errorMessage = nil
            onContinue()
        } catch {
            presentError(UserFacingError.message(for: error))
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

    private func clearSecrets() {
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        generatedWords = []
        showAdvancedOptions = false
        selectedScriptType = .bip84NativeSegwit
        usePassphrase = false
        passphraseInput = ""
        confirmPassphraseInput = ""
        showPassphrase = false
        isRevealed = false
        quiz = nil
        verifyIndex = 0
        answers = [:]
        passphraseRecheck = ""
        showPassphraseRecheck = false
        quizFailed = false
        quizFailures = 0
        errorMessage = nil
        hasRevealedWords = false
        needsBackupReview = false
        hasViewedSecondHalf = false
        activeWordPage = 0
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

// MARK: - Extracted CreateSeedView Modifiers

private struct CreateSeedScrollModifier: ViewModifier {
    let stage: CreateSeedStage
    let isRevealed: Bool
    let activeWordPage: Int
    let verifyIndex: Int
    let quizFailures: Int
    let errorMessage: String?
    let errorRevision: Int
    let showAdvancedOptions: Bool
    var focusedPassphraseField: FocusState<CreateSeedPassphraseField?>.Binding
    let usePassphrase: Bool
    #if os(iOS)
    @Binding var keyboardHeight: CGFloat
    #endif
    let onScheduleScroll: (CreateSeedScrollTarget, UnitPoint, UInt64) -> Void
    let onCancelScrollTask: () -> Void

    private func scrollTarget(for field: CreateSeedPassphraseField) -> CreateSeedScrollTarget {
        switch field {
        case .primary: return .passphrasePrimary
        case .confirm: return .passphraseConfirm
        case .verify: return .verifyPassphrase
        }
    }

    private func postVoiceOverScreenChangedIfNeeded() {
        #if os(iOS)
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
        #endif
    }

    private func postVoiceOverAnnouncementIfNeeded(_ message: String) {
        #if os(iOS)
        if UIAccessibility.isVoiceOverRunning {
            let attributed = NSAttributedString(
                string: message,
                attributes: [.accessibilitySpeechQueueAnnouncement: true]
            )
            UIAccessibility.post(notification: .announcement, argument: attributed)
        }
        #elseif os(macOS)
        if NSWorkspace.shared.isVoiceOverEnabled, let window = NSApp.keyWindow ?? NSApp.mainWindow {
            NSAccessibility.post(
                element: window,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
        #endif
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: stage) { _, _ in
                onScheduleScroll(.top, .top, 20_000_000)
                postVoiceOverScreenChangedIfNeeded()
            }
            .onChange(of: activeWordPage) { _, _ in
                if stage == .backup && isRevealed {
                    onScheduleScroll(.top, .top, 20_000_000)
                    postVoiceOverScreenChangedIfNeeded()
                }
            }
            .onChange(of: verifyIndex) { _, _ in
                if stage == .verify {
                    onScheduleScroll(.top, .top, 20_000_000)
                    postVoiceOverScreenChangedIfNeeded()
                }
            }
            .onChange(of: quizFailures) { _, failures in
                guard failures > 0, stage == .verify else { return }
                onScheduleScroll(.top, .top, 20_000_000)
                postVoiceOverAnnouncementIfNeeded(
                    "One or more words didn't match. Check your paper backup and try again."
                )
            }
            .onChange(of: errorRevision) { _, _ in
                if let errorMessage, !errorMessage.isEmpty {
                    onScheduleScroll(.top, .top, 20_000_000)
                    postVoiceOverAnnouncementIfNeeded(errorMessage)
                }
            }
            .onChange(of: showAdvancedOptions) { _, expanded in
                if expanded {
                    onScheduleScroll(.advancedOptions, .center, 60_000_000)
                } else if focusedPassphraseField.wrappedValue == .primary || focusedPassphraseField.wrappedValue == .confirm {
                    focusedPassphraseField.wrappedValue = nil
                }
            }
            .onChange(of: focusedPassphraseField.wrappedValue) { _, newField in
                if let newField {
                    #if os(iOS)
                    if keyboardHeight > 0 {
                        onScheduleScroll(scrollTarget(for: newField), UnitPoint(x: 0.5, y: 0.22), 60_000_000)
                    }
                    #else
                    onScheduleScroll(scrollTarget(for: newField), UnitPoint(x: 0.5, y: 0.22), 60_000_000)
                    #endif
                } else {
                    onCancelScrollTask()
                }
            }
            .onChange(of: usePassphrase) { _, enabled in
                if enabled {
                    onScheduleScroll(.passphraseSection, .center, 60_000_000)
                } else if focusedPassphraseField.wrappedValue == .primary || focusedPassphraseField.wrappedValue == .confirm {
                    focusedPassphraseField.wrappedValue = nil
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
                if let activeField = focusedPassphraseField.wrappedValue {
                    onScheduleScroll(scrollTarget(for: activeField), UnitPoint(x: 0.5, y: 0.22), 20_000_000)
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

private struct CreateSeedLifecycleModifier: ViewModifier {
    @Binding var measuredWidth: CGFloat
    @Binding var stage: CreateSeedStage
    var focusedPassphraseField: FocusState<CreateSeedPassphraseField?>.Binding
    let onClearSecrets: () -> Void
    let onResetVerifyToBackup: () -> Void
    let onHideSecrets: () -> Void
    let onDisappearCleanup: () -> Void

    @EnvironmentObject private var walletStore: WalletStore

    func body(content: Content) -> some View {
        content
            .modifier(OnboardingWidthMeasureModifier(measuredWidth: $measuredWidth))
            .keyboardDismissible {
                focusedPassphraseField.wrappedValue = nil
            }
            .navigationTitle("Create Wallet")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .onChange(of: walletStore.hasWallet) { _, hasWallet in
                if hasWallet { onClearSecrets() }
            }
            .onChange(of: walletStore.activeWalletID) { _, _ in
                onClearSecrets()
            }
            .onChange(of: walletStore.pendingConfirmation) { wasPending, isPending in
                if wasPending != nil && isPending == nil && stage == .verify {
                    onResetVerifyToBackup()
                }
            }
            .hideSecretsWhenLeaving {
                onHideSecrets()
            }
            .onDisappear {
                onDisappearCleanup()
            }
    }
}

// MARK: - Step 1: Setup

private struct CreateSeedSetupStageView: View {
    let isCompact: Bool
    let activeNetwork: AppNetwork
    let activeAccent: Color
    let isPassphraseValid: Bool
    let visiblePassphraseWarning: String?
    let existingViewedWordCount: Int?
    @Binding var wordCount: Int
    @Binding var showAdvancedOptions: Bool
    @Binding var selectedScriptType: WatchOnlyScriptType
    @Binding var usePassphrase: Bool
    @Binding var passphraseInput: String
    @Binding var confirmPassphraseInput: String
    @Binding var showPassphrase: Bool
    var focusedPassphraseField: FocusState<CreateSeedPassphraseField?>.Binding
    let onContinue: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var phraseLengthCaption: String {
        wordCount == 24
            ? "Recommended. Maximum security for long-term storage."
            : "Shorter to write down and widely supported."
    }

    private var addressFormatCaption: String {
        selectedScriptType == .bip86Taproot
            ? "Taproot (\(selectedScriptType.addressPrefixHint(for: activeNetwork))). Modern format with smaller single-sig transactions."
            : "Default (\(selectedScriptType.addressPrefixHint(for: activeNetwork))). Widest compatibility across wallets and services."
    }

    private var hasCustomizedAdvancedOptions: Bool {
        selectedScriptType != .bip84NativeSegwit || usePassphrase
    }

    private var advancedOptionsSummary: String {
        let formatLabel = selectedScriptType == .bip86Taproot ? "Taproot" : "Native SegWit"
        let passphraseLabel = usePassphrase ? "Passphrase enabled" : "No passphrase"
        return "\(formatLabel) \u{00B7} \(passphraseLabel)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Set up your wallet")
                    .font(.title2.weight(.bold))
                Text("Your recovery phrase is generated offline on this device. Have pen and paper ready before continuing.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                WalletSectionLabel("Recovery Phrase")

                BreakerSegmentedPill(
                    options: [
                        (24, "24 words"),
                        (12, "12 words"),
                    ],
                    selection: $wordCount,
                    activeTint: activeAccent
                )

                Text(phraseLengthCaption)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let existingViewedWordCount {
                    Text("Continuing will replace the \(existingViewedWordCount) words you viewed with \(wordCount) new words.")
                        .font(.footnote)
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        showAdvancedOptions.toggle()
                    }
                } label: {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    Text("Advanced options")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: true, vertical: false)

                                    if hasCustomizedAdvancedOptions {
                                        WalletStatusBadge(
                                            "Custom",
                                            tone: .custom(activeAccent),
                                            size: .compact
                                        )
                                    }
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Advanced options")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)

                                    if hasCustomizedAdvancedOptions {
                                        WalletStatusBadge(
                                            "Custom",
                                            tone: .custom(activeAccent),
                                            size: .compact
                                        )
                                    }
                                }
                            }

                            Text(advancedOptionsSummary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)

                        Image(systemName: "chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showAdvancedOptions ? 180 : 0))
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Advanced options, \(advancedOptionsSummary)")
                .accessibilityValue(showAdvancedOptions ? "Expanded" : "Collapsed")
                .accessibilityHint(showAdvancedOptions ? "Collapses address format and passphrase options" : "Expands address format and passphrase options")

                if !showAdvancedOptions && usePassphrase && !isPassphraseValid {
                    Text("Passphrase incomplete. Open advanced options to finish or turn it off.")
                        .font(.footnote)
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if showAdvancedOptions {
                    Divider().opacity(0.5)

                    VStack(alignment: .leading, spacing: 8) {
                        WalletSectionLabel("Address Format")

                        BreakerSegmentedPill(
                            options: [
                                (
                                    WatchOnlyScriptType.bip84NativeSegwit,
                                    isCompact
                                        ? "SegWit (\(WatchOnlyScriptType.bip84NativeSegwit.shortPrefixToken(for: activeNetwork)))"
                                        : "Native SegWit (\(WatchOnlyScriptType.bip84NativeSegwit.shortPrefixToken(for: activeNetwork)))"
                                ),
                                (
                                    WatchOnlyScriptType.bip86Taproot,
                                    "Taproot (\(WatchOnlyScriptType.bip86Taproot.shortPrefixToken(for: activeNetwork)))"
                                ),
                            ],
                            selection: $selectedScriptType,
                            activeTint: activeAccent
                        )

                        Text(addressFormatCaption)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider().opacity(0.5)

                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Passphrase (optional)")
                                    .font(.body.weight(.semibold))
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("Adds an extra secret word on top of your recovery phrase.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Spacer(minLength: 8)

                            Toggle(
                                "Optional passphrase",
                                isOn: Binding(
                                    get: { usePassphrase },
                                    set: { newValue in
                                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                            usePassphrase = newValue
                                            if !newValue {
                                                passphraseInput = ""
                                                confirmPassphraseInput = ""
                                                showPassphrase = false
                                            }
                                        }
                                    }
                                )
                            )
                            .labelsHidden()
                            .tint(activeAccent)
                        }

                        if usePassphrase {
                            InfoCallout(
                                style: .warning,
                                message: "You need both your recovery words and this exact passphrase to restore. A forgotten passphrase cannot be recovered."
                            )

                            CreateSeedPassphraseInputRow(
                                placeholder: "Passphrase",
                                text: $passphraseInput,
                                showText: $showPassphrase,
                                field: .primary,
                                isCompact: isCompact,
                                submitLabel: .next,
                                showToggle: true,
                                focusedPassphraseField: focusedPassphraseField,
                                onSubmit: {
                                    focusedPassphraseField.wrappedValue = .confirm
                                }
                            )
                            .id(CreateSeedScrollTarget.passphrasePrimary)

                            CreateSeedPassphraseInputRow(
                                placeholder: "Confirm passphrase",
                                text: $confirmPassphraseInput,
                                showText: $showPassphrase,
                                field: .confirm,
                                isCompact: isCompact,
                                submitLabel: .done,
                                showToggle: false,
                                focusedPassphraseField: focusedPassphraseField,
                                onSubmit: {
                                    focusedPassphraseField.wrappedValue = nil
                                    WalletKeyboard.dismiss()
                                }
                            )
                            .id(CreateSeedScrollTarget.passphraseConfirm)

                            if !passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && BIP39Validator.passphraseHasEdgeWhitespace(passphraseInput)
                            {
                                Text("Starts or ends with a space. Spaces are part of your passphrase.")
                                    .font(.footnote)
                                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            if let visiblePassphraseWarning {
                                Text(visiblePassphraseWarning)
                                    .font(.footnote)
                                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                                    .fixedSize(horizontal: false, vertical: true)
                            } else if passphraseInput.isEmpty {
                                Text("Enter and confirm a passphrase, or turn this option off to continue.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .id(CreateSeedScrollTarget.passphraseSection)
                }
            }
            .padding(14)
            .background(WalletTheme.recessedBackground)
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
            )
            .id(CreateSeedScrollTarget.advancedOptions)

            if !isCompact {
                HStack {
                    Spacer()
                    Button(action: onContinue) {
                        HStack(spacing: 6) {
                            Text("Continue")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 14, weight: .semibold))
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(fullWidth: false, accent: activeAccent))
                    .frame(minWidth: 160)
                    .disabled(!isPassphraseValid)
                }
            }
        }
    }
}

// MARK: - Step 2: Backup (Write Down Words)

private struct CreateSeedBackupStageView: View {
    let availableWidth: CGFloat
    let isCompact: Bool
    let needsWordPagination: Bool
    let activeAccent: Color
    let wordCount: Int
    let selectedScriptType: WatchOnlyScriptType
    let generatedWords: [String]
    let usePassphrase: Bool
    let hasRevealedWords: Bool
    let canStartVerification: Bool
    @Binding var isRevealed: Bool
    @Binding var activeWordPage: Int
    @Binding var hasViewedSecondHalf: Bool
    let onReveal: () -> Void
    let onRequestRegenerate: () -> Void
    let onStartVerification: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var accentText: Color {
        WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme)
    }

    private var customOptionBadgeText: String? {
        switch (selectedScriptType == .bip86Taproot, usePassphrase) {
        case (true, true):
            return "Taproot \u{00B7} Passphrase enabled"
        case (true, false):
            return "Taproot"
        case (false, true):
            return "Passphrase enabled \u{00B7} write it down too"
        case (false, false):
            return nil
        }
    }

    private var displayedWords: [String] {
        guard needsWordPagination, generatedWords.count == 24 else {
            return generatedWords
        }
        return activeWordPage == 0
            ? Array(generatedWords.prefix(12))
            : Array(generatedWords.suffix(12))
    }

    private var displayedStartNumber: Int {
        guard needsWordPagination, generatedWords.count == 24 else { return 1 }
        return activeWordPage == 0 ? 1 : 13
    }

    private var wordPageBinding: Binding<Int> {
        Binding(
            get: { activeWordPage },
            set: { nextPage in
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    activeWordPage = nextPage
                    if nextPage == 1 {
                        hasViewedSecondHalf = true
                    }
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Write down your \(wordCount) words")
                    .font(.title2.weight(.bold))
                Text("Write them on paper in exact order. Deleting Breaker permanently removes this wallet from your device, so your paper backup is the only way to restore funds.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let customOptionBadgeText {
                    WalletStatusBadge(
                        customOptionBadgeText,
                        tone: .custom(activeAccent),
                        size: .regular,
                        systemImage: usePassphrase ? "lock.fill" : "slider.horizontal.3"
                    )
                    .padding(.top, 2)
                }
            }

            if !isRevealed {
                privacyGateCard
            } else {
                revealedWordsSection
            }

            if !isCompact && (isRevealed || canStartVerification) {
                HStack {
                    Spacer()
                    Button(action: onStartVerification) {
                        HStack(spacing: 6) {
                            Text("I've Written Them Down")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 14, weight: .semibold))
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(fullWidth: false, accent: activeAccent))
                    .disabled(!canStartVerification)
                }
            }
        }
    }

    private var privacyGateCard: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(activeAccent.opacity(colorScheme == .dark ? 0.14 : 0.11))
                    .frame(width: 52, height: 52)
                    .overlay(
                        Circle()
                            .strokeBorder(activeAccent.opacity(0.30), lineWidth: 1)
                    )
                Image(systemName: hasRevealedWords ? "lock.fill" : "eye.slash.fill")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(accentText)
            }
            .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(hasRevealedWords ? "Recovery words hidden" : "Ready to view your words?")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                Text("Make sure nobody can see your screen. Never take a screenshot or store these words digitally.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
            }

            Button(action: onReveal) {
                Label(
                    hasRevealedWords ? "Show Words Again" : "Reveal \(wordCount) Words",
                    systemImage: "eye.fill"
                )
            }
            .buttonStyle(WalletPrimaryButtonStyle(height: 48, fullWidth: false, accent: activeAccent))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 28)
        .frame(maxWidth: .infinity)
        .background(WalletTheme.recessedBackground)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
        )
    }

    private var revealedWordsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                WalletActionChip(
                    "Hide",
                    systemImage: "eye.slash",
                    accessibilityLabel: "Hide recovery words"
                ) {
                    isRevealed = false
                }

                Spacer(minLength: 8)

                WalletActionChip(
                    "New Words",
                    systemImage: "arrow.clockwise",
                    accessibilityLabel: "Generate new recovery words"
                ) {
                    onRequestRegenerate()
                }
            }

            if needsWordPagination {
                BreakerSegmentedPill(
                    options: [
                        (0, "Words 1\u{2013}12"),
                        (1, "Words 13\u{2013}24"),
                    ],
                    selection: wordPageBinding,
                    size: .compact,
                    activeTint: activeAccent
                )
            }

            SeedWordGrid(
                words: displayedWords,
                isRevealed: true,
                availableWidth: availableWidth,
                startingNumber: displayedStartNumber
            )

            Label("Never take a screenshot or store these words digitally.", systemImage: "hand.raised.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Step 3: Verify (One-at-a-Time Quiz)

private struct CreateSeedVerifyStageView: View {
    let isCompact: Bool
    let activeAccent: Color
    let quiz: BackupQuiz?
    let usePassphrase: Bool
    let verifyIndex: Int
    let totalChecks: Int
    let transitionForward: Bool
    let currentCheckAnswered: Bool
    let canSubmit: Bool
    let answers: [Int: String]
    let quizFailed: Bool
    let quizFailures: Int
    @Binding var passphraseRecheck: String
    @Binding var showPassphraseRecheck: Bool
    var focusedPassphraseField: FocusState<CreateSeedPassphraseField?>.Binding
    let onSelectOption: (Int, String) -> Void
    let onPreviousCheck: () -> Void
    let onNextCheck: () -> Void
    let onFinishVerification: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var accentText: Color {
        WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme)
    }

    private var questionTransition: AnyTransition {
        if reduceMotion {
            return .identity
        }
        if transitionForward {
            return .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            )
        }
        return .asymmetric(
            insertion: .move(edge: .leading).combined(with: .opacity),
            removal: .move(edge: .trailing).combined(with: .opacity)
        )
    }

    private func isCheckAnswered(_ index: Int, quiz: BackupQuiz) -> Bool {
        if index < quiz.questions.count {
            return answers[quiz.questions[index].position] != nil
        }
        return !passphraseRecheck.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let quiz, totalChecks > 0 {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 8) {
                        Text("Check \(min(verifyIndex + 1, totalChecks)) of \(totalChecks)")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)

                        Spacer(minLength: 8)

                        if verifyIndex > 0 {
                            WalletActionChip(
                                "Previous",
                                systemImage: "chevron.left",
                                accessibilityLabel: "Previous verification check"
                            ) {
                                onPreviousCheck()
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        ForEach(0..<totalChecks, id: \.self) { idx in
                            let isCurrent = idx == verifyIndex
                            let isAnswered = isCheckAnswered(idx, quiz: quiz)
                            Capsule()
                                .fill(
                                    isCurrent
                                        ? activeAccent
                                        : (isAnswered ? activeAccent.opacity(0.42) : WalletTheme.cardBorder)
                                )
                                .frame(height: 4)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .accessibilityHidden(true)
                }

                if quizFailed {
                    InfoCallout(
                        style: .warning,
                        message: "One or more words didn't match. Check your paper backup and try again."
                    )
                }

                Group {
                    if verifyIndex < quiz.questions.count {
                        let question = quiz.questions[verifyIndex]
                        wordQuestionCard(question)
                            .id("verify-word-\(quizFailures)-\(question.position)-\(verifyIndex)")
                            .transition(questionTransition)
                    } else if usePassphrase {
                        passphraseCheckCard
                            .id("verify-passphrase-\(quizFailures)")
                            .transition(questionTransition)
                    }
                }

                if !isCompact {
                    HStack(spacing: 12) {
                        Spacer()

                        if verifyIndex < totalChecks - 1 {
                            Button(action: onNextCheck) {
                                HStack(spacing: 6) {
                                    Text("Next")
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 14, weight: .semibold))
                                }
                            }
                            .buttonStyle(WalletPrimaryButtonStyle(fullWidth: false, accent: activeAccent))
                            .frame(minWidth: 140)
                            .disabled(!currentCheckAnswered)
                        } else {
                            Button(action: onFinishVerification) {
                                HStack(spacing: 6) {
                                    Text("Verify Backup")
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 14, weight: .semibold))
                                }
                            }
                            .buttonStyle(WalletPrimaryButtonStyle(fullWidth: false, accent: activeAccent))
                            .frame(minWidth: 160)
                            .disabled(!canSubmit)
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    private func wordQuestionCard(_ question: BackupQuiz.Question) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                (Text("Select word ") + Text("#\(question.position)").foregroundStyle(accentText))
                    .font(.title2.weight(.bold).monospacedDigit())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Select word number \(question.position)")

                Text("Pick the word at position \(question.position) from your written backup.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            LazyVGrid(
                columns: dynamicTypeSize.isAccessibilitySize
                    ? [GridItem(.flexible(), spacing: 10)]
                    : [
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10),
                    ],
                spacing: 10
            ) {
                ForEach(question.options, id: \.self) { option in
                    let isSelected = answers[question.position] == option
                    Button {
                        onSelectOption(question.position, option)
                    } label: {
                        Text(verbatim: option)
                            .font(.system(.body, design: .monospaced).weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: isCompact ? 56 : 48)
                            .background(isSelected ? activeAccent.opacity(0.16) : WalletTheme.recessedBackground)
                            .overlay(
                                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                                    .strokeBorder(isSelected ? activeAccent : WalletTheme.cardBorder, lineWidth: isSelected ? 1.5 : 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                            .walletHoverHighlight(cornerRadius: WalletTheme.insetCornerRadius)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Word option \(option)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .privacySensitive()
        }
    }

    private var passphraseCheckCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Confirm your passphrase")
                    .font(.title2.weight(.bold))
                Text("Re-enter the exact passphrase you set in Step 1.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            CreateSeedPassphraseInputRow(
                placeholder: "Re-enter passphrase",
                text: $passphraseRecheck,
                showText: $showPassphraseRecheck,
                field: .verify,
                isCompact: isCompact,
                submitLabel: .done,
                showToggle: true,
                focusedPassphraseField: focusedPassphraseField,
                onSubmit: {
                    focusedPassphraseField.wrappedValue = nil
                    WalletKeyboard.dismiss()
                    #if os(macOS)
                    if canSubmit {
                        onFinishVerification()
                    }
                    #endif
                }
            )
            .id(CreateSeedScrollTarget.verifyPassphrase)
        }
    }
}

// MARK: - Shared Passphrase Input Row

private struct CreateSeedPassphraseInputRow: View {
    let placeholder: String
    @Binding var text: String
    @Binding var showText: Bool
    let field: CreateSeedPassphraseField
    let isCompact: Bool
    let submitLabel: SubmitLabel
    let showToggle: Bool
    var focusedPassphraseField: FocusState<CreateSeedPassphraseField?>.Binding
    let onSubmit: () -> Void

    @EnvironmentObject private var walletStore: WalletStore

    var body: some View {
        WalletInputContainer(
            isFocused: focusedPassphraseField.wrappedValue == field,
            minHeight: isCompact ? 48 : 44,
            horizontalPadding: 12,
            verticalPadding: 0,
            accentColor: WalletTheme.accentColor(for: walletStore.serverConfig.network)
        ) {
            HStack(spacing: 10) {
                Group {
                    if showText {
                        TextField(placeholder, text: $text)
                            .focused(focusedPassphraseField, equals: field)
                    } else {
                        SecureField(placeholder, text: $text)
                            #if os(iOS)
                            .textContentType(.oneTimeCode)
                            #endif
                            .focused(focusedPassphraseField, equals: field)
                    }
                }
                .textFieldStyle(.plain)
                .font(.system(isCompact ? .body : .callout, design: .monospaced))
                .autocorrectionDisabled(true)
                .submitLabel(submitLabel)
                .onSubmit(onSubmit)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .privacySensitive()
                .accessibilityLabel(placeholder)

                if showToggle {
                    Button {
                        let previousFocus = focusedPassphraseField.wrappedValue
                        showText.toggle()
                        if let previousFocus {
                            Task { @MainActor in
                                focusedPassphraseField.wrappedValue = previousFocus
                            }
                        }
                    } label: {
                        Image(systemName: showText ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                            #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44)
                            #endif
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showText ? "Hide passphrase" : "Show passphrase")
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            focusedPassphraseField.wrappedValue = field
        }
    }
}
