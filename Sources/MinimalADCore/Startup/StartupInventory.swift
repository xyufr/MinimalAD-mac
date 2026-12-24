import Foundation
import Security
import Darwin

/// Reads macOS LaunchAgents and LaunchDaemons, verifies code signatures via Security.framework,
/// and toggles user LaunchAgents cleanly without deleting any plist files.
public enum StartupInventory {
    public struct DirectorySpec: Sendable {
        public let path: String
        public let source: StartupSource

        public init(path: String, source: StartupSource) {
            self.path = path
            self.source = source
        }
    }

    private static let scriptRunners: Set<String> = [
        "sh", "bash", "zsh", "dash", "csh", "tcsh", "fish",
        "osascript", "python", "python3", "perl", "ruby", "node", "curl", "wget"
    ]

    public static var defaultDirectories: [DirectorySpec] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            DirectorySpec(path: "\(home)/Library/LaunchAgents", source: .userLaunchAgent),
            DirectorySpec(path: "/Library/LaunchAgents", source: .globalLaunchAgent),
            DirectorySpec(path: "/Library/LaunchDaemons", source: .systemLaunchDaemon)
        ]
    }

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T

        init(_ initial: T) {
            self.value = initial
        }

        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }

    private struct ParsedPlist: Sendable {
        let plistPath: String
        let source: StartupSource
        let name: String
        let command: String
        let plistDisabled: Bool
        let baseNotes: StartupNotes
        let resolvedPath: String?
        let signatureTargetPath: String?
        let isWritable: Bool
    }

    public static func read(
        directories: [DirectorySpec]? = nil,
        checkLaunchctlOverrides: Bool = true
    ) -> StartupReport {
        let dirs = directories ?? defaultDirectories

        // Run launchctl query concurrently with filesystem plist scanning & signature checks.
        let overridesBox = LockedBox<[String: Bool]>([:])
        let launchctlGroup = DispatchGroup()
        if checkLaunchctlOverrides {
            launchctlGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let map = readLaunchctlDisabledOverrides()
                overridesBox.withLock { $0 = map }
                launchctlGroup.leave()
            }
        }

        var parsedEntries: [ParsedPlist] = []
        var errors: [StartupReadError] = []

        let fm = FileManager.default
        for spec in dirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: spec.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            let fileNames: [String]
            do {
                fileNames = try fm.contentsOfDirectory(atPath: spec.path)
            } catch let err as NSError {
                let denied = err.domain == NSCocoaErrorDomain &&
                    (err.code == NSFileReadNoPermissionError || err.code == NSFileNoSuchFileError)
                errors.append(StartupReadError(
                    location: spec.path,
                    accessDenied: denied || err.code == Int(EACCES) || err.code == Int(EPERM),
                    message: err.localizedDescription
                ))
                continue
            }

            for name in fileNames.sorted() where name.hasSuffix(".plist") {
                let fullPath = (spec.path as NSString).appendingPathComponent(name)
                if let entry = parsePlistMetadata(at: fullPath, source: spec.source) {
                    parsedEntries.append(entry)
                }
            }
        }

        // Deduplicate signature targets (by enclosing .app bundle when applicable) and verify in parallel.
        var uniqueTargets: [String] = []
        var seenTargets: Set<String> = []
        for entry in parsedEntries {
            if let target = entry.signatureTargetPath, seenTargets.insert(target).inserted {
                uniqueTargets.append(target)
            }
        }

        let sigResultsBox = LockedBox<[String: (SignatureState, String?)]>([:])
        if !uniqueTargets.isEmpty {
            let targetsSnapshot = uniqueTargets
            DispatchQueue.concurrentPerform(iterations: targetsSnapshot.count) { idx in
                let targetPath = targetsSnapshot[idx]
                let sig = inspectCodeSignature(at: targetPath)
                sigResultsBox.withLock { $0[targetPath] = sig }
            }
        }

        if checkLaunchctlOverrides {
            launchctlGroup.wait()
        }

        let overrides = overridesBox.withLock { $0 }
        let sigResults = sigResultsBox.withLock { $0 }

        var items: [StartupItem] = []
        items.reserveCapacity(parsedEntries.count)

        for entry in parsedEntries {
            let state: StartupState
            if let overriddenDisabled = overrides[entry.name] {
                state = overriddenDisabled ? .disabled : .enabled
            } else {
                state = entry.plistDisabled ? .disabled : .enabled
            }

            var notes = entry.baseNotes
            var sigState: SignatureState = .notChecked
            var publisher: String? = nil

            if let target = entry.signatureTargetPath, let (s, pub) = sigResults[target] {
                sigState = s
                publisher = pub
                switch s {
                case .unsigned: notes.insert(.notSigned)
                case .invalid: notes.insert(.invalidSignature)
                case .error: notes.insert(.signatureUnchecked)
                case .valid, .notChecked: break
                }
            }

            let isApple = entry.name.hasPrefix("com.apple.") && notes.isEmpty
            let canUserSwitch = entry.source == .userLaunchAgent &&
                entry.isWritable &&
                !entry.name.hasPrefix("com.apple.")

            items.append(StartupItem(
                id: entry.plistPath,
                name: entry.name,
                command: entry.command,
                filePath: entry.resolvedPath,
                location: entry.plistPath,
                source: entry.source,
                state: state,
                signature: sigState,
                publisher: publisher,
                notes: notes,
                isAppleSystem: isApple,
                switchTarget: canUserSwitch
                    ? StartupSwitchTarget(plistPath: entry.plistPath, label: entry.name, source: entry.source)
                    : nil
            ))
        }

        items.sort { lhs, rhs in
            lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return StartupReport(items: items, errors: errors)
    }

    /// Enables or disables a user LaunchAgent by updating its plist `Disabled` key and syncing `launchctl`.
    /// Never deletes the plist file or terminates an already-running process.
    public static func setEnabled(
        _ target: StartupSwitchTarget,
        enabled: Bool,
        syncLaunchctl: Bool = true
    ) -> StartupSwitchResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: target.plistPath) else {
            return .notFound
        }
        guard target.source == .userLaunchAgent && fm.isWritableFile(atPath: target.plistPath) else {
            return .needsAdmin
        }

        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: target.plistPath))
            var format: PropertyListSerialization.PropertyListFormat = .xml
            guard var dict = try PropertyListSerialization.propertyList(
                from: data,
                options: [.mutableContainersAndLeaves],
                format: &format
            ) as? [String: Any] else {
                return .failed
            }

            if enabled {
                dict["Disabled"] = false
                if dict["RunAtLoad"] == nil && dict["KeepAlive"] == nil {
                    dict["RunAtLoad"] = true
                }
            } else {
                dict["Disabled"] = true
            }

            let outFormat: PropertyListSerialization.PropertyListFormat = (format == .binary) ? .binary : .xml
            let updated = try PropertyListSerialization.data(fromPropertyList: dict, format: outFormat, options: 0)
            try updated.write(to: URL(fileURLWithPath: target.plistPath), options: .atomic)
        } catch {
            return .failed
        }

        if syncLaunchctl {
            let uid = getuid()
            let verb = enabled ? "enable" : "disable"
            _ = runLaunchctl(arguments: [verb, "gui/\(uid)/\(target.label)"])
        }

        return .done
    }

    /// Removes an orphaned startup `.plist` whose target executable no longer exists (`.fileMissing`).
    /// For system-wide `/Library/LaunchAgents` and `/Library/LaunchDaemons`, prompts macOS for administrator approval.
    public static func removeOrphanedPlist(
        _ item: StartupItem,
        syncLaunchctl: Bool = true
    ) -> StartupSwitchResult {
        guard item.notes.contains(.fileMissing),
              !item.name.hasPrefix("com.apple.") else {
            return .failed
        }

        let path = (item.location as NSString).standardizingPath
        guard path.hasSuffix(".plist"), !path.contains("..") else {
            return .failed
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            return .notFound
        }

        if fm.isWritableFile(atPath: path) {
            if syncLaunchctl && item.source == .userLaunchAgent {
                let uid = getuid()
                _ = runLaunchctl(arguments: ["bootout", "gui/\(uid)", path])
            }
            do {
                try fm.removeItem(atPath: path)
                return .done
            } catch {
                return .failed
            }
        }

        // System-wide LaunchAgents / LaunchDaemons: strictly validate directory before requesting admin authorization.
        guard path.hasPrefix("/Library/LaunchAgents/") || path.hasPrefix("/Library/LaunchDaemons/") else {
            return .needsAdmin
        }

        return removeSystemPlistWithAdmin(at: path, isDaemon: item.source == .systemLaunchDaemon, syncLaunchctl: syncLaunchctl)
    }

    private static func removeSystemPlistWithAdmin(at path: String, isDaemon: Bool, syncLaunchctl: Bool) -> StartupSwitchResult {
        let shPath = shellSingleQuoted(path)
        let shellCmd: String
        if syncLaunchctl && isDaemon {
            shellCmd = "/bin/launchctl bootout system \(shPath) 2>/dev/null || true; /bin/rm -f \(shPath)"
        } else {
            shellCmd = "/bin/rm -f \(shPath)"
        }
        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let errPipe = Pipe()
        proc.standardOutput = Pipe()
        proc.standardError = errPipe

        do {
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                return FileManager.default.fileExists(atPath: path) ? .failed : .done
            }
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            if errStr.contains("-128") || errStr.localizedCaseInsensitiveContains("cancel") {
                return .cancelled
            }
            return .failed
        } catch {
            return .failed
        }
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Plist Parsing & Inspection

    private static func parsePlistMetadata(
        at plistPath: String,
        source: StartupSource
    ) -> ParsedPlist? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }

        let fallbackName = ((plistPath as NSString).lastPathComponent as NSString).deletingPathExtension
        let label = (dict["Label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (label?.isEmpty == false) ? label! : fallbackName

        let program = dict["Program"] as? String
        let args = dict["ProgramArguments"] as? [String] ?? []

        let executableRaw: String?
        if let p = program, !p.isEmpty {
            executableRaw = p
        } else if let firstArg = args.first, !firstArg.isEmpty {
            executableRaw = firstArg
        } else {
            executableRaw = nil
        }

        let command: String
        if !args.isEmpty {
            command = args.joined(separator: " ")
        } else if let p = program {
            command = p
        } else {
            command = ""
        }

        let plistDisabled = (dict["Disabled"] as? Bool) ?? false

        var notes: StartupNotes = []
        var resolvedPath: String? = nil
        var signatureTargetPath: String? = nil

        if let raw = executableRaw {
            let expanded = (raw as NSString).expandingTildeInPath
            let baseName = (expanded as NSString).lastPathComponent.lowercased()
            if scriptRunners.contains(baseName) {
                notes.insert(.runsCommand)
            }

            if isInTempFolder(expanded) {
                notes.insert(.tempFolder)
            }

            if expanded.hasPrefix("/Volumes/") {
                resolvedPath = expanded
                notes.insert(.networkFile)
            } else if FileManager.default.fileExists(atPath: expanded) {
                resolvedPath = expanded
                signatureTargetPath = enclosingAppBundlePath(for: expanded) ?? expanded
            } else {
                resolvedPath = expanded
                notes.insert(.fileMissing)
            }
        } else {
            notes.insert(.fileUnknown)
        }

        let isWritable = source == .userLaunchAgent && FileManager.default.isWritableFile(atPath: plistPath)

        return ParsedPlist(
            plistPath: plistPath,
            source: source,
            name: name,
            command: command,
            plistDisabled: plistDisabled,
            baseNotes: notes,
            resolvedPath: resolvedPath,
            signatureTargetPath: signatureTargetPath,
            isWritable: isWritable
        )
    }

    private static func isInTempFolder(_ path: String) -> Bool {
        let lower = path.lowercased()
        let tempDir = NSTemporaryDirectory().lowercased()
        return lower.hasPrefix("/tmp/") ||
            lower.hasPrefix("/private/tmp/") ||
            lower.hasPrefix("/var/tmp/") ||
            lower.hasPrefix("/private/var/tmp/") ||
            (!tempDir.isEmpty && lower.hasPrefix(tempDir))
    }

    // MARK: - Native Code Signature Verification

    private static func enclosingAppBundlePath(for path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        let appPath = String(path[..<range.upperBound].dropLast())
        return FileManager.default.fileExists(atPath: appPath) ? appPath : nil
    }

    public static func inspectCodeSignature(at path: String) -> (SignatureState, String?) {
        let url = URL(fileURLWithPath: path) as CFURL
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url, SecCSFlags(), &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            return (.error, nil)
        }

        let validStatus = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)

        var infoCF: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
        var publisher: String? = nil
        if infoStatus == errSecSuccess, let info = infoCF as? [String: Any] {
            if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
                publisher = SecCertificateCopySubjectSummary(leaf) as String?
            }
            if publisher == nil, let team = info[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty {
                publisher = team
            }
            if publisher == nil, let ident = info[kSecCodeInfoIdentifier as String] as? String, ident.hasPrefix("com.apple.") {
                publisher = "Apple Inc."
            }
        }

        switch validStatus {
        case errSecSuccess:
            return (.valid, publisher)
        case errSecCSUnsigned:
            return (.unsigned, nil)
        case errSecCSSignatureFailed, errSecCSSignatureInvalid, errSecCSBadResource,
             errSecCSResourcesNotFound, errSecCSStaticCodeChanged:
            return (.invalid, publisher)
        default:
            return (.error, publisher)
        }
    }

    // MARK: - launchctl Disabled Overrides

    private static func readLaunchctlDisabledOverrides() -> [String: Bool] {
        let uid = getuid()
        guard let output = runLaunchctl(arguments: ["print-disabled", "gui/\(uid)"]) else {
            return [:]
        }
        return parseLaunchctlDisabledOutput(output)
    }

    public static func parseLaunchctlDisabledOutput(_ output: String) -> [String: Bool] {
        var map: [String: Bool] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("\""), let arrowRange = trimmed.range(of: "\" => ") else {
                continue
            }
            let label = String(trimmed[trimmed.index(after: trimmed.startIndex)..<arrowRange.lowerBound])
            let rhs = trimmed[arrowRange.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
            if rhs.hasPrefix("true") || rhs.hasPrefix("disabled") {
                map[label] = true
            } else if rhs.hasPrefix("false") || rhs.hasPrefix("enabled") {
                map[label] = false
            }
        }
        return map
    }

    @discardableResult
    private static func runLaunchctl(arguments: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
