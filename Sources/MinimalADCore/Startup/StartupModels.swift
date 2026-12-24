import Foundation

/// Where a macOS startup item is defined.
public enum StartupSource: String, Codable, CaseIterable, Sendable {
    case userLaunchAgent
    case globalLaunchAgent
    case systemLaunchDaemon
}

/// Whether a startup item is enabled to start automatically.
public enum StartupState: String, Codable, Sendable {
    case unknown
    case enabled
    case disabled
}

/// Result of checking a file's macOS code signature.
public enum SignatureState: String, Codable, Sendable {
    case notChecked
    case valid
    case unsigned
    case invalid
    case error
}

/// Factual observations worth inspecting on a startup item. Not a malware verdict.
public struct StartupNotes: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let fileMissing        = StartupNotes(rawValue: 1 << 0)
    public static let fileUnknown        = StartupNotes(rawValue: 1 << 1)
    public static let notSigned          = StartupNotes(rawValue: 1 << 2)
    public static let invalidSignature   = StartupNotes(rawValue: 1 << 3)
    public static let signatureUnchecked = StartupNotes(rawValue: 1 << 4)
    public static let tempFolder         = StartupNotes(rawValue: 1 << 5)
    public static let networkFile        = StartupNotes(rawValue: 1 << 6)
    public static let runsCommand        = StartupNotes(rawValue: 1 << 7)

    public static let orderedFlags: [StartupNotes] = [
        .fileMissing, .fileUnknown, .notSigned, .invalidSignature,
        .signatureUnchecked, .tempFolder, .networkFile, .runsCommand
    ]
}

/// Identifies a startup LaunchAgent that can be enabled or disabled.
public struct StartupSwitchTarget: Equatable, Hashable, Sendable {
    public let plistPath: String
    public let label: String
    public let source: StartupSource

    public init(plistPath: String, label: String, source: StartupSource) {
        self.plistPath = plistPath
        self.label = label
        self.source = source
    }
}

public enum StartupSwitchResult: Equatable, Sendable {
    case done
    case cancelled
    case notFound
    case needsAdmin
    case failed
}

public struct StartupItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let command: String
    public let filePath: String?
    public let location: String
    public let source: StartupSource
    public var state: StartupState
    public let signature: SignatureState
    public let publisher: String?
    public let notes: StartupNotes
    public let isAppleSystem: Bool
    public let switchTarget: StartupSwitchTarget?

    public var canSwitch: Bool {
        switchTarget != nil
    }

    public init(
        id: String,
        name: String,
        command: String,
        filePath: String?,
        location: String,
        source: StartupSource,
        state: StartupState,
        signature: SignatureState,
        publisher: String?,
        notes: StartupNotes,
        isAppleSystem: Bool,
        switchTarget: StartupSwitchTarget?
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.filePath = filePath
        self.location = location
        self.source = source
        self.state = state
        self.signature = signature
        self.publisher = publisher
        self.notes = notes
        self.isAppleSystem = isAppleSystem
        self.switchTarget = switchTarget
    }
}

public struct StartupReadError: Equatable, Sendable {
    public let location: String
    public let accessDenied: Bool
    public let message: String

    public init(location: String, accessDenied: Bool, message: String) {
        self.location = location
        self.accessDenied = accessDenied
        self.message = message
    }
}

public struct StartupReport: Equatable, Sendable {
    public var items: [StartupItem]
    public let errors: [StartupReadError]

    public init(items: [StartupItem], errors: [StartupReadError]) {
        self.items = items
        self.errors = errors
    }
}
