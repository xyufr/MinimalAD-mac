import Foundation
import AppKit
import CoreGraphics

/// Captures global and local mouse clicks and current cursor/button state for recording pointer effects.
/// Filters out clicks that land on ignored windows (such as the RecordingBar).
final class MouseClickMonitor: @unchecked Sendable {
    struct ClickEvent: Sendable {
        let cgX: Double
        let cgY: Double
        let isRight: Bool
    }

    private let lock = NSLock()
    private var pendingClicks: [ClickEvent] = []
    private var ignoredWindowNumbers: Set<Int> = []
    private var ignoredFramesAppKit: [NSRect] = []
    private nonisolated(unsafe) var globalMonitor: Any?
    private nonisolated(unsafe) var localMonitor: Any?

    @MainActor
    func start() {
        stop()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleEvent(event) }
            } else {
                Task { @MainActor [weak self] in self?.handleEvent(event) }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleEvent(event) }
            } else {
                Task { @MainActor [weak self] in self?.handleEvent(event) }
            }
            return event
        }
    }

    @MainActor
    func stop() {
        if let gm = globalMonitor {
            NSEvent.removeMonitor(gm)
            globalMonitor = nil
        }
        if let lm = localMonitor {
            NSEvent.removeMonitor(lm)
            localMonitor = nil
        }
        lock.lock()
        pendingClicks.removeAll()
        lock.unlock()
    }

    func setIgnoredWindows(windowNumbers: Set<Int>, framesAppKit: [NSRect]) {
        lock.lock()
        ignoredWindowNumbers = windowNumbers
        ignoredFramesAppKit = framesAppKit
        lock.unlock()
    }

    func drainClicks() -> [ClickEvent] {
        lock.lock()
        let out = pendingClicks
        pendingClicks.removeAll(keepingCapacity: true)
        lock.unlock()
        return out
    }

    /// Current cursor location in CG global top-left points, and held button state.
    func currentPointerState() -> (cgPoint: CGPoint?, leftHeld: Bool, rightHeld: Bool) {
        let loc = CGEvent(source: nil)?.location
        let buttons = NSEvent.pressedMouseButtons
        let leftHeld = (buttons & 1) != 0
        let rightHeld = (buttons & 2) != 0
        return (loc, leftHeld, rightHeld)
    }

    @MainActor
    private func handleEvent(_ event: NSEvent) {
        let mouseAppKit = NSEvent.mouseLocation
        lock.lock()
        let ignoredNums = ignoredWindowNumbers
        let ignoredRects = ignoredFramesAppKit
        lock.unlock()

        if let winNum = event.window?.windowNumber, ignoredNums.contains(winNum) {
            return
        }
        for rect in ignoredRects where rect.contains(mouseAppKit) {
            return
        }

        let cgPoint: CGPoint
        if let evLoc = CGEvent(source: nil)?.location {
            cgPoint = evLoc
        } else {
            let primaryH = NSScreen.screens.first?.frame.height ?? 0
            cgPoint = CGPoint(x: mouseAppKit.x, y: primaryH - mouseAppKit.y)
        }

        let isRight = (event.type == .rightMouseDown)
        lock.lock()
        pendingClicks.append(ClickEvent(cgX: Double(cgPoint.x), cgY: Double(cgPoint.y), isRight: isRight))
        lock.unlock()
    }
}
