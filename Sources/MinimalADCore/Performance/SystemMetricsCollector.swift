import Foundation
import Darwin
import IOKit

/// Ultra-lightweight native macOS system telemetry collector.
/// Uses Mach host_processor_info / host_statistics64, IOKit (IOAccelerator & IOBlockStorageDriver),
/// sysctl NET_RT_IFLIST2 (64-bit network byte counters), and libproc (proc_pid_rusage).
/// Zero shell subprocesses, zero root/admin required.
public final class SystemMetricsCollector: @unchecked Sendable {
    public let logicalCoreCount: Int
    public let cpuBrand: String
    private let totalPhysicalBytes: UInt64
    private let machTimebaseNum: UInt64
    private let machTimebaseDen: UInt64

    // Previous CPU ticks per core: [coreIndex: (user, system, idle, nice)]
    private var prevCoreTicks: [(UInt32, UInt32, UInt32, UInt32)] = []

    // Previous disk I/O totals
    private var prevDiskReadBytes: UInt64 = 0
    private var prevDiskWriteBytes: UInt64 = 0
    private var prevDiskTime: TimeInterval = 0
    private var hasPrevDisk: Bool = false

    // Previous network I/O totals
    private var prevNetInBytes: UInt64 = 0
    private var prevNetOutBytes: UInt64 = 0
    private var prevNetTime: TimeInterval = 0
    private var hasPrevNet: Bool = false

    // Previous self process CPU time (nanoseconds)
    private var prevSelfCpuNs: UInt64 = 0
    private var prevSelfTime: TimeInterval = 0
    private var hasPrevSelf: Bool = false

    // Previous per-process CPU & Disk baselines (only updated when top processes are requested)
    private struct ProcPrevSample {
        var cpuNs: UInt64
        var diskRead: UInt64
        var diskWrite: UInt64
        var timestamp: TimeInterval
    }
    private var prevProcSamples: [Int32: ProcPrevSample] = [:]

    private static let devToolNames: Set<String> = [
        "xcode", "xcodebuild", "swift-frontend", "swiftc", "swift", "clang", "clang++",
        "ld", "lld", "sourcekit-lsp", "sourcekitservice", "lldb", "lldb-rpc-server",
        "cargo", "rustc", "rust-analyzer", "node", "npm", "pnpm", "yarn", "bun", "deno",
        "dotnet", "msbuild", "java", "javac", "gradle", "kotlin", "go", "gopls",
        "python", "python3", "gcc", "g++", "cmake", "ninja", "make", "docker", "orbstack",
        "code helper", "cursor helper", "idea", "clion", "goland", "pycharm", "webstorm"
    ]

    public init() {
        self.logicalCoreCount = max(1, ProcessInfo.processInfo.processorCount)
        self.totalPhysicalBytes = ProcessInfo.processInfo.physicalMemory
        self.cpuBrand = Self.readSysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"

        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.machTimebaseNum = UInt64(max(1, info.numer))
        self.machTimebaseDen = UInt64(max(1, info.denom))
    }

