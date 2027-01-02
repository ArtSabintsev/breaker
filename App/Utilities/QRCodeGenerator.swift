import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import SwiftUI
import Vision

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Shared CoreImage QR code generator and Vision/CoreImage QR decoder for iOS and macOS.
/// Reuses a single `CIContext` and an in-memory `NSCache` so SwiftUI re-renders never
/// recompute QR bitmaps on the main thread.
enum QRCodeGenerator {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    private final class ImageBox: @unchecked Sendable {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    /// Thread-safe `NSCache` wrapper (`NSCache` is explicitly documented as thread-safe by Foundation).
    private final class SafeImageCache: @unchecked Sendable {
        private let storage: NSCache<NSString, ImageBox>

        init(countLimit: Int) {
            let cache = NSCache<NSString, ImageBox>()
            cache.countLimit = countLimit
            self.storage = cache
        }

        func object(forKey key: NSString) -> ImageBox? {
            storage.object(forKey: key)
        }

        func setObject(_ obj: ImageBox, forKey key: NSString) {
            storage.setObject(obj, forKey: key)
        }

        func removeAllObjects() {
            storage.removeAllObjects()
        }
    }

    private static let cache = SafeImageCache(countLimit: 32)

    /// Maximum image file size (20 MB) read into memory when decoding QR codes from disk,
    /// preventing OOM DoS from oversized files or special non-regular file descriptors.
    static let maxImageFileBytes: Int = 20 * 1024 * 1024

    /// Evicts all cached QR code bitmaps and payload keys from memory.
    /// Called on App Lock / sleep / wallet wipe so cached payloads never linger unnecessarily.
    static func clearCache() {
        cache.removeAllObjects()
    }

    /// Reads an image file strictly from a local regular file URL up to `maxBytes`.
    /// Rejects non-file URLs (preventing clearnet requests via `Data(contentsOf:)`) and oversized files.
    static func loadBoundedImageData(
        fromFileURL url: URL,
        maxBytes: Int = maxImageFileBytes
    ) -> Data? {
        guard url.isFileURL else { return nil }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return nil
        }
        if let fileSize = values.fileSize, (fileSize <= 0 || fileSize > maxBytes) {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1),
              !data.isEmpty,
              data.count <= maxBytes else {
            return nil
        }
        return data
    }

    /// Synchronous cache lookup for previously rendered cacheable QR codes.
    static func cachedCGImage(from string: String, scale: CGFloat = 10) -> CGImage? {
        guard !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let integerScale = max(1, Int(scale.rounded()))
        let cacheKey = "\(integerScale)|\(string)" as NSString
        return cache.object(forKey: cacheKey)?.image
    }

    /// Generates a pixel-sharp, opaque pure-black-on-pure-white QR `CGImage` suitable for
    /// both Light Mode and Dark Mode rendering.
    ///
    /// Pass `cacheable: false` for privacy-sensitive payloads (such as account `xpub`/`zpub` keys)
    /// so they are never retained as keys or bitmaps in the process-wide `NSCache`.
    static func generateCGImage(
        from string: String,
        scale: CGFloat = 10,
        cacheable: Bool = true
    ) -> CGImage? {
        guard !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let integerScale = max(1, Int(scale.rounded()))
        let cacheKey = "\(integerScale)|\(string)" as NSString
        if cacheable, let cached = cache.object(forKey: cacheKey) {
            return cached.image
        }

        guard let data = string.data(using: .utf8) else { return nil }
        let qrFilter = CIFilter.qrCodeGenerator()
        qrFilter.message = data
        qrFilter.correctionLevel = "M"

        guard let qrOutput = qrFilter.outputImage else { return nil }

        // Force pure opaque black foreground on pure opaque white background so scanners
        // always see maximum contrast regardless of display gamut or Dark Mode appearance.
        let falseColor = CIFilter.falseColor()
        falseColor.inputImage = qrOutput
        falseColor.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
        falseColor.color1 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)

