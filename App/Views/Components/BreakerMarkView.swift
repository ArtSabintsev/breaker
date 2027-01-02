import SwiftUI
import Metal
import MetalKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Motion intensity for `BreakerMarkView`.
enum BreakerMarkMotion: Equatable {
    /// Completely static with zero timer or GPU overhead.
    case calm
    /// Slow, subtle ocean swell for hero placements (onboarding, lock screen).
    case ambient
    /// Energetic left-to-right surge and foam sheen while syncing.
    case syncing
    /// Stronger cresting swell with expanding tide rings for launch / loading states.
    case cresting

    var isActive: Bool {
        self != .calm
    }

    var swellStrength: Double {
        switch self {
        case .calm: return 0
        case .ambient: return 0.35
        case .syncing: return 0.65
        case .cresting: return 0.75
        }
    }

    var speed: Double {
        switch self {
        case .calm: return 0
        case .ambient: return 0.65
        case .syncing: return 1.25
        case .cresting: return 1.15
        }
    }

    var sheenIntensity: Double {
        switch self {
        case .calm: return 0
        case .ambient: return 0.22
        case .syncing: return 0.44
        case .cresting: return 0.42
        }
    }
}

/// Animated wave Bitcoin emblem combining multi-harmonic ocean swell, subtle 3D wave roll,
/// an alpha-masked foam-crest sheen sweep, and procedural Canvas wave currents/tide rings.
/// Pure SwiftUI (no external dependencies or Metal Toolchain required), pauses its timeline
/// completely when `.calm` settles, and automatically respects Reduce Motion.
struct BreakerMarkView: View {
    let size: CGFloat
    var motion: BreakerMarkMotion = .calm
    var showAura: Bool = false
    var showTideRings: Bool = false
    var showShadow: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @State private var activeOrigin: Date = Date()
    @State private var settleOrigin: Date?
    @State private var settleFromMotion: BreakerMarkMotion = .calm
    @State private var settlePhaseOffset: Double = 0
    @State private var isSettling: Bool = false
    @State private var settleTask: Task<Void, Never>?

    private static let rampUpDuration: TimeInterval = 0.28
    private static let settleDuration: TimeInterval = 0.50

    private var shouldRunTimeline: Bool {
        !reduceMotion && scenePhase == .active && (motion.isActive || isSettling)
    }

    var body: some View {
        ZStack {
            if shouldRunTimeline {
                TimelineView(.animation) { context in
                    emblemContent(sample: waveSample(at: context.date))
                }
            } else {
                emblemContent(sample: .rest)
            }
        }
        .frame(width: size, height: size)
        .onAppear {
            if motion.isActive {
                activeOrigin = Date()
                settleOrigin = nil
                isSettling = false
                settleFromMotion = motion
            }
        }
        .onChange(of: motion) { _, newMotion in
            settleTask?.cancel()
            settleTask = nil
            let now = Date()
            if newMotion.isActive {
                activeOrigin = now
                settleOrigin = nil
                isSettling = false
                settleFromMotion = newMotion
            } else if !reduceMotion {
                let elapsed = max(0, now.timeIntervalSince(activeOrigin))
                settlePhaseOffset = elapsed * settleFromMotion.speed
                settleOrigin = now
                isSettling = true
                settleTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64((Self.settleDuration + 0.04) * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    if motion == .calm {
                        isSettling = false
                        settleOrigin = nil
                    }
                    settleTask = nil
                }
            } else {
                isSettling = false
                settleOrigin = nil
            }
        }
        .onDisappear {
            settleTask?.cancel()
            settleTask = nil
        }
        .accessibilityHidden(true)
    }

    private struct WaveSample {
        let phase: Double
        let strength: Double
        let sheen: Double
        let energy: Double

        static let rest = WaveSample(phase: 0, strength: 0, sheen: 0, energy: 0)
    }

    private func waveSample(at date: Date) -> WaveSample {
        if motion.isActive {
            let elapsed = max(0, date.timeIntervalSince(activeOrigin))
            let ramp = min(1.0, elapsed / Self.rampUpDuration)
            let easedRamp = 1.0 - pow(1.0 - ramp, 3.0)
            return WaveSample(
                phase: elapsed * motion.speed,
                strength: motion.swellStrength * easedRamp,
                sheen: motion.sheenIntensity * easedRamp,
                energy: easedRamp
            )
        }

        if isSettling, let settleOrigin {
            let elapsed = max(0, date.timeIntervalSince(settleOrigin))
            let progress = min(1.0, elapsed / Self.settleDuration)
            let decay = pow(1.0 - progress, 2.2)
            return WaveSample(
                phase: settlePhaseOffset + elapsed * settleFromMotion.speed * 0.65,
                strength: settleFromMotion.swellStrength * decay,
                sheen: settleFromMotion.sheenIntensity * decay,
                energy: decay
            )
        }

        return .rest
    }

    @ViewBuilder
    private func emblemContent(sample: WaveSample) -> some View {
        ZStack {
            if showAura {
                auraLayer(sample: sample)
            }

            if showTideRings && (motion.isActive || isSettling) && !reduceMotion {
                tideRingLayer(phase: sample.phase, energy: sample.energy)
            }

            markImage(sample: sample)
        }
    }

    private func auraLayer(sample: WaveSample) -> some View {
        let breath = reduceMotion ? 0.5 : (0.5 + 0.5 * sin(sample.phase * 1.2))
        let glowScale = 1.0 + CGFloat(breath * 0.035 * max(sample.energy, motion.isActive ? 0.35 : 0))
        let amberOpacity = 0.14 + 0.08 * breath * (motion.isActive ? 1.0 : 0.35)
        let mistOpacity = 0.06 + 0.05 * (1.0 - breath) * (motion.isActive ? 1.0 : 0.35)

        return ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            WalletTheme.oceanMist.opacity(mistOpacity),
                            Color.clear,
                        ],
                        center: .center,
                        startRadius: size * 0.08,
                        endRadius: size * 0.85
                    )
                )
                .frame(width: size * 1.72, height: size * 1.72)
                .offset(x: -size * 0.06, y: size * 0.05)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            WalletTheme.bitcoinAmber.opacity(amberOpacity),
                            WalletTheme.bitcoinAmberDeep.opacity(amberOpacity * 0.32),
                            Color.clear,
                        ],
                        center: .center,
                        startRadius: size * 0.10,
                        endRadius: size * 0.88
                    )
                )
                .frame(width: size * 1.78, height: size * 1.78)
                .scaleEffect(glowScale)
        }
        .allowsHitTesting(false)
    }

    /// Single refined hairline crest ring expanding softly outward during active tide states.
    private func tideRingLayer(phase: Double, energy: Double) -> some View {
        Canvas(opaque: false, rendersAsynchronously: true) { context, canvasSize in
            let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            let baseRadius = size * 0.50

            let progress = (phase * 0.36).truncatingRemainder(dividingBy: 1.0)
            let eased = 1.0 - pow(1.0 - progress, 2.2)
            let radius = baseRadius * (0.94 + CGFloat(eased) * 0.62)
            let opacity = sin(progress * .pi) * (1.0 - progress * 0.35) * 0.34 * energy

            guard opacity > 0.01 else { return }

            let rect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            let ringPath = Path(ellipseIn: rect)
            let gradient = Gradient(colors: [
                WalletTheme.oceanMist.opacity(opacity),
                WalletTheme.bitcoinAmber.opacity(opacity),
            ])
            context.stroke(
                ringPath,
                with: .linearGradient(
                    gradient,
                    startPoint: CGPoint(x: rect.minX, y: rect.midY),
                    endPoint: CGPoint(x: rect.maxX, y: rect.midY)
                ),
                lineWidth: max(1.0, size * 0.022)
            )
        }
        .frame(width: size * 1.85, height: size * 1.85)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func markImage(sample: WaveSample) -> some View {
        let base = Image("BreakerMark")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)

        if !reduceMotion, sample.strength > 0.005 {
            // Calm, sculptural swell paired with a clean molten-amber / foam-white sheen sweep.
            let swell = sin(sample.phase * 1.55)
            let yBob = CGFloat(swell * Double(size) * 0.015 * sample.strength)
            let swellScale = 1.0 + CGFloat(sin(sample.phase * 1.55 + 0.45) * 0.014 * sample.strength)

            let sweepCycle = (sample.phase * 0.42).truncatingRemainder(dividingBy: 1.0)
            let sheenOffset = (-0.95 + sweepCycle * 2.0) * Double(size)

            base
                .overlay {
                    if sample.sheen > 0.01 {
                        Color.clear
                            .overlay {
                                LinearGradient(
                                    colors: [
                                        Color.clear,
                                        WalletTheme.warmCrest.opacity(sample.sheen * 0.85),
                                        Color.white.opacity(sample.sheen * 0.52),
                                        Color.clear,
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                .frame(width: size * 0.56, height: size * 1.55)
                                .rotationEffect(.degrees(16))
                                .offset(x: CGFloat(sheenOffset))
                                .allowsHitTesting(false)
                            }
                            .mask(base)
                            .blendMode(.plusLighter)
                    }
                }
                .scaleEffect(swellScale)
                .offset(y: yBob)
                .shadow(
                    color: showShadow ? WalletTheme.bitcoinAmber.opacity(0.16 + 0.12 * sample.energy) : .clear,
                    radius: showShadow ? max(6, size * 0.22) : 0,
                    y: showShadow ? max(2, size * 0.07) : 0
                )
        } else {
            base
                .opacity(reduceMotion && motion == .syncing ? 0.85 : 1.0)
                .shadow(
                    color: showShadow ? WalletTheme.bitcoinAmber.opacity(0.16) : .clear,
                    radius: showShadow ? max(6, size * 0.22) : 0,
                    y: showShadow ? max(2, size * 0.07) : 0
                )
        }
    }
}

/// Quiet desktop toolbar refresh glyph (non-spinning; sync state is communicated by
/// `BreakerWordmarkView` and `BreakerSyncPulseDot`).
struct BreakerRefreshIcon: View {
    let isSyncing: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "arrow.clockwise")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(isSyncing ? WalletTheme.amberText(for: colorScheme) : Color.secondary)
            .opacity(isSyncing ? 0.82 : 1.0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isSyncing)
    }
}

