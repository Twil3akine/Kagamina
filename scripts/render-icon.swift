#!/usr/bin/env swift
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let size = 1024
let width = size
let height = size

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("Failed to create CGContext\n", stderr)
    exit(1)
}

ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [r, g, b, a])!
}

// 1. Deep obsidian midnight background gradient
let bgGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        color(0.055, 0.095, 0.19, 1.0),
        color(0.025, 0.045, 0.10, 1.0),
        color(0.012, 0.018, 0.045, 1.0)
    ] as CFArray,
    locations: [0.0, 0.55, 1.0]
)!
ctx.drawRadialGradient(
    bgGrad,
    startCenter: CGPoint(x: 560, y: 620),
    startRadius: 40,
    endCenter: CGPoint(x: 512, y: 512),
    endRadius: 760,
    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
)

// Subtle ambient cyan glow behind bottom-right touch zone
let ambientGlow = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        color(0.08, 0.62, 1.0, 0.32),
        color(0.05, 0.35, 0.95, 0.10),
        color(0.0, 0.0, 0.0, 0.0)
    ] as CFArray,
    locations: [0.0, 0.48, 1.0]
)!
ctx.drawRadialGradient(
    ambientGlow,
    startCenter: CGPoint(x: 690, y: 380),
    startRadius: 10,
    endCenter: CGPoint(x: 690, y: 380),
    endRadius: 340,
    options: []
)

// 2. Frosted glass desktop monitor stand
ctx.saveGState()
let standPath = CGMutablePath()
standPath.move(to: CGPoint(x: 448, y: 348))
standPath.addLine(to: CGPoint(x: 576, y: 348))
standPath.addLine(to: CGPoint(x: 598, y: 274))
standPath.addQuadCurve(to: CGPoint(x: 618, y: 262), control: CGPoint(x: 604, y: 264))
standPath.addLine(to: CGPoint(x: 406, y: 262))
standPath.addQuadCurve(to: CGPoint(x: 426, y: 274), control: CGPoint(x: 420, y: 264))
standPath.closeSubpath()

ctx.addPath(standPath)
ctx.clip()
let standGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        color(0.38, 0.46, 0.58, 0.72),
        color(0.58, 0.67, 0.78, 0.85),
        color(0.75, 0.83, 0.92, 0.92)
    ] as CFArray,
    locations: [0.0, 0.68, 1.0]
)!
ctx.drawLinearGradient(
    standGrad,
    start: CGPoint(x: 512, y: 350),
    end: CGPoint(x: 512, y: 260),
    options: []
)
ctx.restoreGState()

// Stand base highlight
let baseRect = CGRect(x: 400, y: 256, width: 224, height: 14)
let basePath = CGPath(roundedRect: baseRect, cornerWidth: 7, cornerHeight: 7, transform: nil)
ctx.setFillColor(color(0.72, 0.80, 0.90, 0.85))
ctx.addPath(basePath)
ctx.fillPath()

// 3. Frosted glass monitor body
let monitorRect = CGRect(x: 204, y: 344, width: 616, height: 424)
let monitorPath = CGPath(roundedRect: monitorRect, cornerWidth: 44, cornerHeight: 44, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 48, color: color(0.0, 0.0, 0.0, 0.55))
ctx.addPath(monitorPath)
ctx.setFillColor(color(0.30, 0.37, 0.48, 0.42))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(monitorPath)
ctx.clip()
let glassGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        color(0.62, 0.72, 0.84, 0.44),
        color(0.32, 0.40, 0.52, 0.34),
        color(0.18, 0.24, 0.35, 0.48)
    ] as CFArray,
    locations: [0.0, 0.45, 1.0]
)!
ctx.drawLinearGradient(
    glassGrad,
    start: CGPoint(x: 240, y: 768),
    end: CGPoint(x: 780, y: 344),
    options: []
)

// Inner screen bezel
let innerRect = monitorRect.insetBy(dx: 24, dy: 24)
let innerPath = CGPath(roundedRect: innerRect, cornerWidth: 26, cornerHeight: 26, transform: nil)
let innerGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        color(0.24, 0.31, 0.42, 0.55),
        color(0.11, 0.16, 0.25, 0.72)
    ] as CFArray,
    locations: [0.0, 1.0]
)!
ctx.addPath(innerPath)
ctx.clip()
ctx.drawLinearGradient(
    innerGrad,
    start: CGPoint(x: 300, y: 744),
    end: CGPoint(x: 740, y: 368),
    options: []
)
ctx.restoreGState()

