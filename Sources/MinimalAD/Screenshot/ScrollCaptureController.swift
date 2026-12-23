import AppKit
import CoreGraphics
import ApplicationServices
import ScreenCaptureKit
import MinimalADCore

struct ScrollCaptureResult {
    let stitcher: ScrollStitcher
    let noteKey: String?
}

enum ScrollPictureHelper {
    static let maxImagePixels: Int64 = 50_000_000
    static let previewSliceRows = 800

    static func isPdfOnly(_ stitcher: ScrollStitcher) -> Bool {
        Int64(stitcher.width) * Int64(stitcher.height) > maxImagePixels
    }

    static func makeCGImage(from stitcher: ScrollStitcher, firstRow: Int = 0, rows: Int? = nil) -> CGImage? {
        let count = rows ?? (stitcher.height - firstRow)
        guard count > 0, stitcher.width > 0 else { return nil }
        let stride = stitcher.width * 4
        var buffer = [UInt8](repeating: 0, count: count * stride)
        stitcher.copyRows(firstRow: firstRow, rows: count, into: &buffer)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(buffer) as CFData) else { return nil }
        return CGImage(
            width: stitcher.width,
            height: count,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    static func writePdf(_ stitcher: ScrollStitcher, to url: URL) throws {
        var rgbaRow = [UInt8](repeating: 0, count: stitcher.width * 4)
        try PdfImageWriter.write(to: url, width: stitcher.width, height: stitcher.height) { y, rgbRow in
            stitcher.copyRows(firstRow: y, rows: 1, into: &rgbaRow)
            var src = 0
            var dst = 0
            while dst + 2 < rgbRow.count {
                rgbRow[dst] = rgbaRow[src]
                rgbRow[dst + 1] = rgbaRow[src + 1]
                rgbRow[dst + 2] = rgbaRow[src + 2]
                src += 4
                dst += 3
            }
        }
    }
}

/// Non-activating borderless floating panel for scroll capture overlays.
private final class ScrollHudPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class ScrollCaptureController {
    private static let maxPixels: Int64 = 500_000_000
    private static let minAreaHeight: CGFloat = 40

    private let display: CapturedDisplay
    private let lang: AppLanguage
    private var area: CGRect // top-left points relative to display.screen

    private let framePanel: ScrollHudPanel
    private let gripPanel: ScrollHudPanel
    private let barPanel: ScrollHudPanel

    private let statusLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let doneButton = NSButton()
    private let continueButton = NSButton()
    private let enableAutoButton = NSButton()

    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var captureFilter: SCContentFilter?

    private var activeLocalPointer: CGPoint?
    private var notchHeightPx: Double = 0
    private var isAdjusting = false
    private var stopRequested = false
    private var finishRequested = false
    private var continueRequested = false
    private var isDraggingGrip = false
    private var pendingResize = false

    static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    init(display: CapturedDisplay, localTopLeftRect: CGRect, lang: AppLanguage) {
        self.display = display
        self.area = localTopLeftRect
        self.lang = lang

        self.framePanel = Self.makeHudPanel(ignoresMouse: true)
        self.gripPanel = Self.makeHudPanel(ignoresMouse: false)
        self.barPanel = Self.makeHudPanel(ignoresMouse: false)

        setupFrameView()
        setupGripView()
        setupBarView()
    }