/// Pulsing tide indicator dot shown beside "Updating…" in secondary status bars when the Wave B banner isn't visible.
struct BreakerSyncPulseDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if reduceMotion || scenePhase != .active {
                Circle()
                    .fill(WalletTheme.bitcoinAmber)
                    .frame(width: 6, height: 6)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    let wave = 0.5 + 0.5 * sin(t * 4.2)
                    ZStack {
                        Circle()
                            .fill(WalletTheme.oceanMist.opacity(0.45 * (1.0 - wave)))
                            .frame(width: 6 + CGFloat(wave * 7), height: 6 + CGFloat(wave * 7))
                        Circle()
                            .fill(WalletTheme.bitcoinAmber)
                            .frame(width: 6, height: 6)
                            .scaleEffect(0.88 + CGFloat(wave * 0.22))
                    }
                    .frame(width: 13, height: 13)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Quantum vacuum pull-to-refresh animation for iOS / iPadOS.
/// - Pulling down activates real-time Metal Q1 bubble-chamber pair production across the pull cavity:
///   molten Bitcoin-orange `₿` particles and mirrored icy glacier-blue `₿̄` antiparticles emerge from
///   the vacuum, curve apart along opposing Lorentz tracks, and annihilate in champagne photon bursts.
/// - Crossing the refresh threshold fires a central annihilation photon flash and ripple ring.
/// - Respects Reduce Motion with a calm static particle–antiparticle pair fading in with pull progress.
struct BreakerPullToRefreshIndicator: View {
    let pullDistance: CGFloat
    let threshold: CGFloat
    let hasTriggered: Bool

    static let cavityHeight: CGFloat = 84

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var burstOrigin: Date?
    @State private var burstTask: Task<Void, Never>?

    private static let burstDuration: TimeInterval = 0.56

    private var pullProgress: CGFloat {
        let start: CGFloat = 6
        let span = max(threshold - start, 1)
        return min(1.0, max(0.0, (pullDistance - start) / span))
    }

    private var isVisible: Bool {
        pullDistance > 4
    }

    private var shouldRunBurstTimeline: Bool {
        guard !reduceMotion, scenePhase == .active else { return false }
        return isVisible && burstOrigin != nil
    }

