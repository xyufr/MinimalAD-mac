import Foundation
import Darwin

/// High-performance, multi-threaded POSIX disk usage scanner for macOS APFS & local volumes.
/// Avoids symlink loops, deduplicates hardlinks, skips APFS duplicate/virtual mountpoints when scanning `/`,
/// and reports permission/I/O issues cleanly without spawning external processes.
public final class DiskUsageScanner: Sendable {
    private struct InodeKey: Hashable, Sendable {
        let dev: dev_t
        let ino: ino_t
    }

    private final class SharedScanContext: @unchecked Sendable {
        private let inodeLock = NSLock()
        private var seenHardlinks: Set<InodeKey> = []

        private let progressLock = NSLock()
        private var scannedFiles: Int64 = 0
        private var scannedFolders: Int64 = 0
        private var scannedBytes: Int64 = 0
        private var scannedAllocated: Int64 = 0
        private var issueCount: Int = 0
        private var currentPath: String = ""
        private var lastProgressUptime: TimeInterval = 0

        let excludedPaths: Set<String>
        let isCancelled: @Sendable () -> Bool
        let onProgress: (@Sendable (DiskScanProgress) -> Void)?

        init(
            excludedPaths: Set<String>,
            isCancelled: @escaping @Sendable () -> Bool,
            onProgress: (@Sendable (DiskScanProgress) -> Void)?
        ) {
            self.excludedPaths = excludedPaths
            self.isCancelled = isCancelled
            self.onProgress = onProgress
            self.lastProgressUptime = ProcessInfo.processInfo.systemUptime
        }

        /// Returns `true` if this hardlink inode is seen for the first time (so its bytes should be counted).
        func claimHardlink(dev: dev_t, ino: ino_t) -> Bool {
            let key = InodeKey(dev: dev, ino: ino)
            inodeLock.lock()
            let inserted = seenHardlinks.insert(key).inserted
            inodeLock.unlock()
            return inserted
        }

        func addBatchProgress(
            files: Int64,
            folders: Int64,
            bytes: Int64,
            allocated: Int64,
            issues: Int,
            path: String
        ) {
            progressLock.lock()
            scannedFiles += files
            scannedFolders += folders
            scannedBytes += bytes
            scannedAllocated += allocated
            issueCount += issues
            if !path.isEmpty {
                currentPath = path
            }
            var snapshot: DiskScanProgress? = nil
            if onProgress != nil {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastProgressUptime >= 0.16 {
                    lastProgressUptime = now
                    snapshot = DiskScanProgress(
                        scannedFiles: scannedFiles,
                        scannedFolders: scannedFolders,
                        scannedBytes: scannedBytes,
                        scannedAllocated: scannedAllocated,
                        issueCount: issueCount,
                        currentPath: currentPath
                    )
                }
            }
            progressLock.unlock()

            if let snapshot, let onProgress {
                onProgress(snapshot)
            }
        }
    }

    private final class SubtreeArena: @unchecked Sendable {
        var nodes: [DiskNodeRecord] = []
        var extensions: [String] = ["", ""] // 0 = dir, 1 = no extension
        var extMap: [String: UInt16] = ["": DiskScanTree.noExtensionId]
        var issues: [DiskScanIssue] = []
        var totalIssues: Int = 0
        static let maxStoredIssuesPerWorker = 300

        func internExtension(_ ext: String) -> UInt16 {
            if ext.isEmpty { return DiskScanTree.noExtensionId }
            if let id = extMap[ext] { return id }
            if extensions.count < Int(UInt16.max) {
                let id = UInt16(extensions.count)
                extensions.append(ext)
                extMap[ext] = id
                return id
            }
            return DiskScanTree.noExtensionId
        }

        func recordIssue(path: String, errCode: Int32) {
            totalIssues += 1
            if issues.count < Self.maxStoredIssuesPerWorker {
                let isPerm = (errCode == EACCES || errCode == EPERM)
                let reason = String(cString: strerror(errCode))
                issues.append(DiskScanIssue(path: path, reason: reason, isPermissionDenied: isPerm))
            }
        }
    }

    public init() {}

    /// Builds the set of mount points and macOS virtual/duplicate volumes to exclude when scanning `rootPath`.
    public static func defaultExcludedPaths(for rootPath: String) -> Set<String> {
        let normalizedRoot = normalizePath(rootPath)
        var excluded: Set<String> = []

        // Exclude any other mounted filesystem root nested inside `normalizedRoot`.
        if let mounted = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        ) {
            for url in mounted {
                let mp = normalizePath(url.path)
                if mp != normalizedRoot && mp != "/" {
                    excluded.insert(mp)
                }
            }
        }