    func run() async -> ScrollCaptureResult? {
        placeWindows()
        framePanel.orderFront(nil)
        barPanel.orderFront(nil)
        installEscMonitor()

        defer {
            removeEscMonitor()
            gripPanel.close()
            framePanel.close()
            barPanel.close()
        }

        // Wait briefly for the previous screenshot overlay to disappear cleanly
        try? await Task.sleep(nanoseconds: 140_000_000)

        do {
            captureFilter = try await ScreenCaptureService.makeSelfExcludedFilter(for: display.displayID)
        } catch {
            return nil
        }

        guard let first = await captureCurrentFrame() else {
            return nil
        }

        let stitcher = ScrollStitcher(width: first.width, height: first.height, first: first.pixels)

        // Check Accessibility permission for synthetic scroll events
        let hasAx = Self.hasAccessibilityPermission()
        if !hasAx {
            // Prompt once per install so user knows why auto-scroll needs Accessibility,
            // while immediately allowing manual trackpad/wheel scrolling inside the blue frame.
            let promptKey = "MinimalAD.PromptedAccessibilityForScroll"
            if !UserDefaults.standard.bool(forKey: promptKey) {
                UserDefaults.standard.set(true, forKey: promptKey)
                Self.requestAccessibilityPermission()
            }
        }

        var note: String? = nil
        if hasAx {
            repeat {
                continueRequested = false
                stopRequested = finishRequested
                setAdjusting(false)
                note = await autoScrollToEnd(stitcher: stitcher)
                if !finishRequested {
                    setAdjusting(true)
                    note = await manualAdjustLoop(stitcher: stitcher, initialNote: note, manualOnly: false)
                }
            } while continueRequested && !finishRequested
        } else {
            setAdjusting(true)
            note = await manualAdjustLoop(stitcher: stitcher, initialNote: nil, manualOnly: true)
        }

        return ScrollCaptureResult(stitcher: stitcher, noteKey: note)
    }

    // MARK: - Auto Scroll (with Accessibility Permission)

    private var candidateLocalPointers: [CGPoint] {
        let margin = min(24.0, area.width / 4.0)
        let midY = area.midY
        return [
            CGPoint(x: area.midX, y: midY),
            CGPoint(x: area.minX + margin, y: midY),
            CGPoint(x: area.maxX - margin, y: midY)
        ]
    }

    private func warpCursor(to localPt: CGPoint) {
        let cgPt = toCGGlobalPoint(localPt)
        CGAssociateMouseAndMouseCursorPosition(1)
        CGWarpMouseCursorPosition(cgPt)
    }

    private func findScrollablePointer(stitcher: ScrollStitcher) async -> Bool {
        for candidate in candidateLocalPointers {
            if stopRequested || finishRequested { return false }
            warpCursor(to: candidate)
            try? await Task.sleep(nanoseconds: 60_000_000)

            postLineScroll(lines: -4, at: candidate)
            guard let frame = await captureSettledFrame() else { continue }
            guard frame.width == stitcher.width && frame.height == stitcher.frameHeight else { continue }

            let step = await Task.detached(priority: .userInitiated) {
                stitcher.add(frame.pixels, expectedShift: 0, maxStillPart: 0.85)
            }.value

            if step == .added {
                activeLocalPointer = candidate
                notchHeightPx = Double(stitcher.lastShift) / 4.0
                return true
            }
        }
        return false
    }