    var body: some View {
        Group {
            if isVisible {
                ZStack {
                    if reduceMotion {
                        reduceMotionPairPreview
                    } else {
                        BreakerQuantumVacuumView(
                            energy: hasTriggered ? 1.0 : Double(pullProgress)
                        )

                        if shouldRunBurstTimeline {
                            TimelineView(.animation) { context in
                                if let origin = burstOrigin {
                                    let dt = context.date.timeIntervalSince(origin)
                                    if dt >= 0 && dt <= Self.burstDuration {
                                        annihilationTriggerBurst(elapsed: dt)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(height: Self.cavityHeight)
                .frame(maxWidth: .infinity)
                .offset(y: verticalOffset)
                .opacity(Double(min(1.0, max(0.0, (pullDistance - 4) / 20.0))))
            }
        }
        .onChange(of: hasTriggered) { _, triggered in
            burstTask?.cancel()
            burstTask = nil
            if triggered && !reduceMotion {
                let origin = Date()
                burstOrigin = origin
                burstTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64((Self.burstDuration + 0.06) * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    if burstOrigin == origin {
                        burstOrigin = nil
                    }
                    burstTask = nil
                }
            }
        }
        .onDisappear {
            burstTask?.cancel()
            burstTask = nil
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var verticalOffset: CGFloat {
        let normalized = min(1.0, max(0.0, pullDistance / max(threshold, 1)))
        let overPull = max(0, (pullDistance - threshold) * 0.20)
        return (normalized - 1.0) * (Self.cavityHeight * 0.44) + overPull
    }

    /// Calm static particle–antiparticle pair shown under Reduce Motion.
    private var reduceMotionPairPreview: some View {
        let opacity = hasTriggered ? 0.95 : Double(min(1.0, max(0.15, pullProgress)))
        return HStack(spacing: 14) {
            BreakerBitcoinIcon(size: 20, color: WalletTheme.bitcoinAmber, style: .coin)
            BreakerBitcoinIcon(size: 20, color: WalletTheme.oceanMist, style: .coin)
                .scaleEffect(x: -1, y: 1)
        }
        .opacity(opacity)
    }

    /// One-shot central champagne-white photon cross-flare and expanding quantum ripple on refresh trigger.
    private func annihilationTriggerBurst(elapsed: Double) -> some View {
        let p = min(1.0, max(0.0, elapsed / Self.burstDuration))
        let eased = 1.0 - pow(1.0 - p, 2.6)
        let ringFade = (1.0 - p) * (1.0 - p)
        let sparkFade = exp(-p * 5.5)

        return Canvas(opaque: false, rendersAsynchronously: true) { context, size in
            guard ringFade > 0.01 else { return }
            let cx = size.width / 2
            let cy = size.height / 2

            // Expanding quantum annihilation ripple ring
            let radius = CGFloat(8.0 + eased * 30.0)
            let rect = CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
            context.stroke(
                Path(ellipseIn: rect),
                with: .linearGradient(
                    Gradient(colors: [
                        WalletTheme.oceanMist.opacity(ringFade * 0.72),
                        WalletTheme.warmCrest.opacity(ringFade * 0.90),
                        WalletTheme.bitcoinAmber.opacity(ringFade * 0.80),
                    ]),
                    startPoint: CGPoint(x: rect.minX, y: rect.midY),
                    endPoint: CGPoint(x: rect.maxX, y: rect.midY)
                ),
                lineWidth: max(0.75, 1.8 * CGFloat(1.0 - p))
            )

            // Crisp cross-star photon flare at center
            if sparkFade > 0.02 {
                let arm = CGFloat(16.0 * (1.0 - p * 0.35))
                var hLine = Path()
                hLine.move(to: CGPoint(x: cx - arm, y: cy))
                hLine.addLine(to: CGPoint(x: cx + arm, y: cy))
                var vLine = Path()
                vLine.move(to: CGPoint(x: cx, y: cy - arm))
                vLine.addLine(to: CGPoint(x: cx, y: cy + arm))
                let flareStyle = StrokeStyle(lineWidth: 1.5, lineCap: .round)
                context.stroke(hLine, with: .color(WalletTheme.warmCrest.opacity(sparkFade * 0.9)), style: flareStyle)
                context.stroke(vLine, with: .color(WalletTheme.warmCrest.opacity(sparkFade * 0.9)), style: flareStyle)
            }
        }
        .frame(width: 120, height: Self.cavityHeight)
        .allowsHitTesting(false)
    }
}

/// Pixel-accurate isolated letter sprite extracted from `BreakerWordmark.png`.
private struct BreakerWordmarkLetterSlice: Sendable {
    let image: CGImage
    /// Tight bounding box in normalized `[0, 1]` top-left coordinates of the full wordmark.
    let normalizedRect: CGRect
    /// Alpha-weighted visual centroid in normalized `[0, 1]` top-left coordinates.
    let normalizedCenter: CGPoint
    /// True for the larger splashing hero `B` emblem at index 0.
    let isHeroMark: Bool
}

/// Cached connected-component letter atlas for `BreakerWordmark.png`.
private struct BreakerWordmarkAtlas: Sendable {
    let aspectRatio: CGFloat
    let letters: [BreakerWordmarkLetterSlice]
}

@MainActor
private enum BreakerWordmarkSliceCache {
    static private(set) var cached: BreakerWordmarkAtlas?
    private static var inflightTask: Task<BreakerWordmarkAtlas?, Never>?
    #if os(iOS)
    private static var didInstallMemoryWarningObserver = false
    #endif

    static func load() async -> BreakerWordmarkAtlas? {
        #if os(iOS)
        installMemoryWarningObserverIfNeeded()
        #endif
        if let cached { return cached }
        if let inflightTask { return await inflightTask.value }

        guard let sourceImage = loadWordmarkCGImage() else { return nil }

        let task = Task.detached(priority: .userInitiated) { () -> BreakerWordmarkAtlas? in
            Self.segmentWordmark(sourceImage)
        }
        inflightTask = task
        let result = await task.value
        if let result {
            cached = result
        }
        inflightTask = nil
        return result
    }

    static func clearCache() {
        cached = nil
    }

    #if os(iOS)
    private static func installMemoryWarningObserverIfNeeded() {
        guard !didInstallMemoryWarningObserver else { return }
        didInstallMemoryWarningObserver = true
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                BreakerWordmarkSliceCache.clearCache()
            }
        }
    }
    #endif

    private static func loadWordmarkCGImage() -> CGImage? {
        #if os(iOS)
        return UIImage(named: "BreakerWordmark")?.cgImage
        #elseif os(macOS)
        guard let nsImage = NSImage(named: "BreakerWordmark") else { return nil }
        return nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        return nil
        #endif
    }

    /// Segments `BreakerWordmark.png` into its 7 letter islands (`B-r-e-a-k-e-r`), using
    /// bounded distance-transform erosion if narrow foam/serif bridges connect adjacent letters,
    /// and assigns every bridge pixel, splash droplet, and anti-aliased edge to its nearest
    /// letter via multi-source BFS, producing tightly cropped `CGImage` slices with zero clipping.
    nonisolated private static func segmentWordmark(_ source: CGImage) -> BreakerWordmarkAtlas? {
        let w = source.width
        let h = source.height
        let total = w * h
        guard w > 0, h > 0 else { return nil }

        let colorSpace: CGColorSpace = {
            if let cs = source.colorSpace, cs.model == .rgb {
                return cs
            }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        var rgba = [UInt8](repeating: 0, count: total * 4)
        let drew: Bool = rgba.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return nil }

        let alphaThreshold: UInt8 = 40
        let expectedLetterCount = 7
        var labels = [Int32](repeating: -1, count: total)
        var queue = [Int](repeating: 0, count: total)
        var compSizes: [Int] = []
        var compMinX: [Int] = []

        func labelComponents(
            labels: inout [Int32],
            queue: inout [Int],
            compSizes: inout [Int],
            compMinX: inout [Int],
            isForeground: (Int) -> Bool
        ) {
            labels.withUnsafeMutableBufferPointer { lbl in
                lbl.initialize(repeating: -1)
            }
            compSizes.removeAll(keepingCapacity: true)
            compMinX.removeAll(keepingCapacity: true)

            labels.withUnsafeMutableBufferPointer { lbl in
                queue.withUnsafeMutableBufferPointer { q in
                    for i in 0..<total {
                        if lbl[i] == -1 && isForeground(i) {
                            let cid = Int32(compSizes.count)
                            var head = 0
                            var tail = 0
                            q[tail] = i
                            tail += 1
                            lbl[i] = cid
                            var minX = i % w

                            while head < tail {
                                let cur = q[head]
                                head += 1
                                let cx = cur % w
                                let cy = cur / w
                                if cx < minX { minX = cx }

                                if cx > 0 {
                                    let n = cur - 1
                                    if lbl[n] == -1 && isForeground(n) {
                                        lbl[n] = cid
                                        q[tail] = n
                                        tail += 1
                                    }
                                }
                                if cx + 1 < w {
                                    let n = cur + 1
                                    if lbl[n] == -1 && isForeground(n) {
                                        lbl[n] = cid
                                        q[tail] = n
                                        tail += 1
                                    }
                                }
                                if cy > 0 {
                                    let n = cur - w
                                    if lbl[n] == -1 && isForeground(n) {
                                        lbl[n] = cid
                                        q[tail] = n
                                        tail += 1
                                    }
                                }
                                if cy + 1 < h {
                                    let n = cur + w
                                    if lbl[n] == -1 && isForeground(n) {
                                        lbl[n] = cid
                                        q[tail] = n
                                        tail += 1
                                    }
                                }
                            }

                            compSizes.append(tail)
                            compMinX.append(minX)
                        }
                    }
                }
            }
        }

        rgba.withUnsafeBufferPointer { px in
            labelComponents(
                labels: &labels,
                queue: &queue,
                compSizes: &compSizes,
                compMinX: &compMinX
            ) { idx in
                px[idx * 4 + 3] > alphaThreshold
            }
        }

        // Major letter islands (>0.3% of canvas area), ordered left-to-right.
        let minLetterPixels = max(120, total / 320)
        var majorIDs = compSizes.indices
            .filter { compSizes[$0] >= minLetterPixels }
            .sorted { compMinX[$0] < compMinX[$1] }
        var compCount = compSizes.count

        // If narrow splash or serif bridges connect adjacent letters, erode via a bounded
        // distance transform until the 7 letter cores separate cleanly.
        if majorIDs.count < expectedLetterCount {
            let maxRadius = max(8, w / 80)
            let maxDist = Int16(min(maxRadius + 1, Int(Int16.max) - 1))
            var dist = [Int16](repeating: maxDist, count: total)

            rgba.withUnsafeBufferPointer { px in
                dist.withUnsafeMutableBufferPointer { d in
                    queue.withUnsafeMutableBufferPointer { q in
                        var head = 0
                        var tail = 0
                        for i in 0..<total {
                            if px[i * 4 + 3] <= alphaThreshold {
                                d[i] = 0
                                q[tail] = i
                                tail += 1
                            }
                        }

                        while head < tail {
                            let cur = q[head]
                            head += 1
                            let curD = d[cur]
                            guard curD < Int16(maxRadius) else { continue }
                            let nd = curD + 1
                            let cx = cur % w
                            let cy = cur / w

                            if cx > 0 {
                                let n = cur - 1
                                if d[n] > nd { d[n] = nd; q[tail] = n; tail += 1 }
                            }
                            if cx + 1 < w {
                                let n = cur + 1
                                if d[n] > nd { d[n] = nd; q[tail] = n; tail += 1 }
                            }
                            if cy > 0 {
                                let n = cur - w
                                if d[n] > nd { d[n] = nd; q[tail] = n; tail += 1 }
                            }
                            if cy + 1 < h {
                                let n = cur + w
                                if d[n] > nd { d[n] = nd; q[tail] = n; tail += 1 }
                            }
                        }
                    }
                }
            }

            let erodedMinPixels = max(80, (minLetterPixels * 3) / 5)
            var bestLabels = labels
            var bestMajorIDs = majorIDs
            var bestCompCount = compCount

            for radius in 1...maxRadius {
                let threshold = Int16(radius)
                dist.withUnsafeBufferPointer { d in
                    labelComponents(
                        labels: &labels,
                        queue: &queue,
                        compSizes: &compSizes,
                        compMinX: &compMinX
                    ) { idx in
                        d[idx] > threshold
                    }
                }

                let candidateIDs = compSizes.indices
                    .filter { compSizes[$0] >= erodedMinPixels }
                    .sorted { compMinX[$0] < compMinX[$1] }

                if candidateIDs.count == expectedLetterCount {
                    bestLabels = labels
                    bestMajorIDs = candidateIDs
                    bestCompCount = compSizes.count
                    break
                } else if candidateIDs.count > bestMajorIDs.count && candidateIDs.count <= expectedLetterCount {
                    bestLabels = labels
                    bestMajorIDs = candidateIDs
                    bestCompCount = compSizes.count
                }
            }

            labels = bestLabels
            majorIDs = bestMajorIDs
            compCount = bestCompCount
        }

        guard majorIDs.count >= 2, majorIDs.count <= Int(Int16.max) else { return nil }
        let letterCount = majorIDs.count

        // Use Int16 rather than Int8 so customized wordmark assets with >127 connected
        // components can never trap on integer conversion.
        var majorRemap = [Int16](repeating: -1, count: compCount)
        for (letterIndex, cid) in majorIDs.enumerated() {
            majorRemap[cid] = Int16(letterIndex)
        }

        // Multi-source BFS assigns every splash droplet and feathered edge to its nearest letter.
        var owner = [Int16](repeating: -1, count: total)
        labels.withUnsafeBufferPointer { lbl in
            majorRemap.withUnsafeBufferPointer { remap in
                owner.withUnsafeMutableBufferPointer { own in
                    queue.withUnsafeMutableBufferPointer { q in
                        var head = 0
                        var tail = 0
                        for i in 0..<total {
                            let cid = Int(lbl[i])
                            if cid >= 0 {
                                let li = remap[cid]
                                if li >= 0 {
                                    own[i] = li
                                    q[tail] = i
                                    tail += 1
                                }
                            }
                        }

                        while head < tail {
                            let cur = q[head]
                            head += 1
                            let o = own[cur]
                            let cx = cur % w
                            let cy = cur / w

                            if cx > 0 {
                                let n = cur - 1
                                if own[n] == -1 { own[n] = o; q[tail] = n; tail += 1 }
                            }
                            if cx + 1 < w {
                                let n = cur + 1
                                if own[n] == -1 { own[n] = o; q[tail] = n; tail += 1 }
                            }
                            if cy > 0 {
                                let n = cur - w
                                if own[n] == -1 { own[n] = o; q[tail] = n; tail += 1 }
                            }
                            if cy + 1 < h {
                                let n = cur + w
                                if own[n] == -1 { own[n] = o; q[tail] = n; tail += 1 }
                            }
                        }
                    }
                }
            }
        }

        var minXs = [Int](repeating: w, count: letterCount)
        var maxXs = [Int](repeating: -1, count: letterCount)
        var minYs = [Int](repeating: h, count: letterCount)
        var maxYs = [Int](repeating: -1, count: letterCount)
        var sumX = [Double](repeating: 0, count: letterCount)
        var sumY = [Double](repeating: 0, count: letterCount)
        var sumW = [Double](repeating: 0, count: letterCount)

        rgba.withUnsafeBufferPointer { px in
            owner.withUnsafeBufferPointer { own in
                for y in 0..<h {
                    let rowBase = y * w
                    for x in 0..<w {
                        let i = rowBase + x
                        let alpha = px[i * 4 + 3]
                        if alpha > 0 {
                            let li = Int(own[i])
                            guard li >= 0 else { continue }
                            if x < minXs[li] { minXs[li] = x }
                            if x > maxXs[li] { maxXs[li] = x }
                            if y < minYs[li] { minYs[li] = y }
                            if y > maxYs[li] { maxYs[li] = y }
                            let weight = Double(alpha)
                            sumX[li] += Double(x) * weight
                            sumY[li] += Double(y) * weight
                            sumW[li] += weight
                        }
                    }
                }
            }
        }

        var slices: [BreakerWordmarkLetterSlice] = []
        slices.reserveCapacity(letterCount)

        for li in 0..<letterCount {
            let x0 = minXs[li]
            let x1 = maxXs[li]
            let y0 = minYs[li]
            let y1 = maxYs[li]
            guard x1 >= x0, y1 >= y0 else { continue }

            let bw = x1 - x0 + 1
            let bh = y1 - y0 + 1
            var crop = [UInt8](repeating: 0, count: bw * bh * 4)

            rgba.withUnsafeBufferPointer { px in
                owner.withUnsafeBufferPointer { own in
                    crop.withUnsafeMutableBufferPointer { dst in
                        let targetOwner = Int16(li)
                        for ly in 0..<bh {
                            let srcRow = (y0 + ly) * w
                            let dstRow = ly * bw
                            for lx in 0..<bw {
                                let srcIdx = srcRow + x0 + lx
                                if own[srcIdx] == targetOwner {
                                    let s = srcIdx * 4
                                    let d = (dstRow + lx) * 4
                                    dst[d] = px[s]
                                    dst[d + 1] = px[s + 1]
                                    dst[d + 2] = px[s + 2]
                                    dst[d + 3] = px[s + 3]
                                }
                            }
                        }
                    }
                }
            }

            let letterCGImage: CGImage? = crop.withUnsafeMutableBytes { rawBuf in
                guard let ptr = rawBuf.baseAddress,
                      let ctx = CGContext(
                          data: ptr,
                          width: bw,
                          height: bh,
                          bitsPerComponent: 8,
                          bytesPerRow: bw * 4,
                          space: colorSpace,
                          bitmapInfo: bitmapInfo
                      ) else { return nil }
                return ctx.makeImage()
            }

            guard let letterCGImage else { return nil }

            let normRect = CGRect(
                x: CGFloat(x0) / CGFloat(w),
                y: CGFloat(y0) / CGFloat(h),
                width: CGFloat(bw) / CGFloat(w),
                height: CGFloat(bh) / CGFloat(h)
            )
            let cx = sumW[li] > 0 ? (sumX[li] / sumW[li]) / Double(w) : Double(normRect.midX)
            let cy = sumW[li] > 0 ? (sumY[li] / sumW[li]) / Double(h) : Double(normRect.midY)

            slices.append(
                BreakerWordmarkLetterSlice(
                    image: letterCGImage,
                    normalizedRect: normRect,
                    normalizedCenter: CGPoint(x: cx, y: cy),
                    isHeroMark: li == 0
                )
            )
        }

        guard slices.count == letterCount else { return nil }
        return BreakerWordmarkAtlas(
            aspectRatio: CGFloat(w) / CGFloat(h),
            letters: slices
        )
    }
}

/// Pre-cropped, vertically flipped lower-66% sprite of `BreakerWordmark.png` used to render
/// the rippled ocean-surface water reflection beneath hero wordmark placements.
@MainActor
private enum BreakerWordmarkReflectionCache {
    static private(set) var cached: CGImage?
    private static var inflightTask: Task<CGImage?, Never>?
    #if os(iOS)
    private static var didInstallMemoryWarningObserver = false
    #endif

    static func load() async -> CGImage? {
        #if os(iOS)
        installMemoryWarningObserverIfNeeded()
        #endif
        if let cached { return cached }
        if let inflightTask { return await inflightTask.value }

        guard let sourceImage = loadWordmarkCGImage() else { return nil }

        let task = Task.detached(priority: .userInitiated) { () -> CGImage? in
            Self.makeFlippedReflection(from: sourceImage)
        }
        inflightTask = task
        let result = await task.value
        if let result {
            cached = result
        }
        inflightTask = nil
        return result
    }

    static func clearCache() {
        cached = nil
    }

    #if os(iOS)
    private static func installMemoryWarningObserverIfNeeded() {
        guard !didInstallMemoryWarningObserver else { return }
        didInstallMemoryWarningObserver = true
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                BreakerWordmarkReflectionCache.clearCache()
            }
        }
    }
    #endif

    private static func loadWordmarkCGImage() -> CGImage? {
        #if os(iOS)
        return UIImage(named: "BreakerWordmark")?.cgImage
        #elseif os(macOS)
        guard let nsImage = NSImage(named: "BreakerWordmark") else { return nil }
        return nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        return nil
        #endif
    }

    /// Samples the lower ~66% of `BreakerWordmark.png` flipped vertically so both the icy-blue
    /// wave base and molten-amber letter bottoms mirror naturally on the water surface.
    nonisolated private static func makeFlippedReflection(from source: CGImage) -> CGImage? {
        let natW = source.width
        let natH = source.height
        guard natW > 0, natH > 0 else { return nil }

        let srcY = Int((Double(natH) * 0.34).rounded())
        let srcH = max(1, natH - srcY)
        guard let cropped = source.cropping(to: CGRect(x: 0, y: srcY, width: natW, height: srcH)) else {
            return nil
        }

        // Cap width at 768px (crisp 2×–3× Retina while keeping buffer ~350 KB).
        let targetW = min(natW, 768)
        let targetH = max(1, Int((Double(srcH) * (Double(targetW) / Double(natW))).rounded()))
        let colorSpace: CGColorSpace = {
            if let cs = source.colorSpace, cs.model == .rgb {
                return cs
            }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()

        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        // CGContext has a bottom-left origin, so flipping vertically places the original
        // bottom wave puddle along the top edge (y=0 in SwiftUI top-left space).
        ctx.translateBy(x: 0, y: CGFloat(targetH))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }
}

/// Animated full "Breaker" wave wordmark for hero screens, navigation bars, and sidebars.
/// Animates all 7 letters (`B-r-e-a-k-e-r`) independently as a travelling ocean wave with
/// an alpha-masked foam sheen, optional rippled water reflection beneath the wordmark,
/// smooth damping back to static rest when `.calm`, and full Reduce Motion support.
struct BreakerWordmarkView: View {
    let height: CGFloat
    var motion: BreakerMarkMotion = .calm
    var playEntranceSheen: Bool = true
    var showAura: Bool = false
    var showReflection: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    @State private var atlas: BreakerWordmarkAtlas? = BreakerWordmarkSliceCache.cached
    @State private var reflectionImage: CGImage? = BreakerWordmarkReflectionCache.cached
    @State private var activeOrigin: Date = Date()
    @State private var settleOrigin: Date?
    @State private var settleFromMotion: BreakerMarkMotion = .calm
    @State private var settlePhaseOffset: Double = 0
    @State private var isSettling: Bool = false
    @State private var entranceOrigin: Date?
    @State private var hasPlayedEntrance: Bool = false
    @State private var splashOrigin: Date?
    @State private var settleTask: Task<Void, Never>?
    @State private var entranceTask: Task<Void, Never>?
    @State private var splashTask: Task<Void, Never>?

    private static let defaultAspectRatio: CGFloat = 1230.0 / 390.0
    private static let rampUpDuration: TimeInterval = 0.32
    private static let settleDuration: TimeInterval = 0.55
    private static let entranceDuration: TimeInterval = 2.0
    private static let splashDuration: TimeInterval = 1.4
    /// Spatial wave frequency across the normalized `[0, 1]` wordmark width.
    private static let spatialWaveFrequency: Double = .pi * 2.15
    private static let waveSpeedMultiplier: Double = 2.35

    private static func wordmarkSpeed(for motion: BreakerMarkMotion) -> Double {
        switch motion {
        case .calm: return 0
        case .ambient: return 0.72    // ~3.7s cycle (lock screen & onboarding)
        case .syncing: return 0.96    // ~2.8s cycle (calm, readable nav-bar sync)
        case .cresting: return 1.05   // ~2.5s cycle (cold launch)
        }
    }

    private static func wordmarkStrength(for motion: BreakerMarkMotion) -> Double {
        switch motion {
        case .calm: return 0
        case .ambient: return 0.45
        case .syncing: return 0.68
        case .cresting: return 0.85
        }
    }

    private var wordmarkWidth: CGFloat {
        height * (atlas?.aspectRatio ?? Self.defaultAspectRatio)
    }

    private var reflectionHeight: CGFloat {
        height * 0.56
    }

    private var reflectionOverlap: CGFloat {
        height * 0.18
    }

    private var needsWordmarkAtlas: Bool {
        !reduceMotion && (motion.isActive || playEntranceSheen)
    }

    private var shouldRunTimeline: Bool {
        !reduceMotion
            && scenePhase == .active
            && (motion.isActive || isSettling || entranceOrigin != nil || (showReflection && splashOrigin != nil))
    }

    private var timelineMinimumInterval: TimeInterval? {
        motion == .ambient && !isSettling && entranceOrigin == nil && splashOrigin == nil ? (1.0 / 30.0) : nil
    }

    var body: some View {
        Group {
            if showReflection {
                wordmarkStage
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !reduceMotion {
                            triggerWaterSplash()
                        }
                    }
            } else {
                wordmarkStage
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Breaker")
        .accessibilityAddTraits(.isImage)
        .accessibilityRemoveTraits(.isButton)
        .task(id: needsWordmarkAtlas) {
            guard needsWordmarkAtlas else { return }
            if atlas == nil {
                atlas = await BreakerWordmarkSliceCache.load()
            }
            if !hasPlayedEntrance && playEntranceSheen && !reduceMotion && !motion.isActive {
                triggerEntranceRipple()
            }
        }
        .task(id: showReflection) {
            guard showReflection else { return }
            if reflectionImage == nil {
                reflectionImage = await BreakerWordmarkReflectionCache.load()
            }
        }
        .onAppear {
            let now = Date()
            if motion.isActive {
                hasPlayedEntrance = true
                activeOrigin = now
                settleOrigin = nil
                isSettling = false
                settleFromMotion = motion
            } else if atlas != nil && !hasPlayedEntrance && playEntranceSheen && !reduceMotion {
                triggerEntranceRipple()
            }
        }
        .onChange(of: motion) { _, newMotion in
            settleTask?.cancel()
            settleTask = nil
            let now = Date()
            if newMotion.isActive {
                entranceTask?.cancel()
                entranceTask = nil
                hasPlayedEntrance = true
                entranceOrigin = nil
                activeOrigin = now
                settleOrigin = nil
                isSettling = false
                settleFromMotion = newMotion
            } else if !reduceMotion {
                let elapsed = max(0, now.timeIntervalSince(activeOrigin))
                settlePhaseOffset = elapsed * Self.wordmarkSpeed(for: settleFromMotion)
                settleOrigin = now
                isSettling = true
                settleTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64((Self.settleDuration + 0.04) * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    if motion == .calm {
                        isSettling = false
                        settleOrigin = nil
                    }
                    settleTask = nil
                }
            } else {
                isSettling = false
                settleOrigin = nil
            }
        }
        .onDisappear {
            settleTask?.cancel()
            settleTask = nil
            entranceTask?.cancel()
            entranceTask = nil
            splashTask?.cancel()
            splashTask = nil
        }
    }

    @ViewBuilder
    private var wordmarkStage: some View {
        if shouldRunTimeline {
            TimelineView(.animation(minimumInterval: timelineMinimumInterval, paused: false)) { context in
                stagedWordmark(at: context.date)
            }
        } else {
            staticStagedWordmark
        }
    }

    private func triggerEntranceRipple() {
        entranceTask?.cancel()
        hasPlayedEntrance = true
        let now = Date()
        entranceOrigin = now
        entranceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((Self.entranceDuration + 0.06) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if entranceOrigin == now {
                entranceOrigin = nil
            }
            entranceTask = nil
        }
    }

    private func triggerWaterSplash() {
        splashTask?.cancel()
        let now = Date()
        splashOrigin = now
        splashTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((Self.splashDuration + 0.06) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if splashOrigin == now {
                splashOrigin = nil
            }
            splashTask = nil
        }
    }

    private func splashStrength(at date: Date) -> Double {
        guard let splashOrigin else { return 0 }
        let dt = max(0, date.timeIntervalSince(splashOrigin))
        guard dt < Self.splashDuration else { return 0 }
        return exp(-dt * 3.6)
    }

    private var wordmarkShadowColor: Color {
        guard showReflection else { return .clear }
        return colorScheme == .dark ? Color.black.opacity(0.46) : Color.black.opacity(0.10)
    }

    @ViewBuilder
    private var staticStagedWordmark: some View {
        let mark = baseWordmark
            .opacity(reduceMotion && motion == .syncing ? 0.85 : 1.0)
            .shadow(
                color: wordmarkShadowColor,
                radius: showReflection ? height * 0.14 : 0,
                y: showReflection ? height * 0.08 : 0
            )
            .background {
                if showAura {
                    wordmarkAura(phase: 0, energy: 0)
                }
            }

        if showReflection {
            VStack(spacing: -reflectionOverlap) {
                mark.zIndex(2)
                waterReflection(phase: 0, splash: 0, animated: false)
                    .zIndex(1)
            }
        } else {
            mark
        }
    }

    @ViewBuilder
    private func stagedWordmark(at date: Date) -> some View {
        let reflectionPhase: Double = {
            if motion.isActive || isSettling {
                return motionSample(at: date).phase * 2.0
            } else if let origin = entranceOrigin {
                return max(0, date.timeIntervalSince(origin)) * 1.4
            } else if let origin = splashOrigin {
                return max(0, date.timeIntervalSince(origin)) * 1.6
            }
            return 0
        }()

        let mark = wordmarkContent(at: date)
            .shadow(
                color: wordmarkShadowColor,
                radius: showReflection ? height * 0.14 : 0,
                y: showReflection ? height * 0.08 : 0
            )

        if showReflection {
            VStack(spacing: -reflectionOverlap) {
                mark.zIndex(2)
                waterReflection(
                    phase: reflectionPhase,
                    splash: splashStrength(at: date),
                    animated: !reduceMotion
                )
                .zIndex(1)
            }
        } else {
            mark
        }
    }

    private var baseWordmark: some View {
        Image("BreakerWordmark")
            .resizable()
            .scaledToFit()
            .frame(width: wordmarkWidth, height: height)
    }

    private struct LetterMotion {
        let dx: CGFloat
        let dy: CGFloat
        let angle: Angle
        let scale: CGFloat
    }

    @ViewBuilder
    private func wordmarkContent(at date: Date) -> some View {
        if motion.isActive || isSettling {
            let sample = motionSample(at: date)
            if let atlas {
                // Phase-lock periodic foam sheen crests directly to the travelling wave crests
                // so the highlight rides continuously from `B` all the way off the final `r`.
                let wavelengthU = (.pi * 2.0) / Self.spatialWaveFrequency
                let rawCrest = (sample.phase * Self.waveSpeedMultiplier - .pi * 0.5) / Self.spatialWaveFrequency
                let wrappedCrest = rawCrest - floor(rawCrest / wavelengthU) * wavelengthU
                let sheenCenters = [wrappedCrest - wavelengthU, wrappedCrest, wrappedCrest + wavelengthU]
                    .filter { $0 >= -0.35 && $0 <= 1.35 }

                animatedLettersCanvas(
                    atlas: atlas,
                    sheenCentersU: sheenCenters,
                    sheenIntensity: sample.sheen
                ) { slice in
                    let u = Double(slice.normalizedCenter.x)
                    let theta = sample.phase * Self.waveSpeedMultiplier - u * Self.spatialWaveFrequency
                    let swell = sin(theta)
                    let slope = cos(theta)
                    let crest = max(0.0, swell)

                    let liftAmp = slice.isHeroMark ? 0.048 : 0.062
                    let tiltAmp = slice.isHeroMark ? 2.6 : 4.2
                    let scaleAmp = slice.isHeroMark ? 0.032 : 0.048

                    return LetterMotion(
                        dx: CGFloat(slope * Double(height) * 0.014 * sample.strength),
                        dy: CGFloat(-swell * Double(height) * liftAmp * sample.strength),
                        angle: .degrees(-slope * tiltAmp * sample.strength),
                        scale: 1.0 + CGFloat(crest * scaleAmp * sample.strength)
                    )
                }
                .background {
                    if showAura {
                        wordmarkAura(phase: sample.phase, energy: sample.energy)
                    }
                }
            } else {
                // Brief full-width sheen fallback while slices finish loading on first cold frame.
                let cycle = (sample.phase * 0.36).truncatingRemainder(dividingBy: 1.0)
                let sheenX = (-0.75 + cycle * 1.5) * Double(wordmarkWidth)
                fallbackSheenWordmark(offsetX: CGFloat(sheenX), intensity: sample.sheen)
                    .background {
                        if showAura {
                            wordmarkAura(phase: sample.phase, energy: sample.energy)
                        }
                    }
            }
        } else if let origin = entranceOrigin {
            let elapsed = max(0, date.timeIntervalSince(origin))
            let p = min(1.0, elapsed / Self.entranceDuration)
            // Smoothstep keeps the wave front lively across all 7 letters including `k-e-r`.
            let smooth = p * p * (3.0 - 2.0 * p)
            let frontU = -0.22 + smooth * 1.44
            let sheenIntensity = sin(p * .pi) * 0.48

            if let atlas {
                animatedLettersCanvas(
                    atlas: atlas,
                    sheenCentersU: [frontU],
                    sheenIntensity: sheenIntensity
                ) { slice in
                    let u = Double(slice.normalizedCenter.x)
                    let dist = (u - frontU) / 0.16
                    let env = exp(-dist * dist)

                    let liftAmp = slice.isHeroMark ? 0.036 : 0.048
                    let tiltAmp = slice.isHeroMark ? 2.0 : 3.2
                    let scaleAmp = slice.isHeroMark ? 0.022 : 0.034

                    return LetterMotion(
                        dx: CGFloat(-dist * env * Double(height) * 0.010),
                        dy: CGFloat(-env * Double(height) * liftAmp),
                        angle: .degrees(-dist * env * tiltAmp),
                        scale: 1.0 + CGFloat(env * scaleAmp)
                    )
                }
                .background {
                    if showAura {
                        wordmarkAura(phase: smooth * .pi, energy: sin(p * .pi) * 0.6)
                    }
                }
            } else {
                let sheenX = (-0.72 + smooth * 1.44) * Double(wordmarkWidth)
                fallbackSheenWordmark(offsetX: CGFloat(sheenX), intensity: sheenIntensity)
                    .background {
                        if showAura {
                            wordmarkAura(phase: smooth * .pi, energy: sin(p * .pi) * 0.6)
                        }
                    }
            }
        } else {
            baseWordmark
                .background {
                    if showAura {
                        wordmarkAura(phase: 0, energy: 0)
                    }
                }
        }
    }

    /// Renders all 7 isolated letters inside a bleed-padded Canvas anchored strictly to
    /// `(wordmarkWidth, height)` so layout never shifts and crests never clip at edges.
    /// Masks the additive foam sheen via SwiftUI `.mask(lettersCanvas)` across the full
    /// canvas bounds so zero sheen pixels can ever bleed outside the moving letter alpha.
    private func animatedLettersCanvas(
        atlas: BreakerWordmarkAtlas,
        sheenCentersU: [Double],
        sheenIntensity: Double,
        motionForLetter: @escaping (BreakerWordmarkLetterSlice) -> LetterMotion
    ) -> some View {
        let bleedX = height * 0.25
        let bleedY = height * 0.28
        let totalW = wordmarkWidth + bleedX * 2
        let totalH = height + bleedY * 2

        let transforms: [(BreakerWordmarkLetterSlice, CGRect, CGPoint, LetterMotion)] = atlas.letters.map { slice in
            let rect = CGRect(
                x: bleedX + slice.normalizedRect.minX * wordmarkWidth,
                y: bleedY + slice.normalizedRect.minY * height,
                width: slice.normalizedRect.width * wordmarkWidth,
                height: slice.normalizedRect.height * height
            )
            let pivot = CGPoint(
                x: bleedX + slice.normalizedCenter.x * wordmarkWidth,
                y: bleedY + slice.normalizedCenter.y * height
            )
            return (slice, rect, pivot, motionForLetter(slice))
        }

        let lettersCanvas = Canvas(opaque: false, rendersAsynchronously: false) { context, _ in
            for (slice, rect, pivot, m) in transforms {
                var letterCtx = context
                letterCtx.translateBy(x: pivot.x + m.dx, y: pivot.y + m.dy)
                letterCtx.rotate(by: m.angle)
                letterCtx.scaleBy(x: m.scale, y: m.scale)
                letterCtx.translateBy(x: -pivot.x, y: -pivot.y)
                letterCtx.draw(Image(decorative: slice.image, scale: 1.0), in: rect)
            }
        }
        .frame(width: totalW, height: totalH)

        return Color.clear
            .frame(width: wordmarkWidth, height: height)
            .overlay {
                ZStack {
                    lettersCanvas

                    if sheenIntensity > 0.01 && !sheenCentersU.isEmpty {
                        Canvas(opaque: false, rendersAsynchronously: false) { context, _ in
                            let bandWidth = max(24, wordmarkWidth * 0.24)
                            let bandHeight = totalH * 1.6
                            let bandRect = CGRect(
                                x: -bandWidth * 0.5,
                                y: -bandHeight * 0.5,
                                width: bandWidth,
                                height: bandHeight
                            )
                            let centerY = bleedY + height * 0.5
                            let sheenGradient = Gradient(colors: [
                                Color.clear,
                                WalletTheme.warmCrest.opacity(sheenIntensity * 0.85),
                                Color.white.opacity(sheenIntensity * 0.58),
                                WalletTheme.warmCrest.opacity(sheenIntensity * 0.75),
                                Color.clear,
                            ])

                            context.blendMode = .plusLighter
                            for centerU in sheenCentersU {
                                let centerX = bleedX + CGFloat(centerU) * wordmarkWidth
                                var bandCtx = context
                                bandCtx.translateBy(x: centerX, y: centerY)
                                bandCtx.rotate(by: .degrees(16))
                                bandCtx.fill(
                                    Path(bandRect),
                                    with: .linearGradient(
                                        sheenGradient,
                                        startPoint: CGPoint(x: -bandWidth * 0.5, y: 0),
                                        endPoint: CGPoint(x: bandWidth * 0.5, y: 0)
                                    )
                                )
                            }
                        }
                        .frame(width: totalW, height: totalH)
                        .mask(lettersCanvas)
                        .blendMode(.plusLighter)
                    }
                }
                .allowsHitTesting(false)
            }
    }

    /// Rippled water reflection beneath hero wordmarks, mirroring the lower ~66% of
    /// `BreakerWordmark.png` with dual-harmonic horizontal wave displacement, ocean-surface
    /// glow, and zero-hard-edge alpha dissolution on all four sides.
    private func waterReflection(phase: Double, splash: Double, animated: Bool) -> some View {
        let isDark = colorScheme == .dark
        let rHeight = reflectionHeight
        let horizontalPad = max(14, height * 0.20)
        let canvasWidth = wordmarkWidth + horizontalPad * 2
        let glowAlpha = (isDark ? 0.22 : 0.12) + splash * (isDark ? 0.18 : 0.10)
        let peakOpacity = isDark ? 0.36 : 0.24
        let midOpacity = isDark ? 0.17 : 0.11
        let tailOpacity = isDark ? 0.03 : 0.02

        return Color.clear
            .frame(width: wordmarkWidth, height: rHeight)
            .overlay {
                Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                    let glowX = horizontalPad + wordmarkWidth * (0.44 + (animated ? CGFloat(sin(phase * 0.7) * 0.04) : 0))
                    let glowCenter = CGPoint(x: glowX, y: size.height * 0.28)
                    let glowGradient = Gradient(stops: [
                        .init(color: WalletTheme.oceanMist.opacity(glowAlpha), location: 0.0),
                        .init(color: WalletTheme.bitcoinAmber.opacity(glowAlpha * 0.38), location: 0.55),
                        .init(color: Color.clear, location: 1.0),
                    ])
                    context.fill(
                        Path(CGRect(origin: .zero, size: size)),
                        with: .radialGradient(
                            glowGradient,
                            center: glowCenter,
                            startRadius: 4,
                            endRadius: wordmarkWidth * 0.48
                        )
                    )

                    guard let reflectionImage else { return }
                    let resolved = context.resolve(Image(decorative: reflectionImage, scale: 1.0))

                    if !animated {
                        context.draw(
                            resolved,
                            in: CGRect(x: horizontalPad, y: 0, width: wordmarkWidth, height: size.height)
                        )
                    } else {
                        let stripCount = max(28, Int((size.height * 1.5).rounded()))
                        let stripHeight = size.height / CGFloat(stripCount)
                        let scaleFactor = Double(height / 65.0)
                        let splashBoost = 1.0 + splash * 1.4

                        for idx in 0..<stripCount {
                            let y0 = CGFloat(idx) * stripHeight
                            let y1 = (idx == stripCount - 1) ? size.height : CGFloat(idx + 1) * stripHeight
                            let t = (Double(idx) + 0.5) / Double(stripCount)
                            let rippleAmp = (0.85 + t * 3.8) * scaleFactor * splashBoost
                            let wave1: Double = sin(t * 13.5 - phase * 2.35) * rippleAmp
                            let wave2: Double = cos(t * 21.0 - phase * 1.6) * (rippleAmp * 0.35)
                            let dx = CGFloat(wave1 + wave2)

                            var stripCtx = context
                            stripCtx.clip(to: Path(CGRect(x: 0, y: y0, width: size.width, height: y1 - y0)))
                            stripCtx.draw(
                                resolved,
                                in: CGRect(x: horizontalPad + dx, y: 0, width: wordmarkWidth, height: size.height)
                            )
                        }
                    }
                }
                .frame(width: canvasWidth, height: rHeight)
                .blur(radius: 0.45)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black.opacity(peakOpacity), location: 0.18),
                            .init(color: .black.opacity(midOpacity), location: 0.48),
                            .init(color: .black.opacity(tailOpacity), location: 0.84),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.07),
                            .init(color: .black, location: 0.93),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
                .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
    }

    /// Full-width masked sheen fallback (properly sized container so the mask spans 0%..100%).
    private func fallbackSheenWordmark(offsetX: CGFloat, intensity: Double) -> some View {
        baseWordmark
            .overlay {
                Color.clear
                    .overlay {
                        LinearGradient(
                            colors: [
                                Color.clear,
                                WalletTheme.warmCrest.opacity(intensity * 0.85),
                                Color.white.opacity(intensity * 0.55),
                                Color.clear,
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: max(22, wordmarkWidth * 0.26), height: height * 1.8)
                        .rotationEffect(.degrees(16))
                        .offset(x: offsetX)
                        .allowsHitTesting(false)
                    }
                    .mask(baseWordmark)
                    .blendMode(.plusLighter)
            }
    }

    /// Soft amber + ocean-mist atmospheric halo sized to frame hero wordmark placements.
    private func wordmarkAura(phase: Double, energy: Double) -> some View {
        let pulse = reduceMotion ? 0.5 : (0.5 + 0.5 * sin(phase * 1.35))
        let driftX = reduceMotion ? 0 : CGFloat(cos(phase * 0.85) * Double(wordmarkWidth) * 0.03 * energy)
        let activeFactor = motion.isActive ? 1.0 : 0.45
        let amberOpacity = 0.14 + 0.09 * pulse * activeFactor
        let mistOpacity = 0.08 + 0.07 * (1.0 - pulse) * activeFactor

        return ZStack {
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [
                            WalletTheme.oceanMist.opacity(mistOpacity),
                            Color.clear,
                        ],
                        center: .center,
                        startRadius: height * 0.08,
                        endRadius: wordmarkWidth * 0.62
                    )
                )
                .frame(width: wordmarkWidth * 1.35, height: height * 2.2)
                .offset(x: -wordmarkWidth * 0.12 - driftX, y: height * 0.10)

            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [
                            WalletTheme.bitcoinAmber.opacity(amberOpacity),
                            WalletTheme.bitcoinAmberDeep.opacity(amberOpacity * 0.35),
                            Color.clear,
                        ],
                        center: .center,
                        startRadius: height * 0.10,
                        endRadius: wordmarkWidth * 0.65
                    )
                )
                .frame(width: wordmarkWidth * 1.40, height: height * 2.3)
                .offset(x: wordmarkWidth * 0.06 + driftX, y: -height * 0.04)
                .scaleEffect(1.0 + CGFloat(pulse * 0.06 * energy))
        }
        .allowsHitTesting(false)
    }

    private func motionSample(at date: Date) -> (phase: Double, strength: Double, sheen: Double, energy: Double) {
        if motion.isActive {
            let elapsed = max(0, date.timeIntervalSince(activeOrigin))
            let ramp = min(1.0, elapsed / Self.rampUpDuration)
            let easedRamp = 1.0 - pow(1.0 - ramp, 3.0)
            return (
                phase: elapsed * Self.wordmarkSpeed(for: motion),
                strength: Self.wordmarkStrength(for: motion) * easedRamp,
                sheen: motion.sheenIntensity * easedRamp,
                energy: easedRamp
            )
        }

        if isSettling, let settleOrigin {
            let elapsed = max(0, date.timeIntervalSince(settleOrigin))
            let progress = min(1.0, elapsed / Self.settleDuration)
            let decay = pow(1.0 - progress, 2.2)
            return (
                phase: settlePhaseOffset + elapsed * Self.wordmarkSpeed(for: settleFromMotion) * 0.65,
                strength: Self.wordmarkStrength(for: settleFromMotion) * decay,
                sheen: settleFromMotion.sheenIntensity * decay,
                energy: decay
            )
        }

        return (0, 0, 0, 0)
    }
}

/// Non-blocking cold-launch crest & wallet-opening view featuring the animated full Breaker wordmark.
struct BreakerLaunchView: View {
    let showStatusLabel: Bool
    var isDismissing: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasAppeared = false

