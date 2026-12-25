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

/// Trivial 48-byte arena node stored contiguously inside `DiskScanTree` with zero per-node heap allocations.
/// Names live in a shared UTF-8 byte buffer (`namePool`), and directory children form an intrusive singly-linked list
/// via `firstChild` / `nextSibling`.
public struct CompactDiskNode: Sendable {
    public static let noNode: Int32 = -1
    public static let maxNameLength: Int = 0x3FFF
    private static let lengthMask: UInt16 = 0x3FFF
    private static let directoryBit: UInt16 = 0x4000
    private static let deletedBit: UInt16 = 0x8000

    public var size: Int64
    public var allocated: Int64
    public var parentIndex: Int32
    public var firstChild: Int32
    public var nextSibling: Int32
    public var nameOffset: UInt32
    public var fileCount: UInt32
    public var folderCount: UInt32
    public var modifiedAtSec: UInt32
    public var nameLengthAndFlags: UInt16
    public var extId: UInt16

    @inline(__always)
    public init(
        parentIndex: Int32,
        nameOffset: UInt32,
        nameLength: UInt16,
        isDirectory: Bool,
        size: Int64,
        allocated: Int64,
        fileCount: UInt32,
        folderCount: UInt32,
        extId: UInt16,
        modifiedAt: TimeInterval = 0,
        firstChild: Int32 = CompactDiskNode.noNode,
        nextSibling: Int32 = CompactDiskNode.noNode,
        isDeleted: Bool = false
    ) {
        self.size = size
        self.allocated = allocated
        self.parentIndex = parentIndex
        self.firstChild = firstChild
        self.nextSibling = nextSibling
        self.nameOffset = nameOffset
        self.fileCount = fileCount
        self.folderCount = folderCount
        if modifiedAt > 0 && modifiedAt.isFinite {
            self.modifiedAtSec = UInt32(clamping: Int64(modifiedAt))
        } else {
            self.modifiedAtSec = 0
        }
        var packed = nameLength & Self.lengthMask
        if isDirectory { packed |= Self.directoryBit }
        if isDeleted { packed |= Self.deletedBit }
        self.nameLengthAndFlags = packed
        self.extId = extId
    }

    @inline(__always)
    public var nameLength: Int {
        Int(nameLengthAndFlags & Self.lengthMask)
    }

    @inline(__always)
    public var isDirectory: Bool {
        (nameLengthAndFlags & Self.directoryBit) != 0
    }

    @inline(__always)
    public var isDeleted: Bool {
        get { (nameLengthAndFlags & Self.deletedBit) != 0 }
        set {
            if newValue {
                nameLengthAndFlags |= Self.deletedBit
            } else {
                nameLengthAndFlags &= ~Self.deletedBit
            }
        }
    }

    @inline(__always)
    public var itemCount: Int64 {
        Int64(fileCount) + Int64(folderCount)
    }

    @inline(__always)
    public var modifiedAt: TimeInterval {
        TimeInterval(modifiedAtSec)
    }
}

/// On-demand value snapshot of a single file or directory node in `DiskScanTree`.
/// Constructed lazily only for nodes inspected by UI or callers (never stored for all nodes).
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

/// Compact in-memory arena of a scanned directory tree backed by 48-byte trivial structs
/// and a single contiguous UTF-8 name pool, with zero per-node heap allocations.
public final class DiskScanTree: @unchecked Sendable {
    public let rootPath: String
    public let rootIndex: Int = 0
    internal private(set) var compactNodes: [CompactDiskNode]
    internal private(set) var namePool: [UInt8]
    /// Index 0 is reserved for directories (`""`), index 1 is reserved for files without extension (`""`).
    public private(set) var extensions: [String]
    public private(set) var issues: [DiskScanIssue]
    public private(set) var totalIssueCount: Int
    public let wasCancelled: Bool
    public let scanDurationSeconds: Double

    public static let noExtensionId: UInt16 = 1

