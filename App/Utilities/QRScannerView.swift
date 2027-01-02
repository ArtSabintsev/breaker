@preconcurrency import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import WalletCore

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
@preconcurrency import CoreImage
import Vision
#endif

private enum CameraUnavailableReason: Equatable, Sendable {
    case noCamera
    case permissionDenied
    case permissionRestricted
    case setupFailed(String)

    var iconName: String {
        switch self {
        case .noCamera:
            return "qrcode.viewfinder"
        case .permissionDenied, .permissionRestricted:
            return "camera.fill.badge.ellipsis"
        case .setupFailed:
            return "exclamationmark.triangle"
        }
    }

    var title: String {
        switch self {
        case .noCamera:
            return "No Camera Available"
        case .permissionDenied:
            return "Camera Access Disabled"
        case .permissionRestricted:
            return "Camera Access Restricted"
        case .setupFailed:
            return "Camera Unavailable"
        }
    }

    var message: String {
        switch self {
        case .noCamera:
            #if os(iOS)
            return "No camera is available on this device. Paste a QR image, choose a photo, or import an image file below."
            #else
            return "No camera detected. Drop a QR image here, paste from clipboard, or import an image file below."
            #endif
        case .permissionDenied:
            #if os(iOS)
            return "Enable Camera access in Settings to scan live QR codes, or import a QR image below."
            #else
            return "Enable Camera access for Breaker in System Settings \u{2192} Privacy & Security \u{2192} Camera, or drop/paste a QR image below."
            #endif
        case .permissionRestricted:
            return "Camera access is restricted on this device. You can still scan a QR code from an image below."
        case .setupFailed(let details):
            return details
        }
    }

    var canRetry: Bool {
        switch self {
        case .noCamera, .permissionDenied, .setupFailed:
            return true
        case .permissionRestricted:
            return false
        }
    }
}

/// Cross-platform QR code scanner sheet:
/// - iOS: live `AVCaptureSession` camera QR scanner + clipboard image paste + Photos Library picker + image file importer.
/// - macOS: live `AVCaptureSession` webcam QR scanner + drag-and-drop + clipboard image paste + image file importer + Photos Library picker.
struct QRScannerSheet: View {
    let title: String
    let subtitle: String
    let onScan: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    /// Maximum character length accepted from any scanned or imported QR payload before delivery
    /// (above QR v40 binary capacity and well above any valid BIP21 URI, address, WIF, or xpub).
    private static let maxScannedPayloadLength = 4_096

    @State private var cameraUnavailableReason: CameraUnavailableReason?
    @State private var cameraSessionToken = UUID()
    @State private var importErrorMessage: String?
    @State private var isImportingImageFile = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var isDecodingImage = false
    @State private var didDeliverCode = false
    @State private var isDismissed = false
    @State private var activeDecodeTask: Task<Void, Never>?
    #if os(macOS)
    @State private var isDropTargeted = false
    #endif
    #if os(iOS)
    @State private var isTorchAvailable = false
    @State private var isTorchOn = false
    #endif

    init(title: String, subtitle: String, onScan: @escaping (String) -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.onScan = onScan
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Text(subtitle)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)

                    if let reason = cameraUnavailableReason {
                        cameraUnavailableCard(reason)
                            .padding(.horizontal)
                    } else {
                        cameraPreviewCard
                            .padding(.horizontal)
                    }

                    if isDecodingImage {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Reading QR code\u{2026}")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let importErrorMessage {
                        InfoCallout(
                            style: .warning,
                            message: importErrorMessage,
                            dismissAccessibilityLabel: "Dismiss error"
                        ) {
                            self.importErrorMessage = nil
                        }
                        .padding(.horizontal)
                    }