    var body: some View {
        ZStack {
            WalletTheme.canvasBackground
                .ignoresSafeArea()

            RadialGradient(
                colors: [
                    WalletTheme.bitcoinAmber.opacity(hasAppeared ? 0.16 : 0.04),
                    WalletTheme.bitcoinAmberDeep.opacity(hasAppeared ? 0.04 : 0.0),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.56, y: 0.40),
                startRadius: 12,
                endRadius: 340
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            RadialGradient(
                colors: [
                    WalletTheme.oceanMist.opacity(hasAppeared ? 0.11 : 0.02),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.36, y: 0.58),
                startRadius: 8,
                endRadius: 280
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 14) {
                // Keep cold-launch crest static + aura-lit so launch never triggers 7-pass BFS
                // letter segmentation alongside `bootstrapOnLaunch()` or retains a 1 MiB sprite atlas.
                BreakerWordmarkView(
                    height: 76,
                    motion: .calm,
                    playEntranceSheen: false,
                    showAura: true
                )
                .scaleEffect(reduceMotion ? 1.0 : (isDismissing ? 1.05 : (hasAppeared ? 1.0 : 0.90)))
                .opacity(hasAppeared ? 1.0 : 0.0)

                Text("Opening\u{2026}")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .opacity(showStatusLabel ? 1.0 : 0.0)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: showStatusLabel)
            }
        }
        .opacity(isDismissing ? 0.0 : 1.0)
        .animation(
            reduceMotion ? nil : .spring(response: 0.52, dampingFraction: 0.82),
            value: hasAppeared
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: isDismissing)
        .onAppear {
            hasAppeared = true
        }
    }
}

// MARK: - Slanted Bitcoin Icon (Breaker Design Language)

/// Canonical Bitcoin ₿ vector silhouette tilted clockwise (~14°) like the real Bitcoin mark,
/// with balanced double prongs, classic left serifs, and a fuller lower bowl.
struct BitcoinGlyphShape: Shape {
    var slantDegrees: Double = 14.0

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let originX = rect.midX - side / 2
        let originY = rect.midY - side / 2

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: originX + x * side, y: originY + y * side)
        }

