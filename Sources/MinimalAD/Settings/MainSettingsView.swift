import SwiftUI
import AppKit
import MinimalADCore

struct MainSettingsView: View {
    @ObservedObject var store: AppStore
    let onPauseHotkey: () -> Void
    let onResumeHotkey: () -> Void

    private static let cachedLogoImage: NSImage? = {
        if let logoURL = Bundle.main.url(forResource: "AppLogo", withExtension: "png"),
           let nsImg = NSImage(contentsOf: logoURL) {
            return nsImg
        }
        return nil
    }()

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    @State private var visitedTabs: Set<Int> = []
    @State private var hotkeyFeedback: String = ""
    @State private var hotkeyFeedbackIsError: Bool = false
    @State private var folderError: String = ""
    @State private var hasScreenPermission: Bool = ScreenCaptureService.hasPermission()
    @State private var hasAccessibilityPermission: Bool = ScrollCaptureController.hasAccessibilityPermission()

    private var selectedTab: Int {
        store.selectedSettingsTab
    }

    private func isTabMounted(_ index: Int) -> Bool {
        selectedTab == index || visitedTabs.contains(index)
    }

    var body: some View {
        let pal = store.palette

        VStack(spacing: 0) {
            // Header
            headerBar(pal: pal)

            // Tab Strip
            HStack(spacing: 6) {
                tabButton(index: 0, title: store.t("TabPerfMonitor"), icon: "gauge.with.dots.needle.33percent", pal: pal)
                tabButton(index: 1, title: store.t("TabScreenshot"), icon: "camera.viewfinder", pal: pal)
                tabButton(index: 2, title: store.t("TabStartup"), icon: "power.circle", pal: pal)
                tabButton(index: 3, title: store.t("TabCleanup"), icon: "sparkles", pal: pal)
                tabButton(index: 4, title: store.t("TabDiskUsage"), icon: "internaldrive", pal: pal)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(pal.bgPrimary)

            Divider().overlay(pal.borderSubtle)

            // Content (lazily mounted on first visit and kept alive for instant tab switching)
            ZStack(alignment: .topLeading) {
                if isTabMounted(0) {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 12) {
                            performanceSettingsTab(pal: pal)
                        }
                        .padding(16)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .opacity(selectedTab == 0 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 0)
                    .accessibilityHidden(selectedTab != 0)
                    .zIndex(selectedTab == 0 ? 1 : 0)
                }

                if isTabMounted(1) {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 12) {
                            screenshotSettingsTab(pal: pal)
                        }
                        .padding(16)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .opacity(selectedTab == 1 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 1)
                    .accessibilityHidden(selectedTab != 1)
                    .zIndex(selectedTab == 1 ? 1 : 0)
                }

                if isTabMounted(2) {
                    StartupSettingsView(store: store, model: store.startupModel)
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .opacity(selectedTab == 2 ? 1 : 0)
                        .allowsHitTesting(selectedTab == 2)
                        .accessibilityHidden(selectedTab != 2)
                        .zIndex(selectedTab == 2 ? 1 : 0)
                }

                if isTabMounted(3) {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 12) {
                            CleanupSettingsView(store: store, model: store.cleanupModel)
                        }
                        .padding(16)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .opacity(selectedTab == 3 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 3)
                    .accessibilityHidden(selectedTab != 3)
                    .zIndex(selectedTab == 3 ? 1 : 0)
                }

                if isTabMounted(4) {
                    DiskUsageSettingsView(store: store, model: store.diskUsageModel)
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .opacity(selectedTab == 4 ? 1 : 0)
                        .allowsHitTesting(selectedTab == 4)
                        .accessibilityHidden(selectedTab != 4)
                        .zIndex(selectedTab == 4 ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(pal.bgPrimary)

            Divider().overlay(pal.borderSubtle)

            // Footer
            HStack(spacing: 10) {
                Text("v\(AppUpdater.currentVersion.description)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(pal.textMuted)

                if let rel = store.availableRelease {
                    Button {
                        store.openReleaseDownload()
                    } label: {
                        Text(store.tf("UpdateOpenRelease", rel.version.description))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(pal.onAccent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(RoundedRectangle(cornerRadius: 5).fill(pal.accentPrimary))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        Task { await store.checkForUpdates(silent: false) }
                    } label: {
                        let updateMsg = store.resolvedUpdateStatusMessage
                        Text(updateMsg.isEmpty ? store.t("UpdateCheck") : updateMsg)
                            .font(.system(size: 11))
                            .foregroundStyle(pal.accentText)
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isCheckingUpdate)
                }

                Divider().frame(height: 12)

                let footerMsg = store.resolvedStatusMessage
                Text(footerMsg.isEmpty ? store.t("FooterReady") : footerMsg)
                    .font(.system(size: 11.5))
                    .foregroundStyle(pal.textSecondary)
                    .lineLimit(1)
                Spacer()
                FooterTelemetryView(telemetry: store.telemetry, textColor: pal.textMuted)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(pal.bgCard)
        }
        .frame(minWidth: 740, minHeight: 580)
        .background(pal.bgPrimary)
        .preferredColorScheme(pal.isDark ? .dark : .light)
        .onAppear {
            visitedTabs.insert(store.selectedSettingsTab)
            hasScreenPermission = ScreenCaptureService.hasPermission()
            hasAccessibilityPermission = ScrollCaptureController.hasAccessibilityPermission()
            if store.selectedSettingsTab == 4 {
                store.diskUsageModel.cancelIdleRelease()
            }
        }
        .onChange(of: store.selectedSettingsTab) { oldTab, newTab in
            visitedTabs.insert(newTab)
            if oldTab == 1 && newTab != 1 {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
            if oldTab == 4 && newTab != 4 {
                store.diskUsageModel.scheduleIdleRelease()
            }
            if newTab == 1 {
                hasScreenPermission = ScreenCaptureService.hasPermission()
                hasAccessibilityPermission = ScrollCaptureController.hasAccessibilityPermission()
            } else if newTab == 4 {
                store.diskUsageModel.prepareForDisplay(store: store)
            }
        }
        .onChange(of: store.config.language) { _, _ in
            hotkeyFeedback = ""
            folderError = ""
        }
    }

    // MARK: - Header

    private func headerBar(pal: ThemePalette) -> some View {
        HStack(spacing: 10) {
            appLogoBadge(pal: pal)

            VStack(alignment: .leading, spacing: 1) {
                Text("MinimalAD")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(pal.textPrimary)
                Text(store.t("HeaderSubtitle"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(pal.textSecondary)
            }

            Spacer()

            // Quick Screenshot button
            Button {
                store.onRequestScreenshot?()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "camera.viewfinder")
                    Text("\(store.t("BtnScreenshot")) (\(store.config.screenshotHotkey.displayText))")
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(pal.secondaryButtonFg)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
            }
            .buttonStyle(.plain)

            // Quick Record / Stop Recording button
            Button {
                store.onRequestRecording?()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: store.isRecording ? "stop.circle.fill" : "record.circle")
                        .foregroundStyle(store.isRecording ? Color(hex: "#F5222D") : pal.secondaryButtonFg)
                    Text(store.isRecording
                         ? store.t("BtnStopRecord")
                         : "\(store.t("BtnRecord")) (\(store.config.recordingHotkey.displayText))")
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(pal.secondaryButtonFg)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
            }
            .buttonStyle(.plain)

            // Open Detail Panel button
            Button {
                store.onRequestToggleFlyout?()
            } label: {
                Text(store.t("PerfBtnOpenPanel"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(pal.secondaryButtonFg)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
            }
            .buttonStyle(.plain)

            // Language Picker (English / 简体中文 / Français)
            Menu {
                ForEach(AppLanguage.allCases, id: \.self) { lang in
                    Button {
                        store.updateConfig { $0.language = lang }
                    } label: {
                        HStack {
                            Text(L10n.languageDisplayName(lang))
                            if store.config.language == lang {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "globe")
                    Text(L10n.languageShortCode(store.config.language))
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(pal.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(pal.bgPrimary))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(pal.borderSubtle, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // Theme Picker (Light / Sunny / Dark)
            Menu {
                ForEach(AppTheme.allCases, id: \.self) { theme in
                    Button {
                        store.updateConfig { $0.theme = theme }
                    } label: {
                        HStack {
                            Text(themeTitle(theme))
                            if store.config.theme == theme {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "paintpalette")
                    Text(themeTitle(store.config.theme))
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(pal.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(pal.bgPrimary))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(pal.borderSubtle, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(pal.bgCard)
    }

    private func tabButton(index: Int, title: String, icon: String, pal: ThemePalette) -> some View {
        let active = selectedTab == index
        return Button {
            if store.selectedSettingsTab != index {
                store.selectedSettingsTab = index
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 12.5, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? pal.selectedFg : pal.textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(active ? pal.selectedBg : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Tab 1: Performance Monitor Settings

    @ViewBuilder
    private func performanceSettingsTab(pal: ThemePalette) -> some View {
        let perf = store.config.performance

        // Overview & General Options
        settingsCard(pal: pal) {
            VStack(alignment: .leading, spacing: 10) {
                Text(store.t("PerfSetTitle"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(pal.textPrimary)
                Text(store.t("PerfSetDesc"))
                    .font(.system(size: 12))
                    .foregroundStyle(pal.textSecondary)

                HStack(spacing: 20) {
                    Toggle(store.t("PerfSetEnable"), isOn: Binding(
                        get: { perf.enabled },
                        set: { v in store.updateConfig { $0.performance.enabled = v } }
                    ))
                    .toggleStyle(.checkbox)

                    Toggle(store.t("PerfSetAutoStart"), isOn: Binding(
                        get: { perf.launchAtLogin },
                        set: { v in store.updateConfig { $0.performance.launchAtLogin = v } }
                    ))
                    .toggleStyle(.checkbox)

                    Toggle(store.t("UpdateAutoCheck"), isOn: Binding(
                        get: { store.config.autoCheckUpdates },
                        set: { v in store.updateConfig { $0.autoCheckUpdates = v } }
                    ))
                    .toggleStyle(.checkbox)
                    .help(store.t("UpdateAutoCheckHint"))
                }
                .foregroundStyle(pal.textPrimary)

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    GridRow {
                        Text(store.t("PerfSetPlacementLabel"))
                            .foregroundStyle(pal.textSecondary)
                        Picker("", selection: Binding(
                            get: { perf.placementMode },
                            set: { v in store.updateConfig { $0.performance.placementMode = v } }
                        )) {
                            Text(store.t("PerfPlaceMenuBar")).tag(BarPlacementMode.menuBar)
                            Text(store.t("PerfPlaceFloating")).tag(BarPlacementMode.floatingDocked)
                            Text(store.t("PerfPlaceIconOnly")).tag(BarPlacementMode.iconOnly)
                        }
                        .labelsHidden()
                        .frame(width: 180)

                        Text(store.t("PerfSetDisplayModeLabel"))
                            .foregroundStyle(pal.textSecondary)
                        Picker("", selection: Binding(
                            get: { perf.displayMode },
                            set: { v in store.updateConfig { $0.performance.displayMode = v } }
                        )) {
                            Text("Compact").tag(BarDisplayMode.compact)
                            Text("Standard (Bars)").tag(BarDisplayMode.standard)
                            Text("Graph (Sparkline)").tag(BarDisplayMode.graph)
                        }
                        .labelsHidden()
                        .frame(width: 170)
                    }

                    GridRow {
                        Text(store.t("PerfSetIntervalLabel"))
                            .foregroundStyle(pal.textSecondary)
                        Picker("", selection: Binding(
                            get: { perf.refreshIntervalMs },
                            set: { v in store.updateConfig { $0.performance.refreshIntervalMs = v } }
                        )) {
                            Text("500 ms").tag(500)
                            Text("1000 ms").tag(1000)
                            Text("2000 ms").tag(2000)
                            Text("5000 ms").tag(5000)
                        }
                        .labelsHidden()
                        .frame(width: 180)

                        Text(store.t("PerfSetThemeLabel"))
                            .foregroundStyle(pal.textSecondary)
                        Picker("", selection: Binding(
                            get: { perf.themeMode },
                            set: { v in store.updateConfig { $0.performance.themeMode = v } }
                        )) {
                            Text(store.t("PerfThemeAuto")).tag(PerfThemeMode.auto)
                            Text(store.t("ThemeLight")).tag(PerfThemeMode.light)
                            Text(store.t("ThemeDark")).tag(PerfThemeMode.dark)
                        }
                        .labelsHidden()
                        .frame(width: 170)
                    }

                    GridRow {
                        Text(store.t("PerfSetRetentionLabel"))
                            .foregroundStyle(pal.textSecondary)
                        Picker("", selection: Binding(
                            get: { perf.historyRetentionHours },
                            set: { v in store.updateConfig { $0.performance.historyRetentionHours = v } }
                        )) {
                            Text("1h").tag(1)
                            Text("6h").tag(6)
                            Text("12h").tag(12)
                            Text("24h").tag(24)
                        }
                        .labelsHidden()
                        .frame(width: 180)
                    }
                }
                .font(.system(size: 12))
            }
        }

        // Visible Metrics & Display Order + Style/Colors Side by Side
        HStack(alignment: .top, spacing: 12) {
            settingsCard(pal: pal) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(store.t("PerfSetMetricsTitle"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(pal.textPrimary)
                    Text(store.t("PerfSetMetricsHint"))
                        .font(.system(size: 11))
                        .foregroundStyle(pal.textSecondary)

                    VStack(spacing: 4) {
                        ForEach(Array(perf.metricOrder.enumerated()), id: \.element) { idx, kind in
                            let isEnabled = perf.enabledMetrics.contains(kind)
                            HStack(spacing: 8) {
                                Toggle(metricLabel(kind), isOn: Binding(
                                    get: { isEnabled },
                                    set: { checked in
                                        store.updateConfig { cfg in
                                            if checked {
                                                if !cfg.performance.enabledMetrics.contains(kind) {
                                                    cfg.performance.enabledMetrics.append(kind)
                                                }
                                            } else {
                                                cfg.performance.enabledMetrics.removeAll { $0 == kind }
                                            }
                                        }
                                    }
                                ))
                                .toggleStyle(.checkbox)
                                .foregroundStyle(pal.textPrimary)

                                Spacer()

                                Button {
                                    moveMetric(at: idx, delta: -1)
                                } label: {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 22, height: 20)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(pal.secondaryButtonBg))
                                }
                                .buttonStyle(.plain)
                                .disabled(idx == 0)

                                Button {
                                    moveMetric(at: idx, delta: 1)
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 22, height: 20)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(pal.secondaryButtonBg))
                                }
                                .buttonStyle(.plain)
                                .disabled(idx == perf.metricOrder.count - 1)
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(pal.bgPrimary))
                        }
                    }
                }
            }

            settingsCard(pal: pal) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(store.t("PerfSetStyleTitle"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(pal.textPrimary)

                    HStack {
                        Text("\(store.t("PerfSetFontSizeLabel")) \(Int(perf.fontSize)) pt")
                            .font(.system(size: 12))
                            .foregroundStyle(pal.textSecondary)
                            .frame(width: 110, alignment: .leading)
                        Slider(value: Binding(
                            get: { perf.fontSize },
                            set: { v in store.updateConfig { $0.performance.fontSize = round(v) } }
                        ), in: 8...16, step: 1)
                    }

                    HStack {
                        Text("\(store.t("PerfSetSpacingLabel")) \(perf.itemSpacing) pt")
                            .font(.system(size: 12))
                            .foregroundStyle(pal.textSecondary)
                            .frame(width: 110, alignment: .leading)
                        Slider(value: Binding(
                            get: { Double(perf.itemSpacing) },
                            set: { v in store.updateConfig { $0.performance.itemSpacing = Int(round(v)) } }
                        ), in: 2...24, step: 1)
                    }

                    Divider().overlay(pal.borderSubtle)

                    colorRow(label: store.t("PerfSetColorLow"), hex: perf.colorLow, pal: pal) { hex in
                        store.updateConfig { $0.performance.colorLow = hex }
                    }
                    colorRow(label: store.t("PerfSetColorMed"), hex: perf.colorMedium, pal: pal) { hex in
                        store.updateConfig { $0.performance.colorMedium = hex }
                    }
                    colorRow(label: store.t("PerfSetColorHigh"), hex: perf.colorHigh, pal: pal) { hex in
                        store.updateConfig { $0.performance.colorHigh = hex }
                    }
                    colorRow(label: store.t("PerfSetColorCrit"), hex: perf.colorCritical, pal: pal) { hex in
                        store.updateConfig { $0.performance.colorCritical = hex }
                    }
                }
            }
        }

        // High-CPU Spike Alert Card
        settingsCard(pal: pal) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(store.t("PerfSetAlertTitle"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(pal.textPrimary)
                    Spacer()
                    if !store.spikeIncidents.isEmpty {
                        Button(store.t("PerfBtnClearSpikes")) {
                            store.clearSpikeLog()
                        }
                        .font(.system(size: 11.5))
                        .buttonStyle(.plain)
                        .foregroundStyle(pal.accentText)
                    }
                }

                Toggle(store.t("PerfSetAlertEnable"), isOn: Binding(
                    get: { perf.cpuAlertEnabled },
                    set: { v in store.updateConfig { $0.performance.cpuAlertEnabled = v } }
                ))
                .toggleStyle(.checkbox)
                .foregroundStyle(pal.textPrimary)

                HStack(spacing: 16) {
                    HStack(spacing: 6) {
                        Text(store.t("PerfSetThresholdLabel"))
                            .font(.system(size: 12))
                            .foregroundStyle(pal.textSecondary)
                        Stepper(
                            "\(Int(perf.cpuAlertThreshold))%",
                            value: Binding(
                                get: { perf.cpuAlertThreshold },
                                set: { v in store.updateConfig { $0.performance.cpuAlertThreshold = v } }
                            ),
                            in: 20...100,
                            step: 5
                        )
                        .font(.system(size: 12).monospacedDigit())
                    }

                    HStack(spacing: 6) {
                        Text(store.t("PerfSetDurationLabel"))
                            .font(.system(size: 12))
                            .foregroundStyle(pal.textSecondary)
                        Stepper(
                            "\(perf.cpuAlertDurationSeconds)s",
                            value: Binding(
                                get: { perf.cpuAlertDurationSeconds },
                                set: { v in store.updateConfig { $0.performance.cpuAlertDurationSeconds = v } }
                            ),
                            in: 3...120,
                            step: 1
                        )
                        .font(.system(size: 12).monospacedDigit())
                    }
                }
                .foregroundStyle(pal.textPrimary)

                if !store.spikeIncidents.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(store.spikeIncidents.prefix(5)) { inc in
                            HStack {
                                Text(formatTime(inc.startedUtc))
                                    .frame(width: 68, alignment: .leading)
                                Text(String(format: "%.0fs", inc.durationSeconds))
                                    .frame(width: 44, alignment: .trailing)
                                Text(String(format: "%.1f%%", inc.peakCpuPercent))
                                    .frame(width: 54, alignment: .trailing)
                                    .foregroundStyle(Color(hex: perf.colorCritical))
                                Text(inc.correlatedDevProcesses.isEmpty ? inc.topProcesses.prefix(3).joined(separator: ", ") : inc.correlatedDevProcesses.joined(separator: ", "))
                                    .lineLimit(1)
                                    .foregroundStyle(pal.textSecondary)
                                Spacer()
                            }
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(pal.textPrimary)
                            .padding(.vertical, 3)
                            .padding(.horizontal, 6)
                            .background(RoundedRectangle(cornerRadius: 5).fill(pal.bgPrimary))
                        }
                    }
                }
            }
        }

        // Bottom Actions
        HStack(spacing: 10) {
            Button {
                store.exportHistoryCsv()
            } label: {
                Text(store.t("PerfBtnExportCsv"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(pal.secondaryButtonFg)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
            }
            .buttonStyle(.plain)

            Button {
                store.restorePerformanceDefaults()
            } label: {
                Text(store.t("PerfBtnRestoreDefault"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(pal.secondaryButtonFg)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                store.openActivityMonitor()
            } label: {
                Text(store.t("PerfBtnActivityMonitor"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(pal.secondaryButtonFg)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Tab 2: Capture Settings (Screenshot & Screen Recording)

    @ViewBuilder
    private func screenshotSettingsTab(pal: ThemePalette) -> some View {
        // Shortcuts Card (Screenshot + Active Window Selection + Recording)
        settingsCard(pal: pal) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(pal.accentPrimary)
                        .frame(width: 28, height: 28)
                        .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
                    Text(store.t("HotkeysTitle"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(pal.textPrimary)
                    Spacer()
                }

                // Screenshot Hotkey
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(store.t("ShotHotkeyLabel"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(pal.textSecondary)
                        Spacer()
                        Text(store.hotkeyRegistered ? store.t("ShotHotkeyActive") : store.t("ShotHotkeyInUse"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(store.hotkeyRegistered ? pal.badgeOkFg : pal.badgeWarnFg)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(store.hotkeyRegistered ? pal.badgeOkBg : pal.badgeWarnBg))
                    }

                    HStack(spacing: 10) {
                        HotkeyRecorderView(
                            currentHotkey: store.config.screenshotHotkey,
                            placeholderText: store.t("ShotHotkeyClickToRecord"),
                            onRecordingChanged: { recording in
                                if recording {
                                    onPauseHotkey()
                                } else {
                                    onResumeHotkey()
                                }
                            },
                            onHotkeyCaptured: { candidate in
                                if !candidate.isAllowed {
                                    hotkeyFeedback = store.t("ShotHotkeyNotAllowed")
                                    hotkeyFeedbackIsError = true
                                    onResumeHotkey()
                                } else if candidate == store.config.recordingHotkey {
                                    hotkeyFeedback = store.t("HotkeysSame")
                                    hotkeyFeedbackIsError = true
                                    onResumeHotkey()
                                } else if !store.applyHotkey(candidate) {
                                    hotkeyFeedback = store.t("ShotHotkeyInUse")
                                    hotkeyFeedbackIsError = true
                                    onResumeHotkey()
                                } else {
                                    hotkeyFeedback = "\(store.t("ShotHotkeyActive")): \(candidate.displayText)"
                                    hotkeyFeedbackIsError = false
                                    onResumeHotkey()
                                }
                            }
                        )
                        .frame(width: 170, height: 32)

                        Button {
                            applyScreenshotPreset(.default)
                        } label: {
                            Text(store.t("ShotHotkeyDefault"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(pal.secondaryButtonFg)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                        }
                        .buttonStyle(.plain)

                        Button {
                            applyScreenshotPreset(.f1Preset)
                        } label: {
                            Text(store.t("ShotHotkeyF1"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(pal.secondaryButtonFg)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                        }
                        .buttonStyle(.plain)
                    }

                    Toggle(store.t("ShotSelectWindow"), isOn: Binding(
                        get: { store.config.screenshotSelectActiveWindow },
                        set: { v in store.updateConfig { $0.screenshotSelectActiveWindow = v } }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12.5))
                    .foregroundStyle(pal.textPrimary)
                    .padding(.top, 2)
                }

                Divider().overlay(pal.borderSubtle)

                // Screen Recording Hotkey
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(store.t("RecordHotkeyLabel"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(pal.textSecondary)
                        Spacer()
                        Text(store.recordingHotkeyRegistered ? store.t("ShotHotkeyActive") : store.t("ShotHotkeyInUse"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(store.recordingHotkeyRegistered ? pal.badgeOkFg : pal.badgeWarnFg)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(store.recordingHotkeyRegistered ? pal.badgeOkBg : pal.badgeWarnBg))
                    }

                    HStack(spacing: 10) {
                        HotkeyRecorderView(
                            currentHotkey: store.config.recordingHotkey,
                            placeholderText: store.t("ShotHotkeyClickToRecord"),
                            onRecordingChanged: { recording in
                                if recording {
                                    onPauseHotkey()
                                } else {
                                    onResumeHotkey()
                                }
                            },
                            onHotkeyCaptured: { candidate in
                                if !candidate.isAllowed {
                                    hotkeyFeedback = store.t("ShotHotkeyNotAllowed")
                                    hotkeyFeedbackIsError = true
                                    onResumeHotkey()
                                } else if candidate == store.config.screenshotHotkey {
                                    hotkeyFeedback = store.t("HotkeysSame")
                                    hotkeyFeedbackIsError = true
                                    onResumeHotkey()
                                } else if !store.applyRecordingHotkey(candidate) {
                                    hotkeyFeedback = store.t("RecordHotkeyInUse")
                                    hotkeyFeedbackIsError = true
                                    onResumeHotkey()
                                } else {
                                    hotkeyFeedback = "\(store.t("ShotHotkeyActive")): \(candidate.displayText)"
                                    hotkeyFeedbackIsError = false
                                    onResumeHotkey()
                                }
                            }
                        )
                        .frame(width: 170, height: 32)

                        Button {
                            applyRecordingPreset(.recordingDefault)
                        } label: {
                            Text(store.t("RecordHotkeyDefault"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(pal.secondaryButtonFg)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                        }
                        .buttonStyle(.plain)

                        Button {
                            applyRecordingPreset(.ctrlF1Preset)
                        } label: {
                            Text(store.t("RecordHotkeyCtrlF1"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(pal.secondaryButtonFg)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text(store.t("ShotHotkeyHint"))
                    .font(.system(size: 12))
                    .foregroundStyle(pal.textSecondary)

                if !hotkeyFeedback.isEmpty {
                    Text(hotkeyFeedback)
                        .font(.system(size: 11.5))
                        .foregroundStyle(hotkeyFeedbackIsError ? pal.badgeWarnFg : pal.badgeOkFg)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(hotkeyFeedbackIsError ? pal.badgeWarnBg : pal.badgeOkBg))
                }
            }
        }

        // Save Folders Card
        settingsCard(pal: pal) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(pal.accentPrimary)
                        .frame(width: 28, height: 28)
                        .background(RoundedRectangle(cornerRadius: 7).fill(pal.secondaryButtonBg))
                    Text(store.t("SaveFolderTitle"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(pal.textPrimary)
                    Spacer()
                }

                folderRow(
                    label: store.t("SaveFolderScreenshots"),
                    path: SaveFolderResolver.chosenPath(configuredPath: store.config.screenshotSaveFolder),
                    pal: pal,
                    onChange: { chooseSaveFolder(forRecordings: false) },
                    onDefault: { applySaveFolder(SaveFolderResolver.desktopPath, forRecordings: false) }
                )

                folderRow(
                    label: store.t("SaveFolderRecordings"),
                    path: SaveFolderResolver.chosenPath(configuredPath: store.config.recordingSaveFolder),
                    pal: pal,
                    onChange: { chooseSaveFolder(forRecordings: true) },
                    onDefault: { applySaveFolder(SaveFolderResolver.desktopPath, forRecordings: true) }
                )

                Text(store.t("SaveFolderHint"))
                    .font(.system(size: 12))
                    .foregroundStyle(pal.textSecondary)

                if !folderError.isEmpty {
                    Text(folderError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(pal.badgeWarnFg)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pal.badgeWarnBg))
                }
            }
        }

        // Screen Recording Permission Card
        settingsCard(pal: pal) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(store.t("ShotPermTitle"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(pal.textPrimary)
                    Spacer()
                    Text(hasScreenPermission ? store.t("ShotPermGranted") : store.t("ShotPermDenied"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(hasScreenPermission ? pal.badgeOkFg : pal.badgeWarnFg)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 6).fill(hasScreenPermission ? pal.badgeOkBg : pal.badgeWarnBg))
                }

                HStack(spacing: 10) {
                    if !hasScreenPermission {
                        Button {
                            _ = ScreenCaptureService.requestPermission()
                            hasScreenPermission = ScreenCaptureService.hasPermission()
                        } label: {
                            Text(store.t("ShotPermRequest"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(pal.onAccent)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(pal.accentPrimary))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        ScreenCaptureService.openPrivacySettings()
                    } label: {
                        Text(store.t("ShotPermOpenSettings"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(pal.secondaryButtonFg)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                    }
                    .buttonStyle(.plain)

                    if !hasScreenPermission {
                        Button {
                            AppDelegate.relaunchApp()
                        } label: {
                            Text(store.t("ShotPermRelaunch"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(pal.secondaryButtonFg)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    Button {
                        hasScreenPermission = ScreenCaptureService.hasPermission()
                        hasAccessibilityPermission = ScrollCaptureController.hasAccessibilityPermission()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12))
                            .foregroundStyle(pal.textSecondary)
                            .padding(6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(pal.bgPrimary))
                    }
                    .buttonStyle(.plain)
                }

                Divider().overlay(pal.borderSubtle)

                HStack {
                    Text(store.t("ShotAxPermTitle"))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(pal.textPrimary)
                    Spacer()
                    Text(hasAccessibilityPermission ? store.t("ShotAxPermGranted") : store.t("ShotAxPermDenied"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(hasAccessibilityPermission ? pal.badgeOkFg : pal.badgeInfoFg)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 6).fill(hasAccessibilityPermission ? pal.badgeOkBg : pal.badgeInfoBg))
                }

                HStack(spacing: 10) {
                    if !hasAccessibilityPermission {
                        Button {
                            ScrollCaptureController.requestAccessibilityPermission()
                            hasAccessibilityPermission = ScrollCaptureController.hasAccessibilityPermission()
                        } label: {
                            Text(store.t("ShotPermRequest"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(pal.onAccent)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(pal.accentPrimary))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        ScrollCaptureController.openAccessibilitySettings()
                    } label: {
                        Text(store.t("ShotPermOpenSettings"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(pal.secondaryButtonFg)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        // Annotation Tools Overview Card
        settingsCard(pal: pal) {
            VStack(alignment: .leading, spacing: 10) {
                Text(store.t("ShotSettingsTitle"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(pal.textPrimary)

                Text(store.t("ShotFeaturesSummary"))
                    .font(.system(size: 12))
                    .foregroundStyle(pal.textSecondary)

                let toolList: [(String, String)] = [
                    ("record.circle", store.t("BtnRecord")),
                    ("square.on.circle", store.t("ShotShape")),
                    ("arrow.up.right", store.t("ShotLine")),
                    ("pencil.tip", store.t("ShotPencil")),
                    ("highlighter", store.t("ShotMarker")),
                    ("checkerboard.rectangle", store.t("ShotMosaic")),
                    ("aqi.medium", store.t("ShotBlur")),
                    ("textformat", store.t("ShotText")),
                    ("eraser", store.t("ShotEraser")),
                    ("eyedropper", store.t("ShotPicker")),
                    ("doc.text.viewfinder", store.t("ShotOcr")),
                    ("arrow.down.to.line.compact", store.t("ShotScroll")),
                    ("pin.fill", store.t("ShotPin"))
                ]

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(toolList, id: \.1) { symbol, label in
                        HStack(spacing: 6) {
                            Image(systemName: symbol)
                                .foregroundStyle(pal.accentPrimary)
                                .frame(width: 18)
                            Text(label)
                                .font(.system(size: 11.5))
                                .foregroundStyle(pal.textPrimary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pal.bgPrimary))
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func applyScreenshotPreset(_ preset: ScreenshotHotkeyConfig) {
        if preset == store.config.recordingHotkey {
            hotkeyFeedback = store.t("HotkeysSame")
            hotkeyFeedbackIsError = true
        } else if store.applyHotkey(preset) {
            hotkeyFeedback = ""
            hotkeyFeedbackIsError = false
        } else {
            hotkeyFeedback = store.t("ShotHotkeyInUse")
            hotkeyFeedbackIsError = true
        }
    }

    private func applyRecordingPreset(_ preset: ScreenshotHotkeyConfig) {
        if preset == store.config.screenshotHotkey {
            hotkeyFeedback = store.t("HotkeysSame")
            hotkeyFeedbackIsError = true
        } else if store.applyRecordingHotkey(preset) {
            hotkeyFeedback = ""
            hotkeyFeedbackIsError = false
        } else {
            hotkeyFeedback = store.t("RecordHotkeyInUse")
            hotkeyFeedbackIsError = true
        }
    }

    private func folderRow(
        label: String,
        path: String,
        pal: ThemePalette,
        onChange: @escaping () -> Void,
        onDefault: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(pal.textSecondary)
            HStack(spacing: 8) {
                Text(path)
                    .font(.system(size: 12))
                    .foregroundStyle(pal.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(pal.bgPrimary)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(pal.borderSubtle, lineWidth: 1))
                    )

                Button(action: onChange) {
                    Text(store.t("SaveFolderChange"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(pal.secondaryButtonFg)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                }
                .buttonStyle(.plain)

                Button(action: onDefault) {
                    Text(store.t("SaveFolderDefault"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(pal.secondaryButtonFg)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func chooseSaveFolder(forRecordings: Bool) {
        let current = forRecordings ? store.config.recordingSaveFolder : store.config.screenshotSaveFolder
        let panel = NSOpenPanel()
        panel.title = store.t(forRecordings ? "SaveFolderRecordings" : "SaveFolderScreenshots")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = SaveFolderResolver.currentURL(configuredPath: current)

        if panel.runModal() == .OK, let url = panel.url {
            applySaveFolder(url.path, forRecordings: forRecordings)
        }
    }

    private func applySaveFolder(_ path: String, forRecordings: Bool) {
        guard SaveFolderResolver.isWritable(directory: path) else {
            folderError = store.tf("SaveFolderNotWritableFmt", path)
            return
        }
        folderError = ""
        store.updateConfig { cfg in
            if forRecordings {
                cfg.recordingSaveFolder = path
            } else {
                cfg.screenshotSaveFolder = path
            }
        }
    }

    @ViewBuilder
    private func appLogoBadge(pal: ThemePalette) -> some View {
        if let nsImg = Self.cachedLogoImage {
            Image(nsImage: nsImg)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 36, height: 36)
        } else if let appIcon = NSApp.applicationIconImage, appIcon.size.width > 0 {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 36, height: 36)
        } else {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(pal.accentPrimary)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 8).fill(pal.selectedBg))
        }
    }

    @ViewBuilder
    private func settingsCard<Content: View>(pal: ThemePalette, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(pal.bgCard)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(pal.borderSubtle, lineWidth: 1))
            )
    }

    private func colorRow(label: String, hex: String, pal: ThemePalette, onChange: @escaping (String) -> Void) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(pal.textSecondary)
            Spacer()
            Text(hex)
                .font(.system(size: 11).monospaced())
                .foregroundStyle(pal.textMuted)
            ColorPicker("", selection: Binding(
                get: { Color(hex: hex) },
                set: { newColor in
                    if let ns = NSColor(newColor).usingColorSpace(.sRGB) {
                        let r = Int(round(ns.redComponent * 255))
                        let g = Int(round(ns.greenComponent * 255))
                        let b = Int(round(ns.blueComponent * 255))
                        onChange(String(format: "#%02X%02X%02X", r, g, b))
                    }
                }
            ), supportsOpacity: false)
            .labelsHidden()
        }
    }

    private func moveMetric(at index: Int, delta: Int) {
        let target = index + delta
        let count = store.config.performance.metricOrder.count
        guard target >= 0 && target < count else { return }
        store.updateConfig { cfg in
            let item = cfg.performance.metricOrder.remove(at: index)
            cfg.performance.metricOrder.insert(item, at: target)
        }
    }

    private func metricLabel(_ kind: PerfMetricKind) -> String {
        switch kind {
        case .cpu: return "CPU"
        case .ram: return "RAM"
        case .gpu: return "GPU"
        case .ssd: return "SSD / Disk"
        case .net: return "Network"
        case .app: return "MinimalAD (App)"
        }
    }

    private func themeTitle(_ theme: AppTheme) -> String {
        switch theme {
        case .light: return store.t("ThemeLight")
        case .sunny: return store.t("ThemeSunny")
        case .dark: return store.t("ThemeDark")
        }
    }

    private func formatTime(_ date: Date) -> String {
        Self.timeFormatter.string(from: date)
    }
}

private struct FooterTelemetryView: View {
    @ObservedObject var telemetry: TelemetryStore
    let textColor: Color

    var body: some View {
        if let snap = telemetry.latestSnapshot {
            Text(String(format: "CPU %.0f%% • RAM %.0f%% • MinimalAD %.1f MB", snap.cpuPercent, snap.ramPercent, snap.appMemoryMb))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(textColor)
        }
    }
}