    public init(
        rootPath: String,
        compactNodes: [CompactDiskNode],
        namePool: [UInt8],
        extensions: [String],
        issues: [DiskScanIssue],
        totalIssueCount: Int,
        wasCancelled: Bool,
        scanDurationSeconds: Double
    ) {
        self.rootPath = rootPath
        self.compactNodes = compactNodes
        self.namePool = namePool
        self.extensions = extensions
        self.issues = issues
        self.totalIssueCount = totalIssueCount
        self.wasCancelled = wasCancelled
        self.scanDurationSeconds = scanDurationSeconds
    }

    /// Convenience initializer converting `DiskNodeRecord` snapshots into the compact arena layout.
    public convenience init(
        rootPath: String,
        nodes: [DiskNodeRecord],
        extensions: [String],
        issues: [DiskScanIssue],
        totalIssueCount: Int,
        wasCancelled: Bool,
        scanDurationSeconds: Double
    ) {
        var pool: [UInt8] = []
        pool.reserveCapacity(nodes.count * 16)
        var compact: [CompactDiskNode] = []
        compact.reserveCapacity(nodes.count)

        for n in nodes {
            let (offset, len) = Self.appendName(n.name, to: &pool)
            compact.append(CompactDiskNode(
                parentIndex: Int32(clamping: n.parentIndex),
                nameOffset: offset,
                nameLength: len,
                isDirectory: n.isDirectory,
                size: n.size,
                allocated: n.allocated,
                fileCount: UInt32(clamping: max(0, n.fileCount)),
                folderCount: UInt32(clamping: max(0, n.folderCount)),
                extId: n.extId,
                modifiedAt: n.modifiedAt,
                firstChild: CompactDiskNode.noNode,
                nextSibling: CompactDiskNode.noNode,
                isDeleted: n.isDeleted
            ))
        }

        // Wire up intrusive child linked lists from each record's `children` array.
        for (idx, n) in nodes.enumerated() where !n.children.isEmpty {
            var first: Int32 = CompactDiskNode.noNode
            var prev: Int32 = CompactDiskNode.noNode
            for child in n.children where child >= 0 && child < compact.count {
                let c32 = Int32(child)
                if first < 0 {
                    first = c32
                } else {
                    compact[Int(prev)].nextSibling = c32
                }
                prev = c32
            }
            compact[idx].firstChild = first
        }

        self.init(
            rootPath: rootPath,
            compactNodes: compact,
            namePool: pool,
            extensions: extensions,
            issues: issues,
            totalIssueCount: totalIssueCount,
            wasCancelled: wasCancelled,
            scanDurationSeconds: scanDurationSeconds
        )
    }

    public var nodeCount: Int {
        compactNodes.count
    }

    /// Approximate heap bytes retained by the core arena buffers (`compactNodes` + `namePool`).
    public var estimatedArenaBytes: Int {
        compactNodes.capacity * MemoryLayout<CompactDiskNode>.stride + namePool.capacity
    }

    public var rootNode: DiskNodeRecord {
        materializeNode(at: rootIndex, includeChildren: true)
    }

    public func node(at index: Int) -> DiskNodeRecord? {
        guard index >= 0 && index < compactNodes.count else { return nil }
        guard !compactNodes[index].isDeleted else { return nil }
        return materializeNode(at: index, includeChildren: true)
    }

    /// Lightweight node lookup without allocating a `children` array.
    public func nodeSummary(at index: Int) -> DiskNodeRecord? {
        guard index >= 0 && index < compactNodes.count else { return nil }
        guard !compactNodes[index].isDeleted else { return nil }
        return materializeNode(at: index, includeChildren: false)
    }

    public func parentIndex(of index: Int) -> Int {
        guard index >= 0 && index < compactNodes.count else { return -1 }
        return Int(compactNodes[index].parentIndex)
    }

    public func isDeleted(at index: Int) -> Bool {
        guard index >= 0 && index < compactNodes.count else { return true }
        return compactNodes[index].isDeleted
    }

    public func isDirectory(at index: Int) -> Bool {
        guard index >= 0 && index < compactNodes.count else { return false }
        return compactNodes[index].isDirectory
    }

