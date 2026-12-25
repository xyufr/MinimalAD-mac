import Foundation
import AppKit
import Combine
import ServiceManagement
import UserNotifications
import MinimalADCore

@MainActor
public final class TelemetryStore: ObservableObject {
    @Published public var latestSnapshot: PerformanceSnapshot?
    @Published public var flyoutSnapshot: PerformanceSnapshot?
}

@MainActor
public final class AppStore: ObservableObject {
    public enum LocalizedNotice: Equatable, Sendable {
        case none
        case key(String, [String])
        case raw(String)
    }

    public let configStore: ConfigStore
    public let monitorService: PerformanceMonitorService
    public let telemetry = TelemetryStore()
    public let startupModel = StartupViewModel()
    public let cleanupModel = CleanupViewModel()
    public let diskUsageModel = DiskUsageViewModel()

    @Published public var config: AppConfig
    @Published public var selectedSettingsTab: Int = 0
    @Published public var hotkeyRegistered: Bool = false
    @Published public var recordingHotkeyRegistered: Bool = false
    @Published public var isRecording: Bool = false
    @Published public var statusMessage: String = ""
    @Published public var statusNotice: LocalizedNotice = .none
    @Published public var spikeIncidents: [CpuSpikeIncident] = []
    @Published public var isCheckingUpdate: Bool = false
    @Published public var availableRelease: AppRelease?
    @Published public var updateStatusNotice: LocalizedNotice = .none
    @Published public var flyoutPinned: Bool = false

    public var latestSnapshot: PerformanceSnapshot? {
        telemetry.latestSnapshot
    }

    public func syncFlyoutSnapshot() {
        telemetry.flyoutSnapshot = telemetry.latestSnapshot ?? monitorService.latestSnapshot
    }

    public var onRequestScreenshot: (() -> Void)?
    public var onRequestRecording: (() -> Void)?
    public var onRequestToggleFlyout: (() -> Void)?
    public var onRequestOpenSettings: ((Int) -> Void)?
    public var onConfigDidChange: ((AppConfig) -> Void)?
    public var onHotkeyChangeRequested: ((ScreenshotHotkeyConfig) -> Bool)?
    public var onRecordingHotkeyChangeRequested: ((ScreenshotHotkeyConfig) -> Bool)?

    public init() {
        let store = ConfigStore()
        var loaded = store.load()
        loaded.normalize()

        self.configStore = store
        self.config = loaded
        self.monitorService = PerformanceMonitorService(
            initialConfig: loaded.performance,
            spikeLogURL: store.spikeLogURL
        )
        self.spikeIncidents = monitorService.spikeTracker.recentIncidents(limit: 30)

        monitorService.onSnapshotUpdated = { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.telemetry.latestSnapshot = snap
                if self.monitorService.detailPanelOpen {
                    self.telemetry.flyoutSnapshot = snap
                }
            }
        }

