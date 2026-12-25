import Foundation

/// Summary of a mounted local volume for capacity display and quick scan target selection.
public struct DiskVolumeInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let totalBytes: Int64
    public let availableBytes: Int64
    public let usedBytes: Int64
    public let isRoot: Bool
    public let isRemovable: Bool

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(usedBytes) / Double(totalBytes), 0), 1)
    }

    public init(
        name: String,
        path: String,
        totalBytes: Int64,
        availableBytes: Int64,
        isRoot: Bool,
        isRemovable: Bool
    ) {
        self.id = path
        self.name = name
        self.path = path
        self.totalBytes = max(0, totalBytes)
        self.availableBytes = max(0, availableBytes)
        self.usedBytes = max(0, totalBytes - availableBytes)
        self.isRoot = isRoot
        self.isRemovable = isRemovable
    }

    /// Queries mounted user-visible volumes via macOS URL resource keys (instant, no subprocesses).
    public static func mountedVolumes() -> [DiskVolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeIsRootFileSystemKey,
            .volumeIsRemovableKey,
            .volumeIsInternalKey,
            .volumeIsBrowsableKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return []
        }

        var volumes: [DiskVolumeInfo] = []
        var seenPaths: Set<String> = []
        for url in urls {
            let path = url.path
            guard !seenPaths.contains(path) else { continue }
            seenPaths.insert(path)

            guard let vals = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let total = Int64(vals.volumeTotalCapacity ?? 0)
            guard total > 0 else { continue }

            let available: Int64
            if let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
                available = important
            } else {
                available = Int64(vals.volumeAvailableCapacity ?? 0)
            }
            let isRoot = vals.volumeIsRootFileSystem ?? (path == "/")
            let isRemovable = vals.volumeIsRemovable ?? false
            let name = vals.volumeName ?? (isRoot ? "Macintosh HD" : url.lastPathComponent)

            volumes.append(DiskVolumeInfo(
                name: name,
                path: path,
                totalBytes: total,
                availableBytes: available,
                isRoot: isRoot,
                isRemovable: isRemovable
            ))
        }

        return volumes.sorted { lhs, rhs in
            if lhs.isRoot != rhs.isRoot { return lhs.isRoot }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
}

/// An inaccessible path or I/O error encountered while scanning.
public struct DiskScanIssue: Identifiable, Equatable, Sendable {
    public let id: String
    public let path: String
    public let reason: String
    public let isPermissionDenied: Bool

    public init(path: String, reason: String, isPermissionDenied: Bool) {
        self.id = path
        self.path = path
        self.reason = reason
        self.isPermissionDenied = isPermissionDenied
    }
}

/// Compact arena node representing one file or directory in the scanned tree.
public struct DiskNodeRecord: Equatable, Sendable {
    public let id: Int
    public let parentIndex: Int
    public let name: String
    public let isDirectory: Bool
    public var size: Int64
    public var allocated: Int64
    public var itemCount: Int64
    public var fileCount: Int64
    public var folderCount: Int64
    /// Index into `DiskScanTree.extensions`. 0 for directories, 1 for files without extension.
    public let extId: UInt16
    public let modifiedAt: TimeInterval
    public var children: [Int]
    public var isDeleted: Bool

    public init(
        id: Int,
        parentIndex: Int,
        name: String,
        isDirectory: Bool,
        size: Int64,
        allocated: Int64,
        itemCount: Int64,
        fileCount: Int64,
        folderCount: Int64,
        extId: UInt16,
        modifiedAt: TimeInterval = 0,
        children: [Int] = [],
        isDeleted: Bool = false
    ) {
        self.id = id
        self.parentIndex = parentIndex
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.allocated = allocated
        self.itemCount = itemCount
        self.fileCount = fileCount
        self.folderCount = folderCount
        self.extId = extId
        self.modifiedAt = modifiedAt
        self.children = children
        self.isDeleted = isDeleted
    }
}

/// Aggregated statistics for one file extension within the currently selected scope.
public struct DiskFileTypeStat: Identifiable, Equatable, Sendable {
    public let id: String
    public let extKey: String
    public let extDisplay: String
    public let typeLabel: String
    public let size: Int64
    public let allocated: Int64
    public let fileCount: Int64
    public let sharePercent: Double
    public let colorHex: String

