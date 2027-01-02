#!/usr/bin/env swift
import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum Device: String {
    case iphone
    case ipad
    case macos

    var canvasSize: (width: Int, height: Int) {
        switch self {
        case .iphone: return (1320, 2868)
        case .ipad:   return (2048, 2732)
        case .macos:  return (2880, 1800)
        }
    }
}

struct Options {
    var device: Device = .iphone
    var inputPath: String = ""
    var outputPath: String = ""
    var pill: String = ""
    var line1: String = ""
    var line2: String = ""
    var subtitle: String = ""
    var markPath: String?
}

func printUsageAndExit() -> Never {
    fputs(
        "Usage: frame-screenshots.swift --device iphone|ipad|macos --input <raw.png> --output <out.png> "
            + "--pill <text> --line1 <text> --line2 <text> --subtitle <text> [--mark <icon.png>]\n",
        stderr
    )
    exit(2)
}

func parseOptions() -> Options {
    var opts = Options()
    var rawDevice = "iphone"
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        let key = args[i]
        let next = (i + 1 < args.count) ? args[i + 1] : ""
        switch key {
        case "--device": rawDevice = next; i += 2
        case "--input": opts.inputPath = next; i += 2
        case "--output": opts.outputPath = next; i += 2
        case "--pill": opts.pill = next; i += 2
        case "--line1": opts.line1 = next; i += 2
        case "--line2": opts.line2 = next; i += 2
        case "--subtitle": opts.subtitle = next; i += 2
        case "--mark": opts.markPath = next.isEmpty ? nil : next; i += 2
        default: i += 1
        }
    }
    guard let parsedDevice = Device(rawValue: rawDevice.lowercased()) else {
        fputs("Error: unsupported --device '\(rawDevice)'. Expected iphone, ipad, or macos.\n", stderr)
        printUsageAndExit()
    }
    opts.device = parsedDevice
    guard !opts.inputPath.isEmpty, !opts.outputPath.isEmpty else {
        printUsageAndExit()
    }
    return opts
}

func loadCGImage(path: String) -> CGImage? {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

func savePNG(_ image: CGImage, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "FrameScreenshots", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "FrameScreenshots", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
}

func drawRadialGlow(
    ctx: CGContext,
    center: CGPoint,
    radius: CGFloat,
    color: NSColor,
    peakAlpha: CGFloat
) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let colors = [
        color.withAlphaComponent(peakAlpha).cgColor,
        color.withAlphaComponent(peakAlpha * 0.42).cgColor,
        color.withAlphaComponent(0.0).cgColor,
    ] as CFArray
    let locations: [CGFloat] = [0.0, 0.45, 1.0]
    guard let gradient = CGGradient(colorsSpace: space, colors: colors, locations: locations) else { return }
    ctx.drawRadialGradient(
        gradient,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: radius,
        options: [.drawsAfterEndLocation]
    )
}

func drawCenteredText(
    _ text: String,
    in rect: CGRect,
    font: NSFont,
    color: NSColor,
    kern: CGFloat = 0,
    lineSpacing: CGFloat = 6
) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    paragraph.lineSpacing = lineSpacing
    paragraph.lineBreakMode = .byWordWrapping

    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
        .kern: kern,
        .paragraphStyle: paragraph,
    ]
    NSAttributedString(string: text, attributes: attrs).draw(in: rect)
}

