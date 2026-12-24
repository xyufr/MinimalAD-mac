import AppKit
import SwiftUI
import CoreGraphics
import MinimalADCore

final class RecordingHudPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Thin red click-through border shown around the recorded region while recording is active.
@MainActor
private final class RecordingFrameOverlay {
    private let panel: RecordingHudPanel
    private let borderView: RecordingFrameBorderView

    var windowNumber: Int { panel.windowNumber }

    init() {
        let p = RecordingHudPanel(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.sharingType = .none
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = RecordingFrameBorderView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        p.contentView = view
        self.panel = p
        self.borderView = view
    }

    func show(areaPixels: PixelRect, display: RecordingDisplayInfo) {
        let s = CGFloat(display.scale)
        let border: CGFloat = 2
        let localPtX = CGFloat(areaPixels.x) / s
        let localPtY = CGFloat(areaPixels.y) / s
        let localPtW = CGFloat(areaPixels.width) / s
        let localPtH = CGFloat(areaPixels.height) / s

        // Convert display-local top-left points to AppKit bottom-left screen coordinates
        let screenFrame = display.screenFrameAppKit
        let appKitX = screenFrame.origin.x + localPtX - border
        let appKitY = screenFrame.maxY - (localPtY + localPtH) - border
        let frame = NSRect(x: appKitX, y: appKitY, width: localPtW + border * 2, height: localPtH + border * 2)

        panel.setFrame(frame, display: true)
        borderView.frame = NSRect(origin: .zero, size: frame.size)
        borderView.needsDisplay = true
        panel.orderFront(nil)
    }

    func hide() {
        panel.orderOut(nil)
    }

    func close() {
        panel.orderOut(nil)
        panel.close()
    }
}

private final class RecordingFrameBorderView: NSView {
    private static let redColor = NSColor(srgbRed: 0xF5 / 255.0, green: 0x22 / 255.0, blue: 0x2D / 255.0, alpha: 1.0)

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        ctx.setStrokeColor(Self.redColor.cgColor)
        ctx.setLineWidth(2)
        ctx.stroke(bounds.insetBy(dx: 1, dy: 1))
    }
}

@MainActor
private final class RecordingBarViewModel: ObservableObject {
    @Published var isStarted: Bool = false
    @Published var isPaused: Bool = false
    @Published var isStopping: Bool = false
    @Published var isCanceled: Bool = false
    @Published var isMuted: Bool = false
    @Published var isSoundAvailable: Bool = true
    @Published var mouseEffect: MouseEffect = .colors
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var language: AppLanguage = .enUS
}

/// Floating control bar for a recording session, coordinating the area editor, red recording frame,
/// global Escape cancellation, live timer, sound mute, and mouse effect toggle.
@MainActor
final class RecordingBarController {
    private let store: AppStore
    private let recorder: ScreenRecorder
    private var areaPixels: PixelRect
    private var display: RecordingDisplayInfo

    private let viewModel = RecordingBarViewModel()
    private let panel: RecordingHudPanel
    private let frameOverlay = RecordingFrameOverlay()
    private var editor: RecordingAreaEditorController?
    private var timer: Timer?
    private var escapeRegistered: Bool = false
    private var closed: Bool = false

