import Foundation

/// Tracks sustained high-CPU spikes, persists incident history as JSONL,
/// and correlates active developer tool processes.
public final class CpuSpikeTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let logURL: URL?
    private var incidents: [CpuSpikeIncident] = []

    private var spikeStart: Date?
    private var spikeSum: Double = 0
    private var spikeSamples: Int = 0
    private var spikePeak: Double = 0
    private var lastAlertUtc: Date = .distantPast
    private var alertFiredForCurrentSpike: Bool = false

    public init(logURL: URL? = nil) {
        self.logURL = logURL
        loadFromDisk()
    }

    public var isCurrentlyAboveThreshold: Bool {
        lock.lock(); defer { lock.unlock() }
        return spikeStart != nil
    }

    public func recentIncidents(limit: Int = 50) -> [CpuSpikeIncident] {
        lock.lock(); defer { lock.unlock() }
        return Array(incidents.suffix(limit).reversed())
    }

    public func evaluate(
        now: Date,
        cpuPercent: Double,
        topProcesses: [ProcessMetricEntry],
        config: PerformanceMonitorConfig
    ) -> CpuSpikeIncident? {
        lock.lock(); defer { lock.unlock() }

        guard config.cpuAlertEnabled else {
            resetCurrentSpikeLocked()
            return nil
        }

        if cpuPercent >= config.cpuAlertThreshold {
            if spikeStart == nil {
                spikeStart = now
                spikeSum = cpuPercent
                spikeSamples = 1
                spikePeak = cpuPercent
                alertFiredForCurrentSpike = false
            } else {
                spikeSum += cpuPercent
                spikeSamples += 1
                if cpuPercent > spikePeak {
                    spikePeak = cpuPercent
                }
            }

            let elapsed = now.timeIntervalSince(spikeStart ?? now)
            let cooldownElapsed = now.timeIntervalSince(lastAlertUtc)
            if !alertFiredForCurrentSpike &&
                elapsed >= Double(config.cpuAlertDurationSeconds) &&
                cooldownElapsed >= Double(config.cpuAlertCooldownSeconds) {
                alertFiredForCurrentSpike = true
                lastAlertUtc = now

                let topNames = topProcesses.prefix(5).map { $0.name }
                let devNames = topProcesses.filter { $0.isDevTool }.prefix(5).map { $0.name }
                let incident = CpuSpikeIncident(
                    startedUtc: spikeStart ?? now,
                    endedUtc: now,
                    durationSeconds: elapsed,
                    peakCpuPercent: spikePeak,
                    avgCpuPercent: spikeSamples > 0 ? spikeSum / Double(spikeSamples) : cpuPercent,
                    topProcesses: Array(topNames),
                    correlatedDevProcesses: Array(devNames)
                )
                incidents.append(incident)
                if incidents.count > 200 {
                    incidents.removeFirst(incidents.count - 200)
                }
                appendToDiskLocked(incident)
                return incident
            }
        } else {
            resetCurrentSpikeLocked()
        }

        return nil
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        incidents.removeAll()
        resetCurrentSpikeLocked()
        if let logURL {
            try? FileManager.default.removeItem(at: logURL)
        }
    }

    private func resetCurrentSpikeLocked() {
        spikeStart = nil
        spikeSum = 0
        spikeSamples = 0
        spikePeak = 0
        alertFiredForCurrentSpike = false
    }

    private func loadFromDisk() {
        guard let logURL,
              let content = try? String(contentsOf: logURL, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for line in content.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let item = try? decoder.decode(CpuSpikeIncident.self, from: data) else { continue }
            incidents.append(item)
        }
        if incidents.count > 200 {
            incidents.removeFirst(incidents.count - 200)
        }
    }

    private func appendToDiskLocked(_ incident: CpuSpikeIncident) {
        guard let logURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: logURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(incident)
            guard var line = String(data: data, encoding: .utf8) else { return }
            line.append("\n")
            if FileManager.default.fileExists(atPath: logURL.path) {
                let handle = try FileHandle(forWritingTo: logURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                if let bytes = line.data(using: .utf8) {
                    try handle.write(contentsOf: bytes)
                }
            } else {
                try line.write(to: logURL, atomically: true, encoding: .utf8)
            }
        } catch {
            // Non-fatal
        }
    }
}
