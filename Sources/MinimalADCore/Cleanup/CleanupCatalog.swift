import Foundation

/// Defines macOS system junk cleanup categories and their safe folder rules.
/// Never touches Documents, Downloads, Desktop, Keychain, browser profiles, or /System.
public enum CleanupCatalog {
    public static let oneDay: TimeInterval = 24 * 60 * 60

    public static let all: [CleanupCategory] = CleanupCategory.allCases

    /// Categories that are safe to pre-select by default (recreatable temp, cache, and old logs).
    public static func selectedByDefault(_ category: CleanupCategory) -> Bool {
        switch category {
        case .userTemp, .userCaches, .userLogs:
            return true
        case .userCrashReports, .xcodeDerivedData, .trash:
            return false
        }
    }

    public static func roots(for category: CleanupCategory) -> [CleanupRoot] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let tempDir = (NSTemporaryDirectory() as NSString).standardizingPath

        switch category {
        case .userTemp:
            var list: [CleanupRoot] = []
            if !tempDir.isEmpty {
                list.append(CleanupRoot(
                    path: tempDir,
                    minimumAge: oneDay,
                    keepTogether: true,
                    requireOwnedByCurrentUser: true
                ))
            }
            list.append(CleanupRoot(
                path: "/tmp",
                minimumAge: oneDay,
                keepTogether: true,
                requireOwnedByCurrentUser: true
            ))
            return list

        case .userCaches:
            return [
                CleanupRoot(
                    path: "\(home)/Library/Caches",
                    minimumAge: oneDay,
                    keepTogether: true,
                    excludedNames: [
                        "com.apple.Safari",
                        "com.apple.nsurlsessiond",
                        "com.apple.bird",
                        "CloudKit",
                        "FamilyCircle",
                        "GeoServices",
                        "PassKit",
                        "com.minimalad.mac"
                    ]
                )
            ]

        case .userLogs:
            return [
                CleanupRoot(
                    path: "\(home)/Library/Logs",
                    minimumAge: oneDay,
                    keepTogether: false,
                    excludedNames: ["DiagnosticReports", "CoreSimulator"]
                )
            ]

        case .userCrashReports:
            return [
                CleanupRoot(
                    path: "\(home)/Library/Logs/DiagnosticReports",
                    minimumAge: oneDay,
                    keepTogether: false
                )
            ]

        case .xcodeDerivedData:
            return [
                CleanupRoot(
                    path: "\(home)/Library/Developer/Xcode/DerivedData",
                    minimumAge: oneDay,
                    keepTogether: true
                )
            ]

        case .trash:
            return [
                CleanupRoot(
                    path: "\(home)/.Trash",
                    minimumAge: 0,
                    keepTogether: false
                )
            ]
        }
    }
}