    public func sample(
        includePerCore: Bool,
        includeGpu: Bool,
        includeDisk: Bool,
        includeNetwork: Bool,
        includeTopProcesses: Bool,
        cpu24hAvg: Double,
        cpu24hPeak: Double
    ) -> PerformanceSnapshot {
        let nowDate = Date()
        let nowMono = ProcessInfo.processInfo.systemUptime

        // 1. CPU (total + per-core)
        let (cpuPct, perCore) = sampleCpu(includePerCore: includePerCore)
        let cpuFreqMhz = readCpuFrequencyMhz()

        // 2. RAM
        let (ramPct, ramUsedGb, ramTotalGb) = sampleMemory()

        // 3. GPU (IOAccelerator)
        let gpuInfo: (name: String, util: Double?, vramUsedMb: Double?, vramTotalMb: Double?)
        if includeGpu {
            gpuInfo = sampleGpu()
        } else {
            gpuInfo = ("N/A", nil, nil, nil)
        }

        // 4. Disk I/O (IOBlockStorageDriver)
        let (diskReadBps, diskWriteBps) = includeDisk ? sampleDiskIO(nowMono: nowMono) : (0.0, 0.0)

        // 5. Network I/O (NET_RT_IFLIST2 64-bit)
        let (netDownBps, netUpBps) = includeNetwork ? sampleNetworkIO(nowMono: nowMono) : (0.0, 0.0)

        // 6. Self App Usage
        let (appCpu, appMemMb) = sampleSelfUsage(nowMono: nowMono)

        // 7. Top 10 Processes
        let topCpu: [ProcessMetricEntry]
        let topMem: [ProcessMetricEntry]
        let topDisk: [ProcessMetricEntry]
        if includeTopProcesses {
            let ranked = sampleTopProcesses(nowMono: nowMono)
            topCpu = ranked.cpu
            topMem = ranked.mem
            topDisk = ranked.disk
        } else {
            topCpu = []
            topMem = []
            topDisk = []
        }

        return PerformanceSnapshot(
            capturedUtc: nowDate,
            cpuBrand: cpuBrand,
            cpuPercent: cpuPct,
            cpuFrequencyMhz: cpuFreqMhz,
            cpuTemperatureC: nil, // Apple Silicon SMC temp requires private HID keys; report N/A honestly
            perCoreCpuPercent: perCore,
            ramPercent: ramPct,
            ramUsedGb: ramUsedGb,
            ramTotalGb: ramTotalGb,
            gpuName: gpuInfo.name,
            gpuPercent: gpuInfo.util,
            gpuVramUsedMb: gpuInfo.vramUsedMb,
            gpuVramTotalMb: gpuInfo.vramTotalMb,
            diskReadBytesPerSec: diskReadBps,
            diskWriteBytesPerSec: diskWriteBps,
            netDownloadBytesPerSec: netDownBps,
            netUploadBytesPerSec: netUpBps,
            appCpuPercent: appCpu,
            appMemoryMb: appMemMb,
            cpu24hAvg: cpu24hAvg,
            cpu24hPeak: cpu24hPeak,
            topCpuProcesses: topCpu,
            topMemoryProcesses: topMem,
            topDiskProcesses: topDisk
        )
    }

    // MARK: - CPU (Mach host_processor_info)

