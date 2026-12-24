import Foundation
import Darwin

/// Walks the folders of one cleanup category and either counts or safely deletes eligible files.
/// Uses POSIX `lstat` so symbolic links are never followed, enforces minimum file age, and keeps
/// `keepTogether` subfolders intact whenever any entry inside them is recent or inaccessible.
public final class CleanupRun {
    private struct Entry {
        let path: String
        let name: String
        let isFolder: Bool
        let isLink: Bool
        let length: Int64
        let hardLinks: UInt16
        let changed: Date
        let ownerUid: uid_t
    }

    private let category: CleanupCategory
    private let delete: Bool
    private let now: Date
    private let progress: ((CleanupResult) -> Void)?
    private let isCancelled: () -> Bool
    private let currentUid: uid_t

    private var result: CleanupResult
    private var lastProgressTime: TimeInterval = 0

    public init(
        category: CleanupCategory,
        delete: Bool,
        now: Date = Date(),
        progress: ((CleanupResult) -> Void)? = nil,
        isCancelled: @escaping () -> Bool = { false }
    ) {
        self.category = category
        self.delete = delete
        self.now = now
        self.progress = progress
        self.isCancelled = isCancelled
        self.currentUid = getuid()
        self.result = CleanupResult(category: category)
        self.lastProgressTime = ProcessInfo.processInfo.systemUptime
    }

    public func execute(roots: [CleanupRoot]) -> CleanupResult {
        for root in roots {
            if isCancelled() {
                result.status = .cancelled
                return result
            }
            visit(root: root)
        }
        if isCancelled() {
            result.status = .cancelled
        }
        return result
    }

    private func visit(root: CleanupRoot) {
        let rootCheck = checkRootFolder(at: root.path)
        switch rootCheck {
        case .missing:
            return
        case .link:
            result.links += 1
            return
        case .denied:
            result.denied += 1
            return
        case .ok:
            break
        }

        let cutoff = now.addingTimeInterval(-root.minimumAge)
        guard let entries = listEntries(in: root.path) else {
            return
        }

        for entry in entries {
            if checkCancelledAndReport() { return }
            if root.excludedNames.contains(entry.name) {
                continue
            }
            if root.requireOwnedByCurrentUser && entry.ownerUid != currentUid {
                continue
            }

            if entry.isLink {
                result.links += 1
                continue
            }

            if entry.isFolder {
                if !root.subfolders {
                    continue
                }
                visitFolder(root: root, top: entry, cutoff: cutoff)
            } else if matchesPattern(root.pattern, name: entry.name) {
                take(file: entry, cutoff: cutoff)
            }
        }
    }

    private func visitFolder(root: CleanupRoot, top: Entry, cutoff: Date) {
        var files: [Entry] = []
        var folders: [Entry] = []
        var recent = false
        let deniedBefore = result.denied

        var stack: [Entry] = [top]
        while let folder = stack.popLast() {
            if checkCancelledAndReport() { return }
            folders.append(folder)
            if folder.changed > cutoff {
                recent = true
            }
            guard let children = listEntries(in: folder.path) else {
                continue
            }
            for entry in children {
                if checkCancelledAndReport() { return }
                if entry.isLink {
                    result.links += 1
                } else if entry.isFolder {
                    stack.append(entry)
                } else if root.keepTogether || matchesPattern(root.pattern, name: entry.name) {
                    files.append(entry)
                    if entry.changed > cutoff {
                        recent = true
                    }
                }
            }
        }

        if !root.keepTogether {
            for f in files {
                if checkCancelledAndReport() { return }
                take(file: f, cutoff: cutoff)
            }
            if delete {
                for folder in folders.reversed() {
                    _ = rmdir(folder.path)
                }
            }
            return
        }

        // Empty folder frees nothing, and a running app may still expect it.
        guard !files.isEmpty else { return }

        if recent {
            result.recent += Int64(files.count)
            return
        }
        if result.denied > deniedBefore {
            // Unreadable entries could be recent or active.
            result.denied += Int64(files.count)
            return
        }

        for f in files {
            if checkCancelledAndReport() { return }
            take(file: f, cutoff: cutoff)
        }
        if delete {
            for folder in folders.reversed() {
                _ = rmdir(folder.path)
            }
        }
    }

