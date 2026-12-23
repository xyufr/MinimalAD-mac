import Foundation

/// Background controller for macOS Performance Monitor.
/// Uses a single low-priority DispatchSourceTimer, pauses during display/system sleep,
/// and only gathers heavy per-core & top-process metrics when the Detail Panel is open.
public final class PerformanceMonitorService: @unchecked Sendable {
    private let configLock = NSLock()
    private let sampleLock = NSLock()
    private let timerQueue = DispatchQueue(label: "com.minimalad.perf.timer", qos: .utility)

    private let collector: SystemMetricsCollector
    public let history: MultiTierHistoryStore
    public let spikeTracker: CpuSpikeTracker

    private var config: PerformanceMonitorConfig
    private var timer: DispatchSourceTimer?
    private var _detailPanelOpen: Bool = false
    private var _isPausedForPower: Bool = false
    private var _isRunning: Bool = false
    private var sampleCount: Int64 = 0
    private var _latestSnapshot: PerformanceSnapshot?

    public var onSnapshotUpdated: (@Sendable (PerformanceSnapshot) -> Void)?
    public var onCpuAlertRaised: (@Sendable (CpuSpikeIncident) -> Void)?
    public var onConfigUpdated: (@Sendable (PerformanceMonitorConfig) -> Void)?

    public init(
        initialConfig: PerformanceMonitorConfig? = nil,
        spikeLogURL: URL? = nil
    ) {
        var cfg = initialConfig ?? .createDefault()
        cfg.normalize()
        self.config = cfg
        self.collector = SystemMetricsCollector()
        self.history = MultiTierHistoryStore(retentionHours: cfg.historyRetentionHours)
        self.spikeTracker = CpuSpikeTracker(logURL: spikeLogURL)
    }

    deinit {
        stop()
    }

    public var logicalCoreCount: Int { collector.logicalCoreCount }
    public var cpuBrand: String { collector.cpuBrand }

    public var isRunning: Bool {
        configLock.lock(); defer { configLock.unlock() }
        return _isRunning
    }

    public var latestSnapshot: PerformanceSnapshot? {
        configLock.lock(); defer { configLock.unlock() }
        return _latestSnapshot
    }

    public var detailPanelOpen: Bool {
        get {
            configLock.lock(); defer { configLock.unlock() }
            return _detailPanelOpen
        }
        set {
            configLock.lock()
            let changed = _detailPanelOpen != newValue
            _detailPanelOpen = newValue
            configLock.unlock()
            if changed && newValue {
                timerQueue.async { [weak self] in
                    self?.sampleOnceSafe()
                }
            }
        }
    }

    public func getConfigSnapshot() -> PerformanceMonitorConfig {
        configLock.lock(); defer { configLock.unlock() }
        return config
    }

    public func updateConfig(_ newConfig: PerformanceMonitorConfig) {
        var normalized = newConfig
        normalized.normalize()

        configLock.lock()
        let oldInterval = config.refreshIntervalMs
        config = normalized
        let running = _isRunning
        configLock.unlock()

        history.retentionHours = normalized.historyRetentionHours
        onConfigUpdated?(normalized)

        if running && oldInterval != normalized.refreshIntervalMs {
            restartTimer()
        }
    }

    public func setPausedForPower(_ paused: Bool) {
        configLock.lock()
        _isPausedForPower = paused
        configLock.unlock()
    }

    public func start() {
        configLock.lock()
        if _isRunning {
            configLock.unlock()
            return
        }
        _isRunning = true
        configLock.unlock()
        startTimer()
    }

    public func stop() {
        configLock.lock()
        _isRunning = false
        configLock.unlock()
        stopTimer()
    }

    private func restartTimer() {
        stopTimer()
        if isRunning {
            startTimer()
        }
    }

    private func startTimer() {
        let intervalMs = getConfigSnapshot().refreshIntervalMs
        let t = DispatchSource.makeTimerSource(queue: timerQueue)
        // Fire quickly to warm up delta baselines, then repeat at interval
        t.schedule(
            deadline: .now() + .milliseconds(100),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(max(25, intervalMs / 10))
        )
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.configLock.lock()
            let paused = self._isPausedForPower
            self.configLock.unlock()
            if !paused {
                self.sampleOnceSafe()
            }
        }
        timer = t
        t.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    @discardableResult
    public func sampleOnce() -> PerformanceSnapshot {
        let cfg = getConfigSnapshot()
        configLock.lock()
        let detailOpen = _detailPanelOpen
        configLock.unlock()

        sampleLock.lock()
        sampleCount += 1
        let tick = sampleCount

        let needGpu = detailOpen || cfg.enabledMetrics.contains(.gpu)
        let needDisk = detailOpen || cfg.enabledMetrics.contains(.ssd)
        let needNet = detailOpen || cfg.enabledMetrics.contains(.net)
        let needPerCore = detailOpen
        let needTopProcs = detailOpen || (spikeTracker.isCurrentlyAboveThreshold && (tick % 5 == 0))

        let (avg24h, peak24h) = history.getCpu24hStats()

        let snap = collector.sample(
            includePerCore: needPerCore,
            includeGpu: needGpu,
            includeDisk: needDisk,
            includeNetwork: needNet,
            includeTopProcesses: needTopProcs,
            cpu24hAvg: avg24h,
            cpu24hPeak: peak24h
        )

        let point = snap.toHistoryPoint()
        history.addSample(point)

        let alert = spikeTracker.evaluate(
            now: snap.capturedUtc,
            cpuPercent: snap.cpuPercent,
            topProcesses: snap.topCpuProcesses,
            config: cfg
        )
        sampleLock.unlock()

        configLock.lock()
        _latestSnapshot = snap
        configLock.unlock()

        onSnapshotUpdated?(snap)
        if let alert {
            onCpuAlertRaised?(alert)
        }
        return snap
    }

    private func sampleOnceSafe() {
        _ = sampleOnce()
    }
}