        var path = Path()

        // Outer contour (clockwise in y-down space)
        path.move(to: pt(0.200, 0.196))
        path.addLine(to: pt(0.354, 0.196))
        path.addLine(to: pt(0.354, 0.082))
        path.addLine(to: pt(0.440, 0.082))
        path.addLine(to: pt(0.440, 0.196))
        path.addLine(to: pt(0.506, 0.196))
        path.addLine(to: pt(0.506, 0.082))
        path.addLine(to: pt(0.592, 0.082))
        path.addLine(to: pt(0.592, 0.199))
        path.addCurve(
            to: pt(0.778, 0.344),
            control1: pt(0.712, 0.206),
            control2: pt(0.778, 0.256)
        )
        path.addCurve(
            to: pt(0.678, 0.478),
            control1: pt(0.778, 0.414),
            control2: pt(0.740, 0.460)
        )
        path.addCurve(
            to: pt(0.822, 0.648),
            control1: pt(0.772, 0.495),
            control2: pt(0.822, 0.554)
        )
        path.addCurve(
            to: pt(0.592, 0.804),
            control1: pt(0.822, 0.752),
            control2: pt(0.734, 0.802)
        )
        path.addLine(to: pt(0.592, 0.918))
        path.addLine(to: pt(0.506, 0.918))
        path.addLine(to: pt(0.506, 0.804))
        path.addLine(to: pt(0.440, 0.804))
        path.addLine(to: pt(0.440, 0.918))
        path.addLine(to: pt(0.354, 0.918))
        path.addLine(to: pt(0.354, 0.804))
        path.addLine(to: pt(0.200, 0.804))
        path.addLine(to: pt(0.214, 0.726))
        path.addLine(to: pt(0.282, 0.726))
        path.addLine(to: pt(0.282, 0.274))
        path.addLine(to: pt(0.200, 0.274))
        path.closeSubpath()

