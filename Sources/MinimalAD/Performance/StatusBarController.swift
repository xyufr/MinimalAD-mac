import AppKit
import SwiftUI
import Combine
import MinimalADCore

final class FloatingFlyoutPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PerformanceFlyoutController: NSObject, NSWindowDelegate {
    private let store: AppStore
    private var panel: FloatingFlyoutPanel?
    private var lastClosedAt: Date = .distantPast
    private var globalClickMonitor: Any?

    var onOpenSettings: (() -> Void)?
    var onTakeScreenshot: (() -> Void)?

    init(store: AppStore) {
        self.store = store
        super.init()
    }

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func toggle(relativeTo anchorRect: NSRect?) {
        if !isVisible && Date().timeIntervalSince(lastClosedAt) < 0.2 {
            return
        }
        if isVisible {
            hide()
            return
        }
        show(relativeTo: anchorRect)
    }

    func show(relativeTo anchorRect: NSRect?) {
        let p = ensurePanel()
        let panelSize = NSSize(width: 476, height: 630)
        p.setContentSize(panelSize)

        let screen = screenFor(rect: anchorRect) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let origin: NSPoint
        if let anchor = anchorRect {
            var x = anchor.midX - panelSize.width / 2
            x = min(max(x, visible.minX + 8), max(visible.minX + 8, visible.maxX - panelSize.width - 8))
            var y = anchor.minY - panelSize.height - 6
            if y < visible.minY + 8 {
                y = min(visible.maxY - panelSize.height - 8, anchor.maxY + 6)
            }
            origin = NSPoint(x: x, y: y)
        } else {
            origin = NSPoint(
                x: visible.maxX - panelSize.width - 12,
                y: visible.maxY - panelSize.height - 8
            )
        }

        p.setFrameOrigin(origin)
        store.monitorService.detailPanelOpen = true
        store.syncFlyoutSnapshot()
        p.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        installOutsideClickMonitor()
    }

    func hide() {
        removeOutsideClickMonitor()
        lastClosedAt = Date()
        store.monitorService.detailPanelOpen = false
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> FloatingFlyoutPanel {
        if let existing = panel {
            return existing
        }

        let p = FloatingFlyoutPanel(
            contentRect: NSRect(x: 0, y: 0, width: 476, height: 630),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.delegate = self

        let root = PerformanceFlyoutView(
            store: store,
            telemetry: store.telemetry,
            onOpenSettings: { [weak self] in
                self?.hide()
                self?.onOpenSettings?()
            },
            onTakeScreenshot: { [weak self] in
                self?.hide()
                self?.onTakeScreenshot?()
            },
            onClose: { [weak self] in
                self?.hide()
            }
        )
        p.contentView = NSHostingView(rootView: root)
        panel = p
        return p
    }

    func windowDidResignKey(_ notification: Notification) {
        if !store.flyoutPinned && isVisible {
            hide()
        }
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible, !self.store.flyoutPinned else { return }
                self.hide()
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }

    private func screenFor(rect: NSRect?) -> NSScreen? {
        guard let rect else { return nil }
        let center = NSPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first { $0.frame.contains(center) }
    }
}

/// Borderless floating HUD panel for FloatingDocked placement mode.
final class FloatingStripPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class StatusBarController: NSObject {
    private let store: AppStore
    private let flyout: PerformanceFlyoutController
    private var statusItem: NSStatusItem
    private let menuBarStripView = StatusStripView()
    private var floatingPanel: FloatingStripPanel?
    private let floatingStripView = StatusStripView()
    private var cancellables: Set<AnyCancellable> = []

    var onRequestScreenshot: (() -> Void)?
    var onRequestRecording: (() -> Void)?
    var onRequestOpenSettings: ((Int) -> Void)?

    init(store: AppStore) {
        self.store = store
        self.flyout = PerformanceFlyoutController(store: store)
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        flyout.onOpenSettings = { [weak self] in
            self?.onRequestOpenSettings?(0)
        }
        flyout.onTakeScreenshot = { [weak self] in
            self?.onRequestScreenshot?()
        }

        setupMenuBarView()
        setupFloatingView()
        bindStore()
        applyConfig()
    }

    func toggleFlyout() {
        flyout.toggle(relativeTo: currentAnchorRect())
    }

    func hideFlyout() {
        flyout.hide()
    }

    private func setupMenuBarView() {
        menuBarStripView.isFloatingHUD = false
        menuBarStripView.onLeftClick = { [weak self] in
            self?.toggleFlyout()
        }
        menuBarStripView.onRightClick = { [weak self] event in
            self?.showContextMenu(from: event, view: self?.menuBarStripView)
        }
    }

    private func setupFloatingView() {
        floatingStripView.isFloatingHUD = true
        floatingStripView.onLeftClick = { [weak self] in
            guard let self else { return }
            self.flyout.toggle(relativeTo: self.floatingPanel?.frame)
        }
        floatingStripView.onRightClick = { [weak self] event in
            self?.showContextMenu(from: event, view: self?.floatingStripView)
        }
        floatingStripView.onDragMoved = { [weak self] newOrigin in
            self?.floatingPanel?.setFrameOrigin(newOrigin)
        }
        floatingStripView.onDragEnded = { [weak self] in
            guard let self, let origin = self.floatingPanel?.frame.origin else { return }
            self.store.updateConfig {
                $0.performance.floatingX = Double(origin.x)
                $0.performance.floatingY = Double(origin.y)
            }
        }
    }

    private func bindStore() {
        store.telemetry.$latestSnapshot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snap in
                self?.updateTelemetry(snap)
            }
            .store(in: &cancellables)

        store.$config
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyConfig()
            }
            .store(in: &cancellables)
    }