    public init(
        extKey: String,
        extDisplay: String,
        typeLabel: String,
        size: Int64,
        allocated: Int64,
        fileCount: Int64,
        sharePercent: Double,
        colorHex: String
    ) {
        self.id = extKey.isEmpty ? "__no_ext__" : extKey
        self.extKey = extKey
        self.extDisplay = extDisplay
        self.typeLabel = typeLabel
        self.size = size
        self.allocated = allocated
        self.fileCount = fileCount
        self.sharePercent = sharePercent
        self.colorHex = colorHex
    }
}

/// Flat row representing one large file in the Large Files list.
public struct DiskLargeFileEntry: Identifiable, Equatable, Sendable {
    public let id: Int
    public let name: String
    public let path: String
    public let relativePath: String
    public let extKey: String
    public let size: Int64
    public let allocated: Int64
    public let shareOfScope: Double
    public let modifiedAt: TimeInterval
    public let colorHex: String

    public init(
        id: Int,
        name: String,
        path: String,
        relativePath: String,
        extKey: String,
        size: Int64,
        allocated: Int64,
        shareOfScope: Double,
        modifiedAt: TimeInterval,
        colorHex: String
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.relativePath = relativePath
        self.extKey = extKey
        self.size = size
        self.allocated = allocated
        self.shareOfScope = shareOfScope
        self.modifiedAt = modifiedAt
        self.colorHex = colorHex
    }
}

public enum DiskSortColumn: String, CaseIterable, Sendable {
    case name
    case parentPercent
    case size
    case allocated
    case items
    case files
    case folders
}

public struct DiskScanProgress: Equatable, Sendable {
    public let scannedFiles: Int64
    public let scannedFolders: Int64
    public let scannedBytes: Int64
    public let scannedAllocated: Int64
    public let issueCount: Int
    public let currentPath: String

    public init(
        scannedFiles: Int64,
        scannedFolders: Int64,
        scannedBytes: Int64,
        scannedAllocated: Int64,
        issueCount: Int,
        currentPath: String
    ) {
        self.scannedFiles = scannedFiles
        self.scannedFolders = scannedFolders
        self.scannedBytes = scannedBytes
        self.scannedAllocated = scannedAllocated
        self.issueCount = issueCount
        self.currentPath = currentPath
    }
}

/// Complete in-memory arena of a scanned directory tree with fast querying and incremental deletion updates.
public final class DiskScanTree: @unchecked Sendable {
    public let rootPath: String
    public let rootIndex: Int = 0
    public private(set) var nodes: [DiskNodeRecord]
    /// Index 0 is reserved for directories (`""`), index 1 is reserved for files without extension (`""`).
    public private(set) var extensions: [String]
    public private(set) var issues: [DiskScanIssue]
    public private(set) var totalIssueCount: Int
    public let wasCancelled: Bool
    public let scanDurationSeconds: Double

    public static let noExtensionId: UInt16 = 1

    public init(
        rootPath: String,
        nodes: [DiskNodeRecord],
        extensions: [String],
        issues: [DiskScanIssue],
        totalIssueCount: Int,
        wasCancelled: Bool,
        scanDurationSeconds: Double
    ) {
        self.rootPath = rootPath
        self.nodes = nodes
        self.extensions = extensions
        self.issues = issues
        self.totalIssueCount = totalIssueCount
        self.wasCancelled = wasCancelled
        self.scanDurationSeconds = scanDurationSeconds
    }

    public var rootNode: DiskNodeRecord {
        nodes[rootIndex]
    }

    public func node(at index: Int) -> DiskNodeRecord? {
        guard index >= 0 && index < nodes.count else { return nil }
        let rec = nodes[index]
        return rec.isDeleted ? nil : rec
    }

    public func extensionKey(for extId: UInt16) -> String {
        let i = Int(extId)
        guard i >= 0 && i < extensions.count else { return "" }
        return extensions[i]
    }

    /// Reconstructs the absolute filesystem path for any node by walking parent indices.
    public func fullPath(of index: Int) -> String {
        guard index >= 0 && index < nodes.count else { return rootPath }
        if index == rootIndex { return rootPath }

        var parts: [String] = []
        var cur = index
        while cur != rootIndex && cur >= 0 && cur < nodes.count {
            parts.append(nodes[cur].name)
            cur = nodes[cur].parentIndex
        }
        parts.reverse()

        if rootPath == "/" {
            return "/" + parts.joined(separator: "/")
        }
        let trimmedRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        return trimmedRoot + "/" + parts.joined(separator: "/")
    }