        // Upper counter (CCW in y-down space)
        path.move(to: pt(0.404, 0.282))
        path.addLine(to: pt(0.404, 0.442))
        path.addLine(to: pt(0.538, 0.442))
        path.addCurve(
            to: pt(0.640, 0.362),
            control1: pt(0.604, 0.442),
            control2: pt(0.640, 0.410)
        )
        path.addCurve(
            to: pt(0.538, 0.282),
            control1: pt(0.640, 0.314),
            control2: pt(0.604, 0.282)
        )
        path.closeSubpath()

        // Lower counter (CCW in y-down space)
        path.move(to: pt(0.404, 0.526))
        path.addLine(to: pt(0.404, 0.718))
        path.addLine(to: pt(0.564, 0.718))
        path.addCurve(
            to: pt(0.680, 0.622),
            control1: pt(0.640, 0.718),
            control2: pt(0.680, 0.680)
        )
        path.addCurve(
            to: pt(0.564, 0.526),
            control1: pt(0.680, 0.564),
            control2: pt(0.640, 0.526)
        )
        path.closeSubpath()

        let cx = rect.midX
        let cy = rect.midY
        let radians = CGFloat(slantDegrees * .pi / 180.0)
        let transform = CGAffineTransform(translationX: cx - side * 0.014, y: cy)
            .rotated(by: radians)
            .translatedBy(x: -cx, y: -cy)
        return path.applying(transform)
    }
}

/// Slanted Bitcoin ₿ icon styled in Breaker's molten-amber / obsidian design language.
/// - `.coin`: Circular gradient coin with crisp specular rim and white slanted ₿ (replaces `bitcoinsign.circle.fill`).
/// - `.glyph`: Standalone slanted ₿ silhouette for tinted icon containers (`SettingsIconBadge`) and inline accents.
struct BreakerBitcoinIcon: View {
    enum Style {
        case coin
        case glyph
    }