    private func autoScrollToEnd(stitcher: ScrollStitcher) async -> String? {
        // Move cursor out of the toolbar and into the capture region immediately!
        let initialPt = activeLocalPointer ?? candidateLocalPointers[0]
        warpCursor(to: initialPt)
        try? await Task.sleep(nanoseconds: 80_000_000)

        showStatus("ShotScrollRunning", hintKey: "ShotScrollRunningHint", stitcher: stitcher)

        if activeLocalPointer == nil {
            let found = await findScrollablePointer(stitcher: stitcher)
            if !found {
                return stopRequested ? nil : "ShotScrollNotMoved"
            }
        }

        var unchangedCount = 0
        var lost = false

        while !stopRequested && !finishRequested {
            if isFull(stitcher) {
                return "ShotScrollLimit"
            }

            if !isCursorInsideArea() {
                showStatus("ShotScrollRunning", hintKey: "ShotScrollPaused", stitcher: stitcher)
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }

            let hint = ScrollPictureHelper.isPdfOnly(stitcher) ? "ShotScrollPdfHint" : "ShotScrollRunningHint"
            showStatus("ShotScrollRunning", hintKey: hint, stitcher: stitcher)

            // Target ~45% of area height per step so there is generous ~55% overlap for stitching
            let targetPx = Double(stitcher.frameHeight) * 0.45
            let lines: Int
            if notchHeightPx > 2.0 {
                lines = min(max(Int((targetPx / notchHeightPx).rounded()), 2), 16)
            } else {
                lines = 6
            }
            let expectedShift = Int(Double(lines) * notchHeightPx)
            let pt = activeLocalPointer ?? candidateLocalPointers[0]

            postLineScroll(lines: -lines, at: pt)

            guard let frame = await captureSettledFrame() else { break }
            guard frame.width == stitcher.width && frame.height == stitcher.frameHeight else { break }

            let step = await Task.detached(priority: .userInitiated) {
                stitcher.add(frame.pixels, expectedShift: expectedShift, maxStillPart: 0.85)
            }.value

            switch step {
            case .added:
                unchangedCount = 0
                lost = false
                if lines > 0 {
                    notchHeightPx = max(notchHeightPx, Double(stitcher.lastShift) / Double(lines))
                }
            case .noOverlap:
                // Went too far: scroll slightly back up and retry once
                lost = true
                postLineScroll(lines: max(1, lines / 2), at: pt)
                if let retryFrame = await captureSettledFrame(),
                   retryFrame.width == stitcher.width && retryFrame.height == stitcher.frameHeight {
                    let retryStep = await Task.detached(priority: .userInitiated) {
                        stitcher.add(retryFrame.pixels, expectedShift: 0, maxStillPart: 0.85)
                    }.value
                    if retryStep == .added {
                        unchangedCount = 0
                        lost = false
                        continue
                    }
                }
                return "ShotScrollLost"
            case .partial, .unchanged:
                unchangedCount += 1
                if unchangedCount >= 2 {
                    return lost ? "ShotScrollLost" : nil
                }
            }
        }
        return nil
    }

    // MARK: - Live Manual Scroll + Bottom-Edge Resize Loop

    private func manualAdjustLoop(
        stitcher: ScrollStitcher,
        initialNote: String?,
        manualOnly: Bool
    ) async -> String? {
        var note = initialNote
        let statusKey: String
        switch note {
        case "ShotScrollLimit": statusKey = "ShotScrollFull"
        case "ShotScrollLost": statusKey = "ShotScrollBroken"
        case "ShotScrollNotMoved": statusKey = "ShotScrollStill"
        default: statusKey = manualOnly ? "ShotScrollRunning" : (stopRequested ? "ShotScrollStopped" : "ShotScrollAtEnd")
        }
        let defaultHint = manualOnly ? "ShotScrollNeedAxHint" : "ShotScrollAdjustHint"
        showStatus(statusKey, hintKey: defaultHint, stitcher: stitcher)

        var aligned = (note != "ShotScrollLost")
        var lastPixels: [UInt8] = []

        while !finishRequested && !continueRequested {
            try? await Task.sleep(nanoseconds: 80_000_000)

            // If user just granted Accessibility permission while panel is open, show Continue button
            if manualOnly && Self.hasAccessibilityPermission() {
                enableAutoButton.isHidden = true
                continueButton.isHidden = false
            }

            if isDraggingGrip {
                let estH = stitcher.height + Int(round(area.height * display.scale)) - stitcher.frameHeight
                showStatus("ShotScrollStopped", hintKey: defaultHint, width: stitcher.width, height: max(1, estH))
                continue
            }

            if pendingResize {
                pendingResize = false
                if aligned, let resized = await captureCurrentFrame(), resized.width == stitcher.width {
                    stitcher.resize(resized.pixels, height: resized.height)
                    note = nil
                }
                showStatus("ShotScrollStopped", hintKey: aligned ? defaultHint : "ShotScrollBackHint", stitcher: stitcher)
                lastPixels = []
                continue
            }

            guard let frame = await captureCurrentFrame() else { continue }
            guard frame.width == stitcher.width && frame.height == stitcher.frameHeight else { continue }
            if frame.pixels == lastPixels { continue }
            lastPixels = frame.pixels

            if isFull(stitcher) {
                note = "ShotScrollLimit"
                showStatus("ShotScrollFull", hintKey: defaultHint, stitcher: stitcher)
                continue
            }

            let step = await Task.detached(priority: .userInitiated) {
                stitcher.add(frame.pixels, expectedShift: 0, maxStillPart: 0.85)
            }.value

            aligned = (step != .noOverlap)
            switch step {
            case .added:
                note = nil
                let hint = ScrollPictureHelper.isPdfOnly(stitcher) ? "ShotScrollPdfHint" : defaultHint
                showStatus("ShotScrollStopped", hintKey: hint, stitcher: stitcher)
            case .noOverlap:
                showStatus("ShotScrollStopped", hintKey: "ShotScrollBackHint", stitcher: stitcher)
            case .partial:
                showStatus("ShotScrollStopped", hintKey: "ShotScrollInnerHint", stitcher: stitcher)
            case .unchanged:
                break
            }
        }

        return note
    }

