import XCTest
@testable import MinimalADCore

final class PerformanceMonitorTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MinimalADCoreTests.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testDefaultConfigAndNormalization() {
        var cfg = PerformanceMonitorConfig.createDefault()
        XCTAssertTrue(cfg.enabled)
        XCTAssertEqual(cfg.refreshIntervalMs, 1000)
        XCTAssertEqual(cfg.orderedEnabledMetrics(), [.cpu, .ram, .net])

        cfg.refreshIntervalMs = 250
        cfg.historyRetentionHours = 99
        cfg.colorLow = "invalid"
        cfg.normalize()
        XCTAssertEqual(cfg.refreshIntervalMs, 500)
        XCTAssertEqual(cfg.historyRetentionHours, 24)
        XCTAssertEqual(cfg.colorLow, "#10B981")
    }

    func testMetricColorRulesThresholds() {
        let cfg = PerformanceMonitorConfig.createDefault()
        XCTAssertEqual(MetricColorRules.generalColorHex(for: 0, config: cfg), cfg.colorLow)
        XCTAssertEqual(MetricColorRules.generalColorHex(for: 49.9, config: cfg), cfg.colorLow)
        XCTAssertEqual(MetricColorRules.generalColorHex(for: 50.0, config: cfg), cfg.colorMedium)
        XCTAssertEqual(MetricColorRules.generalColorHex(for: 69.9, config: cfg), cfg.colorMedium)
        XCTAssertEqual(MetricColorRules.generalColorHex(for: 70.0, config: cfg), cfg.colorHigh)
        XCTAssertEqual(MetricColorRules.generalColorHex(for: 89.9, config: cfg), cfg.colorHigh)
        XCTAssertEqual(MetricColorRules.generalColorHex(for: 90.0, config: cfg), cfg.colorCritical)
        XCTAssertEqual(MetricColorRules.generalColorHex(for: 100.0, config: cfg), cfg.colorCritical)
    }

    func testRingBufferOverwritesOldestChronologically() {
        var rb = RingBuffer<Int>(capacity: 4)
        for i in 1...6 {
            rb.push(i)
        }
        XCTAssertEqual(rb.count, 4)
        XCTAssertEqual(rb.recent(), [3, 4, 5, 6])
        XCTAssertEqual(rb.recent(2), [5, 6])
    }

    func testMultiTierHistoryStoreAndCsvExport() throws {
        let store = MultiTierHistoryStore(retentionHours: 24)
        let base = Date().timeIntervalSince1970 - 120

        for i in 0..<75 {
            let pt = PerfHistoryPoint(
                timestamp: base + Double(i),
                cpuPercent: i == 30 ? 88.5 : Float(20 + (i % 10)),
                ramPercent: 55,
                gpuPercent: -1,
                appCpuPercent: 0.1,
                diskReadMBps: 1.5,
                diskWriteMBps: 0.4,
                netDownKBps: 120,
                netUpKBps: 15
            )
            store.addSample(pt)
        }

        let stats = store.getCpu24hStats()
        XCTAssertGreaterThan(stats.avg, 0)
        XCTAssertEqual(stats.peak, 88.5, accuracy: 0.2)

        let csvURL = tempDir.appendingPathComponent("history.csv")
        try store.exportCsv(to: csvURL, range: .minutes5)
        let content = try String(contentsOf: csvURL, encoding: .utf8)
        let lines = content.split(separator: "\n")
        XCTAssertGreaterThan(lines.count, 10)
        XCTAssertTrue(lines[0].contains("TimestampUtc,CpuPercent,RamPercent,GpuPercent"))
        XCTAssertTrue(lines[1].contains(",N/A,"))
    }

    func testCpuSpikeTrackerPersistsAndCorrelatesDevTools() {
        let logURL = tempDir.appendingPathComponent("spikes.jsonl")
        let tracker = CpuSpikeTracker(logURL: logURL)
        var cfg = PerformanceMonitorConfig.createDefault()
        cfg.cpuAlertThreshold = 80.0
        cfg.cpuAlertDurationSeconds = 10
        cfg.cpuAlertCooldownSeconds = 60

        let procs = [
            ProcessMetricEntry(pid: 10, name: "swift-frontend", cpuPercent: 60.0, memoryMb: 420, diskReadBytesPerSec: 0, diskWriteBytesPerSec: 0, isDevTool: true),
            ProcessMetricEntry(pid: 20, name: "Xcode", cpuPercent: 25.0, memoryMb: 1800, diskReadBytesPerSec: 0, diskWriteBytesPerSec: 0, isDevTool: true)
        ]

        let start = Date()
        var fired: CpuSpikeIncident?
        for sec in 0...11 {
            let res = tracker.evaluate(
                now: start.addingTimeInterval(Double(sec)),
                cpuPercent: 85.0 + (sec == 5 ? 7.5 : 0),
                topProcesses: procs,
                config: cfg
            )
            if let res { fired = res }
        }

        XCTAssertNotNil(fired)
        XCTAssertGreaterThanOrEqual(fired?.durationSeconds ?? 0, 10.0)
        XCTAssertEqual(fired?.peakCpuPercent ?? 0, 92.5, accuracy: 0.1)
        XCTAssertTrue(fired?.correlatedDevProcesses.contains("swift-frontend") ?? false)

        let reloaded = CpuSpikeTracker(logURL: logURL)
        XCTAssertEqual(reloaded.recentIncidents().count, 1)
    }

    func testLiveSystemMetricsCollectorReadsRealMacTelemetry() {
        let service = PerformanceMonitorService(
            initialConfig: .createDefault(),
            spikeLogURL: tempDir.appendingPathComponent("live-spikes.jsonl")
        )
        service.detailPanelOpen = true
        _ = service.sampleOnce()
        Thread.sleep(forTimeInterval: 0.25)
        let snap = service.sampleOnce()

        XCTAssertGreaterThanOrEqual(snap.cpuPercent, 0.0)
        XCTAssertLessThanOrEqual(snap.cpuPercent, 100.0)
        XCTAssertGreaterThan(snap.ramTotalGb, 1.0)
        XCTAssertGreaterThan(snap.ramPercent, 1.0)
        XCTAssertLessThanOrEqual(snap.ramPercent, 100.0)
        XCTAssertEqual(snap.perCoreCpuPercent.count, ProcessInfo.processInfo.processorCount)
        XCTAssertFalse(snap.topMemoryProcesses.isEmpty)
        XCTAssertGreaterThanOrEqual(snap.diskReadBytesPerSec, 0.0)
        XCTAssertGreaterThanOrEqual(snap.diskWriteBytesPerSec, 0.0)
        XCTAssertGreaterThanOrEqual(snap.netDownloadBytesPerSec, 0.0)
        XCTAssertGreaterThanOrEqual(snap.netUploadBytesPerSec, 0.0)
        XCTAssertGreaterThanOrEqual(snap.appMemoryMb, 0.0)
    }

    func testConfigStoreRoundTrip() {
        let store = ConfigStore(directory: tempDir)
        var cfg = AppConfig()
        cfg.theme = .sunny
        cfg.language = .enUS
        cfg.performance.displayMode = .graph
        cfg.screenshotHotkey = .f1Preset
        XCTAssertTrue(store.save(cfg))

        let loaded = store.load()
        XCTAssertEqual(loaded.theme, .sunny)
        XCTAssertEqual(loaded.language, .enUS)
        XCTAssertEqual(loaded.performance.displayMode, .graph)
        XCTAssertEqual(loaded.screenshotHotkey, .f1Preset)
    }
}
