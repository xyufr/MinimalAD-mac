import AppKit
import MinimalADCore

/// Owns the global hotkey, active multi-display capture overlays, OCR result windows,
/// scrolling capture sessions, and pinned floating screenshot windows.
@MainActor
final class ScreenshotManager {
    private let store: AppStore
    private var activeOverlays: [ScreenshotOverlayController] = []
    private var pinnedWindows: [PinnedImageWindowController] = []
    private var ocrWindows: [TextResultWindowController] = []
    private var scrollResultWindows: [ScrollResultWindowController] = []
    private var isCapturing: Bool = false
    private var isScrollCapturing: Bool = false
    private var isShowingPermissionAlert: Bool = false
    private var hasPromptedSystemTCC: Bool = false

    init(store: AppStore) {
        self.store = store
        GlobalHotkeyManager.shared.setHandler(for: .screenshot) { [weak self] in
            guard let self else { return }
            self.startCapture(delayMs: 0, selectActiveWindow: self.store.config.screenshotSelectActiveWindow)
        }
        registerHotkey(store.config.screenshotHotkey)
    }

    @discardableResult
    func registerHotkey(_ hotkey: ScreenshotHotkeyConfig) -> Bool {
        let ok = GlobalHotkeyManager.shared.register(hotkey, for: .screenshot)
        store.hotkeyRegistered = ok
        return ok
    }

    func pauseHotkeyForRecording() {
        GlobalHotkeyManager.shared.unregister(.screenshot)
    }

    func resumeHotkeyAfterRecording() {
        _ = registerHotkey(store.config.screenshotHotkey)
    }