    /// Relative path from a given ancestor directory index.
    public func relativePath(of index: Int, from ancestorIndex: Int) -> String {
        guard index >= 0 && index < nodes.count else { return "" }
        if index == ancestorIndex { return nodes[index].name }

        var parts: [String] = []
        var cur = index
        while cur != ancestorIndex && cur != rootIndex && cur >= 0 && cur < nodes.count {
            parts.append(nodes[cur].name)
            cur = nodes[cur].parentIndex
        }
        parts.reverse()
        return parts.joined(separator: "/")
    }

    /// Fraction (0...100) of parent's allocated (or logical) space used by this node.
    public func parentPercent(of index: Int, byAllocated: Bool = true) -> Double {
        guard index >= 0 && index < nodes.count else { return 0 }
        let node = nodes[index]
        if node.parentIndex < 0 || node.parentIndex >= nodes.count {
            return 100.0
        }
        let parent = nodes[node.parentIndex]
        let denom = byAllocated ? (parent.allocated > 0 ? parent.allocated : parent.size) : parent.size
        let numer = byAllocated ? (parent.allocated > 0 ? node.allocated : node.size) : node.size
        guard denom > 0 else { return 0 }
        return min(100.0, max(0.0, (Double(numer) / Double(denom)) * 100.0))
    }

    /// Direct non-deleted children of `index`, sorted according to column & direction.
    public func sortedChildren(
        of index: Int,
        by column: DiskSortColumn,
        ascending: Bool
    ) -> [Int] {
        guard index >= 0 && index < nodes.count else { return [] }
        let parent = nodes[index]
        let active = parent.children.filter { $0 >= 0 && $0 < nodes.count && !nodes[$0].isDeleted }
        let useAllocatedForPct = parent.allocated > 0

        return active.sorted { a, b in
            let na = nodes[a]
            let nb = nodes[b]
            let ordered: ComparisonResult
            switch column {
            case .name:
                ordered = na.name.localizedCaseInsensitiveCompare(nb.name)
            case .parentPercent:
                let va = useAllocatedForPct ? na.allocated : na.size
                let vb = useAllocatedForPct ? nb.allocated : nb.size
                ordered = va == vb ? .orderedSame : (va < vb ? .orderedAscending : .orderedDescending)
            case .size:
                ordered = na.size == nb.size ? .orderedSame : (na.size < nb.size ? .orderedAscending : .orderedDescending)
            case .allocated:
                ordered = na.allocated == nb.allocated ? .orderedSame : (na.allocated < nb.allocated ? .orderedAscending : .orderedDescending)
            case .items:
                ordered = na.itemCount == nb.itemCount ? .orderedSame : (na.itemCount < nb.itemCount ? .orderedAscending : .orderedDescending)
            case .files:
                ordered = na.fileCount == nb.fileCount ? .orderedSame : (na.fileCount < nb.fileCount ? .orderedAscending : .orderedDescending)
            case .folders:
                ordered = na.folderCount == nb.folderCount ? .orderedSame : (na.folderCount < nb.folderCount ? .orderedAscending : .orderedDescending)
            }
            if ordered == .orderedSame {
                return na.name.localizedCaseInsensitiveCompare(nb.name) == .orderedAscending
            }
            return ascending ? (ordered == .orderedAscending) : (ordered == .orderedDescending)
        }
    }