    // MARK: - Capture & Scroll Event Helpers

    private func captureCurrentFrame() async -> (pixels: [UInt8], width: Int, height: Int)? {
        guard let filter = captureFilter else { return nil }
        do {
            let res = try await ScreenCaptureService.captureRegion(
                filter: filter,
                screenSize: display.screen.frame.size,
                localTopLeftRect: area,
                scale: display.scale
            )
            return (res.pixels, res.pixelWidth, res.pixelHeight)
        } catch {
            return nil
        }
    }

    private func captureSettledFrame() async -> (pixels: [UInt8], width: Int, height: Int)? {
        try? await Task.sleep(nanoseconds: 140_000_000)
        guard var prev = await captureCurrentFrame() else { return nil }
        var same = 0
        for _ in 0..<10 where !stopRequested && !finishRequested {
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard let cur = await captureCurrentFrame() else { break }
            if cur.pixels == prev.pixels {
                same += 1
                if same >= 2 { break }
            } else {
                same = 0
            }
            prev = cur
        }
        return prev
    }

    /// Sends universal macOS line-based scroll wheel ticks routed directly to `localPt`.
    private func postLineScroll(lines: Int, at localPt: CGPoint) {
        let cgPt = toCGGlobalPoint(localPt)
        let dir: Int32 = lines < 0 ? -1 : 1
        let count = abs(lines)
        for _ in 0..<count {
            if let wheel = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .line,
                wheelCount: 1,
                wheel1: dir,
                wheel2: 0,
                wheel3: 0
            ) {
                wheel.location = cgPt
                wheel.post(tap: .cghidEventTap)
            }
            usleep(16_000) // 16ms smooth pacing so apps don't coalesce or drop scroll ticks
        }
    }

    private func toCGGlobalPoint(_ localTopLeft: CGPoint) -> CGPoint {
        let dispBounds = CGDisplayBounds(display.displayID)
        return CGPoint(
            x: dispBounds.origin.x + localTopLeft.x,
            y: dispBounds.origin.y + localTopLeft.y
        )
    }

    private func isCursorInsideArea() -> Bool {
        let loc = NSEvent.mouseLocation
        let screenFrame = display.screen.frame
        let cocoaArea = NSRect(
            x: screenFrame.minX + area.minX,
            y: screenFrame.maxY - area.maxY,
            width: area.width,
            height: area.height
        )
        return cocoaArea.contains(loc) && !barPanel.frame.contains(loc)
    }

    private func isFull(_ stitcher: ScrollStitcher) -> Bool {
        Int64(stitcher.width) * Int64(stitcher.height) >= Self.maxPixels
    }

