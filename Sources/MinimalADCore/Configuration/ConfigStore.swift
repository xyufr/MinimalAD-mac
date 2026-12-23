import Foundation

public final class ConfigStore: @unchecked Sendable {
    public let configURL: URL
    public let spikeLogURL: URL

    public init(directory: URL? = nil) {
        let baseDir: URL
        if let directory {
            baseDir = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            baseDir = appSupport.appendingPathComponent("MinimalAD", isDirectory: true)
        }
        self.configURL = baseDir.appendingPathComponent("config.json")
        self.spikeLogURL = baseDir.appendingPathComponent("cpu-spikes.jsonl")
    }

    public func load() -> AppConfig {
        guard let data = try? Data(contentsOf: configURL),
              var decoded = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            var defaults = AppConfig()
            defaults.normalize()
            return defaults
        }
        decoded.normalize()
        return decoded
    }

    @discardableResult
    public func save(_ config: AppConfig) -> Bool {
        var copy = config
        copy.normalize()
        do {
            try FileManager.default.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(copy)
            try data.write(to: configURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