    /// Computes aggregated extension totals for all files under `scopeIndex` (or its parent if `scopeIndex` is a file).
    public func fileTypeStats(
        under scopeIndex: Int,
        byAllocated: Bool = false,
        limit: Int = 150,
        noExtensionDisplay: String = "(no extension)",
        noExtensionType: String = "No extension"
    ) -> [DiskFileTypeStat] {
        guard scopeIndex >= 0 && scopeIndex < nodes.count else { return [] }
        let effectiveRoot: Int
        if nodes[scopeIndex].isDirectory {
            effectiveRoot = scopeIndex
        } else if nodes[scopeIndex].parentIndex >= 0 {
            effectiveRoot = nodes[scopeIndex].parentIndex
        } else {
            effectiveRoot = rootIndex
        }
        guard !nodes[effectiveRoot].isDeleted else { return [] }

        let extCount = extensions.count
        var sizes = [Int64](repeating: 0, count: extCount)
        var allocs = [Int64](repeating: 0, count: extCount)
        var counts = [Int64](repeating: 0, count: extCount)

        var stack: [Int] = [effectiveRoot]
        stack.reserveCapacity(128)
        while let cur = stack.popLast() {
            let n = nodes[cur]
            if n.isDeleted { continue }
            if n.isDirectory {
                for child in n.children {
                    stack.append(child)
                }
            } else {
                let eid = Int(n.extId)
                if eid < extCount {
                    sizes[eid] += n.size
                    allocs[eid] += n.allocated
                    counts[eid] += 1
                }
            }
        }

        let scopeNode = nodes[effectiveRoot]
        let totalRef = byAllocated
            ? (scopeNode.allocated > 0 ? scopeNode.allocated : scopeNode.size)
            : (scopeNode.size > 0 ? scopeNode.size : scopeNode.allocated)

        var stats: [DiskFileTypeStat] = []
        stats.reserveCapacity(min(extCount, 256))
        for eid in 1..<extCount {
            let c = counts[eid]
            if c == 0 { continue }
            let key = extensions[eid]
            let s = sizes[eid]
            let a = allocs[eid]
            let metric = byAllocated ? a : s
            let pct = totalRef > 0 ? min(100.0, (Double(metric) / Double(totalRef)) * 100.0) : 0.0
            let disp = key.isEmpty ? noExtensionDisplay : key
            let label = Self.typeLabel(for: key, noExtensionType: noExtensionType)
            stats.append(DiskFileTypeStat(
                extKey: key,
                extDisplay: disp,
                typeLabel: label,
                size: s,
                allocated: a,
                fileCount: c,
                sharePercent: pct,
                colorHex: Self.colorHex(forExtension: key)
            ))
        }

        stats.sort { lhs, rhs in
            let lv = byAllocated ? lhs.allocated : lhs.size
            let rv = byAllocated ? rhs.allocated : rhs.size
            if lv != rv { return lv > rv }
            if lhs.fileCount != rhs.fileCount { return lhs.fileCount > rhs.fileCount }
            return lhs.extDisplay < rhs.extDisplay
        }
        if stats.count > limit {
            return Array(stats.prefix(limit))
        }
        return stats
    }

    /// Finds the largest files under `scopeIndex`, optionally filtered by extension key and/or substring query.
    public func largestFiles(
        under scopeIndex: Int,
        extFilter: String? = nil,
        searchQuery: String = "",
        byAllocated: Bool = true,
        limit: Int = 250
    ) -> [DiskLargeFileEntry] {
        guard scopeIndex >= 0 && scopeIndex < nodes.count else { return [] }
        let effectiveRoot: Int
        if nodes[scopeIndex].isDirectory {
            effectiveRoot = scopeIndex
        } else if nodes[scopeIndex].parentIndex >= 0 {
            effectiveRoot = nodes[scopeIndex].parentIndex
        } else {
            effectiveRoot = rootIndex
        }
        guard !nodes[effectiveRoot].isDeleted else { return [] }

        let targetExtId: UInt16?
        if let extFilter {
            if extFilter.isEmpty {
                targetExtId = Self.noExtensionId
            } else if let idx = extensions.firstIndex(of: extFilter) {
                targetExtId = UInt16(idx)
            } else {
                return []
            }
        } else {
            targetExtId = nil
        }

        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasQuery = !trimmedQuery.isEmpty

        // Collect candidates while keeping memory bounded via periodic pruning when huge.
        var candidates: [Int] = []
        candidates.reserveCapacity(min(limit * 4, 2048))
        var minKeptMetric: Int64 = -1

        func metricOf(_ idx: Int) -> Int64 {
            let n = nodes[idx]
            return byAllocated ? (n.allocated > 0 ? n.allocated : n.size) : n.size
        }

        func pruneCandidates() {
            candidates.sort { a, b in
                let ma = metricOf(a)
                let mb = metricOf(b)
                if ma != mb { return ma > mb }
                return nodes[a].size > nodes[b].size
            }
            if candidates.count > limit {
                candidates.removeSubrange(limit...)
                minKeptMetric = metricOf(candidates.last!)
            }
        }

        var stack: [Int] = [effectiveRoot]
        stack.reserveCapacity(128)
        while let cur = stack.popLast() {
            let n = nodes[cur]
            if n.isDeleted { continue }
            if n.isDirectory {
                // Fast branch-and-bound pruning: if the entire folder is smaller than our N-th largest file, skip it!
                if minKeptMetric > 0 {
                    let folderBound = byAllocated ? max(n.allocated, n.size) : n.size
                    if folderBound < minKeptMetric {
                        continue
                    }
                }
                for child in n.children {
                    stack.append(child)
                }
            } else {
                if let targetExtId, n.extId != targetExtId {
                    continue
                }
                let m = metricOf(cur)
                if minKeptMetric > 0 && m < minKeptMetric {
                    continue
                }
                if hasQuery && !n.name.lowercased().contains(trimmedQuery) {
                    continue
                }
                candidates.append(cur)
                if candidates.count >= limit * 4 {
                    pruneCandidates()
                }
            }
        }

        pruneCandidates()

        let scopeNode = nodes[effectiveRoot]
        let denom = byAllocated
            ? (scopeNode.allocated > 0 ? scopeNode.allocated : scopeNode.size)
            : (scopeNode.size > 0 ? scopeNode.size : scopeNode.allocated)

        return candidates.map { idx in
            let n = nodes[idx]
            let extKey = extensionKey(for: n.extId)
            let m = metricOf(idx)
            let share = denom > 0 ? min(100.0, (Double(m) / Double(denom)) * 100.0) : 0.0
            let full = fullPath(of: idx)
            let rel = relativePath(of: idx, from: effectiveRoot)
            return DiskLargeFileEntry(
                id: idx,
                name: n.name,
                path: full,
                relativePath: rel,
                extKey: extKey,
                size: n.size,
                allocated: n.allocated,
                shareOfScope: share,
                modifiedAt: n.modifiedAt,
                colorHex: Self.colorHex(forExtension: extKey)
            )
        }
    }

