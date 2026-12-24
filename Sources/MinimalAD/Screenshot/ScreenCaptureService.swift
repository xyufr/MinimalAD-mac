import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import MinimalADCore

final class CapturedDisplay {
    let screen: NSScreen
    let displayID: CGDirectDisplayID
    let image: CGImage
    let scale: CGFloat
    let pixelBuffer: [UInt8]
    let pixelWidth: Int
    let pixelHeight: Int
    let bytesPerRow: Int

    private var mosaicCache: [Int: (small: CGImage, full: CGImage, cols: Int, rows: Int, block: Int)] = [:]
    private var blurCache: [Int: CGImage] = [:]

    init(
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        image: CGImage,
        scale: CGFloat,
        pixelBuffer: [UInt8],
        pixelWidth: Int,
        pixelHeight: Int,
        bytesPerRow: Int
    ) {
        self.screen = screen
        self.displayID = displayID
        self.image = image
        self.scale = scale
        self.pixelBuffer = pixelBuffer
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.bytesPerRow = bytesPerRow
    }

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

    /// Lazily generates and caches a block-averaged mosaic image for strength 0 (fine), 1 (medium), 2 (coarse).
    func mosaicImage(strength: Int) -> CGImage? {
        let s = min(max(strength, 0), 2)
        if let cached = mosaicCache[s] {
            return cached.full
        }
        let block = max(4, Int(round(Double(6 << s) * Double(scale))))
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
        let fullCG = ctx.makeImage() ?? smallCG
        mosaicCache[s] = (smallCG, fullCG, cols, rows, block)
        return fullCG
    }

    /// Lazily generates and caches a soft blur image by smoothing the downsampled mosaic with a 3x3 binomial kernel
    /// and upscaling with linear interpolation (fast and consistent with MinimalAD Windows).
    func blurImage(strength: Int) -> CGImage? {
        let s = min(max(strength, 0), 2)
        if let cached = blurCache[s] {
            return cached
        }
        if mosaicCache[s] == nil {
            _ = mosaicImage(strength: s)
        }
        guard let entry = mosaicCache[s] else { return nil }
        let w = entry.cols
        let h = entry.rows
        let stride = w * 4

        let (src, _) = ScreenCaptureService.extractRGBA(from: entry.small)
        var dst = [UInt8](repeating: 255, count: src.count)

        for y in 0..<h {
            let above = y == 0 ? 0 : -stride
            let below = y == h - 1 ? 0 : stride
            for x in 0..<w {
                let left = x == 0 ? 0 : -4
                let right = x == w - 1 ? 0 : 4
                let base = y * stride + x * 4
                for c in 0..<3 {
                    let i = base + c
                    let topRow = Int(src[i + above + left]) + 2 * Int(src[i + above]) + Int(src[i + above + right])
                    let midRow = Int(src[i + left]) + 2 * Int(src[i]) + Int(src[i + right])
                    let botRow = Int(src[i + below + left]) + 2 * Int(src[i + below]) + Int(src[i + below + right])
                    dst[i] = UInt8((topRow + 2 * midRow + botRow + 8) / 16)
                }
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(dst) as CFData),
              let smallBlur = CGImage(
                width: w,
                height: h,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: stride,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ),
              let ctx = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: pixelWidth * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.draw(smallBlur, in: CGRect(x: 0, y: 0, width: w * entry.block, height: h * entry.block))
        let result = ctx.makeImage() ?? smallBlur
        blurCache[s] = result
        return result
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

    /// Returns the on-screen top-left global CG bounds of the frontmost app's main window, if suitable for pre-selection.
    static func activeWindowGlobalBounds() -> CGRect? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return nil }
        let myPid = ProcessInfo.processInfo.processIdentifier
        let targetPid = frontApp.processIdentifier
        guard targetPid != myPid else { return nil }
        if frontApp.bundleIdentifier == "com.apple.finder" {
            // Skip Finder desktop background windows; normal Finder windows at layer 0 are allowed below.
        }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for info in infoList {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPid == targetPid else {
                continue
            }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.05 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 40, rect.height >= 40 else {
                continue
            }
            return rect
        }
        return nil
    }

