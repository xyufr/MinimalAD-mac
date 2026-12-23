#!/usr/bin/env swift
import Foundation
import AppKit
import CoreGraphics

// Generates a crisp Apple HIG macOS squircle App Icon (1024x1024), in-app logo PNG,
// and standard multi-resolution AppIcon.icns for MinimalAD.

func makeSquirclePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    let r = min(radius, min(rect.width, rect.height) * 0.5)
    let x0 = rect.minX, x1 = rect.maxX
    let y0 = rect.minY, y1 = rect.maxY
    let k: CGFloat = r * 0.44

    let p = CGMutablePath()
    p.move(to: CGPoint(x: x0 + r, y: y0))
    p.addLine(to: CGPoint(x: x1 - r, y: y0))
    p.addCurve(to: CGPoint(x: x1, y: y0 + r),
               control1: CGPoint(x: x1 - k, y: y0),
               control2: CGPoint(x: x1, y: y0 + k))
    p.addLine(to: CGPoint(x: x1, y: y1 - r))
    p.addCurve(to: CGPoint(x: x1 - r, y: y1),
               control1: CGPoint(x: x1, y: y1 - k),
               control2: CGPoint(x: x1 - k, y: y1))
    p.addLine(to: CGPoint(x: x0 + r, y: y1))
    p.addCurve(to: CGPoint(x: x0, y: y1 - r),
               control1: CGPoint(x: x0 + k, y: y1),
               control2: CGPoint(x: x0, y: y1 - k))
    p.addLine(to: CGPoint(x: x0, y: y0 + r))
    p.addCurve(to: CGPoint(x: x0 + r, y: y0),
               control1: CGPoint(x: x0, y: y0 + k),
               control2: CGPoint(x: x0 + k, y: y0))
    p.closeSubpath()
    return p
}

func makeWaveformPath(in frame: CGRect, fillBottomY: CGFloat) -> (stroke: CGPath, fill: CGPath, peakPoint: CGPoint) {
    let pts: [CGPoint] = [
        CGPoint(x: 0.04, y: 0.36),
        CGPoint(x: 0.21, y: 0.36),
        CGPoint(x: 0.32, y: 0.57),
        CGPoint(x: 0.43, y: 0.27),
        CGPoint(x: 0.57, y: 0.78), // Primary peak
        CGPoint(x: 0.70, y: 0.41),
        CGPoint(x: 0.82, y: 0.63),
        CGPoint(x: 0.95, y: 0.54)
    ].map { CGPoint(x: frame.minX + $0.x * frame.width, y: frame.minY + $0.y * frame.height) }

    let stroke = CGMutablePath()
    stroke.move(to: pts[0])
    let tension: CGFloat = 0.27
    for i in 0..<(pts.count - 1) {
        let p0 = i > 0 ? pts[i - 1] : pts[i]
        let p1 = pts[i]
        let p2 = pts[i + 1]
        let p3 = (i + 2 < pts.count) ? pts[i + 2] : p2

        let cp1 = CGPoint(
            x: p1.x + (p2.x - p0.x) * tension,
            y: p1.y + (p2.y - p0.y) * tension
        )
        let cp2 = CGPoint(
            x: p2.x - (p3.x - p1.x) * tension,
            y: p2.y - (p3.y - p1.y) * tension
        )
        stroke.addCurve(to: p2, control1: cp1, control2: cp2)
    }

    let fill = stroke.mutableCopy()!
    fill.addLine(to: CGPoint(x: pts.last!.x, y: fillBottomY))
    fill.addLine(to: CGPoint(x: pts.first!.x, y: fillBottomY))
    fill.closeSubpath()

    return (stroke, fill, pts[4])
}