        let colored = (falseColor.outputImage ?? qrOutput).cropped(to: qrOutput.extent)
        let scaleFactor = CGFloat(integerScale)
        let scaled = colored
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: scaleFactor, y: scaleFactor))
        let integralExtent = scaled.extent.integral

        guard !integralExtent.isEmpty,
              let cgImage = context.createCGImage(
                  scaled,
                  from: integralExtent,
                  format: .RGBA8,
                  colorSpace: sRGBColorSpace
              )
        else {
            return nil
        }

        if cacheable {
            cache.setObject(ImageBox(cgImage), forKey: cacheKey)
        }
        return cgImage
    }

    /// Decodes the first non-empty QR code payload from a local regular image file URL.
    /// Strictly rejects non-file URLs and files larger than `maxImageFileBytes` before reading.
    static func decodeQRCode(fromImageURL url: URL) -> String? {
        guard let data = loadBoundedImageData(fromFileURL: url) else { return nil }
        return decodeQRCode(from: data)
    }

    /// Decodes the first non-empty QR code payload from raw image data (PNG, JPEG, HEIC, etc.).
    static func decodeQRCode(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let ciImage = CIImage(data: data, options: [.applyOrientationProperty: true]) {
            return decodeQRCode(from: ciImage)
        }
        #if os(iOS)
        if let image = UIImage(data: data) {
            return decodeQRCode(from: image)
        }
        #elseif os(macOS)
        if let image = NSImage(data: data) {
            return decodeQRCode(from: image)
        }
        #endif
        return nil
    }

    #if os(iOS)
    /// Decodes the first non-empty QR code payload from a `UIImage`, respecting `imageOrientation`.
    static func decodeQRCode(from image: UIImage) -> String? {
        let orientation = cgImagePropertyOrientation(from: image.imageOrientation)
        if let ciImage = image.ciImage {
            return decodeQRCode(from: ciImage.oriented(orientation))
        }
        if let cgImage = image.cgImage {
            return decodeQRCode(from: CIImage(cgImage: cgImage).oriented(orientation))
        }
        return nil
    }

    private static func cgImagePropertyOrientation(
        from orientation: UIImage.Orientation
    ) -> CGImagePropertyOrientation {
        switch orientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
    #elseif os(macOS)
    /// Decodes the first non-empty QR code payload from an `NSImage`.
    static func decodeQRCode(from image: NSImage) -> String? {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return decodeQRCode(from: CIImage(cgImage: cgImage))
        }
        if let tiffData = image.tiffRepresentation,
           let ciImage = CIImage(data: tiffData, options: [.applyOrientationProperty: true]) {
            return decodeQRCode(from: ciImage)
        }
        return nil
    }
    #endif

    /// Decodes the first non-empty QR code payload from a `CIImage` using Vision first
    /// (for real-world angled/high-res photos) with a CoreImage `CIDetector` fallback.
    static func decodeQRCode(from ciImage: CIImage) -> String? {
        let extent = ciImage.extent
        guard !extent.isEmpty, extent.width.isFinite, extent.height.isFinite else { return nil }

        let normalized: CIImage
        if extent.origin != .zero {
            normalized = ciImage.transformed(
                by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)
            )
        } else {
            normalized = ciImage
        }

        let maxDimension = max(normalized.extent.width, normalized.extent.height)
        let downscaled: CIImage?
        if maxDimension > 2048 {
            let factor = 2048.0 / maxDimension
            downscaled = normalized.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        } else {
            downscaled = nil
        }

        if let downscaled, let result = decodeWithVision(ciImage: downscaled) {
            return result
        }
        if let result = decodeWithVision(ciImage: normalized) {
            return result
        }
        if let downscaled, let result = decodeWithCIDetector(ciImage: downscaled) {
            return result
        }
        return decodeWithCIDetector(ciImage: normalized)
    }

    private static func decodeWithVision(ciImage: CIImage) -> String? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(ciImage: ciImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observations = request.results else { return nil }
        for observation in observations {
            if let payload = observation.payloadStringValue,
               !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return payload
            }
        }
        return nil
    }

    private static func decodeWithCIDetector(ciImage: CIImage) -> String? {
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: context,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        guard let features = detector?.features(in: ciImage) as? [CIQRCodeFeature] else {
            return nil
        }
        return features
            .compactMap(\.messageString)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// Pixel-sharp QR code view with pure black-on-white contrast, configurable quiet zone,
/// and optional standard Breaker elevation shadow.
struct QRCodeView: View, Equatable {
    let payload: String
    var cornerRadius: CGFloat = 16
    var quietZonePadding: CGFloat = 16
    var cacheable: Bool = true
    var showsShadow: Bool = true

    @State private var renderedImage: CGImage?
    @State private var renderedPayload: String = ""
    @State private var renderFailed: Bool = false

    private struct RenderKey: Equatable {
        let payload: String
        let cacheable: Bool
    }

    init(
        payload: String,
        cornerRadius: CGFloat = 16,
        quietZonePadding: CGFloat = 16,
        cacheable: Bool = true,
        showsShadow: Bool = true
    ) {
        self.payload = payload
        self.cornerRadius = cornerRadius
        self.quietZonePadding = quietZonePadding
        self.cacheable = cacheable
        self.showsShadow = showsShadow
        if cacheable, let cached = QRCodeGenerator.cachedCGImage(from: payload) {
            self._renderedImage = State(initialValue: cached)
            self._renderedPayload = State(initialValue: payload)
        } else {
            self._renderedImage = State(initialValue: nil)
            self._renderedPayload = State(initialValue: "")
        }
    }

    nonisolated static func == (lhs: QRCodeView, rhs: QRCodeView) -> Bool {
        lhs.payload == rhs.payload
            && lhs.cornerRadius == rhs.cornerRadius
            && lhs.quietZonePadding == rhs.quietZonePadding
            && lhs.cacheable == rhs.cacheable
            && lhs.showsShadow == rhs.showsShadow
    }

    private var hasNonEmptyPayload: Bool {
        !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayedImage: CGImage? {
        guard hasNonEmptyPayload else { return nil }
        if renderedPayload == payload, let renderedImage {
            return renderedImage
        }
        if cacheable, let cached = QRCodeGenerator.cachedCGImage(from: payload) {
            return cached
        }
        return renderedImage
    }

    var body: some View {
        Group {
            if let cgImage = displayedImage {
                Image(decorative: cgImage, scale: 1.0)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(quietZonePadding)
                    .aspectRatio(1, contentMode: .fit)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
                    )
                    .shadow(color: showsShadow ? .black.opacity(0.08) : .clear, radius: 8, y: 2)
            } else if hasNonEmptyPayload && !renderFailed {
                Color.white
                    .overlay {
                        ProgressView()
                            .controlSize(.small)
                    }
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
                    )
                    .shadow(color: showsShadow ? .black.opacity(0.08) : .clear, radius: 8, y: 2)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "qrcode")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("QR Unavailable")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(hasNonEmptyPayload
                         ? "Could not render QR code."
                         : "No data available to encode.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(quietZonePadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .background(WalletTheme.recessedBackground)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                )
            }
        }
        .task(id: RenderKey(payload: payload, cacheable: cacheable)) {
            guard hasNonEmptyPayload else {
                renderedImage = nil
                renderedPayload = ""
                renderFailed = false
                return
            }
            if renderedPayload == payload, renderedImage != nil {
                renderFailed = false
                return
            }
            if cacheable, let cached = QRCodeGenerator.cachedCGImage(from: payload) {
                renderedImage = cached
                renderedPayload = payload
                renderFailed = false
                return
            }

            let targetPayload = payload
            let isCacheable = cacheable
            let generated = await Task.detached(priority: .userInitiated) {
                QRCodeGenerator.generateCGImage(from: targetPayload, cacheable: isCacheable)
            }.value
            guard !Task.isCancelled else { return }
            if let generated {
                renderedImage = generated
                renderedPayload = targetPayload
                renderFailed = false
            } else {
                renderedImage = nil
                renderedPayload = ""
                renderFailed = true
            }
        }
        .onDisappear {
            if !cacheable {
                renderedImage = nil
                renderedPayload = ""
            }
        }
    }
}