    /// Marks `nodeIndex` and its entire subtree deleted and updates ancestor totals immediately in O(depth).
    public func markDeleted(nodeIndex: Int) {
        guard nodeIndex > rootIndex && nodeIndex < nodes.count else { return }
        guard !nodes[nodeIndex].isDeleted else { return }

        let target = nodes[nodeIndex]
        let deltaSize = target.size
        let deltaAllocated = target.allocated
        let deltaItems = target.itemCount
        let deltaFiles = target.fileCount
        let deltaFolders = target.folderCount

        // Mark entire subtree deleted
        var stack: [Int] = [nodeIndex]
        while let cur = stack.popLast() {
            if nodes[cur].isDeleted { continue }
            nodes[cur].isDeleted = true
            for child in nodes[cur].children {
                stack.append(child)
            }
        }

        // Remove from parent's children list
        let parentIdx = target.parentIndex
        if parentIdx >= 0 && parentIdx < nodes.count {
            nodes[parentIdx].children.removeAll { $0 == nodeIndex }
        }

        // Subtract deltas up the ancestor chain
        var ancestor = parentIdx
        while ancestor >= 0 && ancestor < nodes.count {
            nodes[ancestor].size = max(0, nodes[ancestor].size - deltaSize)
            nodes[ancestor].allocated = max(0, nodes[ancestor].allocated - deltaAllocated)
            nodes[ancestor].itemCount = max(0, nodes[ancestor].itemCount - deltaItems)
            nodes[ancestor].fileCount = max(0, nodes[ancestor].fileCount - deltaFiles)
            nodes[ancestor].folderCount = max(0, nodes[ancestor].folderCount - deltaFolders)
            ancestor = nodes[ancestor].parentIndex
        }
    }

