import AppKit
import SwiftUI
import MinimalADCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var store: AppStore!
    private var statusBarController: StatusBarController!
    private var screenshotManager: ScreenshotManager!
    private var recordingManager: RecordingManager!
    private var settingsWindow: NSWindow?
    private var isTerminating: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Start as accessory (menu bar app) unless settings window is opened
        NSApp.setActivationPolicy(.accessory)
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImg = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = iconImg
        } else if let logoURL = Bundle.main.url(forResource: "AppLogo", withExtension: "png"),
                  let logoImg = NSImage(contentsOf: logoURL) {
            NSApp.applicationIconImage = logoImg
        }

        store = AppStore()
        screenshotManager = ScreenshotManager(store: store)
        recordingManager = RecordingManager(store: store)
        statusBarController = StatusBarController(store: store)

        store.onRequestScreenshot = { [weak self] in
            self?.triggerScreenshot(delayMs: 180)
        }
        store.onRequestRecording = { [weak self] in
            self?.toggleRecording(delayMs: 220, fromMainWindow: true)
        }
        store.onRequestToggleFlyout = { [weak self] in
            self?.statusBarController.toggleFlyout()
        }
        store.onRequestOpenSettings = { [weak self] tab in
            self?.openSettingsWindow(tab: tab)
        }
        store.onHotkeyChangeRequested = { [weak self] newHotkey in
            self?.screenshotManager.registerHotkey(newHotkey) ?? false
        }
        store.onRecordingHotkeyChangeRequested = { [weak self] newHotkey in
            self?.recordingManager.registerHotkey(newHotkey) ?? false
        }

        recordingManager.onRequestToggleRecording = { [weak self] in
            self?.toggleRecording(delayMs: 0, fromMainWindow: false)
        }

        statusBarController.onRequestScreenshot = { [weak self] in
            self?.triggerScreenshot(delayMs: 180)
        }
        statusBarController.onRequestRecording = { [weak self] in
            self?.toggleRecording(delayMs: 220, fromMainWindow: false)
        }
        statusBarController.onRequestOpenSettings = { [weak self] tab in
            self?.openSettingsWindow(tab: tab)
        }

        // Open main window on launch unless --minimized is specified
        let minimized = CommandLine.arguments.contains("--minimized")
        if !minimized {
            openSettingsWindow(tab: 0)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running silently in the menu bar after closing settings
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        recordingManager?.finishForTermination()
        store?.monitorService.stop()
    }

    private func triggerScreenshot(delayMs: UInt64) {
        statusBarController.hideFlyout()
        screenshotManager.startCapture(delayMs: delayMs)
    }

    private func toggleRecording(delayMs: UInt64, fromMainWindow: Bool) {
        if recordingManager.startOrStop() {
            return
        }
        statusBarController.hideFlyout()
        let shouldRestoreSettings = fromMainWindow && (settingsWindow?.isVisible == true)
        if shouldRestoreSettings {
            settingsWindow?.orderOut(nil)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let url = await self.recordingManager.record(delayMs: delayMs)
            guard !self.isTerminating else { return }
            if shouldRestoreSettings {
                self.openSettingsWindow(tab: self.store.selectedSettingsTab)
            }
            if let url {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    func openSettingsWindow(tab: Int = 0) {
        store.selectedSettingsTab = tab
        if tab == 4 {
            store.diskUsageModel.cancelIdleRelease()
        }
        NSApp.setActivationPolicy(.regular)

        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = MainSettingsView(
            store: store,
            onPauseHotkey: { [weak self] in
                self?.screenshotManager.pauseHotkeyForRecording()
                self?.recordingManager.pauseHotkey()
            },
            onResumeHotkey: { [weak self] in
                self?.screenshotManager.resumeHotkeyAfterRecording()
                self?.recordingManager.resumeHotkey()
            }
        )

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "MinimalAD"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(rootView: rootView)
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = win
    }

    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === settingsWindow {
            // Tear down the Settings window & release heavy Disk Usage scan trees when returning to menu-bar mode
            win.makeFirstResponder(nil)
            win.delegate = nil
            win.contentView = nil
            settingsWindow = nil
            store.diskUsageModel.releaseMemory()
            NSApp.setActivationPolicy(.accessory)
        }
    }

    static func relaunchApp() {
        let bundlePath = Bundle.main.bundleURL.path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        let escaped = bundlePath.replacingOccurrences(of: "'", with: "'\\''")
        task.arguments = ["-c", "sleep 0.4; open -n '\(escaped)'"]
        try? task.run()
        NSApp.terminate(nil)
    }
}