func renderIcon(size: Int, includeOuterPadding: Bool = true) -> CGImage {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Apple HIG macOS icon tile: 824x824 centered on 1024x1024
    let inset = includeOuterPadding ? s * 0.09765625 : s * 0.015
    let tileRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = tileRect.width * 0.228
    let squircle = makeSquirclePath(in: tileRect, radius: cornerRadius)

    // 1. Soft macOS Dock ambient drop shadow
    if includeOuterPadding {
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -s * 0.014),
            blur: s * 0.028,
            color: NSColor(white: 0, alpha: 0.36).cgColor
        )
        ctx.addPath(squircle)
        ctx.setFillColor(NSColor(srgbRed: 0.07, green: 0.15, blue: 0.31, alpha: 1).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }

    // Clip to squircle for all interior layers
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // 2. Deep midnight-navy -> cobalt -> ocean-teal diagonal gradient
    let bgColors = [
        NSColor(srgbRed: 0x0D/255, green: 0x1F/255, blue: 0x42/255, alpha: 1).cgColor,
        NSColor(srgbRed: 0x18/255, green: 0x3D/255, blue: 0x7A/255, alpha: 1).cgColor,
        NSColor(srgbRed: 0x0F/255, green: 0x56/255, blue: 0x6D/255, alpha: 1).cgColor
    ] as CFArray
    let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.56, 1.0])!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: tileRect.minX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.maxX, y: tileRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 3. Subtle top-down glass sheen & center emerald ambient glow
    let topSheenColors = [
        NSColor(white: 1.0, alpha: 0.14).cgColor,
        NSColor(white: 1.0, alpha: 0.0).cgColor
    ] as CFArray
    let topSheen = CGGradient(colorsSpace: colorSpace, colors: topSheenColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        topSheen,
        start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.midX, y: tileRect.midY + tileRect.height * 0.05),
        options: []
    )

    let glowColors = [
        NSColor(srgbRed: 0x2D/255, green: 0xD4/255, blue: 0xBF/255, alpha: 0.25).cgColor,
        NSColor(srgbRed: 0x10/255, green: 0xB9/255, blue: 0x81/255, alpha: 0.0).cgColor
    ] as CFArray
    let centerGlow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        centerGlow,
        startCenter: CGPoint(x: tileRect.midX + tileRect.width * 0.04, y: tileRect.midY + tileRect.height * 0.02),
        startRadius: 0,
        endCenter: CGPoint(x: tileRect.midX, y: tileRect.midY),
        endRadius: tileRect.width * 0.48,
        options: []
    )

    // 4. Inner capture frame geometry (centered)
    let frameSize = tileRect.width * 0.62
    let frameRect = CGRect(
        x: tileRect.midX - frameSize / 2,
        y: tileRect.midY - frameSize / 2,
        width: frameSize,
        height: frameSize
    )
    let innerRect = frameRect.insetBy(dx: frameSize * 0.025, dy: frameSize * 0.025)
    let innerGlass = makeSquirclePath(in: innerRect, radius: frameSize * 0.145)

    // Subtle frosted inner glass backdrop + precision micro-grid
    ctx.saveGState()
    ctx.addPath(innerGlass)
    ctx.setFillColor(NSColor(srgbRed: 0.04, green: 0.10, blue: 0.21, alpha: 0.34).cgColor)
    ctx.fillPath()

    ctx.addPath(innerGlass)
    ctx.clip()
    ctx.setStrokeColor(NSColor(white: 1.0, alpha: 0.07).cgColor)
    ctx.setLineWidth(max(1, s * 0.002))
    let gridDivs = 4
    for i in 1..<gridDivs {
        let t = CGFloat(i) / CGFloat(gridDivs)
        let gx = innerRect.minX + innerRect.width * t
        let gy = innerRect.minY + innerRect.height * t
        ctx.move(to: CGPoint(x: gx, y: innerRect.minY))
        ctx.addLine(to: CGPoint(x: gx, y: innerRect.maxY))
        ctx.move(to: CGPoint(x: innerRect.minX, y: gy))
        ctx.addLine(to: CGPoint(x: innerRect.maxX, y: gy))
    }
    ctx.strokePath()
    ctx.restoreGState()

    // 5. Real-time Performance Telemetry Waveform
    let waveBounds = innerRect.insetBy(dx: frameSize * 0.06, dy: frameSize * 0.08)
    let wave = makeWaveformPath(in: waveBounds, fillBottomY: innerRect.minY)

    // 5a. Smooth gradient area fill fading completely to zero at bottom of inner frame
    ctx.saveGState()
    ctx.addPath(innerGlass)
    ctx.clip()
    ctx.addPath(wave.fill)
    ctx.clip()
    let areaColors = [
        NSColor(srgbRed: 0x34/255, green: 0xD3/255, blue: 0x99/255, alpha: 0.42).cgColor,
        NSColor(srgbRed: 0x10/255, green: 0xB9/255, blue: 0x81/255, alpha: 0.14).cgColor,
        NSColor(srgbRed: 0x10/255, green: 0xB9/255, blue: 0x81/255, alpha: 0.0).cgColor
    ] as CFArray
    let areaGrad = CGGradient(colorsSpace: colorSpace, colors: areaColors, locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(
        areaGrad,
        start: CGPoint(x: waveBounds.midX, y: waveBounds.maxY),
        end: CGPoint(x: waveBounds.midX, y: innerRect.minY),
        options: []
    )
    ctx.restoreGState()

    // 5b. Glowing waveform stroke
    let waveLineW = tileRect.width * 0.040
    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: s * 0.028,
        color: NSColor(srgbRed: 0x34/255, green: 0xD3/255, blue: 0x99/255, alpha: 0.85).cgColor
    )
    ctx.addPath(wave.stroke)
    ctx.setLineWidth(waveLineW)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.replacePathWithStrokedPath()
    ctx.clip()

    let lineColors = [
        NSColor(srgbRed: 0x10/255, green: 0xB9/255, blue: 0x81/255, alpha: 1).cgColor,
        NSColor(srgbRed: 0x34/255, green: 0xD3/255, blue: 0x99/255, alpha: 1).cgColor,
        NSColor(srgbRed: 0x74/255, green: 0xE5/255, blue: 0xD2/255, alpha: 1).cgColor,
        NSColor(srgbRed: 0xC6/255, green: 0xFF/255, blue: 0xEE/255, alpha: 1).cgColor
    ] as CFArray
    let lineGrad = CGGradient(colorsSpace: colorSpace, colors: lineColors, locations: [0.0, 0.42, 0.78, 1.0])!
    ctx.drawLinearGradient(
        lineGrad,
        start: CGPoint(x: waveBounds.minX, y: waveBounds.midY),
        end: CGPoint(x: waveBounds.maxX, y: waveBounds.midY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 5c. Live beacon node centered cleanly on the primary peak
    let ringR = tileRect.width * 0.036
    let coreR = tileRect.width * 0.022
    let haloR = ringR * 2.1
    ctx.saveGState()
    let haloColors = [
        NSColor(srgbRed: 0x74/255, green: 0xE5/255, blue: 0xD2/255, alpha: 0.70).cgColor,
        NSColor(srgbRed: 0x74/255, green: 0xE5/255, blue: 0xD2/255, alpha: 0.0).cgColor
    ] as CFArray
    let haloGrad = CGGradient(colorsSpace: colorSpace, colors: haloColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        haloGrad,
        startCenter: wave.peakPoint,
        startRadius: 0,
        endCenter: wave.peakPoint,
        endRadius: haloR,
        options: []
    )
    ctx.setFillColor(NSColor(srgbRed: 0x74/255, green: 0xE5/255, blue: 0xD2/255, alpha: 1).cgColor)
    ctx.fillEllipse(in: CGRect(x: wave.peakPoint.x - ringR, y: wave.peakPoint.y - ringR, width: ringR * 2, height: ringR * 2))
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fillEllipse(in: CGRect(x: wave.peakPoint.x - coreR, y: wave.peakPoint.y - coreR, width: coreR * 2, height: coreR * 2))
    ctx.restoreGState()

    // 6. Four Crisp Screenshot Viewfinder Corner Brackets
    let bracketStroke = tileRect.width * 0.043
    let arm = frameSize * 0.21
    let br = frameSize * 0.145
    let bPath = CGMutablePath()

    // Top-left
    bPath.move(to: CGPoint(x: frameRect.minX, y: frameRect.maxY - arm - br))
    bPath.addLine(to: CGPoint(x: frameRect.minX, y: frameRect.maxY - br))
    bPath.addArc(tangent1End: CGPoint(x: frameRect.minX, y: frameRect.maxY),
                 tangent2End: CGPoint(x: frameRect.minX + br, y: frameRect.maxY),
                 radius: br)
    bPath.addLine(to: CGPoint(x: frameRect.minX + br + arm, y: frameRect.maxY))

    // Top-right
    bPath.move(to: CGPoint(x: frameRect.maxX - br - arm, y: frameRect.maxY))
    bPath.addLine(to: CGPoint(x: frameRect.maxX - br, y: frameRect.maxY))
    bPath.addArc(tangent1End: CGPoint(x: frameRect.maxX, y: frameRect.maxY),
                 tangent2End: CGPoint(x: frameRect.maxX, y: frameRect.maxY - br),
                 radius: br)
    bPath.addLine(to: CGPoint(x: frameRect.maxX, y: frameRect.maxY - br - arm))

    // Bottom-right
    bPath.move(to: CGPoint(x: frameRect.maxX, y: frameRect.minY + br + arm))
    bPath.addLine(to: CGPoint(x: frameRect.maxX, y: frameRect.minY + br))
    bPath.addArc(tangent1End: CGPoint(x: frameRect.maxX, y: frameRect.minY),
                 tangent2End: CGPoint(x: frameRect.maxX - br, y: frameRect.minY),
                 radius: br)
    bPath.addLine(to: CGPoint(x: frameRect.maxX - br - arm, y: frameRect.minY))

    // Bottom-left
    bPath.move(to: CGPoint(x: frameRect.minX + br + arm, y: frameRect.minY))
    bPath.addLine(to: CGPoint(x: frameRect.minX + br, y: frameRect.minY))
    bPath.addArc(tangent1End: CGPoint(x: frameRect.minX, y: frameRect.minY),
                 tangent2End: CGPoint(x: frameRect.minX, y: frameRect.minY + br),
                 radius: br)
    bPath.addLine(to: CGPoint(x: frameRect.minX, y: frameRect.minY + br + arm))

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.008),
        blur: s * 0.018,
        color: NSColor(white: 0, alpha: 0.35).cgColor
    )
    ctx.addPath(bPath)
    ctx.setLineWidth(bracketStroke)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.replacePathWithStrokedPath()
    ctx.clip()

    let bracketColors = [
        NSColor(white: 1.0, alpha: 0.98).cgColor,
        NSColor(srgbRed: 0xD8/255, green: 0xE6/255, blue: 0xF8/255, alpha: 0.96).cgColor
    ] as CFArray
    let bracketGrad = CGGradient(colorsSpace: colorSpace, colors: bracketColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        bracketGrad,
        start: CGPoint(x: frameRect.midX, y: frameRect.maxY + bracketStroke),
        end: CGPoint(x: frameRect.midX, y: frameRect.minY - bracketStroke),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 7. Subtle inner specular border rim on squircle
    ctx.addPath(squircle)
    ctx.setStrokeColor(NSColor(white: 1.0, alpha: 0.20).cgColor)
    ctx.setLineWidth(max(1.5, s * 0.0035))
    ctx.strokePath()

    ctx.restoreGState()

    return ctx.makeImage()!
}