        // Critical macOS APFS firmlink/virtual paths that must never be double-counted when scanning `/`.
        if normalizedRoot == "/" {
            let macVirtuals = [
                "/dev",
                "/Volumes",
                "/net",
                "/home",
                "/System/Volumes/Data",
                "/System/Volumes/VM",
                "/System/Volumes/Preboot",
                "/System/Volumes/Update",
                "/System/Volumes/Hardware",
                "/System/Volumes/xarts",
                "/System/Volumes/iSCPreboot",
                "/System/Volumes/BaseSystem"
            ]
            for p in macVirtuals {
                excluded.insert(p)
            }
        }

        excluded.remove(normalizedRoot)
        return excluded
    }

    /// Scans `rootPath` concurrently across worker threads and returns a compact `DiskScanTree`.
    public func scan(
        rootPath: String,
        excludedPaths: Set<String>? = nil,
        maxConcurrency: Int = 6,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        onProgress: (@Sendable (DiskScanProgress) -> Void)? = nil
    ) -> DiskScanTree {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let normalizedRoot = Self.normalizePath(rootPath)
        let rootName = normalizedRoot == "/" ? "/" : (normalizedRoot as NSString).lastPathComponent
        let excludes = excludedPaths ?? Self.defaultExcludedPaths(for: normalizedRoot)

        let ctx = SharedScanContext(
            excludedPaths: excludes,
            isCancelled: isCancelled,
            onProgress: onProgress
        )

        // Read top-level directory entries first so we can fan out top-level subdirectories across workers.
        let rootArena = SubtreeArena()
        rootArena.nodes.append(DiskNodeRecord(
            id: 0,
            parentIndex: -1,
            name: rootName,
            isDirectory: true,
            size: 0,
            allocated: 0,
            itemCount: 1,
            fileCount: 0,
            folderCount: 1,
            extId: 0
        ))

        guard let dir = opendir(normalizedRoot) else {
            rootArena.recordIssue(path: normalizedRoot, errCode: errno)
            return DiskScanTree(
                rootPath: normalizedRoot,
                nodes: rootArena.nodes,
                extensions: rootArena.extensions,
                issues: rootArena.issues,
                totalIssueCount: rootArena.totalIssues,
                wasCancelled: isCancelled(),
                scanDurationSeconds: ProcessInfo.processInfo.systemUptime - startedAt
            )
        }

        struct TopDirJob: Sendable {
            let name: String
            let fullPath: String
            let modifiedAt: TimeInterval
        }

        var topDirs: [TopDirJob] = []
        let fd = dirfd(dir)
        while let dent = readdir(dir) {
            if isCancelled() { break }
            let name = withUnsafePointer(to: dent.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            let childPath = Self.joinPath(normalizedRoot, name)
            if ctx.excludedPaths.contains(childPath) { continue }

            var st = stat()
            let statRC = fd >= 0
                ? fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW)
                : lstat(childPath, &st)
            if statRC != 0 {
                let err = errno
                if err != ENOENT {
                    rootArena.recordIssue(path: childPath, errCode: err)
                }
                continue
            }

            let mode = st.st_mode & S_IFMT
            let mtime = TimeInterval(st.st_mtimespec.tv_sec)
            if mode == S_IFDIR {
                topDirs.append(TopDirJob(name: name, fullPath: childPath, modifiedAt: mtime))
            } else {
                let (fileSize, fileAlloc) = Self.measureNonDirectory(st: st, ctx: ctx)
                let ext = DiskScanTree.extractExtension(from: name)
                let extId = rootArena.internExtension(ext)
                let nodeId = rootArena.nodes.count
                rootArena.nodes.append(DiskNodeRecord(
                    id: nodeId,
                    parentIndex: 0,
                    name: name,
                    isDirectory: false,
                    size: fileSize,
                    allocated: fileAlloc,
                    itemCount: 1,
                    fileCount: 1,
                    folderCount: 0,
                    extId: extId,
                    modifiedAt: mtime
                ))
                rootArena.nodes[0].children.append(nodeId)
                rootArena.nodes[0].size += fileSize
                rootArena.nodes[0].allocated += fileAlloc
                rootArena.nodes[0].itemCount += 1
                rootArena.nodes[0].fileCount += 1
            }
        }
        closedir(dir)

        // Fan out top-level subdirectories across bounded worker threads (each builds an independent arena).
        final class ParallelJobState: @unchecked Sendable {
            let jobs: [TopDirJob]
            private let lock = NSLock()
            private var nextIndex = 0
            private var results: [SubtreeArena?]

            init(jobs: [TopDirJob]) {
                self.jobs = jobs
                self.results = [SubtreeArena?](repeating: nil, count: jobs.count)
            }

            func claimNext() -> (Int, TopDirJob)? {
                lock.lock()
                defer { lock.unlock() }
                guard nextIndex < jobs.count else { return nil }
                let idx = nextIndex
                nextIndex += 1
                return (idx, jobs[idx])
            }

            func store(_ arena: SubtreeArena, at index: Int) {
                lock.lock()
                results[index] = arena
                lock.unlock()
            }

            func allResults() -> [SubtreeArena?] {
                lock.lock()
                defer { lock.unlock() }
                return results
            }
        }

        let jobState = ParallelJobState(jobs: topDirs)
        let workerCount = max(1, min(maxConcurrency, max(1, topDirs.count)))

        if !topDirs.isEmpty && !isCancelled() {
            if workerCount == 1 {
                for i in 0..<topDirs.count {
                    if isCancelled() { break }
                    let job = topDirs[i]
                    let arena = SubtreeArena()
                    Self.scanSubtree(
                        name: job.name,
                        path: job.fullPath,
                        modifiedAt: job.modifiedAt,
                        arena: arena,
                        ctx: ctx
                    )
                    jobState.store(arena, at: i)
                }
            } else {
                let group = DispatchGroup()
                let queue = DispatchQueue(
                    label: "com.minimalad.diskscanner.workers",
                    qos: .userInitiated,
                    attributes: .concurrent
                )
                for _ in 0..<workerCount {
                    group.enter()
                    queue.async {
                        defer { group.leave() }
                        while !ctx.isCancelled(), let (idx, job) = jobState.claimNext() {
                            let arena = SubtreeArena()
                            Self.scanSubtree(
                                name: job.name,
                                path: job.fullPath,
                                modifiedAt: job.modifiedAt,
                                arena: arena,
                                ctx: ctx
                            )
                            jobState.store(arena, at: idx)
                        }
                    }
                }
                group.wait()
            }
        }

        let subArenas = jobState.allResults()

        // Merge all worker arenas into rootArena.
        let totalExpectedNodes = rootArena.nodes.count + subArenas.reduce(0) { $0 + ($1?.nodes.count ?? 0) }
        rootArena.nodes.reserveCapacity(totalExpectedNodes)

        let maxMergedIssues = 600
        for case let arena? in subArenas {
            guard !arena.nodes.isEmpty else { continue }

            // Remap extension IDs into rootArena
            var extRemap = [UInt16](repeating: 0, count: arena.extensions.count)
            for i in 1..<arena.extensions.count {
                extRemap[i] = rootArena.internExtension(arena.extensions[i])
            }

            let baseOffset = rootArena.nodes.count
            for localIdx in 0..<arena.nodes.count {
                let ln = arena.nodes[localIdx]
                let globalId = baseOffset + localIdx
                let globalParent = localIdx == 0 ? 0 : (baseOffset + ln.parentIndex)
                let globalChildren = ln.children.map { baseOffset + $0 }
                let mappedExt = ln.isDirectory ? 0 : extRemap[Int(ln.extId)]
                rootArena.nodes.append(DiskNodeRecord(
                    id: globalId,
                    parentIndex: globalParent,
                    name: ln.name,
                    isDirectory: ln.isDirectory,
                    size: ln.size,
                    allocated: ln.allocated,
                    itemCount: ln.itemCount,
                    fileCount: ln.fileCount,
                    folderCount: ln.folderCount,
                    extId: mappedExt,
                    modifiedAt: ln.modifiedAt,
                    children: globalChildren,
                    isDeleted: false
                ))
            }

            let subRoot = arena.nodes[0]
            rootArena.nodes[0].children.append(baseOffset)
            rootArena.nodes[0].size += subRoot.size
            rootArena.nodes[0].allocated += subRoot.allocated
            rootArena.nodes[0].itemCount += subRoot.itemCount
            rootArena.nodes[0].fileCount += subRoot.fileCount
            rootArena.nodes[0].folderCount += subRoot.folderCount

            rootArena.totalIssues += arena.totalIssues
            if rootArena.issues.count < maxMergedIssues {
                let remaining = maxMergedIssues - rootArena.issues.count
                rootArena.issues.append(contentsOf: arena.issues.prefix(remaining))
            }
        }

        return DiskScanTree(
            rootPath: normalizedRoot,
            nodes: rootArena.nodes,
            extensions: rootArena.extensions,
            issues: rootArena.issues,
            totalIssueCount: rootArena.totalIssues,
            wasCancelled: isCancelled(),
            scanDurationSeconds: ProcessInfo.processInfo.systemUptime - startedAt
        )
    }

    /// Iteratively traverses a directory subtree into a worker-local `SubtreeArena` and rolls up totals bottom-up.
    private static func scanSubtree(
        name: String,
        path: String,
        modifiedAt: TimeInterval,
        arena: SubtreeArena,
        ctx: SharedScanContext
    ) {
        arena.nodes.append(DiskNodeRecord(
            id: 0,
            parentIndex: -1,
            name: name,
            isDirectory: true,
            size: 0,
            allocated: 0,
            itemCount: 1,
            fileCount: 0,
            folderCount: 1,
            extId: 0,
            modifiedAt: modifiedAt
        ))

        var dirStack: [(nodeIndex: Int, path: String)] = [(0, path)]
        dirStack.reserveCapacity(64)

        var batchFiles: Int64 = 0
        var batchFolders: Int64 = 1
        var batchBytes: Int64 = 0
        var batchAlloc: Int64 = 0
        var batchIssues: Int = 0

        while let (dirIdx, dirPath) = dirStack.popLast() {
            if ctx.isCancelled() { break }

            guard let dir = opendir(dirPath) else {
                let err = errno
                if err != ENOENT {
                    arena.recordIssue(path: dirPath, errCode: err)
                    batchIssues += 1
                }
                continue
            }

            let fd = dirfd(dir)
            var childIndices: [Int] = []

            while let dent = readdir(dir) {
                if ctx.isCancelled() { break }
                let entryName = withUnsafePointer(to: dent.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) {
                        String(cString: $0)
                    }
                }
                if entryName == "." || entryName == ".." { continue }
                let childPath = joinPath(dirPath, entryName)
                if ctx.excludedPaths.contains(childPath) { continue }

                var st = stat()
                let statRC = fd >= 0
                    ? fstatat(fd, entryName, &st, AT_SYMLINK_NOFOLLOW)
                    : lstat(childPath, &st)
                if statRC != 0 {
                    let err = errno
                    if err != ENOENT {
                        arena.recordIssue(path: childPath, errCode: err)
                        batchIssues += 1
                    }
                    continue
                }

                let mode = st.st_mode & S_IFMT
                let mtime = TimeInterval(st.st_mtimespec.tv_sec)
                let newId = arena.nodes.count

                if mode == S_IFDIR {
                    arena.nodes.append(DiskNodeRecord(
                        id: newId,
                        parentIndex: dirIdx,
                        name: entryName,
                        isDirectory: true,
                        size: 0,
                        allocated: 0,
                        itemCount: 1,
                        fileCount: 0,
                        folderCount: 1,
                        extId: 0,
                        modifiedAt: mtime
                    ))
                    childIndices.append(newId)
                    dirStack.append((newId, childPath))
                    batchFolders += 1
                } else {
                    let (fileSize, fileAlloc) = measureNonDirectory(st: st, ctx: ctx)
                    let ext = DiskScanTree.extractExtension(from: entryName)
                    let extId = arena.internExtension(ext)
                    arena.nodes.append(DiskNodeRecord(
                        id: newId,
                        parentIndex: dirIdx,
                        name: entryName,
                        isDirectory: false,
                        size: fileSize,
                        allocated: fileAlloc,
                        itemCount: 1,
                        fileCount: 1,
                        folderCount: 0,
                        extId: extId,
                        modifiedAt: mtime
                    ))
                    childIndices.append(newId)
                    batchFiles += 1
                    batchBytes += fileSize
                    batchAlloc += fileAlloc
                }

                if (batchFiles + batchFolders) >= 256 {
                    ctx.addBatchProgress(
                        files: batchFiles,
                        folders: batchFolders,
                        bytes: batchBytes,
                        allocated: batchAlloc,
                        issues: batchIssues,
                        path: dirPath
                    )
                    batchFiles = 0
                    batchFolders = 0
                    batchBytes = 0
                    batchAlloc = 0
                    batchIssues = 0
                }
            }
            closedir(dir)
            arena.nodes[dirIdx].children = childIndices
        }

        if batchFiles > 0 || batchFolders > 0 || batchIssues > 0 {
            ctx.addBatchProgress(
                files: batchFiles,
                folders: batchFolders,
                bytes: batchBytes,
                allocated: batchAlloc,
                issues: batchIssues,
                path: path
            )
        }

        // Bottom-up roll-up: because every child has a strictly larger index than its parent,
        // iterating in reverse index order aggregates every subtree in a single O(N) pass!
        if arena.nodes.count > 1 {
            for idx in stride(from: arena.nodes.count - 1, through: 1, by: -1) {
                let node = arena.nodes[idx]
                let p = node.parentIndex
                if p >= 0 && p < arena.nodes.count {
                    arena.nodes[p].size += node.size
                    arena.nodes[p].allocated += node.allocated
                    arena.nodes[p].itemCount += node.itemCount
                    arena.nodes[p].fileCount += node.fileCount
                    arena.nodes[p].folderCount += node.folderCount
                }
            }
        }
    }

    private static func measureNonDirectory(st: stat, ctx: SharedScanContext) -> (size: Int64, allocated: Int64) {
        let mode = st.st_mode & S_IFMT
        if mode == S_IFLNK {
            return (0, 0)
        }
        let logical = max(0, Int64(st.st_size))
        let blocksBytes = max(0, Int64(st.st_blocks) * 512)
        if st.st_nlink > 1 {
            if !ctx.claimHardlink(dev: st.st_dev, ino: st.st_ino) {
                return (0, 0)
            }
        }
        return (logical, blocksBytes)
    }

    public static func normalizePath(_ path: String) -> String {
        if path.isEmpty { return "/" }
        var normalized = (path as NSString).standardizingPath
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized.isEmpty ? "/" : normalized
    }

    private static func joinPath(_ dir: String, _ name: String) -> String {
        if dir == "/" { return "/" + name }
        return dir + "/" + name
    }
}