                    importControls(prominent: cameraUnavailableReason != nil)
                        .padding(.horizontal)
                }
                .padding(.top)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                BreakerCanvasBackground()
            }
            #if os(macOS)
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: WalletTheme.cardCornerRadius, style: .continuous)
                        .strokeBorder(
                            WalletTheme.bitcoinAmber,
                            style: StrokeStyle(lineWidth: 2, dash: [8, 6])
                        )
                        .background(
                            RoundedRectangle(cornerRadius: WalletTheme.cardCornerRadius, style: .continuous)
                                .fill(WalletTheme.bitcoinAmber.opacity(0.08))
                        )
                        .overlay {
                            Label("Drop QR Image to Scan", systemImage: "qrcode.viewfinder")
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(WalletTheme.cardBackground.opacity(0.95))
                                .clipShape(Capsule())
                                .shadow(color: WalletTheme.subtleShadow, radius: 10, y: 4)
                        }
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
                handleDroppedProviders(providers)
            }
            #endif
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .onAppear {
                isDismissed = false
                refreshCameraAvailability(resetSession: false)
            }
            .onDisappear {
                isDismissed = true
                activeDecodeTask?.cancel()
                activeDecodeTask = nil
            }
            #if os(macOS)
            .background {
                Button("") {
                    handlePasteQRImage()
                }
                .keyboardShortcut("v", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
            .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
                if cameraUnavailableReason == .noCamera {
                    refreshCameraAvailability(resetSession: true)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
                if AVCaptureDevice.default(for: .video) == nil {
                    cameraUnavailableReason = .noCamera
                }
            }
            #endif
            .fileImporter(
                isPresented: $isImportingImageFile,
                allowedContentTypes: [.image]
            ) { result in
                handleFileImport(result)
            }
            .task(id: selectedPhotoItem) {
                guard let item = selectedPhotoItem else { return }
                await handlePhotoPickerItem(item)
            }
        }
        .walletSheetSizing(.form)
    }

    // MARK: - Subviews

    private var cameraPreviewCard: some View {
        ZStack {
            #if os(iOS)
            CameraQRScannerRepresentable(
                isTorchOn: isTorchOn,
                onCodeScanned: { code in
                    deliverScannedCode(code)
                },
                onUnavailable: { reason in
                    cameraUnavailableReason = reason
                },
                onTorchAvailabilityChanged: { available in
                    isTorchAvailable = available
                }
            )
            .id(cameraSessionToken)
            .accessibilityLabel("QR code camera viewfinder")
            .accessibilityHint("Point your camera at a QR code to scan")
            #else
            CameraQRScannerRepresentable(
                onCodeScanned: { code in
                    deliverScannedCode(code)
                },
                onUnavailable: { reason in
                    cameraUnavailableReason = reason
                }
            )
            .id(cameraSessionToken)
            .accessibilityLabel("QR code camera viewfinder")
            .accessibilityHint("Point your camera at a QR code to scan")
            #endif

            ScannerReticleOverlay()
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            #if os(iOS)
            if isTorchAvailable {
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            isTorchOn.toggle()
                        } label: {
                            Image(systemName: isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(isTorchOn ? WalletTheme.bitcoinAmber : Color.white)
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.55))
                                .clipShape(Circle())
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        .accessibilityLabel(isTorchOn ? "Turn off flashlight" : "Turn on flashlight")
                        .padding(12)
                    }
                    Spacer()
                }
            }
            #endif
        }
        .frame(minHeight: 220, idealHeight: 300, maxHeight: 380)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.28), lineWidth: 1.5)
        )
    }

    private func cameraUnavailableCard(_ reason: CameraUnavailableReason) -> some View {
        #if os(iOS)
        let actionHeight: CGFloat = 44
        #else
        let actionHeight: CGFloat = 42
        #endif
        return WalletCard(compactPadding: 20, regularPadding: 22) {
            VStack(spacing: 12) {
                Image(systemName: reason.iconName)
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    .accessibilityHidden(true)

                Text(reason.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)

                Text(reason.message)
                    .font(.body)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        #if os(iOS)
                        if reason == .permissionDenied,
                           let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            Button {
                                openURL(settingsURL)
                            } label: {
                                Label("Open Settings", systemImage: "gear")
                            }
                            .buttonStyle(WalletSecondaryButtonStyle(height: actionHeight, fullWidth: false))
                        }
                        #elseif os(macOS)
                        if reason == .permissionDenied,
                           let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                            Button {
                                openURL(settingsURL)
                            } label: {
                                Label("Open System Settings", systemImage: "gear")
                            }
                            .buttonStyle(WalletSecondaryButtonStyle(height: actionHeight, fullWidth: false))
                        }
                        #endif

                        if reason.canRetry {
                            Button {
                                refreshCameraAvailability(resetSession: true)
                            } label: {
                                Label("Retry Camera", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(WalletSecondaryButtonStyle(height: actionHeight, fullWidth: false))
                        }
                    }

                    VStack(spacing: 10) {
                        #if os(iOS)
                        if reason == .permissionDenied,
                           let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            Button {
                                openURL(settingsURL)
                            } label: {
                                Label("Open Settings", systemImage: "gear")
                            }
                            .buttonStyle(WalletSecondaryButtonStyle(height: actionHeight, fullWidth: true))
                        }
                        #elseif os(macOS)
                        if reason == .permissionDenied,
                           let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                            Button {
                                openURL(settingsURL)
                            } label: {
                                Label("Open System Settings", systemImage: "gear")
                            }
                            .buttonStyle(WalletSecondaryButtonStyle(height: actionHeight, fullWidth: true))
                        }
                        #endif

                        if reason.canRetry {
                            Button {
                                refreshCameraAvailability(resetSession: true)
                            } label: {
                                Label("Retry Camera", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(WalletSecondaryButtonStyle(height: actionHeight, fullWidth: true))
                        }
                    }
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
        }
    }

    @ViewBuilder
    private func importControls(prominent: Bool) -> some View {
        if prominent {
            VStack(spacing: 10) {
                #if os(iOS)
                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                    Label("Choose QR from Photos", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(WalletPrimaryButtonStyle())
                .disabled(isDecodingImage)

                Button {
                    importErrorMessage = nil
                    isImportingImageFile = true
                } label: {
                    Label("Import Image File\u{2026}", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(WalletSecondaryButtonStyle(height: 46))
                .disabled(isDecodingImage)

                iosPasteQRButton
                #else
                Button {
                    importErrorMessage = nil
                    isImportingImageFile = true
                } label: {
                    Label("Import QR Image File\u{2026}", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(WalletPrimaryButtonStyle())
                .disabled(isDecodingImage)

                HStack(spacing: 10) {
                    macPasteImageButton(fullWidth: true, height: 44)
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        Label("Choose from Photos\u{2026}", systemImage: "photo.on.rectangle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: 44))
                    .disabled(isDecodingImage)
                }
                #endif
            }
        } else {
            #if os(macOS)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    macPasteImageButton(fullWidth: false, height: 44)
                    photosPickerButton(title: "Choose from Photos", fullWidth: false)
                    fileImportButton(title: "Import Image File\u{2026}", fullWidth: false)
                }
                VStack(spacing: 10) {
                    macPasteImageButton(fullWidth: true, height: 44)
                    HStack(spacing: 10) {
                        photosPickerButton(title: "Photos", fullWidth: true)
                        fileImportButton(title: "Import File\u{2026}", fullWidth: true)
                    }
                }
            }
            #else
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    photosPickerButton(title: "Photos", fullWidth: true)
                    fileImportButton(title: "Import File\u{2026}", fullWidth: true)
                }
                iosPasteQRButton
            }
            #endif
        }
    }

    #if os(macOS)
    private func macPasteImageButton(fullWidth: Bool, height: CGFloat) -> some View {
        Button {
            handlePasteQRImage()
        } label: {
            Label("Paste QR Image", systemImage: "doc.on.clipboard")
                .fixedSize(horizontal: !fullWidth, vertical: false)
        }
        .buttonStyle(WalletSecondaryButtonStyle(height: height, fullWidth: fullWidth))
        .disabled(isDecodingImage)
    }
    #endif

    #if os(iOS)
    /// Uses SwiftUI's native `PasteButton` on iOS so pasting a QR image never triggers the
    /// system paste-permission alert (which causes `willResignActive` / `PrivacyCurtain` flash).
    private var iosPasteQRButton: some View {
        PasteButton(supportedContentTypes: [.image]) { providers in
            handleIOSPastedProviders(providers)
        }
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .tint(WalletTheme.pasteButtonTint)
        .foregroundStyle(.white)
        .disabled(isDecodingImage)
        .accessibilityLabel("Paste QR Image")
    }
    #endif

    private func photosPickerButton(title: String, fullWidth: Bool) -> some View {
        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
            Label(title, systemImage: "photo.on.rectangle")
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: !fullWidth, vertical: false)
        }
        .buttonStyle(WalletSecondaryButtonStyle(height: 44, fullWidth: fullWidth))
        .disabled(isDecodingImage)
    }

    private func fileImportButton(title: String, fullWidth: Bool) -> some View {
        Button {
            importErrorMessage = nil
            isImportingImageFile = true
        } label: {
            Label(title, systemImage: "folder")
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: !fullWidth, vertical: false)
        }
        .buttonStyle(WalletSecondaryButtonStyle(height: 44, fullWidth: fullWidth))
        .disabled(isDecodingImage)
    }

    // MARK: - Camera Refresh, Decoding & Delivery

    private func refreshCameraAvailability(resetSession: Bool) {
        if AVCaptureDevice.default(for: .video) == nil {
            cameraUnavailableReason = .noCamera
        } else {
            cameraUnavailableReason = nil
            if resetSession {
                cameraSessionToken = UUID()
            }
        }
    }

    private func deliverScannedCode(_ rawCode: String, fromClipboard: Bool = false) {
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isDismissed, !didDeliverCode, !trimmed.isEmpty else { return }
        guard trimmed.count <= Self.maxScannedPayloadLength else {
            if fromClipboard && SecretRedactor.containsSecret(String(trimmed.prefix(Self.maxScannedPayloadLength))) {
                clearSensitiveClipboardAfterPaste()
            }
            importErrorMessage = "This QR code payload is too large to process."
            if !fromClipboard && cameraUnavailableReason == nil {
                cameraSessionToken = UUID()
            }
            return
        }
        if fromClipboard && SecretRedactor.containsSecret(trimmed) {
            clearSensitiveClipboardAfterPaste()
        }
        didDeliverCode = true
        #if os(iOS)
        isTorchOn = false
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        onScan(trimmed)
        dismiss()
    }

    private func clearSensitiveClipboardAfterPaste() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        #elseif os(iOS)
        UIPasteboard.general.items = []
        #endif
        ClipboardManager.shared.clearAfterPaste()
    }

    #if os(macOS)
    private func handlePasteQRImage() {
        guard !isDecodingImage else { return }
        importErrorMessage = nil
        let pasteboard = NSPasteboard.general
        let imageData: Data? = {
            if let png = pasteboard.data(forType: .png) {
                return png
            }
            if let tiff = pasteboard.data(forType: .tiff) {
                return tiff
            }
            if let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
               let image = images.first,
               let tiff = image.tiffRepresentation {
                return tiff
            }
            return nil
        }()
        let fileURL: URL? = (pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL])?.first

        guard imageData != nil || fileURL != nil else {
            importErrorMessage = "No image found on the clipboard."
            return
        }
        if let imageData, imageData.count > QRCodeGenerator.maxImageFileBytes {
            importErrorMessage = "The clipboard image is too large to scan."
            return
        }

        isDecodingImage = true
        activeDecodeTask?.cancel()
        activeDecodeTask = Task {
            defer {
                if !isDismissed {
                    isDecodingImage = false
                }
                activeDecodeTask = nil
            }
            let decoded: String? = await Task.detached(priority: .userInitiated) {
                if let imageData,
                   imageData.count <= QRCodeGenerator.maxImageFileBytes,
                   let payload = QRCodeGenerator.decodeQRCode(from: imageData) {
                    return payload
                }
                // Security invariant: only read bounded local regular files; never fetch remote URLs.
                if let fileURL, fileURL.isFileURL {
                    let accessed = fileURL.startAccessingSecurityScopedResource()
                    defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
                    if let data = QRCodeGenerator.loadBoundedImageData(fromFileURL: fileURL) {
                        return QRCodeGenerator.decodeQRCode(from: data)
                    }
                }
                return nil
            }.value

            guard !Task.isCancelled, !isDismissed else { return }
            if let decoded {
                deliverScannedCode(decoded, fromClipboard: true)
            } else {
                importErrorMessage = "No QR code was detected in the clipboard image."
            }
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        guard !isDecodingImage else { return false }
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }) else {
            return false
        }

        importErrorMessage = nil
        isDecodingImage = true

        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let droppedURL: URL? = {
                    if let url = item as? URL {
                        return url
                    }
                    if let data = item as? Data,
                       let path = String(data: data, encoding: .utf8) {
                        return URL(string: path)
                    }
                    return nil
                }()

                Task { @MainActor in
                    guard !isDismissed else { return }
                    // Security invariant: strictly reject non-file URLs (e.g. `https://`) so drag-and-drop
                    // can never trigger a clearnet HTTP request bypassing Tor.
                    guard let droppedURL, droppedURL.isFileURL else {
                        isDecodingImage = false
                        importErrorMessage = "Only local image files can be dropped here."
                        return
                    }
                    activeDecodeTask?.cancel()
                    activeDecodeTask = Task {
                        defer {
                            if !isDismissed {
                                isDecodingImage = false
                            }
                            activeDecodeTask = nil
                        }
                        let outcome: (tooLargeOrInvalid: Bool, payload: String?) = await Task.detached(priority: .userInitiated) {
                            let accessed = droppedURL.startAccessingSecurityScopedResource()
                            defer { if accessed { droppedURL.stopAccessingSecurityScopedResource() } }
                            guard let data = QRCodeGenerator.loadBoundedImageData(fromFileURL: droppedURL) else {
                                return (true, nil)
                            }
                            return (false, QRCodeGenerator.decodeQRCode(from: data))
                        }.value

                        guard !Task.isCancelled, !isDismissed else { return }
                        if let decoded = outcome.payload {
                            deliverScannedCode(decoded)
                        } else if outcome.tooLargeOrInvalid {
                            importErrorMessage = "Could not read the dropped file (must be a local image under 20 MB)."
                        } else {
                            importErrorMessage = "No QR code was detected in the dropped file."
                        }
                    }
                }
            }
            return true
        }

        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
            Task { @MainActor in
                guard !isDismissed else { return }
                guard let data, data.count <= QRCodeGenerator.maxImageFileBytes else {
                    isDecodingImage = false
                    importErrorMessage = data == nil
                        ? "No QR code was detected in the dropped image."
                        : "The dropped image is too large to scan (max 20 MB)."
                    return
                }
                activeDecodeTask?.cancel()
                activeDecodeTask = Task {
                    defer {
                        if !isDismissed {
                            isDecodingImage = false
                        }
                        activeDecodeTask = nil
                    }
                    let decoded: String? = await Task.detached(priority: .userInitiated) {
                        QRCodeGenerator.decodeQRCode(from: data)
                    }.value

                    guard !Task.isCancelled, !isDismissed else { return }
                    if let decoded {
                        deliverScannedCode(decoded)
                    } else {
                        importErrorMessage = "No QR code was detected in the dropped image."
                    }
                }
            }
        }
        return true
    }
    #endif

    #if os(iOS)
    private func handleIOSPastedProviders(_ providers: [NSItemProvider]) {
        guard !isDecodingImage else { return }
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }) else {
            importErrorMessage = "No image found on the clipboard."
            return
        }

        importErrorMessage = nil
        isDecodingImage = true

        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
            Task { @MainActor in
                guard !isDismissed else { return }
                guard let data, data.count <= QRCodeGenerator.maxImageFileBytes else {
                    isDecodingImage = false
                    importErrorMessage = data == nil
                        ? "No QR code was detected in the clipboard image."
                        : "The clipboard image is too large to scan (max 20 MB)."
                    return
                }
                activeDecodeTask?.cancel()
                activeDecodeTask = Task {
                    defer {
                        if !isDismissed {
                            isDecodingImage = false
                        }
                        activeDecodeTask = nil
                    }
                    let decoded: String? = await Task.detached(priority: .userInitiated) {
                        QRCodeGenerator.decodeQRCode(from: data)
                    }.value

                    guard !Task.isCancelled, !isDismissed else { return }
                    if let decoded {
                        deliverScannedCode(decoded, fromClipboard: true)
                    } else {
                        importErrorMessage = "No QR code was detected in the clipboard image."
                    }
                }
            }
        }
    }
    #endif

    private func handlePhotoPickerItem(_ item: PhotosPickerItem) async {
        importErrorMessage = nil
        isDecodingImage = true
        defer {
            isDecodingImage = false
            selectedPhotoItem = nil
        }

        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                importErrorMessage = "Could not load the selected photo."
                return
            }
            guard !Task.isCancelled, !isDismissed else { return }
            guard data.count <= QRCodeGenerator.maxImageFileBytes else {
                importErrorMessage = "The selected photo is too large to scan (max 20 MB)."
                return
            }
            let decoded = await Task.detached(priority: .userInitiated) {
                QRCodeGenerator.decodeQRCode(from: data)
            }.value

            guard !Task.isCancelled, !isDismissed else { return }
            if let decoded {
                deliverScannedCode(decoded)
            } else {
                importErrorMessage = "No QR code was detected in the selected photo."
            }
        } catch {
            if !Task.isCancelled && !isDismissed {
                importErrorMessage = "Could not read photo: \(SecretRedactor.redact(error.localizedDescription))"
            }
        }
    }

    private func handleFileImport(_ result: Result<URL, Error>) {
        importErrorMessage = nil
        switch result {
        case .success(let url):
            guard url.isFileURL else {
                importErrorMessage = "Only local image files can be imported."
                return
            }
            isDecodingImage = true
            activeDecodeTask?.cancel()
            activeDecodeTask = Task {
                defer {
                    if !isDismissed {
                        isDecodingImage = false
                    }
                    activeDecodeTask = nil
                }
                let outcome: (tooLargeOrInvalid: Bool, payload: String?) = await Task.detached(priority: .userInitiated) {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    guard let data = QRCodeGenerator.loadBoundedImageData(fromFileURL: url) else {
                        return (true, nil)
                    }
                    return (false, QRCodeGenerator.decodeQRCode(from: data))
                }.value

                guard !Task.isCancelled, !isDismissed else { return }
                if let decoded = outcome.payload {
                    deliverScannedCode(decoded)
                } else if outcome.tooLargeOrInvalid {
                    importErrorMessage = "Could not read the selected file (must be a local image under 20 MB)."
                } else {
                    importErrorMessage = "No QR code was detected in the selected image."
                }
            }
        case .failure(let error):
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
                return
            }
            importErrorMessage = SecretRedactor.redact(error.localizedDescription)
        }
    }
}

