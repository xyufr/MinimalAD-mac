import Foundation

public enum HistoryTimeRange: String, CaseIterable, Sendable {
    case seconds60 = "60s"
    case minutes5 = "5m"
    case minutes30 = "30m"
    case hours24 = "24h"
}

/// Compact value-type sample stored in fixed-size ring buffers.
public struct PerfHistoryPoint: Sendable, Equatable {
    public var timestamp: TimeInterval // seconds since 1970 UTC
    public var cpuPercent: Float
    public var ramPercent: Float
    public var gpuPercent: Float // -1 when N/A
    public var appCpuPercent: Float
    public var diskReadMBps: Float
    public var diskWriteMBps: Float
    public var netDownKBps: Float
    public var netUpKBps: Float

    public init(
        timestamp: TimeInterval,
        cpuPercent: Float,
        ramPercent: Float,
        gpuPercent: Float = -1,
        appCpuPercent: Float = 0,
        diskReadMBps: Float = 0,
        diskWriteMBps: Float = 0,
        netDownKBps: Float = 0,
        netUpKBps: Float = 0
    ) {
        self.timestamp = timestamp
        self.cpuPercent = cpuPercent
        self.ramPercent = ramPercent
        self.gpuPercent = gpuPercent
        self.appCpuPercent = appCpuPercent
        self.diskReadMBps = diskReadMBps
        self.diskWriteMBps = diskWriteMBps
        self.netDownKBps = netDownKBps
        self.netUpKBps = netUpKBps
    }
}

public struct ProcessMetricEntry: Sendable, Equatable, Identifiable {
    public let pid: Int32
    public let name: String
    public let cpuPercent: Double
    public let memoryMb: Double
    public let diskReadBytesPerSec: Double
    public let diskWriteBytesPerSec: Double
    public let isDevTool: Bool

    public var id: Int32 { pid }
    public var totalDiskBytesPerSec: Double { diskReadBytesPerSec + diskWriteBytesPerSec }

    public init(
        pid: Int32,
        name: String,
        cpuPercent: Double,
        memoryMb: Double,
        diskReadBytesPerSec: Double,
        diskWriteBytesPerSec: Double,
        isDevTool: Bool
    ) {
        self.pid = pid
        self.name = name
        self.cpuPercent = cpuPercent
        self.memoryMb = memoryMb
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.isDevTool = isDevTool
    }
}

public struct CpuSpikeIncident: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(startedUtc.timeIntervalSince1970)-\(Int(peakCpuPercent))" }
    public let startedUtc: Date
    public let endedUtc: Date
    public let durationSeconds: Double
    public let peakCpuPercent: Double
    public let avgCpuPercent: Double
    public let topProcesses: [String]
    public let correlatedDevProcesses: [String]

    public init(
        startedUtc: Date,
        endedUtc: Date,
        durationSeconds: Double,
        peakCpuPercent: Double,
        avgCpuPercent: Double,
        topProcesses: [String],
        correlatedDevProcesses: [String]
    ) {
        self.startedUtc = startedUtc
        self.endedUtc = endedUtc
        self.durationSeconds = durationSeconds
        self.peakCpuPercent = peakCpuPercent
        self.avgCpuPercent = avgCpuPercent
        self.topProcesses = topProcesses
        self.correlatedDevProcesses = correlatedDevProcesses
    }
}

public struct PerformanceSnapshot: Sendable {
    public let capturedUtc: Date

    // CPU
    public let cpuBrand: String
    public let cpuPercent: Double
    public let cpuFrequencyMhz: Double?
    public let cpuTemperatureC: Double?
    public let perCoreCpuPercent: [Float]

    // RAM
    public let ramPercent: Double
    public let ramUsedGb: Double
    public let ramTotalGb: Double

    // GPU (nil => N/A)
    public let gpuName: String
    public let gpuPercent: Double?
    public let gpuVramUsedMb: Double?
    public let gpuVramTotalMb: Double?

    // SSD / Disk
    public let diskReadBytesPerSec: Double
    public let diskWriteBytesPerSec: Double

    // Network
    public let netDownloadBytesPerSec: Double
    public let netUploadBytesPerSec: Double

    // MinimalAD self
    public let appCpuPercent: Double
    public let appMemoryMb: Double

    // 24h CPU summary
    public let cpu24hAvg: Double
    public let cpu24hPeak: Double

    // Process Rankings (populated when Detail Panel is open or during CPU spike)
    public let topCpuProcesses: [ProcessMetricEntry]
    public let topMemoryProcesses: [ProcessMetricEntry]
    public let topDiskProcesses: [ProcessMetricEntry]