    init(
        areaPixels: PixelRect,
        display: RecordingDisplayInfo,
        recorder: ScreenRecorder,
        store: AppStore
    ) {
        self.areaPixels = areaPixels
        self.display = display
        self.recorder = recorder
        self.store = store

        viewModel.mouseEffect = recorder.mouseEffect
        viewModel.language = store.config.language

        let barSize = NSSize(width: 500, height: 48)
        let p = RecordingHudPanel(
            contentRect: NSRect(origin: .zero, size: barSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.sharingType = .none
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.panel = p

        let rootView = RecordingBarView(
            vm: viewModel,
            onStart: { [weak self] in self?.recorder.start() },
            onStop: { [weak self] in self?.recorder.stop() },
            onCancel: { [weak self] in self?.recorder.cancel() },
            onTogglePause: { [weak self] in
                guard let self else { return }
                self.recorder.isPaused.toggle()
                self.refreshState()
            },
            onToggleSound: { [weak self] in
                guard let self else { return }
                self.recorder.isMuted.toggle()
                self.refreshState()
            },
            onCycleMouseEffect: { [weak self] in
                guard let self else { return }
                let next = self.recorder.mouseEffect.next
                self.recorder.mouseEffect = next
                self.store.updateConfig { $0.recordingMouseEffect = next }
                self.refreshState()
            }
        )
        p.contentView = NSHostingView(rootView: rootView)

        let areaEditor = RecordingAreaEditorController(areaPixels: areaPixels, display: display)
        areaEditor.onAreaChanged = { [weak self] newArea in
            guard let self else { return }
            self.areaPixels = newArea
            self.recorder.setArea(newArea, display: self.display)
        }
        areaEditor.onDragEnded = { [weak self] in
            self?.placeBar()
        }
        self.editor = areaEditor

        recorder.onStarted = { [weak self] in
            guard let self else { return }
            self.editor?.close()
            self.editor = nil
            self.frameOverlay.show(areaPixels: self.areaPixels, display: self.display)
            self.updateIgnoredWindows()
            self.refreshState()
        }
        recorder.onStopping = { [weak self] in
            self?.showSaving()
        }
    }

    func open() {
        editor?.show()
        placeBar()
        panel.orderFront(nil)
        updateIgnoredWindows()
        refreshState()

        GlobalHotkeyManager.shared.setHandler(for: .recordingCancelEscape) { [weak self] in
            self?.recorder.cancel()
        }
        updateEscapeHotkey()

        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshState()
                self?.updateIgnoredWindows()
                self?.updateEscapeHotkey()
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        timer?.invalidate()
        timer = nil
        listenForEscape(false)
        GlobalHotkeyManager.shared.setHandler(for: .recordingCancelEscape, handler: nil)
        editor?.close()
        editor = nil
        frameOverlay.close()
        panel.orderOut(nil)
        panel.close()
    }

    private func placeBar() {
        let barW: CGFloat = 500
        let barH: CGFloat = 48
        let s = display.scale
        let gapPx = 12.0 * s
        let (xPx, yPx) = SelectionGeometry.placeToolbar(
            selection: areaPixels,
            width: Double(barW) * s,
            height: Double(barH) * s,
            gap: gapPx,
            monitor: display.pixelBounds
        )
        let localPtX = CGFloat(xPx / s)
        let localPtY = CGFloat(yPx / s)
        let screenFrame = display.screenFrameAppKit
        let appKitX = screenFrame.origin.x + localPtX
        let appKitY = screenFrame.maxY - (localPtY + barH)
        panel.setFrame(NSRect(x: appKitX, y: appKitY, width: barW, height: barH), display: true)
    }

    private func updateIgnoredWindows() {
        var nums: Set<Int> = [panel.windowNumber, frameOverlay.windowNumber]
        if let editorNum = editor?.windowNumber {
            nums.insert(editorNum)
        }
        recorder.setIgnoredWindows(windowNumbers: nums, framesAppKit: [panel.frame])
    }

    private func showSaving() {
        viewModel.isStopping = true
        viewModel.isCanceled = recorder.isCanceled
        listenForEscape(false)
        timer?.invalidate()
        timer = nil
        editor?.close()
        editor = nil
        frameOverlay.hide()
    }

    private func refreshState() {
        viewModel.language = store.config.language
        viewModel.isStarted = recorder.isStarted
        viewModel.isPaused = recorder.isPaused
        viewModel.isCanceled = recorder.isCanceled
        viewModel.isMuted = recorder.isMuted
        viewModel.isSoundAvailable = recorder.isSoundAvailable
        viewModel.mouseEffect = recorder.mouseEffect
        viewModel.elapsedSeconds = recorder.elapsed
    }

    private func updateEscapeHotkey() {
        guard !viewModel.isStopping && !closed else {
            listenForEscape(false)
            return
        }
        // Keep Escape working normally inside MinimalAD's own windows (e.g., screenshot overlay or settings)
        let ownInteractiveWindowActive = NSApp.isActive && NSApp.keyWindow != nil && NSApp.keyWindow !== panel
        listenForEscape(!ownInteractiveWindowActive)
    }

    private func listenForEscape(_ enable: Bool) {
        if enable && !escapeRegistered {
            escapeRegistered = GlobalHotkeyManager.shared.registerEscape(for: .recordingCancelEscape)
        } else if !enable && escapeRegistered {
            GlobalHotkeyManager.shared.unregister(.recordingCancelEscape)
            escapeRegistered = false
        }
    }
}

private struct RecordingBarView: View {
    @ObservedObject var vm: RecordingBarViewModel
    let onStart: () -> Void
    let onStop: () -> Void
    let onCancel: () -> Void
    let onTogglePause: () -> Void
    let onToggleSound: () -> Void
    let onCycleMouseEffect: () -> Void

    private static let bgNavy = Color(red: 0x13 / 255.0, green: 0x20 / 255.0, blue: 0x37 / 255.0)
    private static let redLight = Color(red: 0xF5 / 255.0, green: 0x22 / 255.0, blue: 0x2D / 255.0)
    private static let mutedLight = Color(red: 0xCB / 255.0, green: 0xD9 / 255.0, blue: 0xED / 255.0)
    private static let primaryBlue = Color(red: 0x25 / 255.0, green: 0x63 / 255.0, blue: 0xEB / 255.0)
    private static let secondaryBg = Color(white: 1.0, opacity: 0.13)

    private func t(_ key: String) -> String {
        L10n.text(key, lang: vm.language)
    }

    private var statusText: String {
        if vm.isStopping {
            return t(vm.isCanceled ? "RecordCanceling" : "RecordSaving")
        }
        if !vm.isStarted {
            return t("RecordReady")
        }
        let total = max(0, Int(vm.elapsedSeconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private var mouseTooltip: String {
        switch vm.mouseEffect {
        case .colors: return t("RecordMouseColors")
        case .lens: return t("RecordMouseLens")
        case .none: return t("RecordMouseOff")
        }
    }

    private var soundTooltip: String {
        if !vm.isSoundAvailable { return t("RecordNoSound") }
        return vm.isMuted ? t("RecordSoundOff") : t("RecordSoundOn")
    }

    private var soundOn: Bool {
        vm.isSoundAvailable && !vm.isMuted
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill((vm.isStarted && !vm.isPaused && !vm.isStopping) ? Self.redLight : Self.mutedLight)
                .frame(width: 10, height: 10)

            Text(statusText)
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)

            Spacer(minLength: 8)

            if !vm.isStopping {
                // Mouse effect cycle button
                Button(action: onCycleMouseEffect) {
                    MouseEffectGlyph(effect: vm.mouseEffect)
                        .frame(width: 16, height: 16)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Self.secondaryBg))
                }
                .buttonStyle(.plain)
                .help(mouseTooltip)

                // System sound toggle button
                Button(action: onToggleSound) {
                    Image(systemName: soundOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(vm.isSoundAvailable ? .white : Color(white: 1, opacity: 0.45))
                        .frame(width: 16, height: 16)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Self.secondaryBg))
                }
                .buttonStyle(.plain)
                .disabled(!vm.isSoundAvailable)
                .help(soundTooltip)

                if vm.isStarted {
                    Button(action: onTogglePause) {
                        Text(t(vm.isPaused ? "RecordResume" : "RecordPause"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Self.secondaryBg))
                    }
                    .buttonStyle(.plain)
                }

                Button(action: onCancel) {
                    Text(t("RecordCancel"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Self.secondaryBg))
                }
                .buttonStyle(.plain)
                .help(t(vm.isStarted ? "RecordCancelHint" : "RecordCancelReadyHint"))

                if vm.isStarted {
                    Button(action: onStop) {
                        Text(t("RecordStop"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Self.primaryBlue))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: onStart) {
                        Text(t("RecordStart"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Self.primaryBlue))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(width: 500, height: 48)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Self.bgNavy)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(white: 1, opacity: 0.16), lineWidth: 1))
        )
    }
}

private struct MouseEffectGlyph: View {
    let effect: MouseEffect

    var body: some View {
        switch effect {
        case .colors:
            Image(systemName: "cursorarrow.click.2")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
        case .lens:
            Image(systemName: "plus.magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
        case .none:
            Image(systemName: "cursorarrow.slash")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color(white: 1, opacity: 0.72))
        }
    }
}
