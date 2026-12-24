import SwiftUI
import AppKit
import MinimalADCore

struct PerformanceFlyoutView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var telemetry: TelemetryStore
    let onOpenSettings: () -> Void
    let onTakeScreenshot: () -> Void
    let onClose: () -> Void

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    @State private var selectedRange: HistoryTimeRange = .seconds60
    @State private var selectedProcTab: ProcTab = .cpu

    enum ProcTab: String, CaseIterable {
        case cpu = "CPU"
        case ram = "RAM"
        case disk = "Disk I/O"
    }

    var body: some View {
        let pal = store.flyoutPalette
        let snap = telemetry.flyoutSnapshot
        let cfg = store.config.performance
        let history = store.monitorService.history.history(for: selectedRange)

        VStack(spacing: 0) {
            // Top Header Bar
            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.t("PerfFlyoutTitle"))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(pal.flyText)
                        .lineLimit(1)
                    Text(headerSubtitle(snap: snap, cfg: cfg))
                        .font(.system(size: 11))
                        .foregroundStyle(pal.flySubText)
                        .lineLimit(1)
                }
                .layoutPriority(1)
                Spacer(minLength: 4)

                // Time range selector
                HStack(spacing: 2) {
                    ForEach(HistoryTimeRange.allCases, id: \.self) { range in
                        Button {
                            selectedRange = range
                        } label: {
                            Text(range.rawValue)
                                .font(.system(size: 11, weight: selectedRange == range ? .semibold : .regular))
                                .foregroundStyle(selectedRange == range ? pal.onAccent : pal.flySubText)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(selectedRange == range ? pal.accentPrimary : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .fixedSize()
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 6).fill(pal.flyPillBg))

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        store.flyoutPinned.toggle()
                    }
                } label: {
                    Image(systemName: store.flyoutPinned ? "pin.fill" : "pin")
                        .font(.system(size: 11.5, weight: .medium))
                        .rotationEffect(.degrees(store.flyoutPinned ? 0 : 45))
                        .foregroundStyle(store.flyoutPinned ? pal.onAccent : pal.flyText)
                        .frame(width: 24, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(store.flyoutPinned ? pal.accentPrimary : pal.flyPillBg))
                }
                .buttonStyle(.plain)
                .help(store.t("PerfFlyoutPinTip"))

                Button {
                    onTakeScreenshot()
                } label: {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 11.5))
                        .foregroundStyle(pal.flyText)
                        .frame(width: 24, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pal.flyPillBg))
                }
                .buttonStyle(.plain)
                .help(store.t("BtnScreenshot"))

                Button {
                    onOpenSettings()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11.5))
                        .foregroundStyle(pal.flyText)
                        .frame(width: 24, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pal.flyPillBg))
                }
                .buttonStyle(.plain)
                .help(store.t("PerfBtnOpenSettings"))

                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(pal.flyText)
                        .frame(width: 24, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pal.flyPillBg))
                }
                .buttonStyle(.plain)
                .help(store.t("ShotClose"))
            }
            .padding(.bottom, 8)

            // Scrollable Telemetry Body
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 8) {
                    // 1. CPU Card + Per-Core Bars
                    flyCard(pal: pal) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text("CPU")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(pal.flyText)
                                Text(cpuHeaderDetail(snap: snap))
                                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                                    .foregroundStyle(Color(hex: MetricColorRules.generalColorHex(for: snap?.cpuPercent ?? 0, config: cfg)))
                                Spacer()
                                Text(snap?.cpuBrand ?? store.monitorService.cpuBrand)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(pal.flySubText)
                                    .lineLimit(1)
                            }

                            HistoryAreaChart(
                                points: history,
                                valueSelector: { $0.cpuPercent },
                                maxScale: 100,
                                strokeColor: Color(hex: MetricColorRules.generalColorHex(for: snap?.cpuPercent ?? 0, config: cfg)),
                                backgroundColor: pal.flyBg
                            )
                            .frame(height: 46)

                            Text(store.t("PerfPerCoreTitle"))
                                .font(.system(size: 11))
                                .foregroundStyle(pal.flySubText)

                            perCoreGrid(snap: snap, cfg: cfg, pal: pal)
                        }
                    }

                    // 2. RAM & GPU Side-by-Side Cards
                    HStack(spacing: 8) {
                        flyCard(pal: pal) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text("RAM")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(pal.flyText)
                                    Text(snap.map { String(format: "%.1f%%", $0.ramPercent) } ?? "--")
                                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(Color(hex: MetricColorRules.generalColorHex(for: snap?.ramPercent ?? 0, config: cfg)))
                                    Spacer()
                                }
                                Text(snap.map { String(format: "%.1f / %.1f GB", $0.ramUsedGb, $0.ramTotalGb) } ?? "--")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(pal.flySubText)

                                HistoryAreaChart(
                                    points: history,
                                    valueSelector: { $0.ramPercent },
                                    maxScale: 100,
                                    strokeColor: Color(hex: MetricColorRules.generalColorHex(for: snap?.ramPercent ?? 0, config: cfg)),
                                    backgroundColor: pal.flyBg
                                )
                                .frame(height: 40)
                            }
                        }

                        flyCard(pal: pal) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text("GPU")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(pal.flyText)
                                    if let gpu = snap?.gpuPercent {
                                        Text(String(format: "%.1f%%", gpu))
                                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(Color(hex: MetricColorRules.generalColorHex(for: gpu, config: cfg)))
                                    } else {
                                        Text("N/A")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(pal.flySubText)
                                    }
                                    Spacer()
                                }
                                Text(gpuDetailText(snap: snap))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(pal.flySubText)
                                    .lineLimit(1)

                                HistoryAreaChart(
                                    points: history,
                                    valueSelector: { $0.gpuPercent >= 0 ? $0.gpuPercent : 0 },
                                    maxScale: 100,
                                    strokeColor: Color(hex: MetricColorRules.generalColorHex(for: snap?.gpuPercent ?? 0, config: cfg)),
                                    backgroundColor: pal.flyBg
                                )
                                .frame(height: 40)
                            }
                        }
                    }

                    // 3. SSD & Network Strip
                    flyCard(pal: pal) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("SSD / Disk")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(pal.flyText)
                                Text(ssdDetailText(snap: snap))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(pal.flySubText)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Network")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(pal.flyText)
                                Text(netDetailText(snap: snap))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(pal.flySubText)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // 4. 24h Summary & MinimalAD Self Overhead
                    flyCard(pal: pal) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("MinimalAD")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(pal.flyText)
                                Spacer()
                                Text(snap.map { String(format: "CPU %.2f%% • RAM %.1f MB", $0.appCpuPercent, $0.appMemoryMb) } ?? "--")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(pal.flySubText)
                            }
                            Text(store.tf("PerfCpu24hFmt", snap?.cpu24hAvg ?? 0, snap?.cpu24hPeak ?? 0))
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(pal.flySubText)
                            Text(spikeSummaryText(cfg: cfg))
                                .font(.system(size: 10.5))
                                .foregroundStyle(pal.flySubText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    // 5. Top 10 Processes
                    flyCard(pal: pal) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 4) {
                                Text(store.t("PerfTopProcsTitle"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(pal.flyText)
                                Spacer()
                                HStack(spacing: 2) {
                                    ForEach(ProcTab.allCases, id: \.self) { tab in
                                        Button {
                                            selectedProcTab = tab
                                        } label: {
                                            Text(tab.rawValue)
                                                .font(.system(size: 10.5, weight: selectedProcTab == tab ? .semibold : .regular))
                                                .foregroundStyle(selectedProcTab == tab ? pal.onAccent : pal.flySubText)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2.5)
                                                .background(RoundedRectangle(cornerRadius: 5).fill(selectedProcTab == tab ? pal.accentPrimary : Color.clear))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(2)
                                .background(RoundedRectangle(cornerRadius: 6).fill(pal.flyPillBg))
                            }

                            let list = activeProcessList(snap: snap)
                            if list.isEmpty {
                                Text("--")
                                    .font(.system(size: 11))
                                    .foregroundStyle(pal.flySubText)
                                    .padding(.vertical, 4)
                            } else {
                                VStack(spacing: 3) {
                                    ForEach(list) { proc in
                                        HStack(spacing: 4) {
                                            Text(proc.isDevTool ? "\(proc.name) [DEV]" : proc.name)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(pal.flyText)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Spacer(minLength: 4)
                                            Text(String(format: "%.1f%%", proc.cpuPercent))
                                                .font(.system(size: 11).monospacedDigit())
                                                .foregroundStyle(Color(hex: MetricColorRules.generalColorHex(for: proc.cpuPercent, config: cfg)))
                                                .frame(width: 46, alignment: .trailing)
                                            Text(String(format: "%.0f MB", proc.memoryMb))
                                                .font(.system(size: 11).monospacedDigit())
                                                .foregroundStyle(pal.flySubText)
                                                .frame(width: 62, alignment: .trailing)
                                            Text(proc.totalDiskBytesPerSec > 0 ? MetricColorRules.formatCompactSpeed(proc.totalDiskBytesPerSec) + "/s" : "0")
                                                .font(.system(size: 11).monospacedDigit())
                                                .foregroundStyle(pal.flySubText)
                                                .frame(width: 58, alignment: .trailing)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.trailing, 2)
            }

            // Footer
            HStack {
                Button {
                    store.openActivityMonitor()
                } label: {
                    Text(store.t("PerfBtnActivityMonitor"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(pal.flyText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pal.flyPillBg))
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    onOpenSettings()
                } label: {
                    Text(store.t("PerfBtnOpenSettings"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(pal.flyText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pal.flyPillBg))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 8)
        }
        .padding(13)
        .frame(width: 476, height: 630)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(pal.flyBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(pal.flyBorder, lineWidth: 1)
                )
        )
    }

    @ViewBuilder
    private func flyCard<Content: View>(pal: ThemePalette, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(pal.flyCard)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(pal.flyBorder, lineWidth: 1)
                    )
            )
    }

    @ViewBuilder
    private func perCoreGrid(snap: PerformanceSnapshot?, cfg: PerformanceMonitorConfig, pal: ThemePalette) -> some View {
        let cores = snap?.perCoreCpuPercent ?? Array(repeating: Float(0), count: store.monitorService.logicalCoreCount)
        let colCount = min(max(cores.count, 1), cores.count > 12 ? 5 : 4)
        let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: colCount)

        LazyVGrid(columns: cols, spacing: 5) {
            ForEach(0..<cores.count, id: \.self) { idx in
                let pct = Double(cores[idx])
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("C\(idx)")
                            .font(.system(size: 10))
                            .foregroundStyle(pal.flySubText)
                        Spacer()
                        Text(String(format: "%.0f%%", pct))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(pal.flyText)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(pal.flyTrack)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color(hex: MetricColorRules.generalColorHex(for: pct, config: cfg)))
                                .frame(width: max(2, geo.size.width * CGFloat(min(max(pct / 100.0, 0), 1))))
                        }
                    }
                    .frame(height: 4)
                }
            }
        }
    }

    private func headerSubtitle(snap: PerformanceSnapshot?, cfg: PerformanceMonitorConfig) -> String {
        guard let snap else { return "-- • \(cfg.refreshIntervalMs)ms" }
        return "\(Self.timeFormatter.string(from: snap.capturedUtc)) • \(cfg.refreshIntervalMs)ms"
    }

    private func cpuHeaderDetail(snap: PerformanceSnapshot?) -> String {
        guard let snap else { return "--" }
        var parts = [String(format: "%.1f%%", snap.cpuPercent)]
        if let freq = snap.cpuFrequencyMhz {
            parts.append(String(format: "%.2f GHz", freq / 1000.0))
        }
        parts.append("\(store.monitorService.logicalCoreCount) cores")
        return parts.joined(separator: " • ")
    }

    private func gpuDetailText(snap: PerformanceSnapshot?) -> String {
        guard let snap else { return "--" }
        if let used = snap.gpuVramUsedMb, let total = snap.gpuVramTotalMb, total > 0 {
            return String(format: "Mem %.0f / %.0f MB", used, total)
        }
        if let used = snap.gpuVramUsedMb {
            return String(format: "Mem %.0f MB", used)
        }
        return snap.gpuName
    }

    private func ssdDetailText(snap: PerformanceSnapshot?) -> String {
        guard let snap else { return "--" }
        return "R \(MetricColorRules.formatBytesPerSec(snap.diskReadBytesPerSec))  W \(MetricColorRules.formatBytesPerSec(snap.diskWriteBytesPerSec))"
    }

    private func netDetailText(snap: PerformanceSnapshot?) -> String {
        guard let snap else { return "--" }
        return "↓ \(MetricColorRules.formatBytesPerSec(snap.netDownloadBytesPerSec))  ↑ \(MetricColorRules.formatBytesPerSec(snap.netUploadBytesPerSec))"
    }

    private func spikeSummaryText(cfg: PerformanceMonitorConfig) -> String {
        if let latest = store.spikeIncidents.first {
            let dev = latest.correlatedDevProcesses.isEmpty
                ? store.t("PerfNoDevCorr")
                : latest.correlatedDevProcesses.prefix(3).joined(separator: ", ")
            return store.tf(
                "PerfLastSpikeFmt",
                Self.timeFormatter.string(from: latest.startedUtc),
                latest.durationSeconds,
                latest.peakCpuPercent,
                dev
            )
        }
        return store.tf("PerfNoSpikesFmt", cfg.cpuAlertThreshold, cfg.cpuAlertDurationSeconds)
    }

    private func activeProcessList(snap: PerformanceSnapshot?) -> [ProcessMetricEntry] {
        guard let snap else { return [] }
        switch selectedProcTab {
        case .cpu: return snap.topCpuProcesses
        case .ram: return snap.topMemoryProcesses
        case .disk: return snap.topDiskProcesses
        }
    }
}