/// Subtle corner-bracket framing guide centered inside the live camera viewfinder.
private struct ScannerReticleOverlay: View {
    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height) * 0.62
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(0.75),
                    style: StrokeStyle(lineWidth: 2.5, dash: [28, max(24, side - 56)])
                )
                .frame(width: side, height: side)
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                .shadow(color: .black.opacity(0.45), radius: 4)
        }
    }
}

#if os(iOS)
private struct CameraQRScannerRepresentable: UIViewControllerRepresentable {
    let isTorchOn: Bool
    let onCodeScanned: (String) -> Void
    let onUnavailable: (CameraUnavailableReason) -> Void
    let onTorchAvailabilityChanged: (Bool) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.onCodeScanned = onCodeScanned
        controller.onUnavailable = onUnavailable
        controller.onTorchAvailabilityChanged = onTorchAvailabilityChanged
        return controller
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {
        uiViewController.onCodeScanned = onCodeScanned
        uiViewController.onUnavailable = onUnavailable
        uiViewController.onTorchAvailabilityChanged = onTorchAvailabilityChanged
        uiViewController.setTorchEnabled(isTorchOn)
    }

    final class ScannerViewController: UIViewController {
        var onCodeScanned: ((String) -> Void)?
        var onUnavailable: ((CameraUnavailableReason) -> Void)?
        var onTorchAvailabilityChanged: ((Bool) -> Void)?