@discardableResult
func drawHeaderPill(
    ctx: CGContext,
    text: String,
    markImage: CGImage?,
    canvasWidth: CGFloat,
    topY: CGFloat,
    height: CGFloat,
    fontSize: CGFloat,
    kern: CGFloat,
    iconWidth: CGFloat,
    dotSize: CGFloat,
    iconGap: CGFloat,
    padX: CGFloat,
    borderWidth: CGFloat,
    amber: NSColor
) -> CGRect {
    let pillFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
    let pillAttrs: [NSAttributedString.Key: Any] = [
        .font: pillFont,
        .foregroundColor: NSColor(srgbRed: 0.96, green: 0.75, blue: 0.46, alpha: 1.0),
        .kern: kern,
    ]
    let pillText = text.uppercased()
    let pillTextSize = NSAttributedString(string: pillText, attributes: pillAttrs).size()
    let resolvedIconWidth: CGFloat = markImage != nil ? iconWidth : dotSize + 2
    let pillWidth = padX * 2 + resolvedIconWidth + iconGap + ceil(pillTextSize.width)
    let pillRect = CGRect(
        x: round((canvasWidth - pillWidth) / 2.0),
        y: topY,
        width: pillWidth,
        height: height
    )

    let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: height / 2, yRadius: height / 2)
    NSColor(srgbRed: 0.969, green: 0.576, blue: 0.102, alpha: 0.085).setFill()
    pillPath.fill()
    NSColor(srgbRed: 0.969, green: 0.576, blue: 0.102, alpha: 0.34).setStroke()
    pillPath.lineWidth = borderWidth
    pillPath.stroke()

    let iconX = pillRect.minX + padX
    if let markImage {
        let iconRect = CGRect(
            x: iconX,
            y: pillRect.midY - resolvedIconWidth / 2,
            width: resolvedIconWidth,
            height: resolvedIconWidth
        )
        ctx.saveGState()
        // Flip back locally for CGContext.draw image
        ctx.translateBy(x: 0, y: iconRect.minY + iconRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(markImage, in: iconRect)
        ctx.restoreGState()
    } else {
        let dotRect = CGRect(
            x: iconX + (resolvedIconWidth - dotSize) / 2,
            y: pillRect.midY - dotSize / 2,
            width: dotSize,
            height: dotSize
        )
        amber.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
    }

    let pillTextPoint = CGPoint(
        x: iconX + resolvedIconWidth + iconGap,
        y: pillRect.midY - pillTextSize.height / 2 + 1
    )
    NSAttributedString(string: pillText, attributes: pillAttrs).draw(at: pillTextPoint)

    return pillRect
}

