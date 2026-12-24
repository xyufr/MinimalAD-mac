import Foundation

/// Resolves user-selected save folders for screenshots and screen recordings,
/// falling back to the user's Desktop when unset or unavailable.
public enum SaveFolderResolver {
    public static var desktopURL: URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)
    }

    public static var desktopPath: String {
        desktopURL.path
    }

    /// The configured path for display (falls back to Desktop when nil/empty).
    public static func chosenPath(configuredPath: String?) -> String {
        if let raw = configuredPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        return desktopPath
    }

    /// The folder to actually use right now: returns Desktop if the configured folder is missing or not a directory.
    public static func currentURL(configuredPath: String?) -> URL {
        let candidate = chosenPath(configuredPath: configuredPath)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
            return URL(fileURLWithPath: candidate, isDirectory: true)
        }
        return desktopURL
    }

    /// Normalizes a chosen path for persistence: returns `nil` when it points to Desktop,
    /// so it tracks Desktop automatically.
    public static func normalizedForStorage(_ path: String?) -> String? {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let std = URL(fileURLWithPath: raw).standardizedFileURL.path
        let stdDesktop = desktopURL.standardizedFileURL.path
        return std == stdDesktop ? nil : std
    }

    /// Verifies that a file can actually be created inside `directory`.
    public static func isWritable(directory: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let probe = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent(".MinimalAD_\(UUID().uuidString).tmp")
        let created = FileManager.default.createFile(atPath: probe.path, contents: Data())
        if created {
            try? FileManager.default.removeItem(at: probe)
        }
        return created
    }
}