        /// Thread-safe, queue-confined camera session controller isolating `AVCaptureSession`
        /// and delegate callbacks from `@MainActor` `UIViewController` state.
        private final class SessionBox: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
            let session = AVCaptureSession()
            private let sessionQueue = DispatchQueue(label: "com.artsabintsev.breaker.iosqr")
            private let lock = NSLock()
            private var _captureDevice: AVCaptureDevice?
            private var _isConfigured = false
            private var _isViewVisible = false
            private var _isStoppedAfterEmit = false
            private var _desiredTorchOn = false
            private var _didEmitCode = false
            private var _onCodeScanned: (@Sendable (String) -> Void)?
            private var _onUnavailable: (@Sendable (CameraUnavailableReason) -> Void)?
            private var _onTorchAvailabilityChanged: (@Sendable (Bool) -> Void)?
            private var _onDeviceConfigured: (@Sendable (AVCaptureDevice) -> Void)?

            var onCodeScanned: (@Sendable (String) -> Void)? {
                get { lock.withLock { _onCodeScanned } }
                set { lock.withLock { _onCodeScanned = newValue } }
            }
            var onUnavailable: (@Sendable (CameraUnavailableReason) -> Void)? {
                get { lock.withLock { _onUnavailable } }
                set { lock.withLock { _onUnavailable = newValue } }
            }
            var onTorchAvailabilityChanged: (@Sendable (Bool) -> Void)? {
                get { lock.withLock { _onTorchAvailabilityChanged } }
                set { lock.withLock { _onTorchAvailabilityChanged = newValue } }
            }
            var onDeviceConfigured: (@Sendable (AVCaptureDevice) -> Void)? {
                get { lock.withLock { _onDeviceConfigured } }
                set { lock.withLock { _onDeviceConfigured = newValue } }
            }

