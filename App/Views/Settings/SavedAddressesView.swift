import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Settings Contact Book Screen

/// Full contact-list management screen under Settings, strictly scoped to the active network.
struct SavedAddressesView: View {
    private struct SelectedContactSheetItem: Identifiable, Equatable {
        let id: UUID
    }

    var onOpenTravelLock: (() -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager

    @State private var viewport: WalletViewport = .compact
    @State private var searchQuery: String = ""
    @State private var isAddSheetPresented = false
    @State private var selectedContact: SelectedContactSheetItem?
    @State private var pendingOpenTravelLock = false
    @State private var editingContact: SavedAddress?
    @State private var pendingDeleteContact: SavedAddress?
    @State private var notification: WalletNotification?

    private var activeNetwork: AppNetwork {
        walletStore.serverConfig.network
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: activeNetwork)
    }

    private var networkSavedAddresses: [SavedAddress] {
        walletStore.savedAddressesForActiveNetwork
    }

    private var filteredAddresses: [SavedAddress] {
        SavedAddressBook.filter(
            walletStore.savedAddresses,
            for: activeNetwork,
            query: searchQuery
        )
    }

    var body: some View {
        Group {
            if networkSavedAddresses.isEmpty {
                emptyStateScrollView
            } else {
                #if os(iOS)
                iosContactList
                #else
                macContactScrollView
                #endif
            }
        }
        .modifier(ConditionalSavedAddressSearchModifier(
            enabled: !networkSavedAddresses.isEmpty,
            text: $searchQuery
        ))
        .measureViewport($viewport)
        .navigationTitle("Saved Addresses")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isAddSheetPresented = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
                .disabled(walletStore.isTravelLockActive)
                .accessibilityLabel("Add saved address")
                .help(walletStore.isTravelLockActive ? "Saved Addresses are read-only while Travel Lock is active" : "Add saved address")
            }
        }
        .walletNotification($notification)
        .sheet(isPresented: $isAddSheetPresented) {
            SavedAddressEditorSheet { saved in
                notification = .success("Saved \"\(saved.name)\".")
            }
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .sheet(item: $editingContact) { contact in
            SavedAddressEditorSheet(editing: contact) { updated in
                notification = .success("Updated \"\(updated.name)\".")
            }
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .sheet(
            item: $selectedContact,
            onDismiss: {
                if pendingOpenTravelLock {
                    pendingOpenTravelLock = false
                    onOpenTravelLock?()
                }
            }
        ) { item in
            SavedAddressDetailSheet(
                contactID: item.id,
                onDeleted: { deletedName in
                    notification = .success("Removed \"\(deletedName)\".")
                },
                onOpenTravelLock: onOpenTravelLock == nil ? nil : {
                    pendingOpenTravelLock = true
                    selectedContact = nil
                }
            )
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .confirmationDialog(
            pendingDeleteContact.map { "Delete \"\($0.name)\"?" } ?? "Delete Saved Address?",
            isPresented: Binding(
                get: { pendingDeleteContact != nil },
                set: { if !$0 { pendingDeleteContact = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let contact = pendingDeleteContact {
                    walletStore.deleteSavedAddress(id: contact.id)
                    if selectedContact?.id == contact.id {
                        selectedContact = nil
                    }
                    notification = .success("Removed \"\(contact.name)\".")
                }
                pendingDeleteContact = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteContact = nil
            }
        } message: {
            Text("This removes the saved recipient from Breaker on this device.")
        }
        .onDisappear {
            pendingOpenTravelLock = false
            pendingDeleteContact = nil
            notification = nil
        }
    }

    // MARK: - Empty State

    private var emptyStateScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                if walletStore.isTravelLockActive {
                    NavigationLink(value: SettingsView.SettingsDestination.travelLock) {
                        TravelLockNoticeCallout(
                            tone: .subtle,
                            message: "Saved Addresses are read-only while Travel Lock is active.",
                            showsChevron: true
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens Travel Lock settings")
                }

                if activeNetwork != .mainnet {
                    WalletNetworkScopeNote(network: activeNetwork)
                }

                WalletEmptyStateCard(
                    systemImage: "person.crop.circle.badge.plus",
                    title: "No Saved Addresses",
                    message: "Save trusted \(activeNetwork.displayName) recipients to fill Send faster and verify addresses at a glance.",
                    accent: activeAccent
                ) {
                    if !walletStore.isTravelLockActive {
                        Button {
                            isAddSheetPresented = true
                        } label: {
                            Label("Add Address", systemImage: "plus")
                        }
                        .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                        .padding(.top, 4)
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
    }

    // MARK: - iOS List (Native Swipe Actions + Search)

    #if os(iOS)
    private var iosContactList: some View {
        List {
            if walletStore.isTravelLockActive {
                Section {
                    if let onOpenTravelLock {
                        Button(action: onOpenTravelLock) {
                            TravelLockNoticeCallout(
                                tone: .subtle,
                                message: "Saved Addresses are read-only while Travel Lock is active.",
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens Travel Lock settings")
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else {
                        TravelLockNoticeCallout(
                            tone: .subtle,
                            message: "Saved Addresses are read-only while Travel Lock is active."
                        )
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
            }

            if activeNetwork != .mainnet {
                Section {
                    WalletNetworkScopeNote(network: activeNetwork)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            if filteredAddresses.isEmpty {
                Section {
                    WalletEmptyStateCard(
                        systemImage: "magnifyingglass",
                        title: "No matching saved addresses",
                        accent: activeAccent,
                        usesCardSurface: false
                    )
                    .listRowBackground(WalletTheme.cardBackground)
                }
            } else {
                Section {
                    ForEach(filteredAddresses) { entry in
                        Button {
                            selectedContact = SelectedContactSheetItem(id: entry.id)
                        } label: {
                            SavedAddressRowContent(
                                entry: entry,
                                accent: activeAccent,
                                showChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(WalletTheme.cardBackground)
                        .listRowSeparatorTint(WalletTheme.cardBorder)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !walletStore.isTravelLockActive {
                                Button(role: .destructive) {
                                    pendingDeleteContact = entry
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }

                                Button {
                                    editingContact = entry
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                                .tint(activeAccent)
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                copyAddress(entry)
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                            }
                            .tint(WalletTheme.emerald)
                        }
                        .contextMenu {
                            contactContextMenuItems(for: entry)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: viewport.isCompact ? .infinity : WalletContentWidth.standard)
        .frame(maxWidth: .infinity)
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
    }
    #endif

    // MARK: - macOS Card List

    #if os(macOS)
    private var macContactScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                if walletStore.isTravelLockActive {
                    NavigationLink(value: SettingsView.SettingsDestination.travelLock) {
                        TravelLockNoticeCallout(
                            tone: .subtle,
                            message: "Saved Addresses are read-only while Travel Lock is active.",
                            showsChevron: true
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens Travel Lock settings")
                }

                if activeNetwork != .mainnet {
                    WalletNetworkScopeNote(network: activeNetwork)
                }

                WalletGroupedCard {
                    if filteredAddresses.isEmpty {
                        WalletEmptyStateCard(
                            systemImage: "magnifyingglass",
                            title: "No matching saved addresses",
                            accent: activeAccent,
                            usesCardSurface: false
                        )
                    } else {
                        let items = filteredAddresses
                        let lastID = items.last?.id
                        LazyVStack(spacing: 0) {
                            ForEach(items) { entry in
                                HStack(spacing: 4) {
                                    Button {
                                        selectedContact = SelectedContactSheetItem(id: entry.id)
                                    } label: {
                                        SavedAddressRowContent(
                                            entry: entry,
                                            accent: activeAccent,
                                            showChevron: true
                                        )
                                    }
                                    .buttonStyle(.plain)

                                    Menu {
                                        contactContextMenuItems(for: entry)
                                    } label: {
                                        Image(systemName: "ellipsis")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 34, height: 34)
                                            .contentShape(Rectangle())
                                    }
                                    .menuStyle(.borderlessButton)
                                    .menuIndicator(.hidden)
                                    .padding(.trailing, 10)
                                    .accessibilityLabel("Options for \(entry.name)")
                                }
                                .walletHoverHighlight()
                                .contextMenu {
                                    contactContextMenuItems(for: entry)
                                }

                                if entry.id != lastID {
                                    WalletRowDivider()
                                }
                            }
                        }
                    }
                }
            }
            .padding(viewport.screenPadding)
            .padding(.bottom, 16)
            .frame(maxWidth: WalletContentWidth.standard)
            .frame(maxWidth: .infinity)
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
    }
    #endif

    // MARK: - Helpers

    @ViewBuilder
    private func contactContextMenuItems(for entry: SavedAddress) -> some View {
        Button {
            copyAddress(entry)
        } label: {
            Label("Copy Address", systemImage: "doc.on.doc")
        }

        if !walletStore.isTravelLockActive {
            Button {
                editingContact = entry
            } label: {
                Label("Edit", systemImage: "pencil")
            }

            Divider()

            Button(role: .destructive) {
                pendingDeleteContact = entry
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func copyAddress(_ entry: SavedAddress) {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        ClipboardManager.shared.copyAddress(entry.address)
        notification = .success("Copied \(entry.name) \u{00B7} clears in 60s")
    }
}

// MARK: - Saved Address Row Content

private struct SavedAddressRowContent: View {
    let entry: SavedAddress
    let accent: Color
    var isSelected: Bool = false
    var showChevron: Bool = true

    @Environment(\.colorScheme) private var colorScheme

    private var spelledOutRowAccessibilityLabel: AttributedString {
        var result = AttributedString("\(entry.name), address ")
        var spellAttrs = AttributeContainer()
        spellAttrs[AttributeScopes.AccessibilityAttributes.SpellOutAttribute.self] = true
        if entry.address.count > 14 {
            var leading = AttributedString(String(entry.address.prefix(6)))
            leading.mergeAttributes(spellAttrs)
            var trailing = AttributedString(String(entry.address.suffix(6)))
            trailing.mergeAttributes(spellAttrs)
            result.append(leading)
            result.append(AttributedString(" to "))
            result.append(trailing)
        } else {
            var full = AttributedString(entry.address)
            full.mergeAttributes(spellAttrs)
            result.append(full)
        }
        return result
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SavedAddressMonogramBadge(name: entry.name, accent: accent, size: 36)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(verbatim: entry.address)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if isSelected {
                Image(systemName: "checkmark")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(WalletTheme.textColor(for: accent, colorScheme: colorScheme))
                    .accessibilityHidden(true)
            }

            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(spelledOutRowAccessibilityLabel))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Saved Address Detail Sheet

private struct SavedAddressDetailSheet: View {
    let contactID: UUID
    var onDeleted: ((String) -> Void)? = nil
    var onOpenTravelLock: (() -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.dismiss) private var dismiss

    @State private var viewport: WalletViewport = .compact
    @State private var isEditing = false
    @State private var confirmDelete = false

    private var entry: SavedAddress? {
        walletStore.savedAddresses.first { $0.id == contactID }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let entry {
                    detailContent(for: entry)
                } else {
                    Color.clear
                        .onAppear { dismiss() }
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if let entry {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: entry.address) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Share address")
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .walletSheetSizing(.form)
    }

    private func detailContent(for entry: SavedAddress) -> some View {
        let accent = WalletTheme.accentColor(for: entry.network)

        return ScrollView {
            VStack(spacing: 16) {
                // Header + Full Chunked Address Card
                WalletCard(compactPadding: 18, regularPadding: 22) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .center, spacing: 12) {
                            SavedAddressMonogramBadge(name: entry.name, accent: accent, size: 42)

                            Text(entry.name)
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 0)
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                WalletSectionLabel("Bitcoin Address")
                                Spacer(minLength: 8)
                                Text("Verify start & end")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }

                            WalletAddressWell(
                                address: entry.address,
                                centered: false,
                                fontSize: 17.5,
                                accentColor: accent,
                                accessibilityPrefix: "Saved Bitcoin address",
                                padding: 14
                            )
                        }

                        CopyFeedbackButton(
                            title: "Copy Address",
                            copiedTitle: "Copied \u{00B7} clears in 60s",
                            value: entry.address,
                            copyKind: .address,
                            style: .primary(height: 48),
                            accent: accent
                        )
                    }
                }

                // Details Card
                WalletGroupedCard {
                    VStack(spacing: 0) {
                        WalletReceiptRow(title: "Network", value: entry.network.displayName, horizontalPadding: 18, verticalPadding: 12)

                        if let lastUsedAt = entry.lastUsedAt {
                            WalletReceiptDivider(leadingInset: 18)
                            WalletReceiptRow(
                                title: "Last sent",
                                value: lastUsedAt.formatted(date: .abbreviated, time: .shortened),
                                horizontalPadding: 18,
                                verticalPadding: 12
                            )
                        }

                        WalletReceiptDivider(leadingInset: 18)
                        WalletReceiptRow(
                            title: "Saved",
                            value: entry.createdAt.formatted(date: .abbreviated, time: .omitted),
                            horizontalPadding: 18,
                            verticalPadding: 12
                        )
                    }
                }

                // Edit & Delete Actions (hidden while Travel Lock is active)
                if !walletStore.isTravelLockActive {
                    VStack(spacing: 10) {
                        Button {
                            isEditing = true
                        } label: {
                            Label("Edit Saved Address", systemImage: "pencil")
                        }
                        .buttonStyle(WalletSecondaryButtonStyle(height: 48))

                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("Delete Saved Address", systemImage: "trash")
                        }
                        .buttonStyle(WalletDestructiveButtonStyle(height: 48))
                    }
                } else {
                    if let onOpenTravelLock {
                        Button(action: onOpenTravelLock) {
                            TravelLockNoticeCallout(
                                tone: .subtle,
                                message: "Editing and deleting Saved Addresses are disabled while Travel Lock is active.",
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens Travel Lock settings")
                    } else {
                        TravelLockNoticeCallout(
                            tone: .subtle,
                            message: "Editing and deleting Saved Addresses are disabled while Travel Lock is active."
                        )
                    }
                }
            }
            .padding(viewport.screenPadding)
            .frame(maxWidth: WalletContentWidth.narrow)
            .frame(maxWidth: .infinity)
        }
        .measureViewport($viewport)
        .background {
            BreakerCanvasBackground(accent: accent)
        }
        .navigationTitle("Saved Address")
        .sheet(isPresented: $isEditing) {
            SavedAddressEditorSheet(editing: entry)
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
        }
        .confirmationDialog(
            "Delete \"\(entry.name)\"?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                let deletedName = entry.name
                walletStore.deleteSavedAddress(id: entry.id)
                onDeleted?(deletedName)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the saved recipient from Breaker on this device.")
        }
    }
}

// MARK: - Reusable Add / Edit Contact Sheet

/// Reusable Add / Edit sheet for saved recipient addresses (used from Settings, Send, and Send Success).
struct SavedAddressEditorSheet: View {
    private enum FocusedField: Hashable {
        case name
        case address
    }

    let editing: SavedAddress?
    let explicitNetwork: AppNetwork?
    let onSaved: ((SavedAddress) -> Void)?

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewport: WalletViewport = .compact
    @State private var nameInput: String
    @State private var addressInput: String
    @State private var hasEditedName = false
    @State private var hasEditedAddress = false
    @State private var hasAttemptedSave = false
    @State private var isScannerPresented = false
    @State private var secretWarning: String?
    @State private var saveErrorMessage: String?

    @FocusState private var focusedField: FocusedField?

    private static let maxInputLength = 4_096
    private static let secretClearedMessage =
        "Cleared because that looked like a private key or recovery phrase. Never paste secrets into a saved address."

    init(
        editing: SavedAddress? = nil,
        initialAddress: String = "",
        initialName: String = "",
        network: AppNetwork? = nil,
        onSaved: ((SavedAddress) -> Void)? = nil
    ) {
        self.editing = editing
        self.explicitNetwork = network
        self.onSaved = onSaved

        let startingName = editing?.name ?? initialName
        let startingAddress = editing?.address ?? initialAddress
        self._nameInput = State(initialValue: startingName)
        self._addressInput = State(initialValue: startingAddress)
        self._hasEditedAddress = State(initialValue: !startingAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var targetNetwork: AppNetwork {
        editing?.network ?? explicitNetwork ?? walletStore.serverConfig.network
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: targetNetwork)
    }

    private var trimmedNameLength: Int {
        nameInput.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    private var nameValidationError: String? {
        let shouldValidate = hasEditedName || hasAttemptedSave || trimmedNameLength > SavedAddress.maximumNameLength
        guard shouldValidate else { return nil }
        do {
            _ = try SavedAddress.validateName(nameInput)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var addressValidationOutcome: (validated: String?, error: String?) {
        let trimmed = addressInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return (nil, hasAttemptedSave ? SavedAddressError.emptyAddress.localizedDescription : nil)
        }
        guard trimmed.count <= Self.maxInputLength else {
            return (nil, "Input is too long. Enter a valid Bitcoin address.")
        }
        do {
            let validated = try SavedAddress.validateAddress(trimmed, expectedNetwork: targetNetwork)
            if let existing = SavedAddressBook.duplicate(
                forAddress: validated,
                network: targetNetwork,
                in: walletStore.savedAddresses,
                excludingID: editing?.id
            ) {
                return (nil, SavedAddressError.duplicateAddress(existingName: existing.name).localizedDescription)
            }
            return (validated, nil)
        } catch SavedAddressError.bip21URINotAllowed {
            do {
                _ = try BIP21URI.parse(trimmed, expectedNetwork: targetNetwork)
                return (nil, SavedAddressError.bip21URINotAllowed.localizedDescription)
            } catch {
                return (nil, error.localizedDescription)
            }
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private var validatedPreviewAddress: String? {
        addressValidationOutcome.validated
    }

    private var addressValidationError: String? {
        guard hasEditedAddress || hasAttemptedSave else { return nil }
        return addressValidationOutcome.error
    }

    private var canSave: Bool {
        guard validatedPreviewAddress != nil else { return false }
        guard (try? SavedAddress.validateName(nameInput)) != nil else { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                    if let secretWarning {
                        InfoCallout(
                            style: .danger,
                            title: "Private key cleared",
                            message: secretWarning,
                            systemImage: "hand.raised.fill"
                        )
                    }

                    if targetNetwork != .mainnet {
                        WalletNetworkScopeNote(
                            network: targetNetwork,
                            message: "Scoped to \(targetNetwork.displayName) only"
                        )
                    }

                    // Unified Form Card (Name + Bitcoin Address)
                    WalletGroupedCard {
                        VStack(spacing: 0) {
                            // Name Section
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    WalletSectionLabel("Name")
                                    Spacer(minLength: 8)
                                    if trimmedNameLength >= 45 {
                                        Text("\(trimmedNameLength)/\(SavedAddress.maximumNameLength)")
                                            .font(.caption.monospacedDigit().weight(.medium))
                                            .foregroundStyle(
                                                trimmedNameLength > SavedAddress.maximumNameLength
                                                    ? WalletTheme.danger
                                                    : .secondary
                                            )
                                    }
                                }

                                WalletInputContainer(
                                    isFocused: focusedField == .name,
                                    hasError: nameValidationError != nil,
                                    horizontalPadding: 14,
                                    verticalPadding: 12,
                                    accentColor: activeAccent
                                ) {
                                    TextField(
                                        "",
                                        text: $nameInput,
                                        prompt: Text("e.g. Hardware Vault, Alice")
                                            .foregroundStyle(WalletTheme.placeholderText)
                                    )
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .textFieldStyle(.plain)
                                    .focused($focusedField, equals: .name)
                                    .onChange(of: nameInput) { _, newValue in
                                        handleNameChange(newValue)
                                    }
                                    .accessibilityLabel("Saved address name")
                                }

                                if let nameValidationError {
                                    Label(nameValidationError, systemImage: "exclamationmark.triangle.fill")
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(WalletTheme.danger)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(16)
                            .id(FocusedField.name)

                            WalletRowDivider(leadingInset: 16)

                            // Bitcoin Address Section
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(alignment: .center, spacing: 8) {
                                    HStack(spacing: 6) {
                                        WalletSectionLabel("Bitcoin Address")

                                        if validatedPreviewAddress != nil {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.footnote.weight(.semibold))
                                                .foregroundStyle(WalletTheme.emerald)
                                                .accessibilityLabel("Valid address")
                                        }
                                    }

                                    Spacer(minLength: 6)

                                    HStack(spacing: 6) {
                                        pasteAddressButton
                                        scanAddressButton
                                    }
                                }
                                .frame(minHeight: 30)

                                WalletInputContainer(
                                    isFocused: focusedField == .address,
                                    hasError: addressValidationError != nil,
                                    horizontalPadding: 14,
                                    verticalPadding: 12,
                                    accentColor: activeAccent
                                ) {
                                    TextField(
                                        "",
                                        text: $addressInput,
                                        prompt: Text("\(targetNetwork.displayName) address")
                                            .foregroundStyle(WalletTheme.placeholderText),
                                        axis: .vertical
                                    )
                                    .font(.subheadline.monospaced().weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1...3)
                                    .textFieldStyle(.plain)
                                    .autocorrectionDisabled(true)
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    #endif
                                    .focused($focusedField, equals: .address)
                                    .onChange(of: addressInput) { _, newValue in
                                        handleAddressChange(newValue)
                                    }
                                    .accessibilityLabel("Bitcoin address")
                                }

                                if let addressValidationError {
                                    Label(addressValidationError, systemImage: "exclamationmark.triangle.fill")
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(WalletTheme.danger)
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                if let previewAddress = validatedPreviewAddress {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                                            Text("Address preview")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                            Spacer(minLength: 8)
                                            Text("Verify start & end")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(.secondary)
                                        }

                                        WalletAddressWell(
                                            address: previewAddress,
                                            centered: false,
                                            fontSize: 17.5,
                                            accentColor: activeAccent,
                                            accessibilityPrefix: "Address preview",
                                            padding: 12
                                        )
                                    }
                                    .padding(.top, 2)
                                }
                            }
                            .padding(16)
                            .id(FocusedField.address)
                        }
                    }

                    if let saveErrorMessage {
                        InfoCallout(style: .danger, message: saveErrorMessage)
                    }
                }
                .padding(viewport.screenPadding)
                .frame(maxWidth: WalletContentWidth.narrow)
                .frame(maxWidth: .infinity)
                }
                .onChange(of: focusedField) { _, newField in
                    guard let newField else { return }
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 60_000_000)
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            scrollProxy.scrollTo(newField, anchor: .center)
                        }
                    }
                }
            }
            .measureViewport($viewport)
            .background {
                BreakerCanvasBackground(accent: activeAccent)
            }
            .safeAreaInset(edge: .bottom) {
                WalletStickyFooterBar(
                    maxWidth: WalletContentWidth.narrow,
                    horizontalPadding: viewport.screenPadding,
                    topPadding: 12,
                    bottomPadding: 12
                ) {
                    Button {
                        saveContact()
                    } label: {
                        Text(editing == nil ? "Save Address" : "Save Changes")
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
                    .disabled(!canSave)
                    #if os(macOS)
                    .keyboardShortcut(.return, modifiers: .command)
                    #endif
                }
            }
            .keyboardDismissible {
                focusedField = nil
            }
            .navigationTitle(editing == nil ? "Add Saved Address" : "Edit Saved Address")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .sheet(isPresented: $isScannerPresented) {
                QRScannerSheet(
                    title: "Scan Address",
                    subtitle: "\(targetNetwork.displayName) address"
                ) { scanned in
                    handleScannedOrPastedAddress(scanned)
                }
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
            .onAppear {
                if nameInput.isEmpty && !addressInput.isEmpty {
                    DispatchQueue.main.async {
                        focusedField = .name
                    }
                }
            }
        }
        .walletSheetSizing(.form)
    }

    // MARK: - Paste & Scan Controls

    @ViewBuilder
    private var pasteAddressButton: some View {
        #if os(iOS)
        PasteButton(payloadType: String.self) { strings in
            Task { @MainActor in
                let pasted = (strings.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !pasted.isEmpty {
                    handleScannedOrPastedAddress(pasted)
                }
            }
        }
        .buttonBorderShape(.capsule)
        .labelStyle(.titleOnly)
        .controlSize(.small)
        .tint(WalletTheme.pasteButtonTint)
        .foregroundStyle(.white)
        .accessibilityLabel("Paste Bitcoin address")
        #else
        WalletActionChip(
            "Paste",
            systemImage: "doc.on.clipboard",
            accessibilityLabel: "Paste Bitcoin address"
        ) {
            let pasted = (NSPasteboard.general.string(forType: .string) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !pasted.isEmpty {
                handleScannedOrPastedAddress(pasted)
            }
        }
        .help("Paste Bitcoin address")
        #endif
    }

    private var scanAddressButton: some View {
        WalletIconCircleButton(
            systemImage: "qrcode.viewfinder",
            accessibilityLabel: "Scan QR code"
        ) {
            focusedField = nil
            isScannerPresented = true
        }
        #if os(macOS)
        .help("Scan QR code")
        #endif
    }

    // MARK: - Input Handling & Validation

    private func handleNameChange(_ raw: String) {
        hasEditedName = true
        saveErrorMessage = nil
        if containsSecretForField(raw) {
            nameInput = ""
            clearClipboardAndWarnSecret()
            return
        }
        if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            secretWarning = nil
        }
    }

    private func handleAddressChange(_ raw: String) {
        hasEditedAddress = true
        saveErrorMessage = nil
        if raw.count > Self.maxInputLength {
            if containsSecretForField(String(raw.prefix(Self.maxInputLength))) {
                addressInput = ""
                clearClipboardAndWarnSecret()
                return
            }
            return
        }
        if containsSecretForField(raw) {
            addressInput = ""
            clearClipboardAndWarnSecret()
            return
        }
        if raw.contains("\n") || raw.contains("\r") {
            let cleaned = raw
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if cleaned != raw {
                addressInput = cleaned
                focusedField = nil
                WalletKeyboard.dismiss()
                return
            }
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("bitcoin:"),
           let parsed = try? BIP21URI.parse(trimmed, expectedNetwork: targetNetwork) {
            applyParsedBIP21(parsed)
        } else if !trimmed.isEmpty {
            secretWarning = nil
        }
    }

    private func handleScannedOrPastedAddress(_ raw: String) {
        hasEditedAddress = true
        saveErrorMessage = nil
        let sample = raw.count > Self.maxInputLength ? String(raw.prefix(Self.maxInputLength)) : raw
        if containsSecretForField(sample) {
            addressInput = ""
            clearClipboardAndWarnSecret()
            return
        }
        guard raw.count <= Self.maxInputLength else {
            saveErrorMessage = "Input is too long. Enter a valid Bitcoin address."
            return
        }
        secretWarning = nil
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("bitcoin:") {
            if let parsed = try? BIP21URI.parse(trimmed, expectedNetwork: targetNetwork) {
                applyParsedBIP21(parsed)
            } else {
                addressInput = trimmed
            }
        } else {
            addressInput = trimmed
        }
        focusedField = nil
    }

    private func applyParsedBIP21(_ parsed: BIP21URI) {
        secretWarning = nil
        saveErrorMessage = nil
        addressInput = parsed.address

        if nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let label = parsed.label,
           let validLabel = try? SavedAddress.validateName(label) {
            nameInput = validLabel
        }
    }

    private func containsSecretForField(_ raw: String) -> Bool {
        if SecretRedactor.containsSecret(raw) {
            return true
        }
        do {
            _ = try SavedAddress.validateName(raw)
        } catch SavedAddressError.secretMaterialNotAllowed {
            return true
        } catch {
            // Non-secret validation errors are handled normally.
        }
        return false
    }

    private func clearClipboardAndWarnSecret() {
        ClipboardManager.shared.clearAfterPaste()
        secretWarning = Self.secretClearedMessage
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        #endif
    }

    private func saveContact() {
        hasAttemptedSave = true
        saveErrorMessage = nil
        focusedField = nil

        do {
            let saved: SavedAddress
            if let editing {
                saved = try walletStore.updateSavedAddress(
                    id: editing.id,
                    name: nameInput,
                    address: addressInput
                )
            } else {
                saved = try walletStore.addSavedAddress(
                    name: nameInput,
                    address: addressInput,
                    network: targetNetwork
                )
            }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
            onSaved?(saved)
            dismiss()
        } catch SavedAddressError.secretMaterialNotAllowed {
            clearClipboardAndWarnSecret()
            if containsSecretForField(nameInput) { nameInput = "" }
            if containsSecretForField(addressInput) { addressInput = "" }
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }
}

// MARK: - Conditional Search Modifier

private struct ConditionalSavedAddressSearchModifier: ViewModifier {
    let enabled: Bool
    @Binding var text: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            #if os(iOS)
            content.searchable(
                text: $text,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Name or address"
            )
            #else
            content.searchable(text: $text, prompt: "Name or address")
            #endif
        } else {
            content
        }
    }
}
