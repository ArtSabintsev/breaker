import AVFoundation
import CoreVideo
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Reusable Transaction Splash Asset Descriptor

/// Media and layout descriptor for a transparent HEVC-with-Alpha transaction splash animation
/// and its matching settled transparent wordmark image. Designed to be reused across Sent,
/// Received, and Confirmed transaction celebration flows.
struct TransactionSplashAsset: Equatable, Sendable {
    /// Ambient glow palette harmonizing the splash backdrop and settled header aura with the sheet.
    enum GlowStyle: Equatable, Sendable {
        /// Ocean-mist cyan paired with molten Bitcoin amber (used for `"Sent"`).
        case oceanAmber
        /// Emerald green paired with molten Bitcoin amber (used for `"Received"` and `"Confirmed"`).
        case emeraldAmber
    }

    /// Bundle resource filename without extension (e.g. `"SentSplashAnimation"`).
    let videoResourceName: String
    /// Bundle resource file extension (e.g. `"mov"`).
    let videoExtension: String
    /// Asset catalog image name for the settled transparent wordmark (e.g. `"SentWordmark"`).
    let wordmarkImageName: String
    /// Natural `width / height` aspect ratio of the HEVC-with-Alpha video frame.
    let videoAspectRatio: CGFloat
    /// Natural `width / height` aspect ratio of the tightly cropped settled wordmark image.
    let wordmarkAspectRatio: CGFloat
    /// Exact normalized bounding box (`[0, 1]` top-left coordinates) of the wordmark inside the
    /// video's final frame so the video-to-image handoff has zero visual jump.
    let wordmarkNormalizedRect: CGRect
    /// Delay from playback start until the wordmark crystallizes (triggers `.success` haptic).
    let crystallizeHapticDelay: TimeInterval
    /// Hard safety ceiling before transitioning to header glide even if video decode stalls.
    let fallbackEndDelay: TimeInterval
    /// VoiceOver description announced for the settled header mark.
    let accessibilityTitle: String
    /// Ambient glow palette for the header aura and splash overlay backdrop.
    let glowStyle: GlowStyle

    /// Breaker's molten-amber + ocean-cyan liquid `"Sent"` broadcast splash.
    static let sent = TransactionSplashAsset(
        videoResourceName: "SentSplashAnimation",
        videoExtension: "mov",
        wordmarkImageName: "SentWordmark",
        videoAspectRatio: 540.0 / 630.0,
        wordmarkAspectRatio: 682.0 / 401.0,
        wordmarkNormalizedRect: CGRect(
            x: 0.02361,
            y: 0.23095,
            width: 0.94722,
            height: 0.47738
        ),
        crystallizeHapticDelay: 1.18,
        fallbackEndDelay: 2.15,
        accessibilityTitle: "Transaction sent",
        glowStyle: .oceanAmber
    )

    /// Breaker's molten-amber + emerald-teal liquid `"Received"` incoming celebration splash.
    static let received = TransactionSplashAsset(
        videoResourceName: "ReceivedSplashAnimation",
        videoExtension: "mov",
        wordmarkImageName: "ReceivedWordmark",
        videoAspectRatio: 540.0 / 630.0,
        wordmarkAspectRatio: 1024.0 / 348.0,
        wordmarkNormalizedRect: CGRect(
            x: 0.02963,
            y: 0.33757,
            width: 0.94074,
            height: 0.27403
        ),
        crystallizeHapticDelay: 1.05,
        fallbackEndDelay: 2.15,
        accessibilityTitle: "Bitcoin received",
        glowStyle: .emeraldAmber
    )

    /// Breaker's molten-amber + emerald-cyan liquid `"Confirmed"` finality celebration splash.
    static let confirmed = TransactionSplashAsset(
        videoResourceName: "ConfirmedSplashAnimation",
        videoExtension: "mov",
        wordmarkImageName: "ConfirmedWordmark",
        videoAspectRatio: 540.0 / 630.0,
        wordmarkAspectRatio: 1024.0 / 315.0,
        wordmarkNormalizedRect: CGRect(
            x: 0.02963,
            y: 0.34966,
            width: 0.94074,
            height: 0.24805
        ),
        crystallizeHapticDelay: 1.05,
        fallbackEndDelay: 2.15,
        accessibilityTitle: "Transaction confirmed",
        glowStyle: .emeraldAmber
    )
}