            func setViewVisible(_ visible: Bool) {
                lock.withLock { _isViewVisible = visible }
            }

            func startIfReady() {
                sessionQueue.async {
                    let canStart = self.lock.withLock {
                        self._isConfigured && self._isViewVisible && !self._isStoppedAfterEmit && !self._didEmitCode
                    }
                    guard canStart else { return }
                    if !self.session.isRunning {
                        self.session.startRunning()
                    }
                    self.applyTorchStateOnQueue()
                }
            }

            func stopAndDisableTorch() {
                sessionQueue.async {
                    let device = self.lock.withLock { self._captureDevice }
                    Self.setTorch(false, on: device)
                    if self.session.isRunning {
                        self.session.stopRunning()
                    }
                }
            }

            func setTorchEnabled(_ enabled: Bool) {
                sessionQueue.async {
                    let changed = self.lock.withLock { () -> Bool in
                        guard self._desiredTorchOn != enabled else { return false }
                        self._desiredTorchOn = enabled
                        return true
                    }
                    guard changed else { return }
                    self.applyTorchStateOnQueue()
                }
            }

            func configureAndStartIfVisible() {
                sessionQueue.async {
                    let alreadyConfigured = self.lock.withLock { self._isConfigured }
                    if alreadyConfigured {
                        let canStart = self.lock.withLock {
                            self._isViewVisible && !self._isStoppedAfterEmit && !self._didEmitCode
                        }
                        if canStart, !self.session.isRunning {
                            self.session.startRunning()
                            self.applyTorchStateOnQueue()
                        }
                        return
                    }

                    guard let device = self.configureSessionOnQueue() else { return }
                    self.lock.withLock {
                        self._captureDevice = device
                        self._isConfigured = true
                    }

                    self.onTorchAvailabilityChanged?(device.hasTorch)
                    self.onDeviceConfigured?(device)

                    let canStart = self.lock.withLock {
                        self._isViewVisible && !self._isStoppedAfterEmit && !self._didEmitCode
                    }
                    if canStart, !self.session.isRunning {
                        self.session.startRunning()
                        self.applyTorchStateOnQueue()
                    }
                }
            }