    // MARK: - HUD Setup & Layout

    private static func makeHudPanel(ignoresMouse: Bool) -> ScrollHudPanel {
        let p = ScrollHudPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .screenSaver
        p.sharingType = .none
        p.ignoresMouseEvents = ignoresMouse
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return p
    }

    private func setupFrameView() {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.borderColor = NSColor(srgbRed: 0x32/255, green: 0x85/255, blue: 1.0, alpha: 1).cgColor
        view.layer?.borderWidth = 2
        framePanel.contentView = view
    }

    private func setupGripView() {
        let grip = ScrollGripView()
        grip.onDragDeltaY = { [weak self] deltaScreenY in
            guard let self else { return }
            self.isDraggingGrip = true
            let maxH = max(Self.minAreaHeight, self.display.screen.frame.height - self.area.minY)
            self.area.size.height = min(max(self.area.height - deltaScreenY, Self.minAreaHeight), maxH)
            self.placeWindows()
        }
        grip.onDragEnded = { [weak self] in
            guard let self else { return }
            self.isDraggingGrip = false
            self.pendingResize = true
        }
        gripPanel.contentView = grip
    }

    private func setupBarView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 0x13/255, green: 0x20/255, blue: 0x37/255, alpha: 0.96).cgColor
        root.layer?.cornerRadius = 10
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor(srgbRed: 0x47/255, green: 0x62/255, blue: 0x8C/255, alpha: 0.8).cgColor

        statusLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        statusLabel.textColor = .white
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        hintLabel.font = NSFont.systemFont(ofSize: 11.5)
        hintLabel.textColor = NSColor(srgbRed: 0xCB/255, green: 0xD9/255, blue: 0xED/255, alpha: 1)
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [statusLabel, hintLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.fittingSizeCompression, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.fittingSizeCompression, for: .horizontal)

        enableAutoButton.bezelStyle = .rounded
        enableAutoButton.title = L10n.text("ShotScrollEnableAuto", lang: lang)
        enableAutoButton.target = self
        enableAutoButton.action = #selector(onEnableAutoClicked)
        enableAutoButton.isHidden = Self.hasAccessibilityPermission()
        enableAutoButton.setContentHuggingPriority(.required, for: .horizontal)
        enableAutoButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        continueButton.bezelStyle = .rounded
        continueButton.title = L10n.text("ShotScrollContinue", lang: lang)
        continueButton.target = self
        continueButton.action = #selector(onContinueClicked)
        continueButton.isHidden = true
        continueButton.setContentHuggingPriority(.required, for: .horizontal)
        continueButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\u{1b}"
        doneButton.title = L10n.text("ShotScrollStop", lang: lang)
        doneButton.target = self
        doneButton.action = #selector(onDoneClicked)
        doneButton.setContentHuggingPriority(.required, for: .horizontal)
        doneButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [textStack, spacer, enableAutoButton, continueButton, doneButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            row.topAnchor.constraint(equalTo: root.topAnchor),
            row.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        barPanel.contentView = root
    }

    private func setAdjusting(_ adjusting: Bool) {
        isAdjusting = adjusting
        doneButton.title = L10n.text(adjusting ? "ShotScrollDone" : "ShotScrollStop", lang: lang)
        let hasAx = Self.hasAccessibilityPermission()
        enableAutoButton.isHidden = hasAx
        continueButton.isHidden = !(adjusting && hasAx)
        if adjusting {
            placeWindows()
            gripPanel.orderFront(nil)
        } else {
            gripPanel.orderOut(nil)
        }
    }

    private func placeWindows() {
        let sf = display.screen.frame
        let border: CGFloat = 2

        let frameTopLeft = CGRect(
            x: area.minX - border,
            y: area.minY - border,
            width: area.width + border * 2,
            height: area.height + border * 2
        )
        framePanel.setFrame(toCocoaRect(frameTopLeft, screenFrame: sf), display: true)

        let gripW: CGFloat = 64
        let gripH: CGFloat = 20
        let gripTopLeft = CGRect(
            x: area.midX - gripW / 2,
            y: min(area.maxY - gripH / 2, sf.height - gripH),
            width: gripW,
            height: gripH
        )
        gripPanel.setFrame(toCocoaRect(gripTopLeft, screenFrame: sf), display: true)

        let barW: CGFloat = 600
        let barH: CGFloat = 56
        let sel = PixelRect(x: Int(area.minX), y: Int(area.minY), width: Int(area.width), height: Int(area.height))
        let mon = PixelRect(x: 0, y: 0, width: Int(sf.width), height: Int(sf.height))
        let barPos = SelectionGeometry.placeToolbar(selection: sel, width: barW, height: barH, gap: 18, monitor: mon)
        let barTopLeft = CGRect(x: barPos.x, y: barPos.y, width: barW, height: barH)
        barPanel.setFrame(toCocoaRect(barTopLeft, screenFrame: sf), display: true)
    }

    private func toCocoaRect(_ topLeft: CGRect, screenFrame: NSRect) -> NSRect {
        NSRect(
            x: screenFrame.minX + topLeft.minX,
            y: screenFrame.maxY - topLeft.maxY,
            width: topLeft.width,
            height: topLeft.height
        )
    }

    private func showStatus(_ statusKey: String, hintKey: String, stitcher: ScrollStitcher) {
        showStatus(statusKey, hintKey: hintKey, width: stitcher.width, height: stitcher.height)
    }

    private func showStatus(_ statusKey: String, hintKey: String, width: Int, height: Int) {
        statusLabel.stringValue = "\(L10n.text(statusKey, lang: lang))  ·  \(width) × \(height)"
        hintLabel.stringValue = L10n.text(hintKey, lang: lang)
    }

    private func stopOrFinish() {
        stopRequested = true
        if isAdjusting {
            finishRequested = true
        }
    }

    @objc private func onDoneClicked() {
        stopOrFinish()
    }

    @objc private func onContinueClicked() {
        continueRequested = true
    }

    @objc private func onEnableAutoClicked() {
        Self.requestAccessibilityPermission()
        Self.openAccessibilitySettings()
    }

    private func installEscMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in self?.stopOrFinish() }
                return nil
            }
            return event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in self?.stopOrFinish() }
            }
        }
    }

    private func removeEscMonitor() {
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
    }
}