// MARK: - Transparent HEVC-with-Alpha AVPlayer Surface

#if os(iOS)
private final class TransparentPlayerUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer? {
        layer as? AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        if let playerLayer {
            playerLayer.backgroundColor = nil
            playerLayer.isOpaque = false
            playerLayer.videoGravity = .resizeAspect
            playerLayer.pixelBufferAttributes = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }
}

private struct TransparentSplashVideoView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> TransparentPlayerUIView {
        let view = TransparentPlayerUIView()
        view.playerLayer?.player = player
        return view
    }

    func updateUIView(_ uiView: TransparentPlayerUIView, context: Context) {
        if uiView.playerLayer?.player !== player {
            uiView.playerLayer?.player = player
        }
    }

    static func dismantleUIView(_ uiView: TransparentPlayerUIView, coordinator: ()) {
        uiView.playerLayer?.player = nil
    }
}
#elseif os(macOS)
private final class TransparentPlayerNSView: NSView {
    let playerLayer: AVPlayerLayer

    override init(frame frameRect: NSRect) {
        let layer = AVPlayerLayer()
        layer.backgroundColor = nil
        layer.isOpaque = false
        layer.videoGravity = .resizeAspect
        layer.pixelBufferAttributes = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        self.playerLayer = layer
        super.init(frame: frameRect)
        wantsLayer = true
        self.layer = layer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }
}

private struct TransparentSplashVideoView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> TransparentPlayerNSView {
        let view = TransparentPlayerNSView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: TransparentPlayerNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    static func dismantleNSView(_ nsView: TransparentPlayerNSView, coordinator: ()) {
        nsView.playerLayer.player = nil
    }
}
#endif

// MARK: - Playback Lifecycle Controller

@MainActor
private final class TransactionSplashPlaybackController: ObservableObject {
    let player: AVPlayer
    @Published private(set) var hasVideoURL: Bool = false

    private var endObserverTask: Task<Void, Never>?

    init(asset: TransactionSplashAsset) {
        if let url = Bundle.main.url(
            forResource: asset.videoResourceName,
            withExtension: asset.videoExtension
        ) {
            let item = AVPlayerItem(url: url)
            let avPlayer = AVPlayer(playerItem: item)
            avPlayer.isMuted = true
            avPlayer.actionAtItemEnd = .pause
            #if os(iOS)
            avPlayer.preventsDisplaySleepDuringVideoPlayback = false
            #endif
            self.player = avPlayer
            self.hasVideoURL = true
        } else {
            let avPlayer = AVPlayer()
            avPlayer.isMuted = true
            self.player = avPlayer
            self.hasVideoURL = false
        }
    }

    func startPlayback(onEnded: @escaping @MainActor () -> Void) {
        guard hasVideoURL, let item = player.currentItem else {
            onEnded()
            return
        }
        endObserverTask?.cancel()
        endObserverTask = Task { @MainActor in
            for await _ in NotificationCenter.default.notifications(
                named: .AVPlayerItemDidPlayToEndTime,
                object: item
            ) {
                guard !Task.isCancelled else { return }
                onEnded()
                return
            }
        }
        player.seek(to: .zero)
        player.play()
    }