    private func updateTelemetry(_ snapshot: PerformanceSnapshot?) {
        let cfg = store.config.performance
        let sparks = cfg.displayMode == .graph ? store.monitorService.history.recentSparkline(maxCount: 32) : []

        menuBarStripView.sparklinePoints = sparks
        menuBarStripView.snapshot = snapshot

        floatingStripView.sparklinePoints = sparks
        floatingStripView.snapshot = snapshot
    }

    private func applyConfig() {
        let cfg = store.config.performance
        menuBarStripView.config = cfg
        floatingStripView.config = cfg

        let showStripInMenuBar = cfg.enabled && cfg.placementMode == .menuBar
        let showFloating = cfg.enabled && cfg.placementMode == .floatingDocked

        if showStripInMenuBar {
            let barH = NSStatusBar.system.thickness
            let size = menuBarStripView.preferredSize(height: barH)
            menuBarStripView.frame = NSRect(origin: .zero, size: size)
            statusItem.length = size.width
            if let button = statusItem.button {
                button.image = nil
                button.title = ""
                if menuBarStripView.superview !== button {
                    button.subviews.forEach { $0.removeFromSuperview() }
                    button.addSubview(menuBarStripView)
                }
                button.frame = NSRect(origin: .zero, size: size)
            }
        } else {
            // Compact icon-only status item (still accessible for flyout, screenshot, and settings)
            menuBarStripView.removeFromSuperview()
            statusItem.length = NSStatusItem.squareLength
            if let button = statusItem.button {
                let img = NSImage(systemSymbolName: "gauge.with.dots.needle.33percent", accessibilityDescription: "MinimalAD")
                img?.isTemplate = true
                button.image = img
                button.title = ""
                button.target = self
                button.action = #selector(onStatusIconClicked(_:))
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            }
        }

        if showFloating {
            showFloatingStrip(config: cfg)
        } else {
            floatingPanel?.orderOut(nil)
        }
    }

    private func showFloatingStrip(config: PerformanceMonitorConfig) {
        let size = floatingStripView.preferredSize(height: 30)
        if floatingPanel == nil {
            let panel = FloatingStripPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = floatingStripView
            floatingPanel = panel
        }

        guard let panel = floatingPanel else { return }
        floatingStripView.frame = NSRect(origin: .zero, size: size)
        panel.setContentSize(size)

        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x: CGFloat
        let y: CGFloat
        if let fx = config.floatingX, let fy = config.floatingY {
            x = min(max(CGFloat(fx), visible.minX), max(visible.minX, visible.maxX - size.width))
            y = min(max(CGFloat(fy), visible.minY), max(visible.minY, visible.maxY - size.height))
        } else {
            x = visible.maxX - size.width - 14
            y = visible.maxY - size.height - 10
        }
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.orderFront(nil)
    }

