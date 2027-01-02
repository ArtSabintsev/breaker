import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

/// Inline, secret-guarded note editor shared by Transaction Detail, Receive, Coin Control,
/// and Address Detail screens.
///
/// Security & accessibility invariants:
/// - Rejects pasted/typed secrets via `SecretRedactor.containsSecret(...)`, clears the field
///   and clipboard immediately, and surfaces an explicit danger warning.
/// - Enforces `WalletLabels.maximumLabelLength` (280 chars) with a live character counter.
/// - Supports Dynamic Type, Reduce Motion, keyboard dismissal, and >=44pt iOS tap targets.
struct InlineNoteEditorView: View {
    let placeholder: String
    let footerNote: String?
    let activeAccent: Color
    @Binding var draftText: String
    @Binding var errorMessage: String?
    var autoFocus: Bool = true
    let onSave: (String) -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isFocused: Bool

    private var trimmedCount: Int {
        draftText.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    private var isOverLimit: Bool {
        trimmedCount > WalletLabels.maximumLabelLength
    }

    private var accentTextColor: Color {
        WalletTheme.textColor(for: activeAccent, colorScheme: colorScheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            WalletInputContainer(
                isFocused: isFocused,
                hasError: errorMessage != nil || isOverLimit,
                horizontalPadding: 12,
                verticalPadding: 10,
                accentColor: activeAccent
            ) {
                HStack(alignment: .center, spacing: 8) {
                    TextField(
                        "",
                        text: $draftText,
                        prompt: Text(placeholder).foregroundStyle(WalletTheme.placeholderText),
                        axis: .vertical
                    )
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($isFocused)
                    .submitLabel(.done)
                    .onSubmit {
                        commitIfValid()
                    }
                    .onChange(of: draftText) { oldValue, newValue in
                        handleDraftChanged(from: oldValue, to: newValue)
                    }
                    .accessibilityLabel("Note")

                    if !draftText.isEmpty {
                        WalletIconCircleButton(
                            systemImage: "xmark",
                            size: 24,
                            accessibilityLabel: "Clear note"
                        ) {
                            draftText = ""
                            errorMessage = nil
                        }
                    }
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WalletTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if isOverLimit {
                Label(
                    "Notes must be \(WalletLabels.maximumLabelLength) characters or fewer.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.footnote.weight(.medium))
                .foregroundStyle(WalletTheme.danger)
            }

            HStack(alignment: .center, spacing: 10) {
                Text("\(trimmedCount)/\(WalletLabels.maximumLabelLength)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isOverLimit ? WalletTheme.danger : .secondary)
                    .accessibilityLabel("\(trimmedCount) of \(WalletLabels.maximumLabelLength) characters")

                Spacer(minLength: 8)

                Button("Cancel") {
                    isFocused = false
                    WalletKeyboard.dismiss()
                    onCancel()
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                #else
                .frame(minWidth: 44, minHeight: 36)
                #endif
                .contentShape(Rectangle())

                Button("Save") {
                    commitIfValid()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isOverLimit ? Color.secondary.opacity(0.6) : accentTextColor)
                .buttonStyle(.plain)
                .disabled(isOverLimit)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                #else
                .frame(minWidth: 44, minHeight: 36)
                #endif
                .contentShape(Rectangle())
            }

            if let footerNote {
                Text(footerNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if autoFocus {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                    isFocused = true
                }
            }
        }
    }

    private func handleDraftChanged(from oldValue: String, to newValue: String) {
        // Bound pasted input before scanning so oversized pastes cannot stall the main thread.
        let boundedInput: String
        if newValue.count > WalletLabels.maximumLabelLength * 8 {
            boundedInput = String(newValue.prefix(WalletLabels.maximumLabelLength * 8))
        } else {
            boundedInput = newValue
        }
        if SecretRedactor.containsSecret(boundedInput) {
            draftText = ""
            ClipboardManager.shared.clearAfterPaste()
            errorMessage = WalletLabelError.secretMaterialNotAllowed.localizedDescription
            return
        }
        if errorMessage != nil && !isOverLimit {
            errorMessage = nil
        }
        if newValue.contains("\n") || newValue.contains("\r") {
            let isSingleReturnKey = newValue.count == oldValue.count + 1
                && (newValue.hasSuffix("\n") || newValue.hasSuffix("\r"))
            let cleaned = newValue
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            if cleaned != newValue {
                draftText = cleaned
                if isSingleReturnKey {
                    commitIfValid()
                }
            }
        } else if boundedInput.count != newValue.count {
            draftText = boundedInput
        }
    }

    private func commitIfValid() {
        guard !isOverLimit else { return }
        if SecretRedactor.containsSecret(draftText) {
            draftText = ""
            ClipboardManager.shared.clearAfterPaste()
            errorMessage = WalletLabelError.secretMaterialNotAllowed.localizedDescription
            return
        }
        isFocused = false
        WalletKeyboard.dismiss()
        onSave(draftText)
    }
}
