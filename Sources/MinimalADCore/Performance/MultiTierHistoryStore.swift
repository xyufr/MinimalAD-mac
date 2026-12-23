import Foundation

/// Multi-resolution ring buffer store supporting 60s, 5m, 30m, and 24h views
/// in fixed pre-allocated memory. Also tracks rolling 24h CPU avg and peak.
public final class MultiTierHistoryStore: @unchecked Sendable {
    private let lock = NSLock()

    // Tier 1: ~1s resolution, 360 slots (covers 60s & 5m)
    private var tier1 = RingBuffer<PerfHistoryPoint>(capacity: 360)
    // Tier 2: 10s aggregated buckets, 180 slots (covers 30m)
    private var tier2 = RingBuffer<PerfHistoryPoint>(capacity: 180)
    // Tier 3: 60s aggregated buckets, 1440 slots (covers 24h)
    private var tier3 = RingBuffer<PerfHistoryPoint>(capacity: 1440)
    private var tier3CpuPeaks = RingBuffer<Float>(capacity: 1440)
    private var tier3CpuAvgs = RingBuffer<Float>(capacity: 1440)

    private var _retentionHours: Int = 24
    private var t2Start: TimeInterval = 0
    private var t2Acc = BucketAccumulator()
    private var t3Start: TimeInterval = 0
    private var t3Acc = BucketAccumulator()

    private var cpu24hAvg: Double = 0
    private var cpu24hPeak: Double = 0

    public init(retentionHours: Int = 24) {
        self._retentionHours = min(max(retentionHours, 1), 24)
    }

    public var retentionHours: Int {
        get {
            lock.lock(); defer { lock.unlock() }
            return _retentionHours
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _retentionHours = min(max(newValue, 1), 24)
        }
    }

    public func getCpu24hStats() -> (avg: Double, peak: Double) {
        lock.lock(); defer { lock.unlock() }
        return (cpu24hAvg, cpu24hPeak)
    }

    public func addSample(_ point: PerfHistoryPoint) {
        lock.lock(); defer { lock.unlock() }

        tier1.push(point)

        if t2Start == 0 {
            t2Start = point.timestamp
            t3Start = point.timestamp
        }

        t2Acc.add(point)
        if point.timestamp - t2Start >= 10.0 {
            let agg = t2Acc.flush(timestamp: point.timestamp)
            tier2.push(agg)
            t2Start = point.timestamp
        }

        t3Acc.add(point)
        if point.timestamp - t3Start >= 60.0 {
            let peak = t3Acc.maxCpu
            let agg = t3Acc.flush(timestamp: point.timestamp)
            tier3.push(agg)
            tier3CpuPeaks.push(peak)
            tier3CpuAvgs.push(agg.cpuPercent)
            t3Start = point.timestamp
        }

        recomputeCpu24hStatsLocked()
    }

    public func history(for range: HistoryTimeRange, now: TimeInterval = Date().timeIntervalSince1970) -> [PerfHistoryPoint] {
        lock.lock(); defer { lock.unlock() }

        let retentionCutoff = now - Double(_retentionHours) * 3600.0
        let raw: [PerfHistoryPoint]
        let rangeCutoff: TimeInterval

        switch range {
        case .seconds60:
            rangeCutoff = now - 60.0
            raw = tier1.recent(120)
        case .minutes5:
            rangeCutoff = now - 300.0
            raw = tier1.recent(360)
        case .minutes30:
            rangeCutoff = now - 1800.0
            raw = tier2.count >= 2 ? tier2.recent(180) : tier1.recent(360)
        case .hours24:
            rangeCutoff = now - Double(min(24, _retentionHours)) * 3600.0
            if tier3.count >= 2 {
                raw = tier3.recent(_retentionHours * 60)
            } else if tier2.count >= 2 {
                raw = tier2.recent(180)
            } else {
                raw = tier1.recent(360)
            }
        }

        let cutoff = max(rangeCutoff, retentionCutoff)
        guard let firstIdx = raw.firstIndex(where: { $0.timestamp >= cutoff }) else {
            return []
        }
        return firstIdx == 0 ? raw : Array(raw[firstIdx...])
    }

    public func recentSparkline(maxCount: Int = 32) -> [PerfHistoryPoint] {
        lock.lock(); defer { lock.unlock() }
        return tier1.recent(maxCount)
    }