/// Safe deletion helper for Disk Usage Analyzer (supports Move to Trash and explicit Permanent Delete).
public enum DiskDeleteMode: String, Sendable {
    case moveToTrash
    case deletePermanently
}

public struct DiskDeleteFailure: Equatable, Sendable {
    public let path: String
    public let message: String

    public init(path: String, message: String) {
        self.path = path
        self.message = message
    }
}

public struct DiskDeleteOutcome: Equatable, Sendable {
    public let deletedPaths: [String]
    public let failures: [DiskDeleteFailure]

    public init(deletedPaths: [String], failures: [DiskDeleteFailure]) {
        self.deletedPaths = deletedPaths
        self.failures = failures
    }
}

public enum DiskDeletionService {
    /// Returns true if `path` is a critical macOS root or the user's home directory itself.
    public static func isProtectedPath(_ path: String, homeDirectory: String = NSHomeDirectory()) -> Bool {
        let norm = DiskUsageScanner.normalizePath(path)
        let normHome = DiskUsageScanner.normalizePath(homeDirectory)

        if norm == "/" || norm == normHome {
            return true
        }
        if norm == "/System" || norm.hasPrefix("/System/") {
            return true
        }

        let protectedRoots: Set<String> = [
            "/Applications",
            "/Library",
            "/Users",
            "/Volumes",
            "/bin",
            "/cores",
            "/dev",
            "/etc",
            "/opt",
            "/private",
            "/private/etc",
            "/private/tmp",
            "/private/var",
            "/sbin",
            "/tmp",
            "/usr",
            "/var"
        ]
        return protectedRoots.contains(norm)
    }