    /// Replaces the subtree rooted at `targetIndex` with a freshly rescanned subtree `replacement`.
    public func replaceSubtree(at targetIndex: Int, with replacement: DiskScanTree) {
        guard targetIndex >= 0 && targetIndex < nodes.count else { return }
        guard !nodes[targetIndex].isDeleted else { return }
        guard !replacement.nodes.isEmpty else { return }

        let oldTarget = nodes[targetIndex]
        let newRoot = replacement.nodes[0]

        // Mark old children deleted
        var oldStack = oldTarget.children
        while let cur = oldStack.popLast() {
            if nodes[cur].isDeleted { continue }
            nodes[cur].isDeleted = true
            for child in nodes[cur].children {
                oldStack.append(child)
            }
        }

        // Build extension ID remapping table
        var extMap: [String: UInt16] = [:]
        extMap.reserveCapacity(extensions.count)
        for i in 1..<extensions.count {
            extMap[extensions[i]] = UInt16(i)
        }
        var extRemap = [UInt16](repeating: 0, count: replacement.extensions.count)
        for i in 1..<replacement.extensions.count {
            let key = replacement.extensions[i]
            if let existing = extMap[key] {
                extRemap[i] = existing
            } else if extensions.count < Int(UInt16.max) {
                let nextId = UInt16(extensions.count)
                extensions.append(key)
                extMap[key] = nextId
                extRemap[i] = nextId
            } else {
                extRemap[i] = Self.noExtensionId
            }
        }

        // Append non-root nodes from replacement with offset indices
        let baseOffset = nodes.count - 1 // replacement index k (>=1) maps to baseOffset + k
        var newDirectChildren: [Int] = []
        newDirectChildren.reserveCapacity(newRoot.children.count)

        for rIdx in 1..<replacement.nodes.count {
            let rNode = replacement.nodes[rIdx]
            let mappedId = baseOffset + rIdx
            let mappedParent = rNode.parentIndex == 0 ? targetIndex : (baseOffset + rNode.parentIndex)
            let mappedChildren = rNode.children.map { baseOffset + $0 }
            let mappedExt = rNode.isDirectory ? 0 : extRemap[Int(rNode.extId)]
            nodes.append(DiskNodeRecord(
                id: mappedId,
                parentIndex: mappedParent,
                name: rNode.name,
                isDirectory: rNode.isDirectory,
                size: rNode.size,
                allocated: rNode.allocated,
                itemCount: rNode.itemCount,
                fileCount: rNode.fileCount,
                folderCount: rNode.folderCount,
                extId: mappedExt,
                modifiedAt: rNode.modifiedAt,
                children: mappedChildren,
                isDeleted: false
            ))
            if rNode.parentIndex == 0 {
                newDirectChildren.append(mappedId)
            }
        }

        // Update target node itself
        nodes[targetIndex].size = newRoot.size
        nodes[targetIndex].allocated = newRoot.allocated
        nodes[targetIndex].itemCount = newRoot.itemCount
        nodes[targetIndex].fileCount = newRoot.fileCount
        nodes[targetIndex].folderCount = newRoot.folderCount
        nodes[targetIndex].children = newDirectChildren

        // Propagate deltas to ancestors
        let dSize = newRoot.size - oldTarget.size
        let dAlloc = newRoot.allocated - oldTarget.allocated
        let dItems = newRoot.itemCount - oldTarget.itemCount
        let dFiles = newRoot.fileCount - oldTarget.fileCount
        let dFolders = newRoot.folderCount - oldTarget.folderCount

        var ancestor = oldTarget.parentIndex
        while ancestor >= 0 && ancestor < nodes.count {
            nodes[ancestor].size = max(0, nodes[ancestor].size + dSize)
            nodes[ancestor].allocated = max(0, nodes[ancestor].allocated + dAlloc)
            nodes[ancestor].itemCount = max(0, nodes[ancestor].itemCount + dItems)
            nodes[ancestor].fileCount = max(0, nodes[ancestor].fileCount + dFiles)
            nodes[ancestor].folderCount = max(0, nodes[ancestor].folderCount + dFolders)
            ancestor = nodes[ancestor].parentIndex
        }
    }

    // MARK: - Helpers

    public static func extractExtension(from name: String) -> String {
        guard !name.isEmpty else { return "" }
        let startIndex = name.first == "." ? name.index(after: name.startIndex) : name.startIndex
        guard startIndex < name.endIndex else { return "" }
        let slice = name[startIndex...]
        guard let dotIdx = slice.lastIndex(of: ".") else { return "" }
        let extStart = slice.index(after: dotIdx)
        guard extStart < slice.endIndex else { return "" }
        let ext = slice[extStart...]
        guard ext.count <= 16 else { return "" }
        for ch in ext {
            if ch.isWhitespace || ch == "/" { return "" }
        }
        return "." + ext.lowercased()
    }

    public static func typeLabel(for extKey: String, noExtensionType: String = "No extension") -> String {
        guard !extKey.isEmpty else { return noExtensionType }
        let raw = extKey.hasPrefix(".") ? String(extKey.dropFirst()) : extKey
        return "\(raw.uppercased()) file"
    }

    private static let extensionPalette: [String] = [
        "#4BA3E3", "#E87A3E", "#9B6DF0", "#3FB96B",
        "#E55353", "#2BB5B5", "#C4B429", "#5C85F5",
        "#DF62B0", "#49C28E", "#E09A2B", "#7B8CF7",
        "#E86985", "#35A8D6", "#9EBF3B", "#B374E8"
    ]

    public static func colorHex(forExtension extKey: String) -> String {
        if extKey.isEmpty { return "#E87A3E" }
        var hash: UInt64 = 14695981039346656037
        for b in extKey.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 1099511628211
        }
        return extensionPalette[Int(hash % UInt64(extensionPalette.count))]
    }
}