// Monitor crisp glass rim stroke
ctx.saveGState()
ctx.addPath(monitorPath)
ctx.setStrokeColor(color(0.76, 0.85, 0.96, 0.72))
ctx.setLineWidth(5.5)
ctx.strokePath()
ctx.restoreGState()

// 4. Concentric glowing cyan-blue touch ripples
let rippleCenter = CGPoint(x: 702, y: 408)
let rippleRadii: [(CGFloat, CGFloat, CGFloat)] = [
    (210, 2.5, 0.12),
    (166, 3.0, 0.22),
    (124, 4.0, 0.34)
]
for (r, lw, alpha) in rippleRadii {
    ctx.saveGState()
    ctx.setStrokeColor(color(0.22, 0.82, 1.0, alpha))
    ctx.setLineWidth(lw)
    ctx.addArc(center: rippleCenter, radius: r, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()
}

// Primary luminous cyan touch ring
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 28, color: color(0.10, 0.80, 1.0, 0.92))
ctx.setLineWidth(14.0)
ctx.setLineCap(.round)
let ringPath = CGMutablePath()
ringPath.addArc(center: rippleCenter, radius: 92, startAngle: -0.25, endAngle: .pi * 1.48, clockwise: false)
ctx.addPath(ringPath)
ctx.replacePathWithStrokedPath()
ctx.clip()
let ringGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        color(0.32, 0.96, 1.0, 1.0),
        color(0.14, 0.64, 1.0, 1.0),
        color(0.22, 0.36, 1.0, 0.95)
    ] as CFArray,
    locations: [0.0, 0.55, 1.0]
)!
ctx.drawLinearGradient(
    ringGrad,
    start: CGPoint(x: rippleCenter.x - 95, y: rippleCenter.y + 95),
    end: CGPoint(x: rippleCenter.x + 95, y: rippleCenter.y - 95),
    options: []
)
ctx.restoreGState()

// 5. Sleek glowing cyan-blue Mac pointer arrow
let cursorPath = CGMutablePath()
cursorPath.move(to: CGPoint(x: 696, y: 424))
cursorPath.addLine(to: CGPoint(x: 696, y: 274))
cursorPath.addLine(to: CGPoint(x: 734, y: 312))
cursorPath.addLine(to: CGPoint(x: 760, y: 256))
cursorPath.addLine(to: CGPoint(x: 786, y: 268))
cursorPath.addLine(to: CGPoint(x: 760, y: 324))
cursorPath.addLine(to: CGPoint(x: 814, y: 324))
cursorPath.closeSubpath()

ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 32, color: color(0.12, 0.72, 1.0, 0.95))
ctx.addPath(cursorPath)
ctx.clip()
let cursorGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        color(0.42, 0.95, 1.0, 1.0),
        color(0.18, 0.62, 1.0, 1.0),
        color(0.24, 0.35, 1.0, 1.0)
    ] as CFArray,
    locations: [0.0, 0.52, 1.0]
)!
ctx.drawLinearGradient(
    cursorGrad,
    start: CGPoint(x: 696, y: 424),
    end: CGPoint(x: 800, y: 256),
    options: []
)
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(cursorPath)
ctx.setStrokeColor(color(0.75, 0.98, 1.0, 0.85))
ctx.setLineWidth(3.0)
ctx.setLineJoin(.round)
ctx.strokePath()
ctx.restoreGState()

guard let cgImage = ctx.makeImage() else {
    fputs("Failed to make CGImage\n", stderr)
    exit(1)
}

let url = URL(fileURLWithPath: outPath)
guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("Failed to create image destination\n", stderr)
    exit(1)
}
CGImageDestinationAddImage(dest, cgImage, nil)
if !CGImageDestinationFinalize(dest) {
    fputs("Failed to write PNG\n", stderr)
    exit(1)
}
print("Rendered icon to \(outPath)")