private final class ScrollGripView: NSView {
    var onDragDeltaY: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?
    private var lastMouseY: CGFloat?

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeUpDown)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let path = CGPath(roundedRect: bounds, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(srgbRed: 0x32/255, green: 0x85/255, blue: 1.0, alpha: 1).cgColor)
        ctx.fillPath()

        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.6)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let cx = bounds.midX
        let cy = bounds.midY
        ctx.move(to: CGPoint(x: cx - 4, y: cy + 2))
        ctx.addLine(to: CGPoint(x: cx, y: cy + 5.5))
        ctx.addLine(to: CGPoint(x: cx + 4, y: cy + 2))
        ctx.move(to: CGPoint(x: cx - 4, y: cy - 2))
        ctx.addLine(to: CGPoint(x: cx, y: cy - 5.5))
        ctx.addLine(to: CGPoint(x: cx + 4, y: cy - 2))
        ctx.strokePath()
    }

    override func mouseDown(with event: NSEvent) {
        lastMouseY = NSEvent.mouseLocation.y
    }

    override func mouseDragged(with event: NSEvent) {
        let cur = NSEvent.mouseLocation.y
        if let last = lastMouseY {
            onDragDeltaY?(cur - last)
        }
        lastMouseY = cur
    }

    override func mouseUp(with event: NSEvent) {
        lastMouseY = nil
        onDragEnded?()
    }
}