func renderMacOS(
    ctx: CGContext,
    colorSpace: CGColorSpace,
    canvasSize: CGSize,
    rawImage: CGImage,
    markImage: CGImage?,
    opts: Options,
    amber: NSColor
) {
    // 1. Compact centered pill badge
    let pillRect = drawHeaderPill(
        ctx: ctx,
        text: opts.pill,
        markImage: markImage,
        canvasWidth: canvasSize.width,
        topY: 64,
        height: 48,
        fontSize: 19,
        kern: 2.0,
        iconWidth: 24,
        dotSize: 10,
        iconGap: 11,
        padX: 24,
        borderWidth: 1.6,
        amber: amber
    )

    // 2. Single-line centered hero headline (line1 white + line2 Bitcoin amber)
    let headlineTopY = pillRect.maxY + 24
    let maxHeadlineWidth = canvasSize.width - 240
    let white = NSColor(srgbRed: 0.985, green: 0.988, blue: 0.995, alpha: 1.0)

    func makeHeadlineString(fontSize: CGFloat) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let kern: CGFloat = -2.0 * (fontSize / 84.0)
        let attributed = NSMutableAttributedString()
        if !opts.line1.isEmpty {
            attributed.append(NSAttributedString(string: opts.line1, attributes: [
                .font: font,
                .foregroundColor: white,
                .kern: kern,
            ]))
        }
        if !opts.line1.isEmpty && !opts.line2.isEmpty {
            attributed.append(NSAttributedString(string: " ", attributes: [
                .font: font,
                .foregroundColor: white,
                .kern: kern,
            ]))
        }
        if !opts.line2.isEmpty {
            attributed.append(NSAttributedString(string: opts.line2, attributes: [
                .font: font,
                .foregroundColor: amber,
                .kern: kern,
            ]))
        }
        return attributed
    }

    var headlineFontSize: CGFloat = 84
    var headlineAttr = makeHeadlineString(fontSize: headlineFontSize)
    var headlineSize = headlineAttr.size()
    if headlineSize.width > maxHeadlineWidth, headlineSize.width > 0 {
        headlineFontSize = floor(headlineFontSize * (maxHeadlineWidth / headlineSize.width))
        headlineAttr = makeHeadlineString(fontSize: headlineFontSize)
        headlineSize = headlineAttr.size()
    }
    let headlinePoint = CGPoint(
        x: round((canvasSize.width - headlineSize.width) / 2.0),
        y: headlineTopY
    )
    headlineAttr.draw(at: headlinePoint)

    // 3. Crisp centered subtitle
    let subtitleTopY = headlineTopY + ceil(headlineSize.height) + 12
    let subtitleFont = NSFont.systemFont(ofSize: 31, weight: .regular)
    let subtitleMarginX: CGFloat = 240
    drawCenteredText(
        opts.subtitle,
        in: CGRect(x: subtitleMarginX, y: subtitleTopY, width: canvasSize.width - subtitleMarginX * 2, height: 86),
        font: subtitleFont,
        color: NSColor(srgbRed: 0.66, green: 0.70, blue: 0.76, alpha: 1.0),
        kern: -0.2,
        lineSpacing: 6
    )

    // 4. Aspect-preserving rounded macOS window frame
    let rawWidth = CGFloat(rawImage.width)
    let rawHeight = CGFloat(rawImage.height)
    let rawAspect = rawWidth / max(rawHeight, 1)

    let windowBandTop: CGFloat = 344
    let windowBandBottom: CGFloat = canvasSize.height - 76
    let windowBandHeight = windowBandBottom - windowBandTop // 1380

    let maxScreenWidth: CGFloat = 2280
    let maxScreenHeight: CGFloat = 1360
    let screenWidth: CGFloat
    let screenHeight: CGFloat
    if maxScreenWidth / maxScreenHeight > rawAspect {
        screenHeight = maxScreenHeight
        screenWidth = round(screenHeight * rawAspect)
    } else {
        screenWidth = maxScreenWidth
        screenHeight = round(screenWidth / rawAspect)
    }

    let windowRect = CGRect(
        x: round((canvasSize.width - screenWidth) / 2.0),
        y: round(windowBandTop + (windowBandHeight - screenHeight) / 2.0),
        width: screenWidth,
        height: screenHeight
    )
    let windowRadius: CGFloat = 24
    let windowPath = NSBezierPath(roundedRect: windowRect, xRadius: windowRadius, yRadius: windowRadius)
    let obsidianFill = NSColor(srgbRed: 0.043, green: 0.055, blue: 0.078, alpha: 1.0)

    // Broad ambient drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -32),
        blur: 96,
        color: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.78).cgColor
    )
    obsidianFill.setFill()
    windowPath.fill()
    ctx.restoreGState()

    // Tighter grounding contact shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -10),
        blur: 28,
        color: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.50).cgColor
    )
    obsidianFill.setFill()
    windowPath.fill()
    ctx.restoreGState()

    // Clipped raw macOS screenshot inside rounded window frame (zero aspect distortion)
    ctx.saveGState()
    windowPath.addClip()
    ctx.translateBy(x: 0, y: windowRect.minY + windowRect.maxY)
    ctx.scaleBy(x: 1, y: -1)
    ctx.draw(rawImage, in: windowRect)
    ctx.restoreGState()

    // Crisp outer dark separation hairline
    let outerHairline = NSBezierPath(
        roundedRect: windowRect.insetBy(dx: -0.75, dy: -0.75),
        xRadius: windowRadius + 0.75,
        yRadius: windowRadius + 0.75
    )
    NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.55).setStroke()
    outerHairline.lineWidth = 1.5
    outerHairline.stroke()

    // Top-lit subtle specular rim matching macOS dark-mode glass chrome
    let rimInsetRect = windowRect.insetBy(dx: 1.0, dy: 1.0)
    let rimCGPath = CGPath(
        roundedRect: rimInsetRect,
        cornerWidth: windowRadius - 1.0,
        cornerHeight: windowRadius - 1.0,
        transform: nil
    )
    ctx.saveGState()
    ctx.addPath(rimCGPath)
    ctx.setLineWidth(2.0)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rimColors = [
        NSColor(srgbRed: 1.0, green: 0.96, blue: 0.90, alpha: 0.24).cgColor,
        NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.11).cgColor,
        NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.06).cgColor,
    ] as CFArray
    if let rimGrad = CGGradient(colorsSpace: colorSpace, colors: rimColors, locations: [0.0, 0.28, 1.0]) {
        ctx.drawLinearGradient(
            rimGrad,
            start: CGPoint(x: rimInsetRect.midX, y: rimInsetRect.minY),
            end: CGPoint(x: rimInsetRect.midX, y: rimInsetRect.maxY),
            options: []
        )
    }
    ctx.restoreGState()
}

