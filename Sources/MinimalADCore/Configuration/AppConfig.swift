import Foundation

public enum PerfMetricKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case cpu = "Cpu"
    case ram = "Ram"
    case gpu = "Gpu"
    case ssd = "Ssd"
    case net = "Net"
    case app = "App"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .cpu: return "CPU"
        case .ram: return "RAM"
        case .gpu: return "GPU"
        case .ssd: return "SSD"
        case .net: return "NET"
        case .app: return "APP"
        }
    }
}

public enum BarDisplayMode: String, Codable, CaseIterable, Sendable {
    case compact = "Compact"
    case standard = "Standard"
    case graph = "Graph"
}

public enum BarPlacementMode: String, Codable, CaseIterable, Sendable {
    case menuBar = "MenuBar"
    case floatingDocked = "FloatingDocked"
    case iconOnly = "IconOnly"
}

public enum PerfThemeMode: String, Codable, CaseIterable, Sendable {
    case auto = "Auto"
    case light = "Light"
    case dark = "Dark"
}

public enum AppTheme: String, Codable, CaseIterable, Sendable {
    case light = "Light"
    case sunny = "Sunny"
    case dark = "Dark"
}

public enum AppLanguage: String, Codable, CaseIterable, Sendable {
    case enUS = "en-US"
    case zhCN = "zh-CN"
    case frFR = "fr-FR"
}

public struct ScreenshotHotkeyConfig: Codable, Equatable, Sendable {
    /// Carbon virtual key code (e.g. 0 = A, 122 = F1)
    public var keyCode: UInt32
    /// Carbon modifier mask (cmdKey = 256, shiftKey = 512, optionKey = 2048, controlKey = 4096)
    public var carbonModifiers: UInt32

    public static let cmdFlag: UInt32 = 1 << 8       // 256 (cmdKey)
    public static let shiftFlag: UInt32 = 1 << 9     // 512 (shiftKey)
    public static let optionFlag: UInt32 = 1 << 11   // 2048 (optionKey)
    public static let controlFlag: UInt32 = 1 << 12  // 4096 (controlKey)

    /// Default shortcut: Option+Command+A (reliable on all Mac keyboards without needing Fn)
    public static let `default` = ScreenshotHotkeyConfig(
        keyCode: 0, // kVK_ANSI_A
        carbonModifiers: optionFlag | cmdFlag
    )

    /// F1 convenience preset (matches MinimalAD Windows default)
    public static let f1Preset = ScreenshotHotkeyConfig(
        keyCode: 122, // kVK_F1
        carbonModifiers: 0
    )

    /// Default recording shortcut on macOS: Option+Command+R
    public static let recordingDefault = ScreenshotHotkeyConfig(
        keyCode: 15, // kVK_ANSI_R
        carbonModifiers: optionFlag | cmdFlag
    )

    /// Ctrl+F1 convenience preset (matches MinimalAD Windows recording default)
    public static let ctrlF1Preset = ScreenshotHotkeyConfig(
        keyCode: 122, // kVK_F1
        carbonModifiers: controlFlag
    )

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    public var isFunctionKey: Bool {
        Self.functionKeyMap[keyCode] != nil
    }

    public var hasRequiredModifier: Bool {
        (carbonModifiers & (Self.cmdFlag | Self.optionFlag | Self.controlFlag)) != 0
    }

    public var isAllowed: Bool {
        if isFunctionKey {
            return true
        }
        if Self.regularKeyMap[keyCode] != nil {
            return hasRequiredModifier
        }
        return false
    }

    public func matches(keyCode: UInt32, carbonModifiers: UInt32) -> Bool {
        let relevantMask = Self.cmdFlag | Self.shiftFlag | Self.optionFlag | Self.controlFlag
        return self.keyCode == keyCode && (self.carbonModifiers & relevantMask) == (carbonModifiers & relevantMask)
    }

