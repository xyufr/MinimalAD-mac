import SwiftUI
import AppKit
import Carbon
import MinimalADCore

struct HotkeyRecorderView: NSViewRepresentable {
    let currentHotkey: ScreenshotHotkeyConfig
    let placeholderText: String
    let onRecordingChanged: (Bool) -> Void
    let onHotkeyCaptured: (ScreenshotHotkeyConfig) -> Void

    func makeNSView(context: Context) -> HotkeyRecorderControl {
        let view = HotkeyRecorderControl()
        view.currentHotkey = currentHotkey
        view.placeholderText = placeholderText
        view.onRecordingChanged = onRecordingChanged
        view.onHotkeyCaptured = onHotkeyCaptured
        return view
    }

    func updateNSView(_ nsView: HotkeyRecorderControl, context: Context) {
        let needsRedraw = nsView.currentHotkey != currentHotkey || nsView.placeholderText != placeholderText
        nsView.currentHotkey = currentHotkey
        nsView.placeholderText = placeholderText
        nsView.onRecordingChanged = onRecordingChanged
        nsView.onHotkeyCaptured = onHotkeyCaptured
        if needsRedraw {
            nsView.needsDisplay = true
        }
    }
}

final class HotkeyRecorderControl: NSView {
    var currentHotkey: ScreenshotHotkeyConfig = .default
    var placeholderText: String = "Press shortcut..."
    var onRecordingChanged: ((Bool) -> Void)?
    var onHotkeyCaptured: ((ScreenshotHotkeyConfig) -> Void)?

    private var isRecording: Bool = false {
        didSet {
            if oldValue != isRecording {
                onRecordingChanged?(isRecording)
                needsDisplay = true
            }
        }
    }

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        isRecording = true
    }

    override func resignFirstResponder() -> Bool {
        isRecording = false
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }

        if event.keyCode == 53 { // Esc cancels recording
            isRecording = false
            window?.makeFirstResponder(nil)
            return
        }

        let mods = Self.carbonModifiers(from: event.modifierFlags)
        let candidate = ScreenshotHotkeyConfig(keyCode: UInt32(event.keyCode), carbonModifiers: mods)
        isRecording = false
        window?.makeFirstResponder(nil)
        onHotkeyCaptured?(candidate)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let path = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)

        ctx.addPath(path)
        ctx.setFillColor(isRecording
            ? NSColor(srgbRed: 0.15, green: 0.45, blue: 0.95, alpha: 0.12).cgColor
            : NSColor.textBackgroundColor.cgColor)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(isRecording
            ? NSColor.controlAccentColor.cgColor
            : NSColor.separatorColor.cgColor)
        ctx.setLineWidth(isRecording ? 2 : 1)
        ctx.strokePath()

        let text = isRecording ? placeholderText : currentHotkey.displayText
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: isRecording ? NSColor.controlAccentColor : NSColor.labelColor
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        str.draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: (bounds.height - sz.height) / 2))
    }

    private static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.command) { mask |= ScreenshotHotkeyConfig.cmdFlag }
        if flags.contains(.shift) { mask |= ScreenshotHotkeyConfig.shiftFlag }
        if flags.contains(.option) { mask |= ScreenshotHotkeyConfig.optionFlag }
        if flags.contains(.control) { mask |= ScreenshotHotkeyConfig.controlFlag }
        return mask
    }
}