func renderIOS(
    ctx: CGContext,
    colorSpace: CGColorSpace,
    canvasSize: CGSize,
    isIPad: Bool,
    rawImage: CGImage,
    markImage: CGImage?,
    opts: Options,
    amber: NSColor
) {
    // 2. Top Pill Badge
    let pillRect = drawHeaderPill(
        ctx: ctx,
        text: opts.pill,
        markImage: markImage,
        canvasWidth: canvasSize.width,
        topY: isIPad ? 114 : 124,
        height: isIPad ? 64 : 60,
        fontSize: isIPad ? 25 : 23,
        kern: isIPad ? 2.4 : 2.1,
        iconWidth: isIPad ? 32 : 30,
        dotSize: 12,
        iconGap: isIPad ? 14 : 12,
        padX: isIPad ? 32 : 28,
        borderWidth: 1.8,
        amber: amber
    )

    // 3. Hero Headline (Line 1 White, Line 2 Bitcoin Amber)
    let headlineSize: CGFloat = isIPad ? 114 : 102
    let headlineFont = NSFont.systemFont(ofSize: headlineSize, weight: .bold)
    let line1TopY: CGFloat = pillRect.maxY + (isIPad ? 42 : 46)
    let lineHeight: CGFloat = isIPad ? 124 : 112

    drawCenteredText(
        opts.line1,
        in: CGRect(x: 72, y: line1TopY, width: canvasSize.width - 144, height: lineHeight + 16),
        font: headlineFont,
        color: NSColor(srgbRed: 0.985, green: 0.988, blue: 0.995, alpha: 1.0),
        kern: -2.0
    )

    drawCenteredText(
        opts.line2,
        in: CGRect(x: 72, y: line1TopY + lineHeight, width: canvasSize.width - 144, height: lineHeight + 16),
        font: headlineFont,
        color: amber,
        kern: -2.0
    )

    // 4. Subtitle
    let subtitleTopY: CGFloat = line1TopY + lineHeight * 2 + (isIPad ? 28 : 26)
    let subtitleFont = NSFont.systemFont(ofSize: isIPad ? 41 : 35, weight: .regular)
    let subtitleMarginX: CGFloat = isIPad ? 200 : 88
    drawCenteredText(
        opts.subtitle,
        in: CGRect(x: subtitleMarginX, y: subtitleTopY, width: canvasSize.width - subtitleMarginX * 2, height: 150),
        font: subtitleFont,
        color: NSColor(srgbRed: 0.66, green: 0.70, blue: 0.76, alpha: 1.0),
        kern: -0.2,
        lineSpacing: 8
    )

    // 5. Hardware Device Frame + Raw Simulator Screenshot
    let rawAspect = CGFloat(rawImage.height) / CGFloat(rawImage.width)
    let bezelThickness: CGFloat = isIPad ? 32 : 24
    let outerWidth: CGFloat = isIPad ? 1440 : 948
    let screenWidth = outerWidth - bezelThickness * 2
    let screenHeight = round(screenWidth * rawAspect)
    let outerHeight = screenHeight + bezelThickness * 2

    let deviceTopY: CGFloat = isIPad ? 710 : 744
    let outerRect = CGRect(
        x: round((canvasSize.width - outerWidth) / 2.0),
        y: deviceTopY,
        width: outerWidth,
        height: outerHeight
    )
    let screenRect = outerRect.insetBy(dx: bezelThickness, dy: bezelThickness)
    let outerRadius: CGFloat = isIPad ? 74 : 134
    let innerRadius: CGFloat = isIPad ? 42 : 112

    // Drop shadow behind device chassis
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -28),
        blur: 88,
        color: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.82).cgColor
    )
    let chassisPath = NSBezierPath(roundedRect: outerRect, xRadius: outerRadius, yRadius: outerRadius)
    NSColor(srgbRed: 0.11, green: 0.115, blue: 0.13, alpha: 1.0).setFill()
    chassisPath.fill()
    ctx.restoreGState()

    // Subtle metallic bezel gradient fill
    ctx.saveGState()
    chassisPath.addClip()
    let bezelColors = [
        NSColor(srgbRed: 0.18, green: 0.16, blue: 0.15, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.09, green: 0.095, blue: 0.11, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.06, green: 0.065, blue: 0.075, alpha: 1.0).cgColor,
    ] as CFArray
    if let bezelGrad = CGGradient(colorsSpace: colorSpace, colors: bezelColors, locations: [0.0, 0.35, 1.0]) {
        ctx.drawLinearGradient(
            bezelGrad,
            start: CGPoint(x: outerRect.minX, y: outerRect.minY),
            end: CGPoint(x: outerRect.maxX, y: outerRect.maxY),
            options: []
        )
    }
    ctx.restoreGState()

    // Inner dark glass border
    let glassRect = outerRect.insetBy(dx: 5, dy: 5)
    let glassPath = NSBezierPath(roundedRect: glassRect, xRadius: outerRadius - 4, yRadius: outerRadius - 4)
    NSColor(srgbRed: 0.035, green: 0.038, blue: 0.045, alpha: 1.0).setFill()
    glassPath.fill()

    // Outer specular titanium rim highlight
    let rimPath = NSBezierPath(roundedRect: outerRect.insetBy(dx: 1.2, dy: 1.2), xRadius: outerRadius - 1, yRadius: outerRadius - 1)
    NSColor(srgbRed: 0.96, green: 0.78, blue: 0.56, alpha: 0.24).setStroke()
    rimPath.lineWidth = 2.4
    rimPath.stroke()

    // Clipped raw screenshot inside display area
    let screenClip = NSBezierPath(roundedRect: screenRect, xRadius: innerRadius, yRadius: innerRadius)
    ctx.saveGState()
    screenClip.addClip()
    // Flip locally for CGContext.draw so image renders right-side-up
    ctx.translateBy(x: 0, y: screenRect.minY + screenRect.maxY)
    ctx.scaleBy(x: 1, y: -1)
    ctx.draw(rawImage, in: screenRect)
    ctx.restoreGState()

    // Realistic Dynamic Island pill on iPhone Pro Max
    if !isIPad {
        let islandWidth = screenWidth * 0.285
        let islandHeight = screenWidth * 0.082
        let islandTop = screenRect.minY + screenWidth * 0.028
        let islandRect = CGRect(
            x: screenRect.midX - islandWidth / 2.0,
            y: islandTop,
            width: islandWidth,
            height: islandHeight
        )
        let islandPath = NSBezierPath(roundedRect: islandRect, xRadius: islandHeight / 2, yRadius: islandHeight / 2)
        NSColor(srgbRed: 0.015, green: 0.016, blue: 0.02, alpha: 1.0).setFill()
        islandPath.fill()
    }

    // Crisp hairline inner screen border
    NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.07).setStroke()
    screenClip.lineWidth = 1.5
    screenClip.stroke()
}