    private func take(file: Entry, cutoff: Date) {
        if file.changed > cutoff {
            result.recent += 1
            return
        }

        let freedBytes: Int64 = file.hardLinks > 1 ? 0 : file.length
        if !delete {
            result.files += 1
            result.bytes += freedBytes
            return
        }

        // Re-verify via lstat immediately before unlink to avoid TOCTOU link swaps.
        var st = stat()
        if lstat(file.path, &st) != 0 {
            if errno == ENOENT || errno == ENOTDIR {
                return
            }
            result.denied += 1
            return
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            result.links += 1
            return
        }
        let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        let btime = Date(timeIntervalSince1970: TimeInterval(st.st_birthtimespec.tv_sec))
        if max(mtime, btime) > cutoff {
            result.recent += 1
            return
        }

        if unlink(file.path) == 0 {
            let actualBytes: Int64 = st.st_nlink > 1 ? 0 : Int64(st.st_size)
            result.files += 1
            result.bytes += actualBytes
        } else {
            switch errno {
            case ENOENT:
                break
            case EBUSY, ETXTBSY:
                result.inUse += 1
            default:
                result.denied += 1
            }
        }
    }

    private enum FolderCheck {
        case ok, missing, link, denied
    }

    private func checkRootFolder(at path: String) -> FolderCheck {
        // Resolve well-known macOS system symlinks at the root (/tmp -> /private/tmp, /var -> /private/var)
        // by standardizing the root itself, while rejecting unexpected symlinked targets.
        let canonicalRoot: String
        if path == "/tmp" || path.hasPrefix("/tmp/") {
            canonicalRoot = "/private" + path
        } else if path == "/var" || path.hasPrefix("/var/") {
            canonicalRoot = "/private" + path
        } else {
            canonicalRoot = path
        }

        var st = stat()
        if lstat(canonicalRoot, &st) != 0 {
            if errno == ENOENT || errno == ENOTDIR {
                return .missing
            }
            return .denied
        }
        let kind = st.st_mode & S_IFMT
        if kind == S_IFLNK {
            return .link
        }
        if kind != S_IFDIR {
            return .missing
        }
        return .ok
    }

    private func listEntries(in folder: String) -> [Entry]? {
        let dirPath: String
        if folder == "/tmp" || folder.hasPrefix("/tmp/") {
            dirPath = "/private" + folder
        } else if folder == "/var" || folder.hasPrefix("/var/") {
            dirPath = "/private" + folder
        } else {
            dirPath = folder
        }

        guard let dir = opendir(dirPath) else {
            if errno != ENOENT && errno != ENOTDIR {
                result.denied += 1
            }
            return nil
        }
        defer { closedir(dir) }

        var entries: [Entry] = []
        while let dent = readdir(dir) {
            let name = withUnsafePointer(to: dent.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." {
                continue
            }
            let fullPath = (dirPath as NSString).appendingPathComponent(name)
            var st = stat()
            if lstat(fullPath, &st) != 0 {
                if errno != ENOENT {
                    result.denied += 1
                }
                continue
            }
            let mode = st.st_mode & S_IFMT
            let isLink = (mode == S_IFLNK)
            let isFolder = (mode == S_IFDIR)
            let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            let btime = Date(timeIntervalSince1970: TimeInterval(st.st_birthtimespec.tv_sec))
            let changed = max(mtime, btime)
            entries.append(Entry(
                path: fullPath,
                name: name,
                isFolder: isFolder,
                isLink: isLink,
                length: isFolder ? 0 : Int64(st.st_size),
                hardLinks: UInt16(st.st_nlink),
                changed: changed,
                ownerUid: st.st_uid
            ))
        }
        return entries
    }

    private func matchesPattern(_ pattern: String, name: String) -> Bool {
        if pattern == "*" || pattern.isEmpty {
            return true
        }
        return fnmatch(pattern, name, FNM_CASEFOLD) == 0
    }

    private func checkCancelledAndReport() -> Bool {
        if isCancelled() {
            return true
        }
        if let progress {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if nowUptime - lastProgressTime >= 0.2 {
                lastProgressTime = nowUptime
                progress(result)
            }
        }
        return false
    }
}