    @objc private func onStatusIconClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            toggleFlyout()
            return
        }
        if event.type == .rightMouseUp || (event.modifierFlags.contains(.control)) {
            showContextMenu(from: event, view: sender)
        } else {
            toggleFlyout()
        }
    }

    private func currentAnchorRect() -> NSRect? {
        if store.config.performance.enabled && store.config.performance.placementMode == .floatingDocked,
           let frame = floatingPanel?.frame {
            return frame
        }
        if let button = statusItem.button, let win = button.window {
            let rectInWin = button.convert(button.bounds, to: nil)
            return win.convertToScreen(rectInWin)
        }
        return nil
    }

    private func showContextMenu(from event: NSEvent, view: NSView?) {
        let menu = NSMenu()
        let cfg = store.config.performance

        let shotItem = NSMenuItem(
            title: "\(store.t("MenuScreenshot"))  (\(store.config.screenshotHotkey.displayText))",
            action: #selector(menuTakeScreenshot),
            keyEquivalent: ""
        )
        shotItem.target = self
        menu.addItem(shotItem)

        let recordTitle = store.isRecording ? store.t("TrayStopRecord") : store.t("TrayRecord")
        let recordItem = NSMenuItem(
            title: "\(recordTitle)  (\(store.config.recordingHotkey.displayText))",
            action: #selector(menuToggleRecording),
            keyEquivalent: ""
        )
        recordItem.target = self
        menu.addItem(recordItem)

        let detailItem = NSMenuItem(title: store.t("MenuOpenDetail"), action: #selector(menuOpenDetail), keyEquivalent: "")
        detailItem.target = self
        menu.addItem(detailItem)

        let mainWindowItem = NSMenuItem(title: store.t("MenuOpenMainWindow"), action: #selector(menuOpenMainWindow), keyEquivalent: "")
        mainWindowItem.target = self
        menu.addItem(mainWindowItem)

        menu.addItem(.separator())

        let modeCompact = NSMenuItem(title: store.t("MenuModeCompact"), action: #selector(menuSetModeCompact), keyEquivalent: "")
        modeCompact.target = self
        modeCompact.state = cfg.displayMode == .compact ? .on : .off
        menu.addItem(modeCompact)

        let modeStandard = NSMenuItem(title: store.t("MenuModeStandard"), action: #selector(menuSetModeStandard), keyEquivalent: "")
        modeStandard.target = self
        modeStandard.state = cfg.displayMode == .standard ? .on : .off
        menu.addItem(modeStandard)

        let modeGraph = NSMenuItem(title: store.t("MenuModeGraph"), action: #selector(menuSetModeGraph), keyEquivalent: "")
        modeGraph.target = self
        modeGraph.state = cfg.displayMode == .graph ? .on : .off
        menu.addItem(modeGraph)

        menu.addItem(.separator())

        let placeBar = NSMenuItem(title: store.t("MenuPlaceMenuBar"), action: #selector(menuPlaceMenuBar), keyEquivalent: "")
        placeBar.target = self
        placeBar.state = cfg.placementMode == .menuBar ? .on : .off
        menu.addItem(placeBar)

        let placeFloat = NSMenuItem(title: store.t("MenuPlaceFloating"), action: #selector(menuPlaceFloating), keyEquivalent: "")
        placeFloat.target = self
        placeFloat.state = cfg.placementMode == .floatingDocked ? .on : .off
        menu.addItem(placeFloat)

        let placeIcon = NSMenuItem(title: store.t("MenuPlaceIconOnly"), action: #selector(menuPlaceIconOnly), keyEquivalent: "")
        placeIcon.target = self
        placeIcon.state = cfg.placementMode == .iconOnly ? .on : .off
        menu.addItem(placeIcon)

        if cfg.placementMode == .floatingDocked {
            let resetPos = NSMenuItem(title: store.t("MenuResetPos"), action: #selector(menuResetFloatingPos), keyEquivalent: "")
            resetPos.target = self
            menu.addItem(resetPos)
        }

        menu.addItem(.separator())

        let actMon = NSMenuItem(title: store.t("MenuActivityMonitor"), action: #selector(menuOpenActivityMonitor), keyEquivalent: "")
        actMon.target = self
        menu.addItem(actMon)

        let settingsItem = NSMenuItem(title: store.t("MenuSettings"), action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: store.t("MenuQuit"), action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        GlobalHotkeyManager.shared.beginTrackingMenu(menu)
        defer { GlobalHotkeyManager.shared.endTrackingMenu(menu) }

        if let view {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    @objc private func menuTakeScreenshot() { onRequestScreenshot?() }
    @objc private func menuToggleRecording() { onRequestRecording?() }
    @objc private func menuOpenDetail() { toggleFlyout() }
    @objc private func menuOpenMainWindow() { onRequestOpenSettings?(store.selectedSettingsTab) }
    @objc private func menuSetModeCompact() { store.updateConfig { $0.performance.displayMode = .compact } }
    @objc private func menuSetModeStandard() { store.updateConfig { $0.performance.displayMode = .standard } }
    @objc private func menuSetModeGraph() { store.updateConfig { $0.performance.displayMode = .graph } }
    @objc private func menuPlaceMenuBar() { store.updateConfig { $0.performance.placementMode = .menuBar } }
    @objc private func menuPlaceFloating() { store.updateConfig { $0.performance.placementMode = .floatingDocked } }
    @objc private func menuPlaceIconOnly() { store.updateConfig { $0.performance.placementMode = .iconOnly } }
    @objc private func menuResetFloatingPos() {
        store.updateConfig {
            $0.performance.floatingX = nil
            $0.performance.floatingY = nil
        }
    }
    @objc private func menuOpenActivityMonitor() { store.openActivityMonitor() }
    @objc private func menuOpenSettings() { onRequestOpenSettings?(0) }
    @objc private func menuQuit() { NSApp.terminate(nil) }
}