    var size: CGFloat = 18
    var color: Color = WalletTheme.bitcoinAmber
    var style: Style = .coin

    private var deepColor: Color {
        if color == WalletTheme.bitcoinAmber {
            return WalletTheme.bitcoinAmberGradientBottom
        }
        return color.opacity(0.80)
    }

    var body: some View {
        switch style {
        case .coin:
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [color, deepColor],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.32),
                                        Color.white.opacity(0.05),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: max(0.6, size * 0.03)
                            )
                    )

                BitcoinGlyphShape()
                    .fill(Color.white, style: FillStyle(eoFill: true))
                    .frame(width: size * 0.74, height: size * 0.74)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)

        case .glyph:
            BitcoinGlyphShape()
                .fill(color, style: FillStyle(eoFill: true))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Quantum Vacuum Bubble-Chamber Pairs (Pull-to-Refresh Runtime Metal)

/// Real-time Metal GPU visualization of virtual Bitcoin particle (`₿`, molten amber) and
/// charge–parity mirrored antiparticle (`₿̄`, icy glacier-blue) pairs spontaneously emerging from
/// the quantum vacuum along opposing bubble-chamber Lorentz tracks and annihilating into
/// champagne-white photon bursts inside `BreakerPullToRefreshIndicator`.
///
/// Compiles its MSL shader once at runtime via `MTLDevice.makeLibrary(source:)` so zero Xcode
/// Metal Toolchain build components or video assets are required, only mounts while pulling to
/// refresh (0% idle GPU overhead), adapts to Light and Dark Mode, and disables under Reduce Motion.
struct BreakerQuantumVacuumView: View {
    /// Pull/refresh energy in `0...1` modulating pair intensity as the user drags down.
    var energy: Double = 1.0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if !reduceMotion && energy > 0.02 {
                BreakerQuantumVacuumMetalRepresentable(
                    energy: Float(min(1.0, max(0.0, energy))),
                    isDark: colorScheme == .dark,
                    isActive: scenePhase == .active
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor
private final class QuantumVacuumMetalResources {
    static let shared: QuantumVacuumMetalResources? = QuantumVacuumMetalResources()

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipelineState: MTLRenderPipelineState
    let glyphTexture: MTLTexture

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.metalShaderSource, options: nil),
              let vertexFn = library.makeFunction(name: "quantumVacuumVertex"),
              let fragmentFn = library.makeFunction(name: "quantumVacuumFragment") else {
            return nil
        }

        let pipeDesc = MTLRenderPipelineDescriptor()
        pipeDesc.vertexFunction = vertexFn
        pipeDesc.fragmentFunction = fragmentFn
        if let attachment = pipeDesc.colorAttachments[0] {
            attachment.pixelFormat = .bgra8Unorm
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }

        guard let pipeline = try? device.makeRenderPipelineState(descriptor: pipeDesc),
              let glyphTex = Self.makeBitcoinGlyphTexture(device: device, queue: queue) else {
            return nil
        }

        self.device = device
        self.commandQueue = queue
        self.pipelineState = pipeline
        self.glyphTexture = glyphTex
    }

    /// Rasterizes `BitcoinGlyphShape` into a 128×128 mipmapped texture:
    /// - R channel: crisp slanted `₿` glyph alpha
    /// - G channel: crisp outer token ring alpha
    private static func makeBitcoinGlyphTexture(device: MTLDevice, queue: MTLCommandQueue) -> MTLTexture? {
        let side = 128
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let drew: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let ptr = buf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: side,
                      height: side,
                      bitsPerComponent: 8,
                      bytesPerRow: side * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }

            ctx.clear(CGRect(x: 0, y: 0, width: side, height: side))

            // Outer token ring in green channel
            ctx.saveGState()
            ctx.setStrokeColor(red: 0, green: 1, blue: 0, alpha: 1)
            ctx.setLineWidth(4.5)
            ctx.strokeEllipse(in: CGRect(x: 11, y: 11, width: CGFloat(side - 22), height: CGFloat(side - 22)))
            ctx.restoreGState()

            // Canonical slanted Bitcoin ₿ silhouette in red channel (flipped to y-down CG coordinates)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(side))
            ctx.scaleBy(x: 1, y: -1)
            let glyphRect = CGRect(x: 24, y: 24, width: CGFloat(side - 48), height: CGFloat(side - 48))
            let glyphPath = BitcoinGlyphShape().path(in: glyphRect).cgPath
            ctx.addPath(glyphPath)
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()
            return true
        }
        guard drew else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: side,
            height: side,
            mipmapped: true
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(
            region: MTLRegionMake2D(0, 0, side, side),
            mipmapLevel: 0,
            withBytes: rgba,
            bytesPerRow: side * 4
        )
        if let cmd = queue.makeCommandBuffer(),
           let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cmd.commit()
        }
        return tex
    }

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct QuantumUniforms {
        float time;          // continuous elapsed cycle time
        float aspect;        // width / height
        float opacityScale;  // pull energy multiplier
        float isDark;        // 1.0 dark mode, 0.0 light mode
        uint seed;           // fresh per-pull random seed
        uint _pad0;
        uint _pad1;
        uint _pad2;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut quantumVacuumVertex(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        float2 uv[3]  = { float2(0.0, 1.0),  float2(2.0, 1.0),  float2(0.0, -1.0) };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.uv = uv[vid];
        return out;
    }

    uint pcgHash(uint v) {
        uint state = v * 747796405u + 2891336453u;
        uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
        return (word >> 22u) ^ word;
    }

    float rand01(uint seed, uint slot, uint gen, uint channel) {
        uint h = pcgHash(seed ^ pcgHash(slot * 1664525u ^ (gen * 1013904223u + channel * 374761393u)));
        return float(h) * (1.0 / 4294967296.0);
    }

    float2 pairArcPos(float2 origin, float2 axis, float2 perp, float lengthAlong, float bowOut, float life, float signSide) {
        float along = life * lengthAlong;
        float arc = sin(life * 3.14159265) * bowOut * signSide;
        return origin + axis * along + perp * arc;
    }

    void accumPremul(thread float3 &rgb, thread float &a, float3 addCol, float addAlpha) {
        float clamped = clamp(addAlpha, 0.0, 1.0);
        rgb += addCol * clamped * (1.0 - a * 0.35);
        a = clamp(a + clamped * (1.0 - a), 0.0, 1.0);
    }

    void drawToken(
        thread float3 &rgb,
        thread float &alphaOut,
        float2 p,
        float2 center,
        float radius,
        float alpha,
        float rot,
        bool isAnti,
        float isDark,
        texture2d<float> btcTex,
        sampler samp
    ) {
        if (alpha <= 0.005 || radius <= 0.002) return;
        float2 d = p - center;
        float dist = length(d);
        if (dist > radius * 2.6) return;

        float3 coreCol = isAnti
            ? mix(float3(0.14, 0.48, 0.68), float3(0.46, 0.85, 1.00), isDark)
            : mix(float3(0.84, 0.43, 0.04), float3(0.99, 0.60, 0.14), isDark);
        float3 hotCol = isAnti
            ? mix(float3(0.08, 0.36, 0.56), float3(0.88, 0.97, 1.00), isDark)
            : mix(float3(0.70, 0.32, 0.02), float3(1.00, 0.93, 0.76), isDark);

        float aura = exp(-pow(dist / max(radius * 0.96, 0.001), 2.0)) * mix(0.16, 0.38, isDark) * alpha;
        accumPremul(rgb, alphaOut, coreCol, aura);

        float ca = cos(rot), sa = sin(rot);
        float2 rD = float2(ca * d.x - sa * d.y, sa * d.x + ca * d.y);
        if (isAnti) rD.x = -rD.x;
        float2 gUV = rD / max(radius * 2.0, 0.001) + 0.5;
        if (gUV.x >= 0.0 && gUV.x <= 1.0 && gUV.y >= 0.0 && gUV.y <= 1.0) {
            float4 g = btcTex.sample(samp, gUV);
            float glyph = g.r;
            float ring  = g.g;
            float disc  = smoothstep(radius * 0.82, radius * 0.62, dist);

            if (isAnti) {
                float ang = atan2(d.y, d.x);
                float phaseRing = ring * (0.65 + 0.35 * sin(ang * 8.0));
                accumPremul(rgb, alphaOut, coreCol, (phaseRing * 0.78 + disc * 0.12) * alpha);
                accumPremul(rgb, alphaOut, mix(coreCol, hotCol, 0.65), glyph * 0.94 * alpha);
            } else {
                accumPremul(rgb, alphaOut, coreCol, (ring * 0.84 + disc * 0.20) * alpha);
                accumPremul(rgb, alphaOut, mix(coreCol, hotCol, 0.72), glyph * 0.98 * alpha);
            }
        }
    }

    void drawQuantumVertexFlash(
        thread float3 &rgb,
        thread float &alphaOut,
        float2 p,
        float2 pos,
        float age,
        float strength,
        bool isAnnihilation,
        float isDark
    ) {
        if (age <= 0.0 || age >= 1.0 || strength <= 0.01) return;
        float dist = length(p - pos);
        float3 flashCol = isAnnihilation
            ? mix(float3(0.86, 0.48, 0.08), float3(1.00, 0.94, 0.80), isDark)
            : mix(float3(0.16, 0.52, 0.72), float3(0.74, 0.92, 1.00), isDark);
        float3 rimCol = isAnnihilation
            ? mix(float3(0.82, 0.42, 0.06), float3(0.99, 0.62, 0.18), isDark)
            : mix(float3(0.14, 0.48, 0.68), float3(0.45, 0.82, 0.98), isDark);

        float sparkFade = exp(-age * 5.8);
        float core = exp(-pow(dist / (0.032 + 0.048 * age), 2.0)) * sparkFade;
        float crossFlare = 0.0;
        if (isAnnihilation) {
            float2 d = p - pos;
            float hRay = exp(-abs(d.y) * 65.0) * exp(-abs(d.x) * (9.0 + age * 14.0));
            float vRay = exp(-abs(d.x) * 65.0) * exp(-abs(d.y) * (9.0 + age * 14.0));
            crossFlare = (hRay + vRay) * sparkFade * 0.72;
        }
        float r = 0.025 + (1.0 - pow(max(1.0 - age, 0.0001), 2.2)) * (isAnnihilation ? 0.22 : 0.14);
        float ring = exp(-pow((dist - r) / 0.014, 2.0)) * (1.0 - age) * (1.0 - age);

        accumPremul(rgb, alphaOut, flashCol, (core * 0.95 + crossFlare) * strength);
        accumPremul(rgb, alphaOut, rimCol, ring * 0.74 * strength);
    }

    void drawArcTrail(
        thread float3 &rgb,
        thread float &alphaOut,
        float2 p,
        float2 origin,
        float2 axis,
        float2 perp,
        float lengthAlong,
        float bowOut,
        float life,
        float signSide,
        float alpha,
        bool isAnti,
        float isDark
    ) {
        if (alpha <= 0.01) return;
        float3 tCol = isAnti
            ? mix(float3(0.16, 0.50, 0.70), float3(0.42, 0.82, 0.98), isDark)
            : mix(float3(0.84, 0.44, 0.06), float3(0.98, 0.58, 0.14), isDark);

        float minD = 1e6;
        float bestFade = 0.0;
        const int steps = 14;
        float trailLen = 0.44;
        for (int i = 0; i < steps; i++) {
            float frac = float(i) / float(steps - 1);
            float sLife = clamp(life - frac * trailLen, 0.0, 1.0);
            float2 pt = pairArcPos(origin, axis, perp, lengthAlong, bowOut, sLife, signSide);
            float d = length(p - pt);
            if (d < minD) {
                minD = d;
                bestFade = pow(max(1.0 - frac, 0.0001), 1.5);
            }
        }
        float glow = exp(-pow(minD / 0.014, 2.0)) * bestFade * alpha * 0.82;
        accumPremul(rgb, alphaOut, tCol, glow);
    }

    fragment float4 quantumVacuumFragment(
        VertexOut in [[stage_in]],
        constant QuantumUniforms &u [[buffer(0)]],
        texture2d<float> btcTex [[texture(0)]]
    ) {
        constexpr sampler linSamp(mag_filter::linear, min_filter::linear, mip_filter::linear, address::clamp_to_edge);

        // Cavity-height normalized coordinates: p.y in [-0.5, +0.5], p.x in [-aspect/2, +aspect/2]
        // so tokens (~17-22pt) and curved bubble-chamber arcs span cleanly across the full 84pt cavity.
        float aspect = max(u.aspect, 0.5);
        float2 p = float2((in.uv.x - 0.5) * aspect, in.uv.y - 0.5);
        float halfW = aspect * 0.5;
        float spreadX = min(halfW * 0.84, 2.05);

        float3 rgb = float3(0.0);
        float alphaOut = 0.0;

        float baseScale = u.opacityScale * mix(0.76, 1.0, u.isDark);
        const uint pairCount = 8u;

        for (uint i = 0u; i < pairCount; i++) {
            // Per-slot random speed & initial phase offset (fresh every pull via u.seed)
            float speed = 0.86 + 0.30 * rand01(u.seed, i, 0u, 1u);
            float phaseOff = (float(i) + rand01(u.seed, i, 0u, 2u) * 0.72) / float(pairCount);
            float rawT = u.time * speed + phaseOff;
            uint gen = uint(max(0.0, floor(rawT)));
            float cyc = fract(rawT);

            float activeSpan = 0.62;
            float birthFlash = clamp(cyc / 0.16, 0.0, 1.0);
            float life = clamp(cyc / activeSpan, 0.0, 1.0);
            float annihAge = clamp((cyc - activeSpan) / 0.24, 0.0, 1.0);

            // Stratified-random horizontal placement across 4 balanced zones (far-left, mid-left,
            // mid-right, far-right) with per-generation random permutation + wide continuous jitter
            // so coins pop randomly across the entire width and never cluster on one side.
            uint perm = pcgHash(u.seed ^ (gen * 2654435761u)) % 4u;
            uint zone = (i + perm) % 4u;
            float zoneWidth = (spreadX * 2.0) / 4.0;
            float zoneCenter = -spreadX + (float(zone) + 0.5) * zoneWidth;
            float jitterX = (rand01(u.seed, i, gen, 3u) * 2.0 - 1.0) * (zoneWidth * 0.62);
            float rx = clamp(zoneCenter + jitterX, -spreadX, spreadX);
            float ry = (rand01(u.seed, i, gen, 4u) * 2.0 - 1.0) * 0.20;
            float2 midPt = float2(rx, ry);

            // Random orientation leaning gently horizontal so pairs stay comfortably inside the 84pt strip
            float flipDir = (rand01(u.seed, i, gen, 5u) < 0.5) ? 0.0 : 3.14159265;
            float dirAng = (rand01(u.seed, i, gen, 6u) * 2.0 - 1.0) * 0.68 + flipDir;
            float2 axis = float2(cos(dirAng), sin(dirAng));
            float2 perp = float2(-axis.y, axis.x);
            float span = 0.34 + 0.22 * rand01(u.seed, i, gen, 7u);
            float bow  = 0.13 + 0.08 * rand01(u.seed, i, gen, 8u);
            float2 origin = midPt - axis * (span * 0.5);
            float2 target = midPt + axis * (span * 0.5);

            if (cyc < 0.16) {
                drawQuantumVertexFlash(rgb, alphaOut, p, origin, birthFlash, 0.85 * baseScale, false, u.isDark);
            }

            if (cyc > 0.0 && cyc < activeSpan) {
                float env = smoothstep(0.0, 0.14, life) * (1.0 - smoothstep(0.86, 1.0, life)) * baseScale;
                float tokRad = (0.105 + 0.030 * rand01(u.seed, i, gen, 9u)) * (0.48 + 0.52 * sin(life * 3.14159265));

                float2 pPlus  = pairArcPos(origin, axis, perp, span, bow, life,  1.0);
                float2 pMinus = pairArcPos(origin, axis, perp, span, bow, life, -1.0);

                // Faint quantum entanglement filament between partners near birth & annihilation
                float entEnv = (1.0 - sin(life * 3.14159265) * 0.65) * env * 0.26;
                float2 pa = p - pPlus, ba = pMinus - pPlus;
                float h = clamp(dot(pa, ba) / max(dot(ba, ba), 0.0001), 0.0, 1.0);
                float lineD = length(pa - ba * h);
                float3 entCol = mix(
                    mix(float3(0.16, 0.50, 0.70), float3(0.45, 0.82, 0.98), u.isDark),
                    mix(float3(0.84, 0.44, 0.06), float3(0.99, 0.62, 0.18), u.isDark),
                    h
                );
                accumPremul(rgb, alphaOut, entCol, exp(-pow(lineD / 0.010, 2.0)) * entEnv);

                drawArcTrail(rgb, alphaOut, p, origin, axis, perp, span, bow, life,  1.0, env, false, u.isDark);
                drawArcTrail(rgb, alphaOut, p, origin, axis, perp, span, bow, life, -1.0, env, true,  u.isDark);

                drawToken(rgb, alphaOut, p, pPlus,  tokRad, env,  life * 1.4, false, u.isDark, btcTex, linSamp);
                drawToken(rgb, alphaOut, p, pMinus, tokRad, env, -life * 1.4, true,  u.isDark, btcTex, linSamp);
            }

            if (cyc >= activeSpan && cyc < activeSpan + 0.24) {
                drawQuantumVertexFlash(rgb, alphaOut, p, target, annihAge, 1.12 * baseScale, true, u.isDark);
            }
        }

        // Soft edge feather so trails & flashes never hard-clip against the pull-to-refresh cavity bounds
        float edgeX = smoothstep(halfW, halfW * 0.76, abs(p.x));
        float edgeY = smoothstep(0.50, 0.34, abs(p.y));
        float edgeMask = edgeX * edgeY;

        float finalA = clamp(alphaOut * edgeMask, 0.0, 1.0);
        float3 finalRGB = min(clamp(rgb * edgeMask, 0.0, 1.0), float3(finalA));
        return float4(finalRGB, finalA);
    }
    """
}

private struct QuantumVacuumUniforms {
    var time: Float
    var aspect: Float
    var opacityScale: Float
    var isDark: Float
    var seed: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var pad2: UInt32 = 0
}

@MainActor
private final class QuantumVacuumCoordinator: NSObject, MTKViewDelegate {
    var energy: Float
    var isDark: Bool
    private var startTime: CFTimeInterval = CACurrentMediaTime()
    private var pullSeed: UInt32 = UInt32.random(in: 1...UInt32.max)
    private static let cycleDurationSeconds: Double = 2.4

    init(energy: Float, isDark: Bool) {
        self.energy = energy
        self.isDark = isDark
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let resources = QuantumVacuumMetalResources.shared,
              let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmd = resources.commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        let dSize = view.drawableSize
        let aspect: Float = dSize.height > 0 ? Float(dSize.width / dSize.height) : 1.0
        let elapsed = max(0, CACurrentMediaTime() - startTime)
        var uniforms = QuantumVacuumUniforms(
            time: Float(elapsed / Self.cycleDurationSeconds),
            aspect: aspect,
            opacityScale: energy,
            isDark: isDark ? 1.0 : 0.0,
            seed: pullSeed
        )

        enc.setRenderPipelineState(resources.pipelineState)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<QuantumVacuumUniforms>.stride, index: 0)
        enc.setFragmentTexture(resources.glyphTexture, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }
}

#if os(iOS)
private struct BreakerQuantumVacuumMetalRepresentable: UIViewRepresentable {
    let energy: Float
    let isDark: Bool
    let isActive: Bool

    func makeCoordinator() -> QuantumVacuumCoordinator {
        QuantumVacuumCoordinator(energy: energy, isDark: isDark)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = QuantumVacuumMetalResources.shared?.device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.layer.isOpaque = false
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 60
        view.isPaused = !isActive || (QuantumVacuumMetalResources.shared == nil)
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.energy = energy
        context.coordinator.isDark = isDark
        let shouldPause = !isActive || (QuantumVacuumMetalResources.shared == nil)
        if view.isPaused != shouldPause {
            view.isPaused = shouldPause
        }
    }

    static func dismantleUIView(_ view: MTKView, coordinator: QuantumVacuumCoordinator) {
        view.isPaused = true
        view.delegate = nil
    }
}
#elseif os(macOS)
private struct BreakerQuantumVacuumMetalRepresentable: NSViewRepresentable {
    let energy: Float
    let isDark: Bool
    let isActive: Bool

    func makeCoordinator() -> QuantumVacuumCoordinator {
        QuantumVacuumCoordinator(energy: energy, isDark: isDark)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = QuantumVacuumMetalResources.shared?.device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 60
        view.isPaused = !isActive || (QuantumVacuumMetalResources.shared == nil)
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.energy = energy
        context.coordinator.isDark = isDark
        let shouldPause = !isActive || (QuantumVacuumMetalResources.shared == nil)
        if view.isPaused != shouldPause {
            view.isPaused = shouldPause
        }
    }

    static func dismantleNSView(_ view: MTKView, coordinator: QuantumVacuumCoordinator) {
        view.isPaused = true
        view.delegate = nil
    }
}
#endif
