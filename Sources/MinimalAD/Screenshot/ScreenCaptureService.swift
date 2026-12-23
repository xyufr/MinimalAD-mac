import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit

struct CapturedDisplay {
    let screen: NSScreen
    let displayID: CGDirectDisplayID
    let image: CGImage
    let scale: CGFloat
    let pixelBuffer: [UInt8]
    let pixelWidth: Int
    let pixelHeight: Int
    let bytesPerRow: Int

    /// Samples the untouched captured pixel color at top-left physical pixel coordinates.
    func colorAt(pixelX: Int, pixelY: Int) -> NSColor {
        let x = min(max(pixelX, 0), max(0, pixelWidth - 1))
        let y = min(max(pixelY, 0), max(0, pixelHeight - 1))
        let idx = y * bytesPerRow + x * 4
        guard idx + 3 < pixelBuffer.count else { return .black }
        let r = CGFloat(pixelBuffer[idx]) / 255.0
        let g = CGFloat(pixelBuffer[idx + 1]) / 255.0
        let b = CGFloat(pixelBuffer[idx + 2]) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    /// Generates an irreversible block-averaged pixelated CGImage for Mosaic strokes.
    func makeMosaicImage(blockSize: Int) -> CGImage? {
        let block = max(8, blockSize)
        let cols = (pixelWidth + block - 1) / block
        let rows = (pixelHeight + block - 1) / block
        guard cols > 0, rows > 0 else { return nil }

        var small = [UInt8](repeating: 255, count: cols * rows * 4)

        for row in 0..<rows {
            let y0 = row * block
            let y1 = min(y0 + block, pixelHeight)
            for col in 0..<cols {
                let x0 = col * block
                let x1 = min(x0 + block, pixelWidth)
                var rSum = 0, gSum = 0, bSum = 0, count = 0
                for y in y0..<y1 {
                    let rowBase = y * bytesPerRow
                    for x in x0..<x1 {
                        let idx = rowBase + x * 4
                        rSum += Int(pixelBuffer[idx])
                        gSum += Int(pixelBuffer[idx + 1])
                        bSum += Int(pixelBuffer[idx + 2])
                        count += 1
                    }
                }
                let outIdx = (row * cols + col) * 4
                if count > 0 {
                    small[outIdx] = UInt8(rSum / count)
                    small[outIdx + 1] = UInt8(gSum / count)
                    small[outIdx + 2] = UInt8(bSum / count)
                    small[outIdx + 3] = 255
                }
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(small) as CFData),
              let smallCG = CGImage(
                width: cols,
                height: rows,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: cols * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }

        // Upscale with nearest-neighbor to full pixel dimensions so clipping matches 1:1
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: pixelWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return smallCG
        }
        ctx.interpolationQuality = .none
        ctx.draw(smallCG, in: CGRect(x: 0, y: 0, width: cols * block, height: rows * block))
        return ctx.makeImage() ?? smallCG
    }
}

enum ScreenCaptureError: LocalizedError {
    case permissionDenied
    case noDisplaysFound
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Screen Recording permission is required."
        case .noDisplaysFound: return "No active displays found."
        case .captureFailed(let msg): return msg
        }
    }
}

@MainActor
enum ScreenCaptureService {
    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    static func captureAllDisplays() async throws -> [CapturedDisplay] {
        guard hasPermission() else {
            _ = requestPermission()
            throw ScreenCaptureError.permissionDenied
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            throw ScreenCaptureError.noDisplaysFound
        }

        // Exclude our own app windows from the frozen desktop snapshot if desired?
        // Actually users might want to screenshot MinimalAD itself or other windows,
        // and the overlay isn't open yet when capture runs.
        var results: [CapturedDisplay] = []

        for screen in screens {
            guard let idNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = CGDirectDisplayID(idNum.uint32Value)
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                continue
            }

            let scale = screen.backingScaleFactor
            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int(screen.frame.width * scale)
            config.height = Int(screen.frame.height * scale)
            config.scalesToFit = false
            config.showsCursor = false
            config.captureResolution = .best

            do {
                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let (buf, bpr) = extractRGBA(from: cgImage)
                results.append(CapturedDisplay(
                    screen: screen,
                    displayID: displayID,
                    image: cgImage,
                    scale: scale,
                    pixelBuffer: buf,
                    pixelWidth: cgImage.width,
                    pixelHeight: cgImage.height,
                    bytesPerRow: bpr
                ))
            } catch {
                throw ScreenCaptureError.captureFailed(error.localizedDescription)
            }
        }

        guard !results.isEmpty else {
            throw ScreenCaptureError.noDisplaysFound
        }
        return results
    }

    private static func extractRGBA(from image: CGImage) -> ([UInt8], Int) {
        let w = image.width
        let h = image.height
        let bpr = w * 4
        var buffer = [UInt8](repeating: 0, count: h * bpr)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: bpr,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (buffer, bpr)
    }
}