struct HistoryAreaChart: View {
    let points: [PerfHistoryPoint]
    let valueSelector: (PerfHistoryPoint) -> Float
    let maxScale: Float
    let strokeColor: Color
    let backgroundColor: Color

    var body: some View {
        Canvas { ctx, size in
            let bgRect = CGRect(origin: .zero, size: size)
            ctx.fill(Path(roundedRect: bgRect, cornerRadius: 6), with: .color(backgroundColor))

            guard points.count >= 2 else { return }
            let w = size.width
            let h = size.height
            let denom = CGFloat(points.count - 1)

            var linePath = Path()
            var areaPath = Path()

            for (i, pt) in points.enumerated() {
                let val = valueSelector(pt)
                let norm = CGFloat(min(max(val / maxScale, 0), 1))
                let x = w * CGFloat(i) / denom
                let y = h - 2 - norm * (h - 5)
                if i == 0 {
                    linePath.move(to: CGPoint(x: x, y: y))
                    areaPath.move(to: CGPoint(x: x, y: h))
                    areaPath.addLine(to: CGPoint(x: x, y: y))
                } else {
                    linePath.addLine(to: CGPoint(x: x, y: y))
                    areaPath.addLine(to: CGPoint(x: x, y: y))
                }
            }
            areaPath.addLine(to: CGPoint(x: w, y: h))
            areaPath.closeSubpath()

            ctx.fill(areaPath, with: .color(strokeColor.opacity(0.20)))
            ctx.stroke(linePath, with: .color(strokeColor), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