    public var displayText: String {
        var result = ""
        if (carbonModifiers & Self.controlFlag) != 0 { result += "⌃" }
        if (carbonModifiers & Self.optionFlag) != 0 { result += "⌥" }
        if (carbonModifiers & Self.shiftFlag) != 0 { result += "⇧" }
        if (carbonModifiers & Self.cmdFlag) != 0 { result += "⌘" }
        result += Self.keyName(for: keyCode)
        return result
    }

    public static func keyName(for keyCode: UInt32) -> String {
        if let f = functionKeyMap[keyCode] { return f }
        if let r = regularKeyMap[keyCode] { return r }
        return "Key(\(keyCode))"
    }

    private static let functionKeyMap: [UInt32: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4",
        96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12",
        105: "F13", 107: "F14", 113: "F15", 106: "F16",
        64: "F17", 79: "F18", 80: "F19", 90: "F20"
    ]

    private static let regularKeyMap: [UInt32: String] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F",
        5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L",
        46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R",
        1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X",
        16: "Y", 6: "Z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4",
        23: "5", 22: "6", 26: "7", 28: "8", 25: "9"
    ]
}

public struct PerformanceMonitorConfig: Codable, Equatable, Sendable {
    public var enabled: Bool = true
    public var placementMode: BarPlacementMode = .menuBar
    public var displayMode: BarDisplayMode = .standard
    public var themeMode: PerfThemeMode = .auto

    /// Supported values: 500, 1000, 2000, 5000
    public var refreshIntervalMs: Int = 1000

    public var metricOrder: [PerfMetricKind] = [.cpu, .ram, .net, .gpu, .ssd, .app]

    /// Compact default for macOS menu bar: CPU, RAM, NET
    public var enabledMetrics: [PerfMetricKind] = [.cpu, .ram, .net]

    // Typography & spacing
    public var fontSize: Double = 11.0
    public var itemSpacing: Int = 10

    // Customizable threshold colors (HTML hex)
    public var colorLow: String = "#10B981"      // Green (0-49%)
    public var colorMedium: String = "#EAB308"   // Yellow (50-69%)
    public var colorHigh: String = "#F97316"     // Orange (70-89%)
    public var colorCritical: String = "#EF4444" // Red (90-100%)

    // High-CPU spike alert settings
    public var cpuAlertEnabled: Bool = true
    public var cpuAlertThreshold: Double = 85.0
    public var cpuAlertDurationSeconds: Int = 10
    public var cpuAlertCooldownSeconds: Int = 120

    // History retention (1, 6, 12, or 24 hours)
    public var historyRetentionHours: Int = 24

    // Launch at login
    public var launchAtLogin: Bool = false

    // Optional saved position when in FloatingDocked mode
    public var floatingX: Double? = nil
    public var floatingY: Double? = nil

    public init() {}

    public static func createDefault() -> PerformanceMonitorConfig {
        PerformanceMonitorConfig()
    }

    public mutating func normalize() {
        switch refreshIntervalMs {
        case ...500: refreshIntervalMs = 500
        case ...1500: refreshIntervalMs = 1000
        case ...3500: refreshIntervalMs = 2000
        default: refreshIntervalMs = 5000
        }

        switch historyRetentionHours {
        case ...1: historyRetentionHours = 1
        case ...6: historyRetentionHours = 6
        case ...12: historyRetentionHours = 12
        default: historyRetentionHours = 24
        }

        fontSize = min(max(fontSize, 8.0), 16.0)
        itemSpacing = min(max(itemSpacing, 2), 28)
        cpuAlertThreshold = min(max(cpuAlertThreshold, 10.0), 100.0)
        cpuAlertDurationSeconds = min(max(cpuAlertDurationSeconds, 1), 600)
        cpuAlertCooldownSeconds = min(max(cpuAlertCooldownSeconds, 10), 3600)

        colorLow = Self.normalizeHex(colorLow, fallback: "#10B981")
        colorMedium = Self.normalizeHex(colorMedium, fallback: "#EAB308")
        colorHigh = Self.normalizeHex(colorHigh, fallback: "#F97316")
        colorCritical = Self.normalizeHex(colorCritical, fallback: "#EF4444")

        var seen = Set<PerfMetricKind>()
        var distinctOrder: [PerfMetricKind] = []
        for kind in metricOrder where seen.insert(kind).inserted {
            distinctOrder.append(kind)
        }
        for kind in PerfMetricKind.allCases where seen.insert(kind).inserted {
            distinctOrder.append(kind)
        }
        metricOrder = distinctOrder

        var seenEnabled = Set<PerfMetricKind>()
        enabledMetrics = enabledMetrics.filter { seenEnabled.insert($0).inserted }
    }