    public func hasActiveChildren(of index: Int) -> Bool {
        guard index >= 0 && index < compactNodes.count else { return false }
        let n = compactNodes[index]
        guard n.isDirectory && !n.isDeleted else { return false }
        var cur = n.firstChild
        while cur >= 0 {
            let idx = Int(cur)
            if !compactNodes[idx].isDeleted {
                return true
            }
            cur = compactNodes[idx].nextSibling
        }
        return false
    }

    public func children(of index: Int) -> [Int] {
        guard index >= 0 && index < compactNodes.count else { return [] }
        let n = compactNodes[index]
        guard n.isDirectory && !n.isDeleted else { return [] }
        var result: [Int] = []
        var cur = n.firstChild
        while cur >= 0 {
            let idx = Int(cur)
            if !compactNodes[idx].isDeleted {
                result.append(idx)
            }
            cur = compactNodes[idx].nextSibling
        }
        return result
    }

    /// Returns `true` if `index` is a strict descendant of `ancestorIndex`.
    public func isDescendant(_ index: Int, of ancestorIndex: Int) -> Bool {
        guard index >= 0 && index < compactNodes.count,
              ancestorIndex >= 0 && ancestorIndex < compactNodes.count,
              index != ancestorIndex else {
            return false
        }
        var cur = Int(compactNodes[index].parentIndex)
        while cur >= 0 && cur < compactNodes.count {
            if cur == ancestorIndex { return true }
            cur = Int(compactNodes[cur].parentIndex)
        }
        return false
    }

    public func nodeName(at index: Int) -> String {
        guard index >= 0 && index < compactNodes.count else { return "" }
        return decodeName(of: compactNodes[index])
    }

    /// Case-insensitive substring match against a node's name without allocating a `String` for ASCII queries.
    public func nameContainsLowercased(at index: Int, lowercasedQuery: String) -> Bool {
        guard index >= 0 && index < compactNodes.count else { return false }
        guard !lowercasedQuery.isEmpty else { return true }
        let n = compactNodes[index]
        let offset = Int(n.nameOffset)
        let len = n.nameLength
        guard len > 0, offset >= 0, offset + len <= namePool.count else { return false }

        // Fast zero-allocation path for pure ASCII queries
        var queryIsAscii = true
        for b in lowercasedQuery.utf8 where b >= 0x80 {
            queryIsAscii = false
            break
        }
        if queryIsAscii {
            let qBytes = Array(lowercasedQuery.utf8)
            let qLen = qBytes.count
            guard qLen <= len else { return false }
            let end = offset + len - qLen
            return namePool.withUnsafeBufferPointer { buf in
                let first = qBytes[0]
                var i = offset
                while i <= end {
                    let b0 = Self.asciiLower(buf[i])
                    if b0 == first {
                        var matched = true
                        var j = 1
                        while j < qLen {
                            if Self.asciiLower(buf[i + j]) != qBytes[j] {
                                matched = false
                                break
                            }
                            j += 1
                        }
                        if matched { return true }
                    }
                    i += 1
                }
                return false
            }
        }

        return decodeName(of: n).lowercased().contains(lowercasedQuery)
    }

    public func extensionKey(for extId: UInt16) -> String {
        let i = Int(extId)
        guard i >= 0 && i < extensions.count else { return "" }
        return extensions[i]
    }