            private func configureSessionOnQueue() -> AVCaptureDevice? {
                guard let device = AVCaptureDevice.default(for: .video) else {
                    onUnavailable?(.noCamera)
                    return nil
                }

                session.beginConfiguration()
                defer { session.commitConfiguration() }

                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    guard session.canAddInput(input) else {
                        onUnavailable?(.setupFailed("Unable to initialize camera input."))
                        return nil
                    }
                    session.addInput(input)

                    let metadataOutput = AVCaptureMetadataOutput()
                    guard session.canAddOutput(metadataOutput) else {
                        onUnavailable?(.setupFailed("Unable to initialize QR metadata scanner."))
                        return nil
                    }
                    session.addOutput(metadataOutput)

                    guard metadataOutput.availableMetadataObjectTypes.contains(.qr) else {
                        onUnavailable?(.setupFailed("QR code scanning is not supported by this camera."))
                        return nil
                    }
                    metadataOutput.setMetadataObjectsDelegate(self, queue: sessionQueue)
                    metadataOutput.metadataObjectTypes = [.qr]
                    return device
                } catch {
                    onUnavailable?(.setupFailed("Camera setup failed: \(SecretRedactor.redact(error.localizedDescription))"))
                    return nil
                }
            }

            private func applyTorchStateOnQueue() {
                let (device, desiredTorchOn) = lock.withLock { (self._captureDevice, self._desiredTorchOn) }
                guard let device, session.isRunning else { return }
                Self.setTorch(desiredTorchOn, on: device)
            }

            private static func setTorch(_ enabled: Bool, on device: AVCaptureDevice?) {
                guard let device, device.hasTorch else { return }
                let targetMode: AVCaptureDevice.TorchMode = enabled ? .on : .off
                guard device.torchMode != targetMode else { return }
                do {
                    try device.lockForConfiguration()
                    defer { device.unlockForConfiguration() }
                    if enabled, device.isTorchModeSupported(.on) {
                        try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
                    } else if device.isTorchModeSupported(.off) {
                        device.torchMode = .off
                    }
                } catch {
                    // Torch control is best-effort; ignore transient lock failures.
                }
            }