    public func orderedEnabledMetrics() -> [PerfMetricKind] {
        var copy = self
        copy.normalize()
        let enabledSet = Set(copy.enabledMetrics)
        return copy.metricOrder.filter { enabledSet.contains($0) }
    }

    public static func normalizeHex(_ hex: String, fallback: String) -> String {
        var trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        if !trimmed.hasPrefix("#") {
            trimmed = "#" + trimmed
        }
        guard trimmed.count == 7 else { return fallback }
        let hexPart = trimmed.dropFirst()
        guard UInt32(hexPart, radix: 16) != nil else { return fallback }
        return trimmed.uppercased()
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public var performance: PerformanceMonitorConfig = .createDefault()
    public var theme: AppTheme = .light
    public var language: AppLanguage = .zhCN
    public var screenshotHotkey: ScreenshotHotkeyConfig = .default
    public var recordingHotkey: ScreenshotHotkeyConfig = .recordingDefault
    public var screenshotSelectActiveWindow: Bool = true
    public var screenshotSaveFolder: String? = nil
    public var recordingSaveFolder: String? = nil
    public var recordingMouseEffect: MouseEffect = .colors
    public var screenshotToolChoices: ToolChoices = ToolChoices()
    public var ocrLanguage: String? = nil
    public var autoCheckUpdates: Bool = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.performance = try container.decodeIfPresent(PerformanceMonitorConfig.self, forKey: .performance) ?? .createDefault()
        self.theme = try container.decodeIfPresent(AppTheme.self, forKey: .theme) ?? .light
        self.language = try container.decodeIfPresent(AppLanguage.self, forKey: .language) ?? .zhCN
        self.screenshotHotkey = try container.decodeIfPresent(ScreenshotHotkeyConfig.self, forKey: .screenshotHotkey) ?? .default
        self.recordingHotkey = try container.decodeIfPresent(ScreenshotHotkeyConfig.self, forKey: .recordingHotkey) ?? .recordingDefault
        self.screenshotSelectActiveWindow = try container.decodeIfPresent(Bool.self, forKey: .screenshotSelectActiveWindow) ?? true
        self.screenshotSaveFolder = try container.decodeIfPresent(String.self, forKey: .screenshotSaveFolder)
        self.recordingSaveFolder = try container.decodeIfPresent(String.self, forKey: .recordingSaveFolder)
        self.recordingMouseEffect = try container.decodeIfPresent(MouseEffect.self, forKey: .recordingMouseEffect) ?? .colors
        self.screenshotToolChoices = try container.decodeIfPresent(ToolChoices.self, forKey: .screenshotToolChoices) ?? ToolChoices()
        self.ocrLanguage = try container.decodeIfPresent(String.self, forKey: .ocrLanguage)
        self.autoCheckUpdates = try container.decodeIfPresent(Bool.self, forKey: .autoCheckUpdates) ?? true
    }

    public mutating func normalize() {
        performance.normalize()
        screenshotToolChoices.normalize()
        if !screenshotHotkey.isAllowed {
            screenshotHotkey = .default
        }
        if !recordingHotkey.isAllowed {
            recordingHotkey = .recordingDefault
        }
        if recordingHotkey == screenshotHotkey {
            recordingHotkey = (screenshotHotkey == .recordingDefault) ? .ctrlF1Preset : .recordingDefault
        }
        screenshotSaveFolder = SaveFolderResolver.normalizedForStorage(screenshotSaveFolder)
        recordingSaveFolder = SaveFolderResolver.normalizedForStorage(recordingSaveFolder)
    }
}
