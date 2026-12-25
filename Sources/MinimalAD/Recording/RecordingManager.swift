import AppKit
import UserNotifications
import MinimalADCore

/// Runs one screen recording at a time, from choosing the area to the finished MP4 file.
@MainActor
final class RecordingManager {
    private let store: AppStore
    private var areaOverlays: [RecordingAreaOverlayController] = []
    private var recorder: ScreenRecorder?
    private var bar: RecordingBarController?
    private var isBusy: Bool = false
    private var isShowingPermissionAlert: Bool = false
    private var hasPromptedSystemTCC: Bool = false

    var onRequestToggleRecording: (() -> Void)?

    init(store: AppStore) {
        self.store = store
        GlobalHotkeyManager.shared.setHandler(for: .recording) { [weak self] in
            self?.onRequestToggleRecording?()
        }
        registerHotkey(store.config.recordingHotkey)
    }

    @discardableResult
    func registerHotkey(_ hotkey: ScreenshotHotkeyConfig) -> Bool {
        let ok = GlobalHotkeyManager.shared.register(hotkey, for: .recording)
        store.recordingHotkeyRegistered = ok
        return ok
    }

    func pauseHotkey() {
        GlobalHotkeyManager.shared.unregister(.recording)
    }

    func resumeHotkey() {
        _ = registerHotkey(store.config.recordingHotkey)
    }

    /// Starts the recording whose area is chosen, or stops the running one.
    /// Returns `false` if there is neither.
    @discardableResult
    func startOrStop() -> Bool {
        guard let rec = recorder else { return false }
        if rec.isStarted {
            rec.stop()
        } else {
            rec.start()
        }
        return true
    }

    /// Lets the user choose an area and records it once the user starts it.
    /// Returns the URL of the finished video, or `nil` if canceled or failed.
    func record(delayMs: UInt64 = 0) async -> URL? {
        if isBusy {
            if let first = areaOverlays.first {
                first.show(makeKey: true)
            }
            return nil
        }
        isBusy = true
        defer {
            recorder?.stop()
            recorder = nil
            bar?.close()
            bar = nil
            store.isRecording = false
            isBusy = false
        }

        if delayMs > 0 {
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
        }

        guard let choice = await chooseArea() else {
            return nil
        }

        // Let the area overlay disappear and windows below repaint cleanly.
        try? await Task.sleep(nanoseconds: 200_000_000)

        let saveFolderPath = store.config.recordingSaveFolder
        let newPath: @Sendable () -> URL = {
            let dir = SaveFolderResolver.currentURL(configuredPath: saveFolderPath)
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd_HHmmss"
            return dir.appendingPathComponent("MinimalAD_\(fmt.string(from: Date())).mp4")
        }

        let rec = ScreenRecorder(
            areaPixels: choice.areaPixels,
            display: choice.displayInfo,
            initialEffect: store.config.recordingMouseEffect,
            newPath: newPath
        )
        self.recorder = rec

        let controlBar = RecordingBarController(
            areaPixels: choice.areaPixels,
            display: choice.displayInfo,
            recorder: rec,
            store: store
        )
        let prevOnStarted = rec.onStarted
        rec.onStarted = { [weak self] in
            prevOnStarted?()
            self?.store.isRecording = true
        }
        let prevOnStopping = rec.onStopping
        rec.onStopping = { [weak self] in
            prevOnStopping?()
            self?.store.isRecording = false
        }
        self.bar = controlBar
        controlBar.open()

        do {
            try await rec.waitUntilFinished()
        } catch {
            let msg = store.tf("RecordFailedFmt", error.localizedDescription)
            store.statusNotice = .raw(msg)
            postNotification(body: msg)
            return nil
        }

        guard let url = rec.outputURL, FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }

        if rec.isCanceled {
            // Move to Trash instead of permanently deleting: Esc is easy to press by mistake.
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
            store.setStatus(key: "RecordCanceled")
            postNotification(body: store.t("RecordCanceled"))
            return nil
        }

        store.setStatus(key: "RecordSavedFmt", url.lastPathComponent)
        return url
    }

    func finishForTermination() {
        dismissAreaOverlays()
        if let rec = recorder {
            rec.finishBlocking(timeoutSeconds: 10)
        }
        bar?.close()
        bar = nil
        recorder = nil
        store.isRecording = false
    }

    // MARK: - Area Picker

    private func chooseArea() async -> (areaPixels: PixelRect, displayInfo: RecordingDisplayInfo)? {
        do {
            let displays = try await ScreenCaptureService.captureAllDisplays()
            await GlobalHotkeyManager.shared.dismissActiveMenusIfNeeded()
            let mouseLoc = NSEvent.mouseLocation

            return await withCheckedContinuation { continuation in
                var resolved = false
                let finish: ((PixelRect, RecordingDisplayInfo)?) -> Void = { result in
                    guard !resolved else { return }
                    resolved = true
                    self.dismissAreaOverlays()
                    continuation.resume(returning: result)
                }

                var controllers: [RecordingAreaOverlayController] = []
                for captured in displays {
                    guard let info = RecordingDisplayInfo.from(screen: captured.screen) else { continue }
                    let isCursorScreen = captured.screen.frame.contains(mouseLoc) || displays.count == 1
                    let ctrl = RecordingAreaOverlayController(
                        display: captured,
                        displayInfo: info,
                        lang: self.store.config.language,
                        showHint: isCursorScreen
                    )
                    ctrl.onAreaChosen = { areaPx, dispInfo in
                        finish((areaPx, dispInfo))
                    }
                    ctrl.onCancelAll = {
                        finish(nil)
                    }
                    controllers.append(ctrl)
                }

                guard !controllers.isEmpty else {
                    finish(nil)
                    return
                }

                self.areaOverlays = controllers
                NSApp.activate(ignoringOtherApps: true)
                for ctrl in controllers {
                    let isCursorScreen = ctrl.display.screen.frame.contains(mouseLoc)
                    ctrl.show(makeKey: isCursorScreen || controllers.count == 1)
                }
            }
        } catch ScreenCaptureError.permissionDenied {
            await GlobalHotkeyManager.shared.dismissActiveMenusIfNeeded()
            showPermissionAlert()
            return nil
        } catch {
            await GlobalHotkeyManager.shared.dismissActiveMenusIfNeeded()
            let msg = store.tf("RecordFailedFmt", error.localizedDescription)
            store.statusNotice = .raw(msg)
            return nil
        }
    }

    private func dismissAreaOverlays() {
        let overlays = areaOverlays
        areaOverlays.removeAll()
        for overlay in overlays {
            overlay.close()
        }
    }

    private func showPermissionAlert() {
        guard !isShowingPermissionAlert else { return }
        isShowingPermissionAlert = true
        defer { isShowingPermissionAlert = false }

        if !hasPromptedSystemTCC {
            hasPromptedSystemTCC = true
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

    private func postNotification(body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            Task { @MainActor in
                let content = UNMutableNotificationContent()
                content.title = "MinimalAD"
                content.body = body
                let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                try? await UNUserNotificationCenter.current().add(req)
            }
        }
    }
}