            func metadataOutput(
                _ output: AVCaptureMetadataOutput,
                didOutput metadataObjects: [AVMetadataObject],
                from connection: AVCaptureConnection
            ) {
                let alreadyEmitted = lock.withLock { _didEmitCode }
                guard !alreadyEmitted else { return }

                for object in metadataObjects {
                    guard let readable = object as? AVMetadataMachineReadableCodeObject,
                          readable.type == .qr,
                          let value = readable.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !value.isEmpty
                    else {
                        continue
                    }

                    let (claimed, device) = lock.withLock { () -> (Bool, AVCaptureDevice?) in
                        guard !_didEmitCode else { return (false, nil) }
                        _didEmitCode = true
                        _isStoppedAfterEmit = true
                        return (true, _captureDevice)
                    }
                    guard claimed else { return }

                    Self.setTorch(false, on: device)
                    if session.isRunning {
                        session.stopRunning()
                    }
                    onCodeScanned?(value)
                    return
                }
            }
        }

        private nonisolated let sessionBox = SessionBox()
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var rotationCoordinatorStorage: AnyObject?

        deinit {
            sessionBox.stopAndDisableTorch()
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black

            sessionBox.onCodeScanned = { [weak self] code in
                Task { @MainActor [weak self] in
                    self?.onCodeScanned?(code)
                }
            }
            sessionBox.onUnavailable = { [weak self] reason in
                Task { @MainActor [weak self] in
                    self?.onUnavailable?(reason)
                }
            }
            sessionBox.onTorchAvailabilityChanged = { [weak self] available in
                Task { @MainActor [weak self] in
                    self?.onTorchAvailabilityChanged?(available)
                }
            }
            sessionBox.onDeviceConfigured = { [weak self] device in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if #available(iOS 17.0, *) {
                        self.rotationCoordinatorStorage = AVCaptureDevice.RotationCoordinator(
                            device: device,
                            previewLayer: self.previewLayer
                        )
                    }
                    self.updatePreviewOrientation()
                }
            }

            let preview = AVCaptureVideoPreviewLayer(session: sessionBox.session)
            preview.videoGravity = .resizeAspectFill
            preview.frame = view.bounds
            view.layer.addSublayer(preview)
            previewLayer = preview

            checkPermissionAndConfigure()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            sessionBox.setViewVisible(true)
            updatePreviewOrientation()
            sessionBox.startIfReady()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
            updatePreviewOrientation()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            sessionBox.setViewVisible(false)
            sessionBox.stopAndDisableTorch()
        }

        func setTorchEnabled(_ enabled: Bool) {
            sessionBox.setTorchEnabled(enabled)
        }

        private func checkPermissionAndConfigure() {
            guard AVCaptureDevice.default(for: .video) != nil else {
                onUnavailable?(.noCamera)
                return
            }

            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                sessionBox.configureAndStartIfVisible()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if granted {
                            self.sessionBox.configureAndStartIfVisible()
                        } else {
                            self.onUnavailable?(.permissionDenied)
                        }
                    }
                }
            case .denied:
                onUnavailable?(.permissionDenied)
            case .restricted:
                onUnavailable?(.permissionRestricted)
            @unknown default:
                onUnavailable?(.permissionDenied)
            }
        }

        private func updatePreviewOrientation() {
            guard let connection = previewLayer?.connection else { return }
            if #available(iOS 17.0, *) {
                if let coordinator = rotationCoordinatorStorage as? AVCaptureDevice.RotationCoordinator {
                    let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                    if connection.isVideoRotationAngleSupported(angle) {
                        connection.videoRotationAngle = angle
                    }
                }
            } else if connection.isVideoOrientationSupported,
                      let interfaceOrientation = view.window?.windowScene?.interfaceOrientation,
                      let videoOrientation = Self.videoOrientation(for: interfaceOrientation) {
                connection.videoOrientation = videoOrientation
            }
        }

        @available(iOS, deprecated: 17.0)
        private static func videoOrientation(
            for interfaceOrientation: UIInterfaceOrientation
        ) -> AVCaptureVideoOrientation? {
            switch interfaceOrientation {
            case .portrait: return .portrait
            case .portraitUpsideDown: return .portraitUpsideDown
            case .landscapeLeft: return .landscapeLeft
            case .landscapeRight: return .landscapeRight
            default: return nil
            }
        }
    }
}
#elseif os(macOS)
private struct CameraQRScannerRepresentable: NSViewControllerRepresentable {
    let onCodeScanned: (String) -> Void
    let onUnavailable: (CameraUnavailableReason) -> Void

    func makeNSViewController(context: Context) -> MacScannerViewController {
        let controller = MacScannerViewController()
        controller.onCodeScanned = onCodeScanned
        controller.onUnavailable = onUnavailable
        return controller
    }

    func updateNSViewController(_ nsViewController: MacScannerViewController, context: Context) {
        nsViewController.onCodeScanned = onCodeScanned
        nsViewController.onUnavailable = onUnavailable
    }

    final class MacScannerViewController: NSViewController {
        var onCodeScanned: ((String) -> Void)?
        var onUnavailable: ((CameraUnavailableReason) -> Void)?

        /// Thread-safe, queue-confined webcam capture controller isolating `AVCaptureSession`
        /// and frame-decoding delegate callbacks from `@MainActor` `NSViewController` state.
        private final class SessionBox: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
            let session = AVCaptureSession()
            private let videoQueue = DispatchQueue(label: "com.artsabintsev.breaker.macqr")
            private let lock = NSLock()
            private var _isConfigured = false
            private var _isViewVisible = false
            private var _didEmitCode = false

            private let ciContext = CIContext(options: [.cacheIntermediates: false])
            private lazy var qrDetector = CIDetector(
                ofType: CIDetectorTypeQRCode,
                context: ciContext,
                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
            )
            private var lastScanTimestamp: CFAbsoluteTime = 0
            private var fallbackFrameCounter: Int = 0
            private var _onCodeScanned: (@Sendable (String) -> Void)?
            private var _onUnavailable: (@Sendable (CameraUnavailableReason) -> Void)?

            var onCodeScanned: (@Sendable (String) -> Void)? {
                get { lock.withLock { _onCodeScanned } }
                set { lock.withLock { _onCodeScanned = newValue } }
            }
            var onUnavailable: (@Sendable (CameraUnavailableReason) -> Void)? {
                get { lock.withLock { _onUnavailable } }
                set { lock.withLock { _onUnavailable = newValue } }
            }

            func setViewVisible(_ visible: Bool) {
                lock.withLock { _isViewVisible = visible }
            }

            private func canStartRunning() -> Bool {
                lock.withLock { _isConfigured && _isViewVisible && !_didEmitCode }
            }

            private func markEmittedIfFirst() -> Bool {
                lock.withLock {
                    guard !_didEmitCode else { return false }
                    _didEmitCode = true
                    return true
                }
            }