    public init(
        capturedUtc: Date = Date(),
        cpuBrand: String = "Apple Silicon",
        cpuPercent: Double = 0,
        cpuFrequencyMhz: Double? = nil,
        cpuTemperatureC: Double? = nil,
        perCoreCpuPercent: [Float] = [],
        ramPercent: Double = 0,
        ramUsedGb: Double = 0,
        ramTotalGb: Double = 0,
        gpuName: String = "N/A",
        gpuPercent: Double? = nil,
        gpuVramUsedMb: Double? = nil,
        gpuVramTotalMb: Double? = nil,
        diskReadBytesPerSec: Double = 0,
        diskWriteBytesPerSec: Double = 0,
        netDownloadBytesPerSec: Double = 0,
        netUploadBytesPerSec: Double = 0,
        appCpuPercent: Double = 0,
        appMemoryMb: Double = 0,
        cpu24hAvg: Double = 0,
        cpu24hPeak: Double = 0,
        topCpuProcesses: [ProcessMetricEntry] = [],
        topMemoryProcesses: [ProcessMetricEntry] = [],
        topDiskProcesses: [ProcessMetricEntry] = []
    ) {
        self.capturedUtc = capturedUtc
        self.cpuBrand = cpuBrand
        self.cpuPercent = cpuPercent
        self.cpuFrequencyMhz = cpuFrequencyMhz
        self.cpuTemperatureC = cpuTemperatureC
        self.perCoreCpuPercent = perCoreCpuPercent
        self.ramPercent = ramPercent
        self.ramUsedGb = ramUsedGb
        self.ramTotalGb = ramTotalGb
        self.gpuName = gpuName
        self.gpuPercent = gpuPercent
        self.gpuVramUsedMb = gpuVramUsedMb
        self.gpuVramTotalMb = gpuVramTotalMb
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.netDownloadBytesPerSec = netDownloadBytesPerSec
        self.netUploadBytesPerSec = netUploadBytesPerSec
        self.appCpuPercent = appCpuPercent
        self.appMemoryMb = appMemoryMb
        self.cpu24hAvg = cpu24hAvg
        self.cpu24hPeak = cpu24hPeak
        self.topCpuProcesses = topCpuProcesses
        self.topMemoryProcesses = topMemoryProcesses
        self.topDiskProcesses = topDiskProcesses
    }

    public func toHistoryPoint() -> PerfHistoryPoint {
        PerfHistoryPoint(
            timestamp: capturedUtc.timeIntervalSince1970,
            cpuPercent: Float(cpuPercent),
            ramPercent: Float(ramPercent),
            gpuPercent: gpuPercent.map { Float($0) } ?? -1,
            appCpuPercent: Float(appCpuPercent),
            diskReadMBps: Float(diskReadBytesPerSec / (1024.0 * 1024.0)),
            diskWriteMBps: Float(diskWriteBytesPerSec / (1024.0 * 1024.0)),
            netDownKBps: Float(netDownloadBytesPerSec / 1024.0),
            netUpKBps: Float(netUploadBytesPerSec / 1024.0)
        )
    }
}

public enum MetricColorRules {
    /// General resource thresholds:
    /// Green: 0-49%, Yellow: 50-69%, Orange: 70-89%, Red: 90-100%.
    public static func generalColorHex(for percent: Double, config: PerformanceMonitorConfig) -> String {
        if percent >= 90.0 { return config.colorCritical }
        if percent >= 70.0 { return config.colorHigh }
        if percent >= 50.0 { return config.colorMedium }
        return config.colorLow
    }

    public static func formatBytesPerSec(_ bytesPerSec: Double) -> String {
        if bytesPerSec < 0 { return "N/A" }
        if bytesPerSec >= 1024.0 * 1024.0 * 1024.0 {
            return String(format: "%.1fGB/s", bytesPerSec / (1024.0 * 1024.0 * 1024.0))
        }
        if bytesPerSec >= 1024.0 * 1024.0 {
            return String(format: "%.1fMB/s", bytesPerSec / (1024.0 * 1024.0))
        }
        if bytesPerSec >= 1024.0 {
            return String(format: "%.0fKB/s", bytesPerSec / 1024.0)
        }
        return String(format: "%.0fB/s", bytesPerSec)
    }

    public static func formatCompactSpeed(_ bytesPerSec: Double) -> String {
        if bytesPerSec < 0 { return "N/A" }
        if bytesPerSec >= 1024.0 * 1024.0 * 1024.0 {
            return String(format: "%.1fG", bytesPerSec / (1024.0 * 1024.0 * 1024.0))
        }
        if bytesPerSec >= 1024.0 * 1024.0 {
            return String(format: "%.1fM", bytesPerSec / (1024.0 * 1024.0))
        }
        if bytesPerSec >= 1024.0 {
            return String(format: "%.0fK", bytesPerSec / 1024.0)
        }
        return String(format: "%.0fB", bytesPerSec)
    }
}