    func startCapture(delayMs: UInt64 = 120, selectActiveWindow: Bool = false) {
        guard !isCapturing && !isScrollCapturing && activeOverlays.isEmpty else { return }
        isCapturing = true

        // Query active window before any delay or activation changes focus.
        // Skip auto-selecting a background window when capturing MinimalAD's own open menu.
        let activeWindowBounds = (selectActiveWindow && !GlobalHotkeyManager.shared.isTrackingMenu)
            ? ScreenCaptureService.activeWindowGlobalBounds()
            : nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isCapturing = false }

            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }

            do {
                let displays = try await ScreenCaptureService.captureAllDisplays()
                // Dismiss any open MinimalAD menu AFTER capturing pixels so the menu appears in the screenshot
                // and modal menu tracking exits cleanly before presenting overlays.
                await GlobalHotkeyManager.shared.dismissActiveMenusIfNeeded()
                let mouseLoc = NSEvent.mouseLocation
                var controllers: [ScreenshotOverlayController] = []
                let savedChoices = self.store.config.screenshotToolChoices

                // Pick the single display containing the largest overlap of the active window (if any).
                var suggestedByDisplay: [CGDirectDisplayID: PixelRect] = [:]
                if let winBounds = activeWindowBounds {
                    var bestDisplay: CGDirectDisplayID?
                    var bestRect: PixelRect?
                    var bestArea = 0
                    for d in displays {
                        if let local = ScreenCaptureService.localSelection(fromGlobalRect: winBounds, on: d) {
                            let area = local.width * local.height
                            if area > bestArea {
                                bestArea = area
                                bestDisplay = d.displayID
                                bestRect = local
                            }
                        }
                    }
                    if let id = bestDisplay, let rect = bestRect {
                        suggestedByDisplay[id] = rect
                    }
                }

                let saveDir = SaveFolderResolver.currentURL(configuredPath: self.store.config.screenshotSaveFolder)
                for display in displays {
                    let ctrl = ScreenshotOverlayController(
                        display: display,
                        lang: self.store.config.language,
                        saveDirectoryURL: saveDir,
                        suggestedSelection: suggestedByDisplay[display.displayID],
                        initialChoices: savedChoices,
                        onChoicesChanged: { [weak self] updated in
                            self?.store.updateConfig { $0.screenshotToolChoices = updated }
                        }
                    )
                    ctrl.onSelectionStarted = { [weak self] activeCtrl in
                        guard let self else { return }
                        for other in self.activeOverlays where other !== activeCtrl {
                            other.clearSelection()
                        }
                    }
                    ctrl.onPinRequested = { [weak self] cgImage, screenRect in
                        self?.pinImage(cgImage, at: screenRect)
                    }
                    ctrl.onOcrRequested = { [weak self] cgImage in
                        self?.openOcrResult(for: cgImage)
                    }
                    ctrl.onScrollRequested = { [weak self] targetDisplay, localTopLeftRect in
                        self?.beginScrollCapture(display: targetDisplay, localTopLeftRect: localTopLeftRect)
                    }
                    ctrl.onDismissAll = { [weak self] in
                        self?.dismissAllOverlays()
                    }
                    controllers.append(ctrl)
                }

                self.activeOverlays = controllers
                NSApp.activate(ignoringOtherApps: true)
                for ctrl in controllers {
                    let isCursorScreen = ctrl.display.screen.frame.contains(mouseLoc)
                    ctrl.show(makeKey: isCursorScreen || controllers.count == 1)
                }
            } catch ScreenCaptureError.permissionDenied {
                await GlobalHotkeyManager.shared.dismissActiveMenusIfNeeded()
                self.showPermissionAlert()
            } catch {
                await GlobalHotkeyManager.shared.dismissActiveMenusIfNeeded()
                self.store.statusMessage = error.localizedDescription
            }
        }
    }

    private func dismissAllOverlays() {
        let overlays = activeOverlays
        activeOverlays.removeAll()
        for overlay in overlays {
            overlay.close()
        }
    }

    private func pinImage(_ cgImage: CGImage, at screenRect: NSRect) {
        let controller = PinnedImageWindowController(
            image: cgImage,
            screenRect: screenRect,
            langProvider: { [weak self] in self?.store.config.language ?? .zhCN },
            saveDirectoryProvider: { [weak self] in
                SaveFolderResolver.currentURL(configuredPath: self?.store.config.screenshotSaveFolder)
            }
        )
        pinnedWindows.append(controller)
        controller.onClosed = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.pinnedWindows.removeAll { $0 === controller }
        }
        controller.show()
    }

    private func openOcrResult(for cgImage: CGImage) {
        let controller = TextResultWindowController(image: cgImage, store: store)
        ocrWindows.append(controller)
        controller.onClosed = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.ocrWindows.removeAll { $0 === controller }
        }
        controller.show()
    }

    private func beginScrollCapture(display: CapturedDisplay, localTopLeftRect: CGRect) {
        dismissAllOverlays()
        guard !isScrollCapturing else { return }
        isScrollCapturing = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isScrollCapturing = false }

            let session = ScrollCaptureController(
                display: display,
                localTopLeftRect: localTopLeftRect,
                lang: self.store.config.language
            )
            if let result = await session.run() {
                let win = ScrollResultWindowController(result: result, store: self.store)
                self.scrollResultWindows.append(win)
                win.onClosed = { [weak self, weak win] in
                    guard let self, let win else { return }
                    self.scrollResultWindows.removeAll { $0 === win }
                }
                win.show()
            }
        }
    }

    private func showPermissionAlert() {
        guard !isShowingPermissionAlert else { return }
        isShowingPermissionAlert = true
        defer { isShowingPermissionAlert = false }

        let buildStamp = Self.executableModStamp()
        let defaultsKey = "MinimalAD.LastScreenCapturePromptBuild"
        if !hasPromptedSystemTCC && UserDefaults.standard.string(forKey: defaultsKey) != buildStamp {
            hasPromptedSystemTCC = true
            UserDefaults.standard.set(buildStamp, forKey: defaultsKey)
            _ = ScreenCaptureService.requestPermission()
            return
        }

        let alert = NSAlert()
        alert.messageText = store.t("ShotPermAlertTitle")
        alert.informativeText = store.t("ShotPermAlertMsg")
        alert.alertStyle = .warning
        alert.addButton(withTitle: store.t("ShotPermOpenSettings"))
        alert.addButton(withTitle: store.t("ShotPermRelaunch"))
        alert.addButton(withTitle: store.t("ShotClose"))
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            ScreenCaptureService.openPrivacySettings()
        } else if response == .alertSecondButtonReturn {
            AppDelegate.relaunchApp()
        }
    }

    private static func executableModStamp() -> String {
        guard let url = Bundle.main.executableURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.modificationDate] as? Date else {
            return "unknown"
        }
        return String(Int(date.timeIntervalSince1970))
    }
}