            func startIfReady() {
                videoQueue.async {
                    guard self.canStartRunning() else { return }
                    if !self.session.isRunning {
                        self.session.startRunning()
                    }
                }
            }

            func stopRunning() {
                videoQueue.async {
                    if self.session.isRunning {
                        self.session.stopRunning()
                    }
                }
            }

            func configureAndStartIfVisible() {
                videoQueue.async {
                    let alreadyConfigured = self.lock.withLock { self._isConfigured }
                    if alreadyConfigured {
                        if self.canStartRunning(), !self.session.isRunning {
                            self.session.startRunning()
                        }
                        return
                    }

                    guard self.configureSessionOnQueue() else { return }
                    self.lock.withLock { self._isConfigured = true }

                    if self.canStartRunning(), !self.session.isRunning {
                        self.session.startRunning()
                    }
                }
            }

            private func configureSessionOnQueue() -> Bool {
                guard let device = AVCaptureDevice.default(for: .video) else {
                    onUnavailable?(.noCamera)
                    return false
                }

                session.beginConfiguration()
                defer { session.commitConfiguration() }

                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    guard session.canAddInput(input) else {
                        onUnavailable?(.setupFailed("Unable to initialize webcam input."))
                        return false
                    }
                    session.addInput(input)

                    let output = AVCaptureVideoDataOutput()
                    output.alwaysDiscardsLateVideoFrames = true
                    output.setSampleBufferDelegate(self, queue: videoQueue)
                    guard session.canAddOutput(output) else {
                        onUnavailable?(.setupFailed("Unable to initialize video frame output."))
                        return false
                    }
                    session.addOutput(output)
                    return true
                } catch {
                    onUnavailable?(.setupFailed("Camera setup failed: \(SecretRedactor.redact(error.localizedDescription))"))
                    return false
                }
            }

            func captureOutput(
                _ output: AVCaptureOutput,
                didOutput sampleBuffer: CMSampleBuffer,
                from connection: AVCaptureConnection
            ) {
                let alreadyEmitted = lock.withLock { _didEmitCode }
                guard !alreadyEmitted else { return }

                let now = CFAbsoluteTimeGetCurrent()
                guard now - lastScanTimestamp >= 0.12 else { return }
                lastScanTimestamp = now

                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
                guard let payload = detectQRCode(in: pixelBuffer) else { return }
                guard markEmittedIfFirst() else { return }

                if session.isRunning {
                    session.stopRunning()
                }
                onCodeScanned?(payload)
            }

            private func detectQRCode(in pixelBuffer: CVPixelBuffer) -> String? {
                let request = VNDetectBarcodesRequest()
                request.symbologies = [.qr]
                let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
                var visionFailed = false
                do {
                    try handler.perform([request])
                    if let observations = request.results {
                        for observation in observations {
                            if let payload = observation.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !payload.isEmpty {
                                return payload
                            }
                        }
                    }
                } catch {
                    visionFailed = true
                }

                let shouldRunFallback = visionFailed || (fallbackFrameCounter % 4 == 0)
                fallbackFrameCounter &+= 1
                guard shouldRunFallback else { return nil }

                let image = CIImage(cvPixelBuffer: pixelBuffer)
                if let features = qrDetector?.features(in: image) as? [CIQRCodeFeature] {
                    return features
                        .compactMap { $0.messageString?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty }
                }
                return nil
            }
        }

        private nonisolated let sessionBox = SessionBox()
        private var previewLayer: AVCaptureVideoPreviewLayer?

        deinit {
            sessionBox.stopRunning()
        }

        override func loadView() {
            view = NSView()
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.black.cgColor
        }

        override func viewDidLoad() {
            super.viewDidLoad()

            sessionBox.onCodeScanned = { [weak self] payload in
                Task { @MainActor [weak self] in
                    self?.onCodeScanned?(payload)
                }
            }
            sessionBox.onUnavailable = { [weak self] reason in
                Task { @MainActor [weak self] in
                    self?.onUnavailable?(reason)
                }
            }

            let preview = AVCaptureVideoPreviewLayer(session: sessionBox.session)
            preview.videoGravity = .resizeAspectFill
            preview.frame = view.bounds
            preview.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            view.layer?.addSublayer(preview)
            previewLayer = preview

            checkPermissionAndConfigure()
        }

        override func viewDidAppear() {
            super.viewDidAppear()
            sessionBox.setViewVisible(true)
            sessionBox.startIfReady()
        }

        override func viewDidLayout() {
            super.viewDidLayout()
            previewLayer?.frame = view.bounds
        }

        override func viewWillDisappear() {
            super.viewWillDisappear()
            sessionBox.setViewVisible(false)
            sessionBox.stopRunning()
        }

        private func checkPermissionAndConfigure() {
            guard AVCaptureDevice.default(for: .video) != nil else {
                onUnavailable?(.noCamera)
                return
            }

            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                sessionBox.configureAndStartIfVisible()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if granted {
                            self.sessionBox.configureAndStartIfVisible()
                        } else {
                            self.onUnavailable?(.permissionDenied)
                        }
                    }
                }
            case .denied:
                onUnavailable?(.permissionDenied)
            case .restricted:
                onUnavailable?(.permissionRestricted)
            @unknown default:
                onUnavailable?(.permissionDenied)
            }
        }
    }
}
#endif