    func tearDown() {
        endObserverTask?.cancel()
        endObserverTask = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

// MARK: - Settled Header Wordmark View

/// Crisp static transparent liquid wordmark shown in the confirmation header after the splash
/// overlay lands (and immediately when Reduce Motion is enabled).
struct SentLiquidHeaderMark: View {
    var asset: TransactionSplashAsset = .sent
    var height: CGFloat = 58
    var showAura: Bool = true
    /// Triggers the subtle entrance sheen only once the header mark is visibly revealed
    /// (rather than finishing invisibly behind the full-sheet splash video).
    var isRevealed: Bool = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sheenProgress: CGFloat = -0.85
    @State private var hasPlayedSheen: Bool = false

    private var wordWidth: CGFloat {
        height * asset.wordmarkAspectRatio
    }

    var body: some View {
        let mark = Image(asset.wordmarkImageName)
            .resizable()
            .scaledToFit()
            .frame(width: wordWidth, height: height)

        ZStack {
            if showAura {
                headerAura
            }

            mark
                .overlay {
                    if !reduceMotion && sheenProgress > -0.80 && sheenProgress < 1.35 {
                        LinearGradient(
                            colors: [
                                .clear,
                                WalletTheme.warmCrest.opacity(0.45),
                                Color.white.opacity(0.36),
                                .clear,
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: max(24, wordWidth * 0.28), height: height * 1.7)
                        .rotationEffect(.degrees(18))
                        .offset(x: sheenProgress * wordWidth)
                        .blendMode(.plusLighter)
                        .mask(mark)
                        .allowsHitTesting(false)
                    }
                }
                .shadow(
                    color: colorScheme == .dark
                        ? WalletTheme.bitcoinAmber.opacity(0.18)
                        : Color(red: 0.05, green: 0.30, blue: 0.42).opacity(0.14),
                    radius: 10,
                    y: 3
                )
        }
        .frame(width: wordWidth, height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(asset.accessibilityTitle)
        .accessibilityAddTraits(.isHeader)
        .onAppear {
            triggerSheenIfNeeded()
        }
        .onChange(of: isRevealed) { _, revealed in
            if revealed {
                triggerSheenIfNeeded()
            }
        }
    }

    private func triggerSheenIfNeeded() {
        guard isRevealed, !hasPlayedSheen, !reduceMotion else { return }
        hasPlayedSheen = true
        sheenProgress = -0.85
        withAnimation(.easeInOut(duration: 0.72).delay(0.06)) {
            sheenProgress = 1.40
        }
    }

    private var headerAura: some View {
        let scale: Double = colorScheme == .dark ? 1.0 : 0.35
        let secondaryGlow: Color = asset.glowStyle == .emeraldAmber
            ? WalletTheme.emerald
            : WalletTheme.oceanMist
        return ZStack {
            Ellipse()
                .fill(
                    EllipticalGradient(
                        colors: [
                            secondaryGlow.opacity(0.16 * scale),
                            .clear,
                        ],
                        center: .center,
                        startRadiusFraction: 0.06,
                        endRadiusFraction: 0.50
                    )
                )
                .frame(width: wordWidth * 1.48, height: height * 1.85)
                .offset(x: -wordWidth * 0.10, y: height * 0.04)

            Ellipse()
                .fill(
                    EllipticalGradient(
                        colors: [
                            WalletTheme.bitcoinAmber.opacity(0.16 * scale),
                            WalletTheme.bitcoinAmberDeep.opacity(0.05 * scale),
                            .clear,
                        ],
                        center: .center,
                        startRadiusFraction: 0.06,
                        endRadiusFraction: 0.50
                    )
                )
                .frame(width: wordWidth * 1.52, height: height * 1.88)
                .offset(x: wordWidth * 0.08, y: -height * 0.02)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Full-Sheet Transparent HEVC-with-Alpha Overlay Controller

/// Full-sheet celebration overlay: plays Breaker's hardware-decoded transparent HEVC-with-Alpha
/// splash video centered in the sheet, then swaps seamlessly onto the pixel-identical transparent
/// wordmark image and glides smoothly into the measured `targetFrame` of `SentLiquidHeaderMark`.
/// Tears down `AVPlayer` immediately once gliding starts (0% idle memory/GPU) and supports tap-to-skip.
struct SentLiquidSplashOverlay: View {
    var asset: TransactionSplashAsset = .sent
    /// Target bounding box of the settled `SentLiquidHeaderMark` in the shared stage coordinate space.
    let targetFrame: CGRect
    /// Name of the shared `CoordinateSpace` matching `targetFrame`.
    let stageCoordinateSpaceName: String
    /// Settled word height matching `SentLiquidHeaderMark`.
    let targetWordHeight: CGFloat
    /// Called once when the overlay finishes gliding into the header (or when tapped to skip).
    let onSettled: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var appLockManager: AppLockManager
    @StateObject private var playback: TransactionSplashPlaybackController
    @State private var isGlidingToHeader = false
    @State private var hasArrivedAtHeader = false
    @State private var didFinish = false
    @State private var hapticTask: Task<Void, Never>?
    @State private var fallbackTask: Task<Void, Never>?
    @State private var settleTask: Task<Void, Never>?

    private static let glideDuration: TimeInterval = 0.44

    private var isObscured: Bool {
        scenePhase != .active
            || appLockManager.isLocked
            || appLockManager.shouldShowPrivacyCover
    }

    private var shouldSkipSplashForAccessibility: Bool {
        if reduceMotion { return true }
        #if os(iOS)
        if UIAccessibility.isVoiceOverRunning { return true }
        #endif
        return false
    }

    init(
        asset: TransactionSplashAsset = .sent,
        targetFrame: CGRect,
        stageCoordinateSpaceName: String,
        targetWordHeight: CGFloat,
        onSettled: @escaping () -> Void
    ) {
        self.asset = asset
        self.targetFrame = targetFrame
        self.stageCoordinateSpaceName = stageCoordinateSpaceName
        self.targetWordHeight = targetWordHeight
        self.onSettled = onSettled
        self._playback = StateObject(wrappedValue: TransactionSplashPlaybackController(asset: asset))
    }

    var body: some View {
        GeometryReader { geo in
            let stageOrigin = geo.frame(in: .named(stageCoordinateSpaceName)).origin
            let videoRect = Self.centeredVideoRect(in: geo.size, aspectRatio: asset.videoAspectRatio)

            let startWordWidth = videoRect.width * asset.wordmarkNormalizedRect.width
            let startWordHeight = videoRect.height * asset.wordmarkNormalizedRect.height
            let startWordCenter = CGPoint(
                x: videoRect.minX + videoRect.width * asset.wordmarkNormalizedRect.midX,
                y: videoRect.minY + videoRect.height * asset.wordmarkNormalizedRect.midY
            )

            let endWordHeight = targetWordHeight
            let endWordWidth = endWordHeight * asset.wordmarkAspectRatio
            let endWordCenter = targetFrame.width > 1
                ? CGPoint(
                    x: targetFrame.midX - stageOrigin.x,
                    y: targetFrame.midY - stageOrigin.y
                )
                : CGPoint(x: geo.size.width * 0.5, y: 58)

            ZStack {
                overlayBackdrop
                    .opacity(hasArrivedAtHeader ? 0.0 : 1.0)
                    .animation(reduceMotion ? nil : .easeOut(duration: Self.glideDuration * 0.85), value: hasArrivedAtHeader)

                if !isGlidingToHeader && playback.hasVideoURL {
                    TransparentSplashVideoView(player: playback.player)
                        .frame(width: videoRect.width, height: videoRect.height)
                        .position(x: videoRect.midX, y: videoRect.midY)
                        .allowsHitTesting(false)
                }

                if isGlidingToHeader || !playback.hasVideoURL {
                    Image(asset.wordmarkImageName)
                        .resizable()
                        .scaledToFit()
                        .frame(
                            width: hasArrivedAtHeader ? endWordWidth : startWordWidth,
                            height: hasArrivedAtHeader ? endWordHeight : startWordHeight
                        )
                        .position(
                            x: hasArrivedAtHeader ? endWordCenter.x : startWordCenter.x,
                            y: hasArrivedAtHeader ? endWordCenter.y : startWordCenter.y
                        )
                        .animation(
                            reduceMotion ? nil : .spring(response: Self.glideDuration, dampingFraction: 0.86),
                            value: hasArrivedAtHeader
                        )
                        .allowsHitTesting(false)
                }
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture {
            skipImmediately()
        }
        .onAppear {
            if isObscured || shouldSkipSplashForAccessibility {
                cancelAllTasksAndTearDown()
                finishIfNeeded()
            } else {
                startSequence()
            }
        }
        .onChange(of: reduceMotion) { _, newValue in
            if newValue {
                cancelAllTasksAndTearDown()
                finishIfNeeded()
            }
        }
        .onChange(of: isObscured) { _, obscured in
            if obscured {
                cancelAllTasksAndTearDown()
                finishIfNeeded()
            }
        }
        .onDisappear {
            cancelAllTasksAndTearDown()
        }
        .accessibilityHidden(true)
    }

    private static func centeredVideoRect(in size: CGSize, aspectRatio: CGFloat) -> CGRect {
        let maxW = min(size.width * 0.96, 440)
        let maxH = min(size.height * 0.72, 510)
        let fittedW: CGFloat
        let fittedH: CGFloat
        if maxW / max(maxH, 1) > aspectRatio {
            fittedH = maxH
            fittedW = maxH * aspectRatio
        } else {
            fittedW = maxW
            fittedH = maxW / max(aspectRatio, 0.01)
        }
        return CGRect(
            x: (size.width - fittedW) * 0.5,
            y: (size.height - fittedH) * 0.45,
            width: fittedW,
            height: fittedH
        )
    }

    private var overlayBackdrop: some View {
        let primaryGlow: Color = asset.glowStyle == .emeraldAmber
            ? WalletTheme.emerald
            : WalletTheme.oceanMist
        return ZStack {
            WalletTheme.canvasBackground
                .opacity(colorScheme == .dark ? 0.95 : 0.93)

            RadialGradient(
                colors: [
                    primaryGlow.opacity(colorScheme == .dark ? 0.18 : 0.10),
                    WalletTheme.bitcoinAmber.opacity(colorScheme == .dark ? 0.13 : 0.07),
                    .clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.45),
                startRadius: 16,
                endRadius: 340
            )
        }
        .ignoresSafeArea()
    }

    private func startSequence() {
        guard !didFinish else { return }
        if isObscured {
            cancelAllTasksAndTearDown()
            finishIfNeeded()
            return
        }

        guard playback.hasVideoURL else {
            beginGlideToHeader()
            return
        }

        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.90)
        #endif

        hapticTask?.cancel()
        hapticTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(asset.crystallizeHapticDelay * 1_000_000_000))
            guard !Task.isCancelled, !didFinish, !isObscured else { return }
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
        }

        fallbackTask?.cancel()
        fallbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(asset.fallbackEndDelay * 1_000_000_000))
            guard !Task.isCancelled, !didFinish else { return }
            beginGlideToHeader()
        }

        playback.startPlayback {
            beginGlideToHeader()
        }
    }

    private func beginGlideToHeader() {
        guard !isGlidingToHeader, !didFinish else { return }
        fallbackTask?.cancel()
        fallbackTask = nil
        isGlidingToHeader = true
        playback.tearDown()

        // Trigger smooth glide on the next run-loop tick so SwiftUI animates cleanly from start -> end.
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, !didFinish else { return }
            hasArrivedAtHeader = true
            try? await Task.sleep(nanoseconds: UInt64((Self.glideDuration + 0.04) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            finishIfNeeded()
        }
    }

    private func skipImmediately() {
        cancelAllTasksAndTearDown()
        finishIfNeeded()
    }

    private func cancelAllTasksAndTearDown() {
        hapticTask?.cancel()
        hapticTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        settleTask?.cancel()
        settleTask = nil
        playback.tearDown()
    }

    private func finishIfNeeded() {
        guard !didFinish else { return }
        didFinish = true
        onSettled()
    }
}

/// Shared `PreferenceKey` measuring the settled `SentLiquidHeaderMark` frame in stage coordinates
/// so `SentLiquidSplashOverlay` glides directly into the header with zero jump.
struct TransactionSplashHeaderMarkFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 {
            value = next
        }
    }
}