    /// Converts a CG global top-left rectangle into display-local top-left `PixelRect` if it meaningfully overlaps `display`.
    static func localSelection(fromGlobalRect globalRect: CGRect, on display: CapturedDisplay) -> PixelRect? {
        let dispBounds = CGDisplayBounds(display.displayID)
        let clipped = globalRect.intersection(dispBounds)
        guard !clipped.isNull, clipped.width >= 24, clipped.height >= 24 else { return nil }
        let localX = clipped.origin.x - dispBounds.origin.x
        let localY = clipped.origin.y - dispBounds.origin.y
        let canvasBounds = PixelRect(x: 0, y: 0, width: Int(display.screen.frame.width), height: Int(display.screen.frame.height))
        let result = SelectionGeometry.fromPoints(
            x1: localX,
            y1: localY,
            x2: localX + clipped.width,
            y2: localY + clipped.height,
            bounds: canvasBounds
        )
        return (result.width >= 24 && result.height >= 24) ? result : nil
    }

    static func captureAllDisplays() async throws -> [CapturedDisplay] {
        guard hasPermission() else {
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

    /// Creates a reusable SCContentFilter for one display that excludes every window belonging to MinimalAD.
    static func makeSelfExcludedFilter(for displayID: CGDirectDisplayID) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenCaptureError.noDisplaysFound
        }
        let myPid = ProcessInfo.processInfo.processIdentifier
        let myApps = content.applications.filter { $0.processID == myPid }
        if !myApps.isEmpty {
            return SCContentFilter(display: scDisplay, excludingApplications: myApps, exceptingWindows: [])
        }
        let myWindows = content.windows.filter { $0.owningApplication?.processID == myPid }
        return SCContentFilter(display: scDisplay, excludingWindows: myWindows)
    }

    /// Captures a specific top-left point-coordinate rectangle on one display using a prebuilt filter.
    /// Captures the full display at native Retina scale and crops in pixel space so coordinates are exact
    /// across all macOS versions and displays, while excluding MinimalAD's own overlay windows.
    static func captureRegion(
        filter: SCContentFilter,
        screenSize: CGSize,
        localTopLeftRect: CGRect,
        scale: CGFloat
    ) async throws -> (pixels: [UInt8], pixelWidth: Int, pixelHeight: Int) {
        let fullW = max(1, Int(round(screenSize.width * scale)))
        let fullH = max(1, Int(round(screenSize.height * scale)))

        let config = SCStreamConfiguration()
        config.width = fullW
        config.height = fullH
        config.scalesToFit = false
        config.showsCursor = false
        config.captureResolution = .best

        let fullImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

        let imgScaleX = CGFloat(fullImage.width) / max(1, screenSize.width)
        let imgScaleY = CGFloat(fullImage.height) / max(1, screenSize.height)
        let cropX = max(0, min(fullImage.width - 1, Int(round(localTopLeftRect.minX * imgScaleX))))
        let cropY = max(0, min(fullImage.height - 1, Int(round(localTopLeftRect.minY * imgScaleY))))
        let cropW = max(1, min(fullImage.width - cropX, Int(round(localTopLeftRect.width * imgScaleX))))
        let cropH = max(1, min(fullImage.height - cropY, Int(round(localTopLeftRect.height * imgScaleY))))

        let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        guard let cropped = fullImage.cropping(to: cropRect) else {
            throw ScreenCaptureError.captureFailed("Could not crop captured region.")
        }
        let (buf, _) = extractRGBA(from: cropped)
        return (buf, cropped.width, cropped.height)
    }

    nonisolated static func extractRGBA(from image: CGImage) -> ([UInt8], Int) {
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