    /// Removes `paths` according to `mode`, skipping any protected path and never following symlinks into targets.
    public static func delete(
        paths: [String],
        mode: DiskDeleteMode,
        homeDirectory: String = NSHomeDirectory()
    ) -> DiskDeleteOutcome {
        var deleted: [String] = []
        var failures: [DiskDeleteFailure] = []
        let fm = FileManager.default

        for rawPath in paths {
            let norm = DiskUsageScanner.normalizePath(rawPath)
            if isProtectedPath(norm, homeDirectory: homeDirectory) {
                failures.append(DiskDeleteFailure(path: norm, message: "Protected system path"))
                continue
            }

            // Confirm item exists via lstat (handles broken symlinks safely too)
            var st = stat()
            if lstat(norm, &st) != 0 {
                if errno == ENOENT {
                    deleted.append(norm)
                } else {
                    failures.append(DiskDeleteFailure(path: norm, message: String(cString: strerror(errno))))
                }
                continue
            }

            let url = URL(fileURLWithPath: norm)
            do {
                switch mode {
                case .moveToTrash:
                    try fm.trashItem(at: url, resultingItemURL: nil)
                case .deletePermanently:
                    try fm.removeItem(at: url)
                }
                deleted.append(norm)
            } catch {
                failures.append(DiskDeleteFailure(path: norm, message: error.localizedDescription))
            }
        }

        return DiskDeleteOutcome(deletedPaths: deleted, failures: failures)
    }
}
