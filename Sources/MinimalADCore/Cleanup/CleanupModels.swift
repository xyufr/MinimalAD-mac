import Foundation

/// Safe, user-space cleanup categories on macOS.
public enum CleanupCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case userTemp
    case userCaches
    case userLogs
    case userCrashReports
    case xcodeDerivedData
    case trash

    public var id: String { rawValue }
}

/// One folder root to inspect or clean for a category.
public struct CleanupRoot: Equatable, Sendable {
    public let path: String
    public let pattern: String
    public let subfolders: Bool
    public let minimumAge: TimeInterval
    /// When true, a top-level subfolder is kept intact if any file inside it is recent or inaccessible.
    public let keepTogether: Bool
    public let excludedNames: Set<String>
    public let requireOwnedByCurrentUser: Bool

    public init(
        path: String,
        pattern: String = "*",
        subfolders: Bool = true,
        minimumAge: TimeInterval = 0,
        keepTogether: Bool = false,
        excludedNames: Set<String> = [],
        requireOwnedByCurrentUser: Bool = false
    ) {
        self.path = path
        self.pattern = pattern
        self.subfolders = subfolders
        self.minimumAge = minimumAge
        self.keepTogether = keepTogether
        self.excludedNames = excludedNames
        self.requireOwnedByCurrentUser = requireOwnedByCurrentUser
    }
}

public enum CleanupStatus: String, Equatable, Sendable {
    case done
    case cancelled
    case failed
}

/// Counts of what a cleanup scan found or what a cleanup run deleted and kept.
public struct CleanupResult: Equatable, Sendable {
    public let category: CleanupCategory
    public var status: CleanupStatus
    public var files: Int64
    public var bytes: Int64
    public var recent: Int64
    public var inUse: Int64
    public var denied: Int64
    public var links: Int64

    public init(
        category: CleanupCategory,
        status: CleanupStatus = .done,
        files: Int64 = 0,
        bytes: Int64 = 0,
        recent: Int64 = 0,
        inUse: Int64 = 0,
        denied: Int64 = 0,
        links: Int64 = 0
    ) {
        self.category = category
        self.status = status
        self.files = files
        self.bytes = bytes
        self.recent = recent
        self.inUse = inUse
        self.denied = denied
        self.links = links
    }
}