func render(opts: Options) throws {
    guard let rawImage = loadCGImage(path: opts.inputPath) else {
        throw NSError(domain: "FrameScreenshots", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not load input image: \(opts.inputPath)"])
    }

    let (width, height) = opts.device.canvasSize
    let canvasSize = CGSize(width: width, height: height)

    // Opaque sRGB bitmap (no alpha channel — required by App Store Connect)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else {
        throw NSError(domain: "FrameScreenshots", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate bitmap context"])
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.setAllowsFontSmoothing(true)
    ctx.setShouldSmoothFonts(true)

    // 1. Background gradient (deep obsidian)
    let bgColors = [
        NSColor(srgbRed: 0.055, green: 0.062, blue: 0.078, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.032, green: 0.036, blue: 0.046, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.022, green: 0.024, blue: 0.031, alpha: 1.0).cgColor,
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.52, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: canvasSize.width * 0.5, y: canvasSize.height),
            end: CGPoint(x: canvasSize.width * 0.5, y: 0),
            options: []
        )
    }

    let amber = NSColor(srgbRed: 0.969, green: 0.576, blue: 0.102, alpha: 1.0) // #F7931A
    let oceanMist = NSColor(srgbRed: 0.36, green: 0.59, blue: 0.71, alpha: 1.0) // WalletTheme.oceanMist

    // Ambient warm amber + cool oceanMist atmospheric glows
    if opts.device == .macos {
        drawRadialGlow(
            ctx: ctx,
            center: CGPoint(x: canvasSize.width * 0.68, y: canvasSize.height * 0.84),
            radius: canvasSize.width * 0.46,
            color: amber,
            peakAlpha: 0.15
        )
        drawRadialGlow(
            ctx: ctx,
            center: CGPoint(x: canvasSize.width * 0.50, y: canvasSize.height * 0.48),
            radius: canvasSize.width * 0.42,
            color: amber,
            peakAlpha: 0.09
        )
        drawRadialGlow(
            ctx: ctx,
            center: CGPoint(x: canvasSize.width * 0.18, y: canvasSize.height * 0.24),
            radius: canvasSize.width * 0.40,
            color: oceanMist,
            peakAlpha: 0.10
        )
    } else {
        drawRadialGlow(
            ctx: ctx,
            center: CGPoint(x: canvasSize.width * 0.68, y: canvasSize.height * 0.78),
            radius: canvasSize.width * 0.88,
            color: amber,
            peakAlpha: 0.17
        )
        drawRadialGlow(
            ctx: ctx,
            center: CGPoint(x: canvasSize.width * 0.50, y: canvasSize.height * 0.48),
            radius: canvasSize.width * 0.76,
            color: amber,
            peakAlpha: 0.11
        )
        drawRadialGlow(
            ctx: ctx,
            center: CGPoint(x: canvasSize.width * 0.18, y: canvasSize.height * 0.22),
            radius: canvasSize.width * 0.70,
            color: oceanMist,
            peakAlpha: 0.085
        )
    }

    // Switch to flipped (top-left origin) AppKit graphics context for crisp typography & layout
    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    ctx.saveGState()
    ctx.translateBy(x: 0, y: canvasSize.height)
    ctx.scaleBy(x: 1, y: -1)

    let markImage = opts.markPath.flatMap(loadCGImage(path:))

    switch opts.device {
    case .macos:
        renderMacOS(
            ctx: ctx,
            colorSpace: colorSpace,
            canvasSize: canvasSize,
            rawImage: rawImage,
            markImage: markImage,
            opts: opts,
            amber: amber
        )
    case .iphone:
        renderIOS(
            ctx: ctx,
            colorSpace: colorSpace,
            canvasSize: canvasSize,
            isIPad: false,
            rawImage: rawImage,
            markImage: markImage,
            opts: opts,
            amber: amber
        )
    case .ipad:
        renderIOS(
            ctx: ctx,
            colorSpace: colorSpace,
            canvasSize: canvasSize,
            isIPad: true,
            rawImage: rawImage,
            markImage: markImage,
            opts: opts,
            amber: amber
        )
    }

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    guard let outImage = ctx.makeImage() else {
        throw NSError(domain: "FrameScreenshots", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to produce output CGImage"])
    }
    try savePNG(outImage, to: opts.outputPath)
}

do {
    let opts = parseOptions()
    try render(opts: opts)
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