    public func exportCsv(to url: URL, range: HistoryTimeRange) throws {
        let points = history(for: range)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var lines: [String] = []
        lines.reserveCapacity(points.count + 1)
        lines.append("TimestampUtc,CpuPercent,RamPercent,GpuPercent,AppCpuPercent,DiskReadMBps,DiskWriteMBps,NetDownKBps,NetUpKBps")

        for p in points {
            let ts = iso.string(from: Date(timeIntervalSince1970: p.timestamp))
            let gpuStr = p.gpuPercent >= 0 ? String(format: "%.2f", p.gpuPercent) : "N/A"
            let line = "\(ts),\(String(format: "%.2f", p.cpuPercent)),\(String(format: "%.2f", p.ramPercent)),\(gpuStr),\(String(format: "%.2f", p.appCpuPercent)),\(String(format: "%.2f", p.diskReadMBps)),\(String(format: "%.2f", p.diskWriteMBps)),\(String(format: "%.2f", p.netDownKBps)),\(String(format: "%.2f", p.netUpKBps))"
            lines.append(line)
        }

        let bom = "\u{FEFF}"
        let content = bom + lines.joined(separator: "\n") + "\n"
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        tier1.clear()
        tier2.clear()
        tier3.clear()
        tier3CpuPeaks.clear()
        tier3CpuAvgs.clear()
        t2Start = 0
        t3Start = 0
        t2Acc = BucketAccumulator()
        t3Acc = BucketAccumulator()
        cpu24hAvg = 0
        cpu24hPeak = 0
    }

    private func recomputeCpu24hStatsLocked() {
        let maxBuckets = min(1440, _retentionHours * 60)
        var sum: Double = 0
        var count = 0
        var peak: Double = 0

        let avgs = tier3CpuAvgs.recent(maxBuckets)
        for v in avgs {
            sum += Double(v)
            count += 1
        }
        let peaks = tier3CpuPeaks.recent(maxBuckets)
        for v in peaks {
            if Double(v) > peak { peak = Double(v) }
        }

        if t3Acc.count > 0 {
            let curAvg = t3Acc.cpuSum / Double(t3Acc.count)
            sum += curAvg
            count += 1
            if Double(t3Acc.maxCpu) > peak {
                peak = Double(t3Acc.maxCpu)
            }
        }

        cpu24hAvg = count > 0 ? sum / Double(count) : 0.0
        cpu24hPeak = peak
    }

    private struct BucketAccumulator {
        var count: Int = 0
        var cpuSum: Double = 0
        var maxCpu: Float = 0
        var ramSum: Double = 0
        var gpuSum: Double = 0
        var gpuCount: Int = 0
        var appCpuSum: Double = 0
        var diskReadSum: Double = 0
        var diskWriteSum: Double = 0
        var netDownSum: Double = 0
        var netUpSum: Double = 0

        mutating func add(_ p: PerfHistoryPoint) {
            count += 1
            cpuSum += Double(p.cpuPercent)
            if p.cpuPercent > maxCpu { maxCpu = p.cpuPercent }
            ramSum += Double(p.ramPercent)
            if p.gpuPercent >= 0 {
                gpuSum += Double(p.gpuPercent)
                gpuCount += 1
            }
            appCpuSum += Double(p.appCpuPercent)
            diskReadSum += Double(p.diskReadMBps)
            diskWriteSum += Double(p.diskWriteMBps)
            netDownSum += Double(p.netDownKBps)
            netUpSum += Double(p.netUpKBps)
        }

        mutating func flush(timestamp: TimeInterval) -> PerfHistoryPoint {
            let c = Double(max(1, count))
            let result = PerfHistoryPoint(
                timestamp: timestamp,
                cpuPercent: Float(cpuSum / c),
                ramPercent: Float(ramSum / c),
                gpuPercent: gpuCount > 0 ? Float(gpuSum / Double(gpuCount)) : -1,
                appCpuPercent: Float(appCpuSum / c),
                diskReadMBps: Float(diskReadSum / c),
                diskWriteMBps: Float(diskWriteSum / c),
                netDownKBps: Float(netDownSum / c),
                netUpKBps: Float(netUpSum / c)
            )
            self = BucketAccumulator()
            return result
        }
    }
}