    private func sampleCpu(includePerCore: Bool) -> (Double, [Float]) {
        var cpuCount: natural_t = 0
        var cpuInfoPtr: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &cpuCount,
            &cpuInfoPtr,
            &numCpuInfo
        )
        guard kr == KERN_SUCCESS, let ptr = cpuInfoPtr else {
            return (0, includePerCore ? Array(repeating: 0, count: logicalCoreCount) : [])
        }
        defer {
            let byteCount = vm_size_t(numCpuInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: ptr), byteCount)
        }

        let count = Int(cpuCount)
        let stride = Int(CPU_STATE_MAX)
        var current: [(UInt32, UInt32, UInt32, UInt32)] = []
        current.reserveCapacity(count)

        for i in 0..<count {
            let base = i * stride
            let user = UInt32(bitPattern: ptr[base + Int(CPU_STATE_USER)])
            let sys = UInt32(bitPattern: ptr[base + Int(CPU_STATE_SYSTEM)])
            let idle = UInt32(bitPattern: ptr[base + Int(CPU_STATE_IDLE)])
            let nice = UInt32(bitPattern: ptr[base + Int(CPU_STATE_NICE)])
            current.append((user, sys, idle, nice))
        }

        if prevCoreTicks.count != count {
            prevCoreTicks = current
            return (0, includePerCore ? Array(repeating: 0, count: count) : [])
        }

        var totalActive: UInt64 = 0
        var totalAll: UInt64 = 0
        var perCore: [Float] = includePerCore ? Array(repeating: 0, count: count) : []

        for i in 0..<count {
            let du = UInt64(current[i].0 &- prevCoreTicks[i].0)
            let ds = UInt64(current[i].1 &- prevCoreTicks[i].1)
            let di = UInt64(current[i].2 &- prevCoreTicks[i].2)
            let dn = UInt64(current[i].3 &- prevCoreTicks[i].3)

            let active = du + ds + dn
            let all = active + di
            totalActive += active
            totalAll += all

            if includePerCore {
                let pct = all > 0 ? (Double(active) / Double(all)) * 100.0 : 0.0
                perCore[i] = Float(min(max(pct, 0.0), 100.0))
            }
        }

        prevCoreTicks = current
        let overall = totalAll > 0 ? (Double(totalActive) / Double(totalAll)) * 100.0 : 0.0
        return (min(max(overall, 0.0), 100.0), perCore)
    }

    private func readCpuFrequencyMhz() -> Double? {
        var freq: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname("hw.cpufrequency", &freq, &size, nil, 0) == 0, freq > 0 {
            return Double(freq) / 1_000_000.0
        }
        return nil
    }

    // MARK: - Memory (Mach host_statistics64)

    private func sampleMemory() -> (percent: Double, usedGb: Double, totalGb: Double) {
        let totalBytes = Double(totalPhysicalBytes)
        let totalGb = totalBytes / (1024.0 * 1024.0 * 1024.0)

        var vmStats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            return (0, 0, totalGb)
        }

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let page = Double(pageSize)

        // Activity Monitor "Memory Used" = App Memory (internal - purgeable) + Wired + Compressed
        // Fallback if internal_page_count < purgeable_count: active + wired + compressed
        let appPages: Double
        if vmStats.internal_page_count >= vmStats.purgeable_count {
            appPages = Double(vmStats.internal_page_count - vmStats.purgeable_count)
        } else {
            appPages = Double(vmStats.active_count)
        }
        let wiredPages = Double(vmStats.wire_count)
        let compressedPages = Double(vmStats.compressor_page_count)
        let usedBytes = min(totalBytes, max(0, (appPages + wiredPages + compressedPages) * page))
        let usedGb = usedBytes / (1024.0 * 1024.0 * 1024.0)
        let pct = totalBytes > 0 ? min(max((usedBytes / totalBytes) * 100.0, 0.0), 100.0) : 0.0
        return (pct, usedGb, totalGb)
    }

    // MARK: - GPU (IOKit IOAccelerator)

    private func sampleGpu() -> (name: String, util: Double?, vramUsedMb: Double?, vramTotalMb: Double?) {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOAccelerator") else {
            return ("N/A", nil, nil, nil)
        }
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS else {
            return ("N/A", nil, nil, nil)
        }
        defer { IOObjectRelease(iterator) }

        var bestName = "GPU"
        var bestUtil: Double?
        var bestVramUsedMb: Double?
        var bestVramTotalMb: Double?

        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }

            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(entry, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = propsRef?.takeRetainedValue() as? [String: Any] else {
                continue
            }

            if let model = props["model"] as? String, !model.isEmpty {
                bestName = model
            } else if let modelData = props["model"] as? Data,
                      let str = String(data: modelData, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters),
                      !str.isEmpty {
                bestName = str
            } else if bestName == "GPU" {
                bestName = cpuBrand
            }

            if let perf = props["PerformanceStatistics"] as? [String: Any] {
                if let util = Self.extractDouble(perf["Device Utilization %"])
                    ?? Self.extractDouble(perf["GPU Activity(%)"])
                    ?? Self.extractDouble(perf["Renderer Utilization %"]) {
                    let clamped = min(max(util, 0.0), 100.0)
                    if bestUtil == nil || clamped > (bestUtil ?? 0) {
                        bestUtil = clamped
                    }
                }

                if let inUse = Self.extractDouble(perf["In use system memory"])
                    ?? Self.extractDouble(perf["vramUsedBytes"]) {
                    bestVramUsedMb = inUse / (1024.0 * 1024.0)
                }

                if let alloc = Self.extractDouble(perf["Alloc system memory"])
                    ?? Self.extractDouble(perf["vramFreeBytes"]) {
                    if let used = bestVramUsedMb, perf["vramFreeBytes"] != nil {
                        bestVramTotalMb = used + alloc / (1024.0 * 1024.0)
                    } else {
                        bestVramTotalMb = alloc / (1024.0 * 1024.0)
                    }
                }
            }
        }

        return (bestName, bestUtil, bestVramUsedMb, bestVramTotalMb)
    }

    // MARK: - Disk I/O (IOKit IOBlockStorageDriver)

    private func sampleDiskIO(nowMono: TimeInterval) -> (readBps: Double, writeBps: Double) {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOBlockStorageDriver") else {
            return (0, 0)
        }
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS else {
            return (0, 0)
        }
        defer { IOObjectRelease(iterator) }

        var totalRead: UInt64 = 0
        var totalWrite: UInt64 = 0

        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            if let statsRef = IORegistryEntryCreateCFProperty(entry, "Statistics" as CFString, kCFAllocatorDefault, 0),
               let stats = statsRef.takeRetainedValue() as? [String: Any] {
                if let r = stats["Bytes (Read)"] as? NSNumber {
                    totalRead &+= r.uint64Value
                }
                if let w = stats["Bytes (Write)"] as? NSNumber {
                    totalWrite &+= w.uint64Value
                }
            }
        }

        if !hasPrevDisk {
            prevDiskReadBytes = totalRead
            prevDiskWriteBytes = totalWrite
            prevDiskTime = nowMono
            hasPrevDisk = true
            return (0, 0)
        }

        let dt = nowMono - prevDiskTime
        guard dt > 0.05 else { return (0, 0) }

        let dRead = totalRead >= prevDiskReadBytes ? Double(totalRead - prevDiskReadBytes) : 0
        let dWrite = totalWrite >= prevDiskWriteBytes ? Double(totalWrite - prevDiskWriteBytes) : 0

        prevDiskReadBytes = totalRead
        prevDiskWriteBytes = totalWrite
        prevDiskTime = nowMono

        return (dRead / dt, dWrite / dt)
    }

    // MARK: - Network I/O (sysctl NET_RT_IFLIST2 64-bit counters)

    private func sampleNetworkIO(nowMono: TimeInterval) -> (downBps: Double, upBps: Double) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len: size_t = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &len, nil, 0) == 0, len > 0 else {
            return (0, 0)
        }

        var buffer = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &len, nil, 0) == 0 else {
            return (0, 0)
        }

        var totalIn: UInt64 = 0
        var totalOut: UInt64 = 0

        buffer.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= len {
                let msg = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr.self).pointee
                let msgLen = Int(msg.ifm_msglen)
                guard msgLen > 0, offset + msgLen <= len else { break }

                if Int32(msg.ifm_type) == RTM_IFINFO2 && offset + MemoryLayout<if_msghdr2>.size <= len {
                    let msg2 = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr2.self).pointee
                    let flags = msg2.ifm_flags
                    let isUp = (flags & IFF_UP) != 0
                    let isRunning = (flags & IFF_RUNNING) != 0
                    let isLoopback = (flags & IFF_LOOPBACK) != 0
                    let ifType = Int32(msg2.ifm_data.ifi_type)
                    // Physical / Ethernet / Wi-Fi (0x06 IFT_ETHER, 0x47 IEEE 802.11) / Cellular
                    let isPhysicalType = (ifType == IFT_ETHER || ifType == 0x47 || ifType == IFT_CELLULAR)
                    if isUp && isRunning && !isLoopback && isPhysicalType {
                        totalIn &+= msg2.ifm_data.ifi_ibytes
                        totalOut &+= msg2.ifm_data.ifi_obytes
                    }
                }
                offset += msgLen
            }
        }

        if !hasPrevNet {
            prevNetInBytes = totalIn
            prevNetOutBytes = totalOut
            prevNetTime = nowMono
            hasPrevNet = true
            return (0, 0)
        }

        let dt = nowMono - prevNetTime
        guard dt > 0.05 else { return (0, 0) }

        let dIn = totalIn >= prevNetInBytes ? Double(totalIn - prevNetInBytes) : 0
        let dOut = totalOut >= prevNetOutBytes ? Double(totalOut - prevNetOutBytes) : 0

        prevNetInBytes = totalIn
        prevNetOutBytes = totalOut
        prevNetTime = nowMono

        return (dIn / dt, dOut / dt)
    }

    // MARK: - Self Resource Usage (libproc proc_pid_rusage)

    private func sampleSelfUsage(nowMono: TimeInterval) -> (cpuPercent: Double, memoryMb: Double) {
        let pid = getpid()
        var rusage = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &rusage) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: rusage_info_t?.self))
            }
        }
        guard ok == 0 else { return (0, 0) }

        let cpuTicks = rusage.ri_user_time &+ rusage.ri_system_time
        let cpuNs = (cpuTicks / machTimebaseDen) &* machTimebaseNum
        let memMb = Double(rusage.ri_phys_footprint) / (1024.0 * 1024.0)

        if !hasPrevSelf {
            prevSelfCpuNs = cpuNs
            prevSelfTime = nowMono
            hasPrevSelf = true
            return (0, memMb)
        }

        let dt = nowMono - prevSelfTime
        let dNs = cpuNs >= prevSelfCpuNs ? Double(cpuNs - prevSelfCpuNs) : 0
        prevSelfCpuNs = cpuNs
        prevSelfTime = nowMono

        guard dt > 0.05 else { return (0, memMb) }
        // Normalized to total system CPU (0..100%)
        let cpuPct = (dNs / (dt * 1_000_000_000.0 * Double(logicalCoreCount))) * 100.0
        return (min(max(cpuPct, 0), 100), memMb)
    }

    // MARK: - Top 10 Processes (libproc)

    private func sampleTopProcesses(nowMono: TimeInterval) -> (
        cpu: [ProcessMetricEntry],
        mem: [ProcessMetricEntry],
        disk: [ProcessMetricEntry]
    ) {
        let estimatedBytes = proc_listallpids(nil, 0)
        guard estimatedBytes > 0 else { return ([], [], []) }

        let maxPids = Int(estimatedBytes) + 128
        var pids = [Int32](repeating: 0, count: maxPids)
        let actualCount = Int(proc_listallpids(&pids, Int32(maxPids * MemoryLayout<Int32>.size)))
        guard actualCount > 0 else { return ([], [], []) }

        var entries: [ProcessMetricEntry] = []
        entries.reserveCapacity(min(actualCount, 400))
        var nextPrev: [Int32: ProcPrevSample] = [:]
        nextPrev.reserveCapacity(min(actualCount, 400))

        var nameBuf = [CChar](repeating: 0, count: 256)

        for i in 0..<min(actualCount, pids.count) {
            let pid = pids[i]
            guard pid > 0 else { continue }

            var rusage = rusage_info_v4()
            let res = withUnsafeMutablePointer(to: &rusage) { ptr -> Int32 in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: rusage_info_t?.self))
            }
            guard res == 0 else { continue }

            let cpuTicks = rusage.ri_user_time &+ rusage.ri_system_time
            let cpuNs = (cpuTicks / machTimebaseDen) &* machTimebaseNum
            let diskRead = rusage.ri_diskio_bytesread
            let diskWrite = rusage.ri_diskio_byteswritten
            let memMb = Double(rusage.ri_phys_footprint) / (1024.0 * 1024.0)

            var cpuPct = 0.0
            var diskReadBps = 0.0
            var diskWriteBps = 0.0

            if let prev = prevProcSamples[pid] {
                let dt = nowMono - prev.timestamp
                if dt > 0.05 {
                    let dCpu = cpuNs >= prev.cpuNs ? Double(cpuNs - prev.cpuNs) : 0
                    // Per-system CPU% (0..100%)
                    cpuPct = min(max((dCpu / (dt * 1_000_000_000.0 * Double(logicalCoreCount))) * 100.0, 0), 100.0)
                    let dR = diskRead >= prev.diskRead ? Double(diskRead - prev.diskRead) : 0
                    let dW = diskWrite >= prev.diskWrite ? Double(diskWrite - prev.diskWrite) : 0
                    diskReadBps = dR / dt
                    diskWriteBps = dW / dt
                }
            }

            nextPrev[pid] = ProcPrevSample(
                cpuNs: cpuNs,
                diskRead: diskRead,
                diskWrite: diskWrite,
                timestamp: nowMono
            )

            nameBuf[0] = 0
            let nameLen = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
            let name: String
            if nameLen > 0 {
                name = Self.decodeCString(nameBuf)
            } else {
                name = "pid \(pid)"
            }

            let isDev = Self.devToolNames.contains(name.lowercased())
            entries.append(ProcessMetricEntry(
                pid: pid,
                name: name,
                cpuPercent: cpuPct,
                memoryMb: memMb,
                diskReadBytesPerSec: diskReadBps,
                diskWriteBytesPerSec: diskWriteBps,
                isDevTool: isDev
            ))
        }

        prevProcSamples = nextPrev

        let topCpu = Array(entries.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(10))
        let topMem = Array(entries.sorted { $0.memoryMb > $1.memoryMb }.prefix(10))
        let topDisk = Array(entries.sorted { $0.totalDiskBytesPerSec > $1.totalDiskBytesPerSec }.prefix(10))

        return (topCpu, topMem, topDisk)
    }

    // MARK: - Helpers

    private static func readSysctlString(_ name: String) -> String? {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return decodeCString(buf)
    }

    private static func decodeCString(_ buffer: [CChar]) -> String {
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        let bytes = buffer.prefix(length).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func extractDouble(_ value: Any?) -> Double? {
        if let num = value as? NSNumber {
            return num.doubleValue
        }
        return nil
    }
}