    /// Reconstructs the absolute filesystem path for any node by walking parent indices.
    public func fullPath(of index: Int) -> String {
        guard index >= 0 && index < compactNodes.count else { return rootPath }
        if index == rootIndex { return rootPath }

        var parts: [String] = []
        var cur = index
        while cur != rootIndex && cur >= 0 && cur < compactNodes.count {
            parts.append(decodeName(of: compactNodes[cur]))
            cur = Int(compactNodes[cur].parentIndex)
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
        guard index >= 0 && index < compactNodes.count else { return "" }
        if index == ancestorIndex { return decodeName(of: compactNodes[index]) }

        var parts: [String] = []
        var cur = index
        while cur != ancestorIndex && cur != rootIndex && cur >= 0 && cur < compactNodes.count {
            parts.append(decodeName(of: compactNodes[cur]))
            cur = Int(compactNodes[cur].parentIndex)
        }
        parts.reverse()
        return parts.joined(separator: "/")
    }

    /// Fraction (0...100) of parent's allocated (or logical) space used by this node.
    public func parentPercent(of index: Int, byAllocated: Bool = true) -> Double {
        guard index >= 0 && index < compactNodes.count else { return 0 }
        let node = compactNodes[index]
        let pIdx = Int(node.parentIndex)
        if pIdx < 0 || pIdx >= compactNodes.count {
            return 100.0
        }
        let parent = compactNodes[pIdx]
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
        guard index >= 0 && index < compactNodes.count else { return [] }
        let parent = compactNodes[index]
        guard parent.isDirectory && !parent.isDeleted else { return [] }

        var active: [Int] = []
        var cur = parent.firstChild
        while cur >= 0 {
            let idx = Int(cur)
            if !compactNodes[idx].isDeleted {
                active.append(idx)
            }
            cur = compactNodes[idx].nextSibling
        }
        guard active.count > 1 else { return active }

        let useAllocatedForPct = parent.allocated > 0

        if column == .name {
            // Decode names once per child when sorting by name
            var pairs = active.map { (idx: $0, name: decodeName(of: compactNodes[$0])) }
            pairs.sort { a, b in
                let ordered = a.name.localizedCaseInsensitiveCompare(b.name)
                return ascending ? (ordered == .orderedAscending) : (ordered == .orderedDescending)
            }
            return pairs.map(\.idx)
        }

        return active.sorted { a, b in
            let na = compactNodes[a]
            let nb = compactNodes[b]
            let ordered: ComparisonResult
            switch column {
            case .name:
                ordered = decodeName(of: na).localizedCaseInsensitiveCompare(decodeName(of: nb))
            case .parentPercent:
                let va = useAllocatedForPct ? na.allocated : na.size
                let vb = useAllocatedForPct ? nb.allocated : nb.size
                ordered = va == vb ? .orderedSame : (va < vb ? .orderedAscending : .orderedDescending)
            case .size:
                ordered = na.size == nb.size ? .orderedSame : (na.size < nb.size ? .orderedAscending : .orderedDescending)
            case .allocated:
                ordered = na.allocated == nb.allocated ? .orderedSame : (na.allocated < nb.allocated ? .orderedAscending : .orderedDescending)
            case .items:
                let ia = na.itemCount
                let ib = nb.itemCount
                ordered = ia == ib ? .orderedSame : (ia < ib ? .orderedAscending : .orderedDescending)
            case .files:
                ordered = na.fileCount == nb.fileCount ? .orderedSame : (na.fileCount < nb.fileCount ? .orderedAscending : .orderedDescending)
            case .folders:
                ordered = na.folderCount == nb.folderCount ? .orderedSame : (na.folderCount < nb.folderCount ? .orderedAscending : .orderedDescending)
            }
            if ordered == .orderedSame {
                return decodeName(of: na).localizedCaseInsensitiveCompare(decodeName(of: nb)) == .orderedAscending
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
        guard scopeIndex >= 0 && scopeIndex < compactNodes.count else { return [] }
        let effectiveRoot: Int
        if compactNodes[scopeIndex].isDirectory {
            effectiveRoot = scopeIndex
        } else if compactNodes[scopeIndex].parentIndex >= 0 {
            effectiveRoot = Int(compactNodes[scopeIndex].parentIndex)
        } else {
            effectiveRoot = rootIndex
        }
        guard !compactNodes[effectiveRoot].isDeleted else { return [] }

        let extCount = extensions.count
        var sizes = [Int64](repeating: 0, count: extCount)
        var allocs = [Int64](repeating: 0, count: extCount)
        var counts = [Int64](repeating: 0, count: extCount)

        var stack: [Int32] = [Int32(effectiveRoot)]
        stack.reserveCapacity(128)
        while let cur32 = stack.popLast() {
            let n = compactNodes[Int(cur32)]
            if n.isDeleted { continue }
            if n.isDirectory {
                var child = n.firstChild
                while child >= 0 {
                    stack.append(child)
                    child = compactNodes[Int(child)].nextSibling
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

        let scopeNode = compactNodes[effectiveRoot]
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
        guard scopeIndex >= 0 && scopeIndex < compactNodes.count else { return [] }
        let effectiveRoot: Int
        if compactNodes[scopeIndex].isDirectory {
            effectiveRoot = scopeIndex
        } else if compactNodes[scopeIndex].parentIndex >= 0 {
            effectiveRoot = Int(compactNodes[scopeIndex].parentIndex)
        } else {
            effectiveRoot = rootIndex
        }
        guard !compactNodes[effectiveRoot].isDeleted else { return [] }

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
            let n = compactNodes[idx]
            return byAllocated ? (n.allocated > 0 ? n.allocated : n.size) : n.size
        }

        func pruneCandidates() {
            candidates.sort { a, b in
                let ma = metricOf(a)
                let mb = metricOf(b)
                if ma != mb { return ma > mb }
                return compactNodes[a].size > compactNodes[b].size
            }
            if candidates.count > limit {
                candidates.removeSubrange(limit...)
                minKeptMetric = metricOf(candidates.last!)
            }
        }

        var stack: [Int32] = [Int32(effectiveRoot)]
        stack.reserveCapacity(128)
        while let cur32 = stack.popLast() {
            let cur = Int(cur32)
            let n = compactNodes[cur]
            if n.isDeleted { continue }
            if n.isDirectory {
                // Fast branch-and-bound pruning: if the entire folder is smaller than our N-th largest file, skip it!
                if minKeptMetric > 0 {
                    let folderBound = byAllocated ? max(n.allocated, n.size) : n.size
                    if folderBound < minKeptMetric {
                        continue
                    }
                }
                var child = n.firstChild
                while child >= 0 {
                    stack.append(child)
                    child = compactNodes[Int(child)].nextSibling
                }
            } else {
                if let targetExtId, n.extId != targetExtId {
                    continue
                }
                let m = metricOf(cur)
                if minKeptMetric > 0 && m < minKeptMetric {
                    continue
                }
                if hasQuery && !nameContainsLowercased(at: cur, lowercasedQuery: trimmedQuery) {
                    continue
                }
                candidates.append(cur)
                if candidates.count >= limit * 4 {
                    pruneCandidates()
                }
            }
        }

        pruneCandidates()

        let scopeNode = compactNodes[effectiveRoot]
        let denom = byAllocated
            ? (scopeNode.allocated > 0 ? scopeNode.allocated : scopeNode.size)
            : (scopeNode.size > 0 ? scopeNode.size : scopeNode.allocated)

        return candidates.map { idx in
            let n = compactNodes[idx]
            let extKey = extensionKey(for: n.extId)
            let m = metricOf(idx)
            let share = denom > 0 ? min(100.0, (Double(m) / Double(denom)) * 100.0) : 0.0
            let full = fullPath(of: idx)
            let rel = relativePath(of: idx, from: effectiveRoot)
            return DiskLargeFileEntry(
                id: idx,
                name: decodeName(of: n),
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
        guard nodeIndex > rootIndex && nodeIndex < compactNodes.count else { return }
        guard !compactNodes[nodeIndex].isDeleted else { return }

        let target = compactNodes[nodeIndex]
        let deltaSize = target.size
        let deltaAllocated = target.allocated
        let deltaFiles = target.fileCount
        let deltaFolders = target.folderCount
        let parentIdx = Int(target.parentIndex)

        // Detach from parent's intrusive child linked list first
        if parentIdx >= 0 && parentIdx < compactNodes.count {
            var cur = compactNodes[parentIdx].firstChild
            var prev: Int32 = CompactDiskNode.noNode
            let target32 = Int32(nodeIndex)
            while cur >= 0 {
                let next = compactNodes[Int(cur)].nextSibling
                if cur == target32 {
                    if prev < 0 {
                        compactNodes[parentIdx].firstChild = next
                    } else {
                        compactNodes[Int(prev)].nextSibling = next
                    }
                    break
                }
                prev = cur
                cur = next
            }
        }

        // Mark entire subtree deleted and detach links
        var stack: [Int32] = [Int32(nodeIndex)]
        while let cur32 = stack.popLast() {
            let cur = Int(cur32)
            if compactNodes[cur].isDeleted { continue }
            var child = compactNodes[cur].firstChild
            while child >= 0 {
                let next = compactNodes[Int(child)].nextSibling
                stack.append(child)
                child = next
            }
            compactNodes[cur].isDeleted = true
            compactNodes[cur].firstChild = CompactDiskNode.noNode
            compactNodes[cur].nextSibling = CompactDiskNode.noNode
        }

        // Subtract deltas up the ancestor chain
        var ancestor = parentIdx
        while ancestor >= 0 && ancestor < compactNodes.count {
            compactNodes[ancestor].size = max(0, compactNodes[ancestor].size - deltaSize)
            compactNodes[ancestor].allocated = max(0, compactNodes[ancestor].allocated - deltaAllocated)
            compactNodes[ancestor].fileCount = compactNodes[ancestor].fileCount > deltaFiles
                ? (compactNodes[ancestor].fileCount - deltaFiles) : 0
            compactNodes[ancestor].folderCount = compactNodes[ancestor].folderCount > deltaFolders
                ? (compactNodes[ancestor].folderCount - deltaFolders) : 0
            ancestor = Int(compactNodes[ancestor].parentIndex)
        }
    }

    /// Replaces the subtree rooted at `targetIndex` with a freshly rescanned subtree `replacement`,
    /// reusing the old subtree's node slots so repeated targeted rescans do not grow `compactNodes` unboundedly.
    public func replaceSubtree(at targetIndex: Int, with replacement: DiskScanTree) {
        guard targetIndex >= 0 && targetIndex < compactNodes.count else { return }
        guard !compactNodes[targetIndex].isDeleted else { return }
        guard !replacement.compactNodes.isEmpty else { return }

        let oldTarget = compactNodes[targetIndex]
        let newRoot = replacement.compactNodes[0]

        // Collect all old descendant slots for reuse and mark them deleted
        var freeSlots: [Int] = []
        var oldStack: [Int32] = []
        var ch = oldTarget.firstChild
        while ch >= 0 {
            oldStack.append(ch)
            ch = compactNodes[Int(ch)].nextSibling
        }
        while let cur32 = oldStack.popLast() {
            let cur = Int(cur32)
            if compactNodes[cur].isDeleted { continue }
            var c = compactNodes[cur].firstChild
            while c >= 0 {
                let next = compactNodes[Int(c)].nextSibling
                oldStack.append(c)
                c = next
            }
            compactNodes[cur].isDeleted = true
            compactNodes[cur].firstChild = CompactDiskNode.noNode
            compactNodes[cur].nextSibling = CompactDiskNode.noNode
            freeSlots.append(cur)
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

        // Assign destination indices for every node in `replacement`, reusing `freeSlots` first
        let rCount = replacement.compactNodes.count
        var mappedIds = [Int32](repeating: CompactDiskNode.noNode, count: rCount)
        mappedIds[0] = Int32(targetIndex)

        var freeCursor = 0
        var extraNeeded = 0
        for rIdx in 1..<rCount {
            if freeCursor < freeSlots.count {
                mappedIds[rIdx] = Int32(freeSlots[freeCursor])
                freeCursor += 1
            } else {
                mappedIds[rIdx] = Int32(compactNodes.count + extraNeeded)
                extraNeeded += 1
            }
        }

        if extraNeeded > 0 {
            let placeholder = CompactDiskNode(
                parentIndex: CompactDiskNode.noNode,
                nameOffset: 0,
                nameLength: 0,
                isDirectory: false,
                size: 0,
                allocated: 0,
                fileCount: 0,
                folderCount: 0,
                extId: 0,
                isDeleted: true
            )
            compactNodes.append(contentsOf: repeatElement(placeholder, count: extraNeeded))
        }

        // Append non-root names from replacement's pool
        let nameBase = namePool.count
        let canAppendPool = nameBase + replacement.namePool.count <= Int(UInt32.max)
        if canAppendPool {
            namePool.append(contentsOf: replacement.namePool)
        }

        for rIdx in 1..<rCount {
            var node = replacement.compactNodes[rIdx]
            let dstIdx = Int(mappedIds[rIdx])
            node.parentIndex = node.parentIndex >= 0 ? mappedIds[Int(node.parentIndex)] : Int32(targetIndex)
            node.firstChild = node.firstChild >= 0 ? mappedIds[Int(node.firstChild)] : CompactDiskNode.noNode
            node.nextSibling = node.nextSibling >= 0 ? mappedIds[Int(node.nextSibling)] : CompactDiskNode.noNode
            if canAppendPool {
                node.nameOffset = UInt32(nameBase) &+ node.nameOffset
            } else {
                node.nameOffset = 0
                node.nameLengthAndFlags &= ~UInt16(CompactDiskNode.maxNameLength)
            }
            if !node.isDirectory {
                node.extId = extRemap[Int(node.extId)]
            }
            compactNodes[dstIdx] = node
        }

        // Update target node itself
        compactNodes[targetIndex].size = newRoot.size
        compactNodes[targetIndex].allocated = newRoot.allocated
        compactNodes[targetIndex].fileCount = newRoot.fileCount
        compactNodes[targetIndex].folderCount = newRoot.folderCount
        compactNodes[targetIndex].firstChild = newRoot.firstChild >= 0
            ? mappedIds[Int(newRoot.firstChild)]
            : CompactDiskNode.noNode

        // Propagate deltas to ancestors
        let dSize = newRoot.size - oldTarget.size
        let dAlloc = newRoot.allocated - oldTarget.allocated
        let dFiles = Int64(newRoot.fileCount) - Int64(oldTarget.fileCount)
        let dFolders = Int64(newRoot.folderCount) - Int64(oldTarget.folderCount)

        var ancestor = Int(oldTarget.parentIndex)
        while ancestor >= 0 && ancestor < compactNodes.count {
            compactNodes[ancestor].size = max(0, compactNodes[ancestor].size + dSize)
            compactNodes[ancestor].allocated = max(0, compactNodes[ancestor].allocated + dAlloc)
            compactNodes[ancestor].fileCount = UInt32(clamping: max(0, Int64(compactNodes[ancestor].fileCount) + dFiles))
            compactNodes[ancestor].folderCount = UInt32(clamping: max(0, Int64(compactNodes[ancestor].folderCount) + dFolders))
            ancestor = Int(compactNodes[ancestor].parentIndex)
        }
    }

    // MARK: - Internal Name Pool & Materialization Helpers

    @inline(__always)
    internal static func appendName(_ name: String, to pool: inout [UInt8]) -> (offset: UInt32, length: UInt16) {
        let utf8 = name.utf8
        let byteLen = min(utf8.count, CompactDiskNode.maxNameLength)
        guard byteLen > 0 else { return (0, 0) }
        guard pool.count + byteLen <= Int(UInt32.max) else { return (0, 0) }
        let offset = UInt32(pool.count)
        if byteLen == utf8.count {
            pool.append(contentsOf: utf8)
        } else {
            pool.append(contentsOf: utf8.prefix(byteLen))
        }
        return (offset, UInt16(byteLen))
    }

    @inline(__always)
    private func decodeName(of node: CompactDiskNode) -> String {
        let offset = Int(node.nameOffset)
        let len = node.nameLength
        guard len > 0, offset >= 0, offset + len <= namePool.count else { return "" }
        return namePool.withUnsafeBufferPointer { buf in
            let slice = UnsafeBufferPointer(rebasing: buf[offset..<(offset + len)])
            return String(decoding: slice, as: UTF8.self)
        }
    }

    private func materializeNode(at index: Int, includeChildren: Bool) -> DiskNodeRecord {
        let n = compactNodes[index]
        return DiskNodeRecord(
            id: index,
            parentIndex: Int(n.parentIndex),
            name: decodeName(of: n),
            isDirectory: n.isDirectory,
            size: n.size,
            allocated: n.allocated,
            itemCount: n.itemCount,
            fileCount: Int64(n.fileCount),
            folderCount: Int64(n.folderCount),
            extId: n.extId,
            modifiedAt: n.modifiedAt,
            children: includeChildren ? children(of: index) : [],
            isDeleted: n.isDeleted
        )
    }

    @inline(__always)
    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? (byte + 32) : byte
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