func pngData(for image: CGImage) throws -> Data {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 1)
    }
    return data
}

func writeICNS(chunks: [(fourCC: String, png: Data)], to url: URL) throws {
    var payload = Data()
    for (code, data) in chunks {
        let codeBytes = Array(code.utf8)
        precondition(codeBytes.count == 4)
        payload.append(contentsOf: codeBytes)
        var chunkLen = UInt32(8 + data.count).bigEndian
        withUnsafeBytes(of: &chunkLen) { payload.append(contentsOf: $0) }
        payload.append(data)
    }

    var fileData = Data()
    fileData.append(contentsOf: Array("icns".utf8))
    var totalLen = UInt32(8 + payload.count).bigEndian
    withUnsafeBytes(of: &totalLen) { fileData.append(contentsOf: $0) }
    fileData.append(payload)

    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fileData.write(to: url, options: .atomic)
}

// Main
let args = CommandLine.arguments
let outDir = args.count > 1 ? URL(fileURLWithPath: args[1]) : URL(fileURLWithPath: "Resources")
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// Standard Apple ICNS PNG-based icon chunks covering 16px through 1024px (@1x and @2x)
let icnsEntries: [(String, Int)] = [
    ("icp4", 16),   // 16x16
    ("icp5", 32),   // 32x32
    ("ic11", 32),   // 16x16@2x
    ("icp6", 64),   // 64x64
    ("ic12", 64),   // 32x32@2x
    ("ic07", 128),  // 128x128
    ("ic13", 256),  // 128x128@2x
    ("ic08", 256),  // 256x256
    ("ic14", 512),  // 256x256@2x
    ("ic09", 512),  // 512x512
    ("ic10", 1024)  // 512x512@2x
]

var renderedCache: [Int: Data] = [:]
var chunks: [(String, Data)] = []
for (code, px) in icnsEntries {
    let data: Data
    if let cached = renderedCache[px] {
        data = cached
    } else {
        data = try pngData(for: renderIcon(size: px, includeOuterPadding: true))
        renderedCache[px] = data
    }
    chunks.append((code, data))
}

let icnsURL = outDir.appendingPathComponent("AppIcon.icns")
try writeICNS(chunks: chunks, to: icnsURL)

// Save 1024px master PNG and crisp 256px in-app header logo PNG
try renderedCache[1024]!.write(to: outDir.appendingPathComponent("AppIcon-1024.png"), options: .atomic)
let inApp256 = try pngData(for: renderIcon(size: 256, includeOuterPadding: false))
try inApp256.write(to: outDir.appendingPathComponent("AppLogo.png"), options: .atomic)

print("Generated AppIcon.icns, AppIcon-1024.png, and AppLogo.png in \(outDir.path)")