        monitorService.onCpuAlertRaised = { [weak self] incident in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.spikeIncidents = self.monitorService.spikeTracker.recentIncidents(limit: 30)
                self.postCpuAlertNotification(incident)
            }
        }

        setupPowerObservers()

        if loaded.performance.enabled {
            monitorService.start()
        }

        if loaded.autoCheckUpdates {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await self?.checkForUpdates(silent: true)
            }
        }
    }

    public var palette: ThemePalette {
        ThemePalette.palette(for: config.theme)
    }

    public var flyoutPalette: ThemePalette {
        switch config.performance.themeMode {
        case .light: return .light
        case .dark: return .dark
        case .auto: return palette
        }
    }

    public func t(_ key: String) -> String {
        L10n.text(key, lang: config.language)
    }

    public func tf(_ key: String, _ args: CVarArg...) -> String {
        let template = L10n.text(key, lang: config.language)
        return String(format: template, arguments: args)
    }

    public func setStatus(key: String, _ args: String...) {
        statusNotice = .key(key, args)
        statusMessage = ""
    }

    public func setUpdateStatus(key: String, _ args: String...) {
        updateStatusNotice = .key(key, args)
    }

    public var resolvedStatusMessage: String {
        switch statusNotice {
        case .key(let key, let args):
            return formatNotice(key: key, args: args)
        case .raw(let text):
            return text
        case .none:
            return statusMessage
        }
    }

    public var resolvedUpdateStatusMessage: String {
        switch updateStatusNotice {
        case .key(let key, let args):
            return formatNotice(key: key, args: args)
        case .raw(let text):
            return text
        case .none:
            return ""
        }
    }

    private func formatNotice(key: String, args: [String]) -> String {
        let template = L10n.text(key, lang: config.language)
        guard !args.isEmpty else { return template }
        let cArgs: [CVarArg] = args.map { $0 as NSString }
        return String(format: template, arguments: cArgs)
    }

    public func updateConfig(_ mutate: (inout AppConfig) -> Void) {
        var next = config
        mutate(&next)
        next.normalize()

        let wasEnabled = config.performance.enabled
        let oldLogin = config.performance.launchAtLogin
        let oldLang = config.language

        config = next
        if next.language != oldLang {
            statusMessage = ""
        }
        configStore.save(next)
        monitorService.updateConfig(next.performance)

        if next.performance.enabled && !wasEnabled {
            monitorService.start()
        } else if !next.performance.enabled && wasEnabled {
            monitorService.stop()
        }

        if next.performance.launchAtLogin != oldLogin {
            applyLaunchAtLogin(next.performance.launchAtLogin)
        }

        onConfigDidChange?(next)
    }

    public func applyHotkey(_ newHotkey: ScreenshotHotkeyConfig) -> Bool {
        guard newHotkey.isAllowed, newHotkey != config.recordingHotkey else { return false }
        if let handler = onHotkeyChangeRequested {
            guard handler(newHotkey) else { return false }
        }
        updateConfig { $0.screenshotHotkey = newHotkey }
        return true
    }

    public func applyRecordingHotkey(_ newHotkey: ScreenshotHotkeyConfig) -> Bool {
        guard newHotkey.isAllowed, newHotkey != config.screenshotHotkey else { return false }
        if let handler = onRecordingHotkeyChangeRequested {
            guard handler(newHotkey) else { return false }
        }
        updateConfig { $0.recordingHotkey = newHotkey }
        return true
    }

    public func restorePerformanceDefaults() {
        updateConfig { $0.performance = .createDefault() }
    }

    public func clearSpikeLog() {
        monitorService.spikeTracker.clear()
        spikeIncidents = []
    }

    public func exportHistoryCsv(range: HistoryTimeRange = .hours24) {
        let panel = NSSavePanel()
        panel.title = t("PerfExportCsvTitle")
        panel.allowedContentTypes = [.commaSeparatedText]
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        panel.nameFieldStringValue = "MinimalAD_Perf_\(fmt.string(from: Date())).csv"
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first

        if panel.runModal() == .OK, let url = panel.url {
            do {
                try monitorService.history.exportCsv(to: url, range: range)
                setStatus(key: "PerfExportedCsvFmt", url.lastPathComponent)
            } catch {
                statusNotice = .raw(error.localizedDescription)
            }
        }
    }

    public func openActivityMonitor() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    public func checkForUpdates(silent: Bool = false) async {
        guard !isCheckingUpdate else { return }
        isCheckingUpdate = true
        if !silent {
            setUpdateStatus(key: "UpdateChecking")
        }
        defer { isCheckingUpdate = false }

        do {
            let release = try await AppUpdater.checkLatest()
            availableRelease = release
            if let release {
                setUpdateStatus(key: "UpdateAvailableFmt", release.version.description)
            } else if !silent {
                setUpdateStatus(key: "UpdateLatest")
            }
        } catch {
            if !silent {
                setUpdateStatus(key: "UpdateFailedFmt", error.localizedDescription)
            }
        }
    }

    public func openReleaseDownload() {
        guard let release = availableRelease else { return }
        NSWorkspace.shared.open(release.downloadURL ?? release.htmlURL)
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // Only works when running from a signed/bundled .app; ignore in swift run
            }
        }
    }

    private func setupPowerObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.monitorService.setPausedForPower(true)
            }
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.monitorService.setPausedForPower(false)
            }
        }
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.monitorService.setPausedForPower(true)
            }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.monitorService.setPausedForPower(false)
            }
        }
    }

    private func postCpuAlertNotification(_ incident: CpuSpikeIncident) {
        // Only send UserNotifications when running as a proper .app bundle
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let title = L10n.text("PerfAlertTitle", lang: config.language)
        let body = String(
            format: L10n.text("PerfAlertBodyFmt", lang: config.language),
            incident.peakCpuPercent,
            incident.durationSeconds
        )
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            Task { @MainActor in
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                try? await UNUserNotificationCenter.current().add(req)
            }
        }
    }
}
