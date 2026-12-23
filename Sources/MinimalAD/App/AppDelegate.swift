import AppKit
import SwiftUI
import MinimalADCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var store: AppStore!
    private var statusBarController: StatusBarController!
    private var screenshotManager: ScreenshotManager!
    private var settingsWindow: NSWindow?
    private var selectedSettingsTab: Int = 0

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
        statusBarController = StatusBarController(store: store)

        store.onRequestScreenshot = { [weak self] in
            self?.triggerScreenshot(delayMs: 180)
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

        statusBarController.onRequestScreenshot = { [weak self] in
            self?.triggerScreenshot(delayMs: 180)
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
        store?.monitorService.stop()
    }

    private func triggerScreenshot(delayMs: UInt64) {
        statusBarController.hideFlyout()
        screenshotManager.startCapture(delayMs: delayMs)
    }

    func openSettingsWindow(tab: Int = 0) {
        selectedSettingsTab = tab
        NSApp.setActivationPolicy(.regular)

        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let tabBinding = Binding<Int>(
            get: { [weak self] in self?.selectedSettingsTab ?? 0 },
            set: { [weak self] in self?.selectedSettingsTab = $0 }
        )

        let rootView = MainSettingsView(
            store: store,
            selectedTab: tabBinding,
            onPauseHotkey: { [weak self] in
                self?.screenshotManager.pauseHotkeyForRecording()
            },
            onResumeHotkey: { [weak self] in
                self?.screenshotManager.resumeHotkeyAfterRecording()
            }
        )

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 640),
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
            // Return to clean menu-bar-only mode when Settings window is closed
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
