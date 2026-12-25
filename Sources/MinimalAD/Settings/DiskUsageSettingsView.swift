import SwiftUI
import AppKit
import MinimalADCore

private final class AtomicDiskCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

public enum DiskLeftViewMode: String, CaseIterable, Sendable {
    case tree
    case largeFiles
}

public struct DiskTreeRowItem: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case node(
            nodeIndex: Int,
            depth: Int,
            name: String,
            isDirectory: Bool,
            hasChildren: Bool,
            isExpanded: Bool,
            parentPercent: Double,
            size: Int64,
            allocated: Int64,
            itemCount: Int64,
            fileCount: Int64,
            folderCount: Int64,
            colorHex: String
        )
        case showMore(parentIndex: Int, depth: Int, remainingCount: Int)
    }

    public let id: String
    public let kind: Kind
}

@MainActor
public final class DiskUsageViewModel: ObservableObject {
    @Published public var volumes: [DiskVolumeInfo] = []
    @Published public var targetPath: String = NSHomeDirectory()
    @Published public var tree: DiskScanTree? = nil
    @Published public var isScanning: Bool = false
    @Published public var isDeleting: Bool = false
    @Published public var scanProgress: DiskScanProgress? = nil

    @Published public var leftMode: DiskLeftViewMode = .tree
    @Published public var selectedNodeId: Int = 0
    @Published public var largeFilesScopeId: Int = 0
    @Published public var inspectedLargeFileId: Int? = nil
    @Published public var expandedNodes: Set<Int> = [0]
    @Published public var uncappedParents: Set<Int> = []
    @Published public var sortColumn: DiskSortColumn = .allocated
    @Published public var sortAscending: Bool = false

    @Published public var searchQuery: String = ""
    @Published public var activeExtFilter: String? = nil
    @Published public var queuedNodeIds: Set<Int> = []

    @Published public private(set) var visibleTreeRows: [DiskTreeRowItem] = []
    @Published public private(set) var fileTypeStats: [DiskFileTypeStat] = []
    @Published public private(set) var largeFiles: [DiskLargeFileEntry] = []

    private var cancelFlag: AtomicDiskCancelFlag? = nil
    private var derivedGeneration: Int = 0
    private var idleReleaseTask: Task<Void, Never>? = nil
    private var pendingReleaseAfterDelete: Bool = false
    private var cachedNoExtDisplay: String = "(no extension)"
    private var cachedNoExtType: String = "No extension"

    private static let defaultChildrenCap = 1500
    private static let defaultIdleReleaseSeconds: UInt64 = 30

    private static let byteFormatter: ByteCountFormatter = {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        return fmt
    }()

    private static let decimalFormatter: NumberFormatter = {
        let fmt = NumberFormatter()
        fmt.numberStyle = .decimal
        return fmt
    }()

    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        return fmt
    }()

    public init() {
        self.volumes = DiskVolumeInfo.mountedVolumes()
    }

    public func formatDate(_ timestamp: TimeInterval) -> String {
        guard timestamp > 0 else { return "—" }
        return Self.dateFormatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    public func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 B" }
        return Self.byteFormatter.string(fromByteCount: bytes)
    }

    public func formatCount(_ count: Int64) -> String {
        Self.decimalFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }

    public func refreshVolumes() {
        volumes = DiskVolumeInfo.mountedVolumes()
    }

    public var selectedNode: DiskNodeRecord? {
        tree?.nodeSummary(at: selectedNodeId) ?? tree?.nodeSummary(at: tree?.rootIndex ?? 0)
    }

    public var selectedPath: String {
        guard let tree else { return targetPath }
        return tree.fullPath(of: selectedNodeId)
    }

    public var isSelectedProtected: Bool {
        DiskDeletionService.isProtectedPath(selectedPath)
    }

    public var scopeNameForRightPane: String {
        guard let tree else { return "" }
        let idx = effectiveScopeIndex
        if idx == tree.rootIndex {
            return tree.rootPath == "/" ? "/" : (tree.rootPath as NSString).lastPathComponent
        }
        return tree.isDeleted(at: idx) ? tree.rootPath : tree.nodeName(at: idx)
    }

    public var effectiveScopeIndex: Int {
        guard let tree else { return 0 }
        if leftMode == .largeFiles {
            if !tree.isDeleted(at: largeFilesScopeId) {
                return largeFilesScopeId
            }
            return tree.rootIndex
        }
        if !tree.isDeleted(at: selectedNodeId) {
            return tree.isDirectory(at: selectedNodeId) ? selectedNodeId : max(0, tree.parentIndex(of: selectedNodeId))
        }
        return tree.rootIndex
    }

    public var largeFilesScopeName: String {
        guard let tree else { return "" }
        if largeFilesScopeId == tree.rootIndex {
            return tree.rootPath == "/" ? "/" : (tree.rootPath as NSString).lastPathComponent
        }
        return tree.isDeleted(at: largeFilesScopeId) ? tree.rootPath : tree.nodeName(at: largeFilesScopeId)
    }

    public var queuedSummary: (count: Int, bytes: Int64) {
        guard let tree else { return (0, 0) }
        var total: Int64 = 0
        var count = 0
        for id in queuedNodeIds {
            if let n = tree.nodeSummary(at: id) {
                total += n.allocated > 0 ? n.allocated : n.size
                count += 1
            }
        }
        return (count, total)
    }

    public func cancelIdleRelease() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        pendingReleaseAfterDelete = false
    }

    /// Schedules automatic release of the in-memory `DiskScanTree` after leaving the Disk Usage tab.
    public func scheduleIdleRelease(afterSeconds seconds: UInt64 = 30) {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        guard tree != nil || isScanning else { return }

        let delayNs = seconds * 1_000_000_000
        idleReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.releaseMemory()
        }
    }

    /// Immediately releases the scanned directory tree and derived tables to minimize background memory.
    /// If a deletion is currently running, defers release until deletion finishes.
    public func releaseMemory() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil

        if isDeleting {
            pendingReleaseAfterDelete = true
            return
        }

        cancelFlag?.cancel()
        cancelFlag = nil
        isScanning = false
        scanProgress = nil
        derivedGeneration += 1

        tree = nil
        visibleTreeRows = []
        fileTypeStats = []
        largeFiles = []
        queuedNodeIds.removeAll(keepingCapacity: false)
        uncappedParents.removeAll(keepingCapacity: false)
        expandedNodes = [0]
        selectedNodeId = 0
        largeFilesScopeId = 0
        inspectedLargeFileId = nil
        activeExtFilter = nil
    }

    /// Prepares lightweight metadata (volumes & localized labels) when the tab becomes visible without auto-scanning.
    public func prepareForDisplay(store: AppStore) {
        cancelIdleRelease()
        refreshVolumes()
        cachedNoExtDisplay = store.t("DiskNoExtDisplay")
        cachedNoExtType = store.t("DiskNoExtType")
    }

    public func ensureScanned(store: AppStore) async {
        prepareForDisplay(store: store)
        guard tree == nil && !isScanning else { return }
        await startScan(path: targetPath, store: store)
    }

    public func cancelScan() {
        cancelFlag?.cancel()
    }

    public func startScan(path: String, store: AppStore) async {
        cancelIdleRelease()
        cancelFlag?.cancel()
        let normalized = DiskUsageScanner.normalizePath(path)
        targetPath = normalized
        cachedNoExtDisplay = store.t("DiskNoExtDisplay")
        cachedNoExtType = store.t("DiskNoExtType")
        refreshVolumes()

        let flag = AtomicDiskCancelFlag()
        cancelFlag = flag
        isScanning = true
        scanProgress = nil
        activeExtFilter = nil
        queuedNodeIds.removeAll()
        uncappedParents.removeAll()

        let onProgress: @Sendable (DiskScanProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.cancelFlag === flag else { return }
                self.scanProgress = progress
            }
        }

        let result = await Task.detached(priority: .userInitiated) {
            let scanner = DiskUsageScanner()
            return scanner.scan(
                rootPath: normalized,
                isCancelled: { flag.isCancelled },
                onProgress: onProgress
            )
        }.value

        // Ignore stale completion if a newer scan was started
        guard cancelFlag === flag else { return }
        cancelFlag = nil
        isScanning = false
        scanProgress = nil
        tree = result
        selectedNodeId = result.rootIndex
        largeFilesScopeId = result.rootIndex
        inspectedLargeFileId = nil
        expandedNodes = [result.rootIndex]
        refreshVolumes()

        rebuildVisibleTreeRows()
        recomputeDerivedAnalyticsAsync()

        let root = result.rootNode
        let sizeStr = formatBytes(root.allocated > 0 ? root.allocated : root.size)
        if result.wasCancelled {
            store.setStatus(key: "DiskScanCancelledFmt", normalized, formatCount(root.fileCount))
        } else {
            let durationStr = String(format: "%.1f", result.scanDurationSeconds)
            store.setStatus(key: "DiskScanDoneFmt", normalized, durationStr, formatCount(root.fileCount), sizeStr)
        }
    }

    public func rescanFolder(nodeIndex: Int, store: AppStore) async {
        guard let tree, !isScanning, !isDeleting else { return }
        guard let node = tree.node(at: nodeIndex), node.isDirectory else { return }
        let folderPath = tree.fullPath(of: nodeIndex)
        if nodeIndex == tree.rootIndex {
            await startScan(path: folderPath, store: store)
            return
        }

        let flag = AtomicDiskCancelFlag()
        cancelFlag = flag
        isScanning = true
        scanProgress = nil

        let onProgress: @Sendable (DiskScanProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.cancelFlag === flag else { return }
                self.scanProgress = progress
            }
        }

        let subTree = await Task.detached(priority: .userInitiated) {
            let scanner = DiskUsageScanner()
            return scanner.scan(
                rootPath: folderPath,
                isCancelled: { flag.isCancelled },
                onProgress: onProgress
            )
        }.value

        guard cancelFlag === flag else { return }
        cancelFlag = nil
        isScanning = false
        scanProgress = nil

        if !subTree.wasCancelled {
            // Clear stale references to descendants before slot reuse inside replaceSubtree
            queuedNodeIds = queuedNodeIds.filter { !tree.isDescendant($0, of: nodeIndex) }
            expandedNodes = expandedNodes.filter { !tree.isDescendant($0, of: nodeIndex) }
            uncappedParents = uncappedParents.filter { !tree.isDescendant($0, of: nodeIndex) }
            if let inspected = inspectedLargeFileId, tree.isDescendant(inspected, of: nodeIndex) {
                inspectedLargeFileId = nil
            }
            if tree.isDescendant(largeFilesScopeId, of: nodeIndex) {
                largeFilesScopeId = nodeIndex
            }
            if tree.isDescendant(selectedNodeId, of: nodeIndex) {
                selectedNodeId = nodeIndex
            }

            tree.replaceSubtree(at: nodeIndex, with: subTree)
            queuedNodeIds = queuedNodeIds.filter { !tree.isDeleted(at: $0) }
            refreshVolumes()
            rebuildVisibleTreeRows()
            recomputeDerivedAnalyticsAsync()
            let subRoot = subTree.nodeSummary(at: subTree.rootIndex) ?? subTree.rootNode
            let sizeStr = formatBytes(subRoot.allocated > 0 ? subRoot.allocated : subRoot.size)
            let durationStr = String(format: "%.1f", subTree.scanDurationSeconds)
            store.setStatus(key: "DiskScanDoneFmt", folderPath, durationStr, formatCount(subRoot.fileCount), sizeStr)
        }
    }

    public func selectNode(_ nodeIndex: Int) {
        guard selectedNodeId != nodeIndex else { return }
        let prevScope = effectiveScopeIndex
        selectedNodeId = nodeIndex
        if leftMode == .tree, let tree, !tree.isDeleted(at: nodeIndex) {
            largeFilesScopeId = tree.isDirectory(at: nodeIndex) ? nodeIndex : max(0, tree.parentIndex(of: nodeIndex))
        }
        if effectiveScopeIndex != prevScope {
            recomputeDerivedAnalyticsAsync()
        }
    }

    public func switchLeftMode(_ mode: DiskLeftViewMode) {
        if mode == .largeFiles {
            inspectedLargeFileId = nil
            if leftMode != .largeFiles {
                if let tree, !tree.isDeleted(at: selectedNodeId) {
                    largeFilesScopeId = tree.isDirectory(at: selectedNodeId) ? selectedNodeId : max(0, tree.parentIndex(of: selectedNodeId))
                }
                leftMode = .largeFiles
                recomputeDerivedAnalyticsAsync()
            } else {
                selectedNodeId = largeFilesScopeId
            }
        } else {
            inspectedLargeFileId = nil
            if leftMode != .tree {
                leftMode = .tree
                recomputeDerivedAnalyticsAsync()
            }
        }
    }

    public func openLargeFileDetail(_ nodeIndex: Int) {
        guard let tree, !tree.isDeleted(at: nodeIndex) else { return }
        selectedNodeId = nodeIndex
        inspectedLargeFileId = nodeIndex
    }

    public func closeLargeFileDetail() {
        inspectedLargeFileId = nil
        selectedNodeId = largeFilesScopeId
    }

    public func resetLargeFilesScopeToRoot() {
        guard let tree else { return }
        inspectedLargeFileId = nil
        largeFilesScopeId = tree.rootIndex
        selectedNodeId = tree.rootIndex
        recomputeDerivedAnalyticsAsync()
    }

    public func locateInTree(_ nodeIndex: Int) {
        guard let tree, !tree.isDeleted(at: nodeIndex) else { return }
        var cur = tree.parentIndex(of: nodeIndex)
        while cur >= 0 {
            expandedNodes.insert(cur)
            cur = tree.parentIndex(of: cur)
        }
        inspectedLargeFileId = nil
        leftMode = .tree
        selectedNodeId = nodeIndex
        largeFilesScopeId = tree.isDirectory(at: nodeIndex) ? nodeIndex : max(0, tree.parentIndex(of: nodeIndex))
        rebuildVisibleTreeRows()
        recomputeDerivedAnalyticsAsync()
    }

    public func siblingFiles(of nodeIndex: Int, limit: Int = 30) -> [DiskNodeRecord] {
        guard let tree, !tree.isDeleted(at: nodeIndex) else { return [] }
        let parentIdx = tree.parentIndex(of: nodeIndex)
        guard parentIdx >= 0 else { return [] }
        let sorted = tree.sortedChildren(of: parentIdx, by: .allocated, ascending: false)
        var result: [DiskNodeRecord] = []
        result.reserveCapacity(min(sorted.count, limit))
        for idx in sorted {
            guard idx != nodeIndex, let child = tree.nodeSummary(at: idx), !child.isDirectory else { continue }
            result.append(child)
            if result.count >= limit { break }
        }
        return result
    }

    public func toggleExpand(_ nodeIndex: Int) {
        if expandedNodes.contains(nodeIndex) {
            expandedNodes.remove(nodeIndex)
        } else {
            expandedNodes.insert(nodeIndex)
        }
        rebuildVisibleTreeRows()
    }

    public func uncapParent(_ parentIndex: Int) {
        uncappedParents.insert(parentIndex)
        rebuildVisibleTreeRows()
    }

    public func toggleSort(column: DiskSortColumn) {
        if sortColumn == column {
            sortAscending.toggle()
        } else {
            sortColumn = column
            sortAscending = (column == .name)
        }
        rebuildVisibleTreeRows()
    }

    public func toggleExtFilter(_ extKey: String) {
        inspectedLargeFileId = nil
        if activeExtFilter == extKey {
            activeExtFilter = nil
        } else {
            activeExtFilter = extKey
            if leftMode != .largeFiles, let tree, let n = tree.node(at: selectedNodeId) {
                largeFilesScopeId = n.isDirectory ? n.id : max(0, n.parentIndex)
            }
            leftMode = .largeFiles
        }
        recomputeDerivedAnalyticsAsync()
    }

    public func clearExtFilter() {
        guard activeExtFilter != nil else { return }
        activeExtFilter = nil
        recomputeDerivedAnalyticsAsync()
    }

    public func updateSearchQuery(_ newValue: String) {
        guard searchQuery != newValue else { return }
        searchQuery = newValue
        rebuildVisibleTreeRows()
        recomputeDerivedAnalyticsAsync()
    }

    public func toggleQueue(nodeIndex: Int) {
        guard let tree, !tree.isDeleted(at: nodeIndex) else { return }
        let path = tree.fullPath(of: nodeIndex)
        guard !DiskDeletionService.isProtectedPath(path) else { return }
        if queuedNodeIds.contains(nodeIndex) {
            queuedNodeIds.remove(nodeIndex)
        } else {
            queuedNodeIds.insert(nodeIndex)
        }
    }

    public func clearQueue() {
        queuedNodeIds.removeAll()
    }

    public func revealInFinder(nodeIndex: Int) {
        guard let tree else { return }
        let path = tree.fullPath(of: nodeIndex)
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func copyPath(nodeIndex: Int, store: AppStore) {
        guard let tree else { return }
        let path = tree.fullPath(of: nodeIndex)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        store.setStatus(key: "DiskPathCopied")
    }

    public func deleteNodes(_ nodeIndices: [Int], mode: DiskDeleteMode, store: AppStore) async {
        guard let tree, !isScanning, !isDeleting else { return }

        // Deduplicate & drop descendants whose ancestor is also being deleted
        let uniqueValid = Array(Set(nodeIndices)).filter { idx in
            guard idx != tree.rootIndex, !tree.isDeleted(at: idx) else { return false }
            let path = tree.fullPath(of: idx)
            return !DiskDeletionService.isProtectedPath(path)
        }
        guard !uniqueValid.isEmpty else { return }

        let targetSet = Set(uniqueValid)
        let topTargets = uniqueValid.filter { idx in
            var cur = tree.parentIndex(of: idx)
            while cur >= 0 {
                if targetSet.contains(cur) { return false }
                cur = tree.parentIndex(of: cur)
            }
            return true
        }
        guard !topTargets.isEmpty else { return }

        let pairs: [(index: Int, path: String, bytes: Int64)] = topTargets.compactMap { idx in
            guard let n = tree.nodeSummary(at: idx) else { return nil }
            let bytes = n.allocated > 0 ? n.allocated : n.size
            return (idx, tree.fullPath(of: idx), bytes)
        }
        let totalBytes = pairs.reduce(Int64(0)) { $0 + $1.bytes }

        // Confirm with native NSAlert
        guard confirmDeletion(pairs: pairs, totalBytes: totalBytes, mode: mode, store: store) else {
            return
        }

        isDeleting = true
        defer {
            isDeleting = false
            if pendingReleaseAfterDelete {
                pendingReleaseAfterDelete = false
                releaseMemory()
            }
        }

        let pathsToDelete = pairs.map(\.path)
        let outcome = await Task.detached(priority: .userInitiated) {
            DiskDeletionService.delete(paths: pathsToDelete, mode: mode)
        }.value

        let deletedPathSet = Set(outcome.deletedPaths)
        var freedBytes: Int64 = 0
        var removedCount = 0

        for item in pairs where deletedPathSet.contains(DiskUsageScanner.normalizePath(item.path)) {
            freedBytes += item.bytes
            removedCount += 1
            tree.markDeleted(nodeIndex: item.index)
            queuedNodeIds.remove(item.index)
            expandedNodes.remove(item.index)
        }

        // Remove any queued IDs that were children of deleted folders
        queuedNodeIds = queuedNodeIds.filter { !tree.isDeleted(at: $0) }
        if let inspected = inspectedLargeFileId, tree.isDeleted(at: inspected) {
            inspectedLargeFileId = nil
        }
        if tree.isDeleted(at: largeFilesScopeId) {
            largeFilesScopeId = tree.rootIndex
        }
        if tree.isDeleted(at: selectedNodeId) {
            selectedNodeId = leftMode == .largeFiles ? largeFilesScopeId : tree.rootIndex
        }

        refreshVolumes()
        rebuildVisibleTreeRows()
        recomputeDerivedAnalyticsAsync()

        if outcome.failures.isEmpty {
            store.setStatus(key: "DiskDeletedFmt", "\(removedCount)", formatBytes(freedBytes))
        } else if removedCount > 0 {
            store.setStatus(
                key: "DiskDeletePartialFmt",
                "\(removedCount)",
                formatBytes(freedBytes),
                "\(outcome.failures.count)"
            )
        } else {
            store.setStatus(key: "DiskDeleteFailedFmt", outcome.failures.first?.message ?? "")
        }
    }

    public func updateLanguageStrings(store: AppStore) {
        cachedNoExtDisplay = store.t("DiskNoExtDisplay")
        cachedNoExtType = store.t("DiskNoExtType")
        recomputeDerivedAnalyticsAsync()
    }

    // MARK: - Internal Derived State Builders

    public func rebuildVisibleTreeRows() {
        guard let tree else {
            visibleTreeRows = []
            return
        }

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasQuery = !trimmed.isEmpty
        var rows: [DiskTreeRowItem] = []
        rows.reserveCapacity(256)

        func appendChildren(of parentIndex: Int, depth: Int) {
            let sorted = tree.sortedChildren(of: parentIndex, by: sortColumn, ascending: sortAscending)
            let filtered: [Int]
            if hasQuery {
                filtered = sorted.filter { childIdx in
                    tree.nameContainsLowercased(at: childIdx, lowercasedQuery: trimmed)
                }
            } else {
                filtered = sorted
            }

            let isUncapped = uncappedParents.contains(parentIndex)
            let limit = isUncapped ? filtered.count : min(filtered.count, Self.defaultChildrenCap)

            for i in 0..<limit {
                let idx = filtered[i]
                guard let n = tree.nodeSummary(at: idx) else { continue }
                let hasChildren = n.isDirectory && tree.hasActiveChildren(of: idx)
                let isExp = hasChildren && expandedNodes.contains(idx)
                let pct = tree.parentPercent(of: idx, byAllocated: true)
                let extKey = n.isDirectory ? "" : tree.extensionKey(for: n.extId)
                let colorHex = n.isDirectory ? "#4BA3E3" : DiskScanTree.colorHex(forExtension: extKey)

                rows.append(DiskTreeRowItem(
                    id: "n-\(idx)",
                    kind: .node(
                        nodeIndex: idx,
                        depth: depth,
                        name: n.name,
                        isDirectory: n.isDirectory,
                        hasChildren: hasChildren,
                        isExpanded: isExp,
                        parentPercent: pct,
                        size: n.size,
                        allocated: n.allocated,
                        itemCount: n.itemCount,
                        fileCount: n.fileCount,
                        folderCount: n.folderCount,
                        colorHex: colorHex
                    )
                ))

                if isExp {
                    appendChildren(of: idx, depth: depth + 1)
                }
            }

            if filtered.count > limit {
                rows.append(DiskTreeRowItem(
                    id: "more-\(parentIndex)",
                    kind: .showMore(
                        parentIndex: parentIndex,
                        depth: depth,
                        remainingCount: filtered.count - limit
                    )
                ))
            }
        }

        appendChildren(of: tree.rootIndex, depth: 0)
        visibleTreeRows = rows
    }

    public func recomputeDerivedAnalyticsAsync() {
        guard let tree else {
            fileTypeStats = []
            largeFiles = []
            return
        }

        derivedGeneration += 1
        let gen = derivedGeneration
        let scope = effectiveScopeIndex
        let extFilter = activeExtFilter
        let query = searchQuery
        let noExtDisp = cachedNoExtDisplay
        let noExtType = cachedNoExtType

        Task.detached(priority: .userInitiated) { [weak self] in
            let stats = tree.fileTypeStats(
                under: scope,
                byAllocated: false,
                limit: 120,
                noExtensionDisplay: noExtDisp,
                noExtensionType: noExtType
            )
            let files = tree.largestFiles(
                under: scope,
                extFilter: extFilter,
                searchQuery: query,
                byAllocated: true,
                limit: 250
            )
            await MainActor.run { [weak self] in
                guard let self, self.derivedGeneration == gen else { return }
                self.fileTypeStats = stats
                self.largeFiles = files
            }
        }
    }

    private func confirmDeletion(
        pairs: [(index: Int, path: String, bytes: Int64)],
        totalBytes: Int64,
        mode: DiskDeleteMode,
        store: AppStore
    ) -> Bool {
        let previewLimit = 8
        var lines = pairs.prefix(previewLimit).map { item in
            "• \(item.path) (\(formatBytes(item.bytes)))"
        }
        if pairs.count > previewLimit {
            lines.append("• ... +\(pairs.count - previewLimit)")
        }

        let alert = NSAlert()
        alert.alertStyle = mode == .deletePermanently ? .critical : .warning
        alert.messageText = store.t(mode == .deletePermanently ? "DiskPermConfirmTitle" : "DiskTrashConfirmTitle")
        alert.informativeText = store.tf(
            mode == .deletePermanently ? "DiskPermConfirmFmt" : "DiskTrashConfirmFmt",
            pairs.count,
            formatBytes(totalBytes),
            lines.joined(separator: "\n")
        )
        alert.addButton(withTitle: store.t(mode == .deletePermanently ? "DiskPermAction" : "DiskTrashAction"))
        alert.addButton(withTitle: store.t("ShotCancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

// MARK: - DuckDisk-Inspired SwiftUI View

struct DiskUsageSettingsView: View {
    private static let paneHeaderHeight: CGFloat = 36
    private static let columnHeaderHeight: CGFloat = 26

    @ObservedObject var store: AppStore
    @ObservedObject var model: DiskUsageViewModel

    @State private var showIssuesPopover: Bool = false

    var body: some View {
        let pal = store.palette

        VStack(spacing: 8) {
            // 1. Top Toolbar: Target selector + Actions (Scan Issues, Rescan, Reveal, Delete)
            topToolbar(pal: pal)

            // 2. Local Volumes Capacity Strip
            if !model.volumes.isEmpty {
                volumesStrip(pal: pal)
            }

            // 3. Summary Metrics Strip (SELECTED | SIZE | ALLOCATED | ITEMS | FILES | FOLDERS)
            summaryMetricsStrip(pal: pal)

            // 4. Main Dual-Pane Split View: TREE VIEW / LARGE FILES (Left) + FILE TYPES (Right)
            HSplitView {
                leftPane(pal: pal)
                    .frame(minWidth: 410, maxWidth: .infinity, maxHeight: .infinity)

                rightFileTypesPane(pal: pal)
                    .frame(minWidth: 230, idealWidth: 310, maxWidth: 460, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // 5. Batch Delete Queue Bar (shown when 1+ items are queued)
            if !model.queuedNodeIds.isEmpty {
                deleteQueueBar(pal: pal)
            }
        }
        .onAppear {
            model.prepareForDisplay(store: store)
        }
        .onChange(of: store.config.language) { _, _ in
            model.updateLanguageStrings(store: store)
        }
    }

    // MARK: - Top Toolbar

    private func topToolbar(pal: ThemePalette) -> some View {
        HStack(spacing: 8) {
            // Scan Target Picker Menu
            Menu {
                Section(store.t("DiskVolumes")) {
                    ForEach(model.volumes) { vol in
                        Button {
                            Task { await model.startScan(path: vol.path, store: store) }
                        } label: {
                            HStack {
                                Text("\(vol.name) (\(vol.path)) — \(model.formatBytes(vol.usedBytes)) / \(model.formatBytes(vol.totalBytes))")
                                if model.targetPath == vol.path {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }

                Divider()

                Section(store.t("DiskQuickFolders")) {
                    let home = NSHomeDirectory()
                    quickFolderButton(title: store.t("DiskHomeFolder"), path: home)
                    quickFolderButton(title: "Downloads (~/Downloads)", path: (home as NSString).appendingPathComponent("Downloads"))
                    quickFolderButton(title: "Applications (/Applications)", path: "/Applications")
                    quickFolderButton(title: "Library (~/Library)", path: (home as NSString).appendingPathComponent("Library"))
                }

                Divider()

                Button {
                    chooseFolderToScan()
                } label: {
                    Label(store.t("DiskChooseFolder"), systemImage: "folder.badge.plus")
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.targetPath == "/" ? "internaldrive.fill" : "folder.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(pal.accentPrimary)
                    Text(model.targetPath)
                        .font(.system(size: 12, weight: .semibold).monospaced())
                        .foregroundStyle(pal.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(pal.textMuted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(pal.bgCard)
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(pal.borderSubtle, lineWidth: 1))
                )
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: 320, alignment: .leading)

            if model.isScanning {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    if let prog = model.scanProgress {
                        Text(store.tf(
                            "DiskScanningFmt",
                            (prog.currentPath as NSString).lastPathComponent,
                            model.formatCount(prog.scannedFiles),
                            model.formatCount(prog.scannedFolders),
                            model.formatBytes(prog.scannedAllocated > 0 ? prog.scannedAllocated : prog.scannedBytes)
                        ))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(pal.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    } else {
                        Text(store.t("CleanupScanning"))
                            .font(.system(size: 11))
                            .foregroundStyle(pal.textSecondary)
                    }
                }
            }

            Spacer(minLength: 4)

            // Scan Issues Button + Popover
            let issueCount = model.tree?.totalIssueCount ?? 0
            Button {
                showIssuesPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 11))
                    Text(issueCount > 0 ? store.tf("DiskScanIssuesFmt", issueCount) : store.t("DiskScanIssues"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(issueCount > 0 ? pal.badgeWarnFg : pal.textMuted)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(issueCount > 0 ? pal.badgeWarnBg : pal.bgCard)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(pal.borderSubtle, lineWidth: 1))
                )
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showIssuesPopover, arrowEdge: .bottom) {
                scanIssuesPopover(pal: pal)
            }

            // Scan / Rescan / Stop Button
            if model.isScanning {
                Button {
                    model.cancelScan()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10))
                        Text(store.t("DiskStop"))
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: store.config.performance.colorCritical)))
                }
                .buttonStyle(.plain)
            } else {
                let isInitialScan = model.tree == nil
                Button {
                    Task { await model.startScan(path: model.targetPath, store: store) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isInitialScan ? "magnifyingglass" : "arrow.clockwise")
                            .font(.system(size: 11))
                        Text(store.t(isInitialScan ? "DiskScan" : "DiskRescan"))
                            .font(.system(size: 11.5, weight: isInitialScan ? .semibold : .medium))
                    }
                    .foregroundStyle(isInitialScan ? pal.onAccent : pal.secondaryButtonFg)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isInitialScan ? pal.accentPrimary : pal.secondaryButtonBg)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(isInitialScan ? Color.clear : pal.borderSubtle, lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .disabled(model.isDeleting)
            }

            // Reveal Selected Button
            Button {
                model.revealInFinder(nodeIndex: model.selectedNodeId)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 11))
                    Text(store.t("DiskReveal"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(pal.secondaryButtonFg)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(pal.secondaryButtonBg)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(pal.borderSubtle, lineWidth: 1))
                )
            }
            .buttonStyle(.plain)
            .disabled(model.tree == nil)

            // Delete Selected Menu (Move to Trash / Delete Permanently)
            let canDeleteSelected = model.tree != nil && !model.isScanning && !model.isDeleting && !model.isSelectedProtected && model.selectedNodeId != model.tree?.rootIndex
            Menu {
                Button {
                    Task { await model.deleteNodes([model.selectedNodeId], mode: .moveToTrash, store: store) }
                } label: {
                    Label(store.t("DiskMoveToTrash"), systemImage: "trash")
                }

                Divider()

                Button(role: .destructive) {
                    Task { await model.deleteNodes([model.selectedNodeId], mode: .deletePermanently, store: store) }
                } label: {
                    Label(store.t("DiskDeletePermanently"), systemImage: "trash.slash")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                    Text(store.t("DiskDelete"))
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(canDeleteSelected ? Color.white : pal.textMuted)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(canDeleteSelected ? Color(hex: store.config.performance.colorCritical) : pal.secondaryButtonBg)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!canDeleteSelected)
            .help(model.isSelectedProtected ? store.t("DiskProtectedHint") : store.t("DiskDelete"))
        }
    }

    @ViewBuilder
    private func quickFolderButton(title: String, path: String) -> some View {
        Button {
            Task { await model.startScan(path: path, store: store) }
        } label: {
            HStack {
                Text(title)
                if model.targetPath == DiskUsageScanner.normalizePath(path) {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    // MARK: - Local Volumes Strip

    private func volumesStrip(pal: ThemePalette) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.volumes) { vol in
                    let isActive = model.targetPath == vol.path
                    let pct = vol.usedFraction
                    let barColor: Color = {
                        if pct >= 0.90 { return Color(hex: store.config.performance.colorCritical) }
                        if pct >= 0.75 { return Color(hex: store.config.performance.colorHigh) }
                        return pal.accentPrimary
                    }()

                    Button {
                        Task { await model.startScan(path: vol.path, store: store) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: vol.isRemovable ? "externaldrive.fill" : "internaldrive.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(isActive ? pal.accentPrimary : pal.textSecondary)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(vol.name)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(pal.textPrimary)
                                    Text(store.tf(
                                        "DiskVolUsedFmt",
                                        model.formatBytes(vol.usedBytes),
                                        model.formatBytes(vol.totalBytes),
                                        model.formatBytes(vol.availableBytes)
                                    ))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(pal.textSecondary)
                                }

                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        RoundedRectangle(cornerRadius: 2.5)
                                            .fill(pal.bgPrimary)
                                        RoundedRectangle(cornerRadius: 2.5)
                                            .fill(barColor)
                                            .frame(width: max(4, geo.size.width * CGFloat(pct)))
                                    }
                                }
                                .frame(height: 4.5)
                            }
                            .frame(minWidth: 210)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isActive ? pal.selectedBg.opacity(pal.isDark ? 0.65 : 0.7) : pal.bgCard)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(isActive ? pal.accentPrimary.opacity(0.6) : pal.borderSubtle, lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Summary Metrics Strip (DuckDisk Top Strip)

    private func summaryMetricsStrip(pal: ThemePalette) -> some View {
        let node = model.selectedNode
        let pathText = model.selectedPath

        return HStack(spacing: 0) {
            metricCell(
                label: store.t("DiskStatSelected"),
                value: pathText,
                pal: pal,
                isPath: true
            )
            .frame(minWidth: 130, maxWidth: .infinity, alignment: .leading)
            .onTapGesture {
                model.copyPath(nodeIndex: model.selectedNodeId, store: store)
            }
            .help(pathText)

            verticalMetricDivider(pal: pal)

            metricCell(
                label: store.t("DiskStatSize"),
                value: node.map { model.formatBytes($0.size) } ?? "—",
                pal: pal
            )
            .frame(minWidth: 88, alignment: .leading)

            verticalMetricDivider(pal: pal)

            metricCell(
                label: store.t("DiskStatAllocated"),
                value: node.map { model.formatBytes($0.allocated) } ?? "—",
                pal: pal
            )
            .frame(minWidth: 92, alignment: .leading)

            verticalMetricDivider(pal: pal)

            metricCell(
                label: store.t("DiskStatItems"),
                value: node.map { model.formatCount($0.itemCount) } ?? "—",
                pal: pal
            )
            .frame(minWidth: 86, alignment: .leading)

            verticalMetricDivider(pal: pal)

            metricCell(
                label: store.t("DiskStatFiles"),
                value: node.map { model.formatCount($0.fileCount) } ?? "—",
                pal: pal
            )
            .frame(minWidth: 82, alignment: .leading)

            verticalMetricDivider(pal: pal)

            metricCell(
                label: store.t("DiskStatFolders"),
                value: node.map { model.formatCount($0.folderCount) } ?? "—",
                pal: pal
            )
            .frame(minWidth: 78, alignment: .leading)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(pal.bgCard)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.borderSubtle, lineWidth: 1))
        )
    }

    private func metricCell(label: String, value: String, pal: ThemePalette, isPath: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(pal.textMuted)
                .lineLimit(1)
            Text(value)
                .font(isPath
                      ? .system(size: 13, weight: .bold)
                      : .system(size: 13.5, weight: .bold).monospacedDigit())
                .foregroundStyle(pal.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 8)
    }

    private func verticalMetricDivider(pal: ThemePalette) -> some View {
        Rectangle()
            .fill(pal.borderSubtle)
            .frame(width: 1, height: 28)
    }

    // MARK: - Left Pane: TREE VIEW / LARGE FILES

    private func leftPane(pal: ThemePalette) -> some View {
        VStack(spacing: 0) {
            // Pane Header: TREE VIEW | LARGE FILES + Extension Filter Pill + Search Box
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    leftModeTab(mode: .tree, title: store.t("DiskTreeView"), pal: pal)
                    leftModeTab(mode: .largeFiles, title: store.t("DiskLargeFiles"), pal: pal)
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 6).fill(pal.bgPrimary))

                if model.leftMode == .largeFiles,
                   model.inspectedLargeFileId == nil,
                   let tree = model.tree,
                   model.largeFilesScopeId != tree.rootIndex {
                    Button {
                        model.resetLargeFilesScopeToRoot()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.system(size: 9.5))
                            Text(store.tf("DiskScopeFmt", model.largeFilesScopeName))
                                .font(.system(size: 10.5, weight: .semibold))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        .foregroundStyle(pal.secondaryButtonFg)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(pal.secondaryButtonBg))
                    }
                    .buttonStyle(.plain)
                    .help(store.t("DiskResetScope"))
                }

                if let ext = model.activeExtFilter {
                    let disp = ext.isEmpty ? store.t("DiskNoExtDisplay") : ext
                    Button {
                        model.clearExtFilter()
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color(hex: DiskScanTree.colorHex(forExtension: ext)))
                                .frame(width: 7, height: 7)
                            Text(store.tf("DiskFilterExtFmt", disp))
                                .font(.system(size: 10.5, weight: .semibold))
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        .foregroundStyle(pal.selectedFg)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(pal.selectedBg))
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 4)

                // Compact Search Input
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(pal.textMuted)
                    TextField(
                        store.t("DiskSearchPlaceholder"),
                        text: Binding(
                            get: { model.searchQuery },
                            set: { model.updateSearchQuery($0) }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(pal.textPrimary)
                    .frame(width: 120)

                    if !model.searchQuery.isEmpty {
                        Button {
                            model.updateSearchQuery("")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(pal.textMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(pal.inputBg)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(pal.inputBorder, lineWidth: 1))
                )
            }
            .padding(.horizontal, 10)
            .frame(height: Self.paneHeaderHeight)

            Divider().overlay(pal.borderSubtle)

            if model.leftMode == .tree {
                treeTableView(pal: pal)
            } else if let detailId = model.inspectedLargeFileId,
                      model.tree?.isDeleted(at: detailId) == false {
                largeFileDetailView(nodeIndex: detailId, pal: pal)
            } else {
                largeFilesTableView(pal: pal)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(pal.bgCard)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.borderSubtle, lineWidth: 1))
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func leftModeTab(mode: DiskLeftViewMode, title: String, pal: ThemePalette) -> some View {
        let active = model.leftMode == mode
        return Button {
            model.switchLeftMode(mode)
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .bold : .medium))
                .foregroundStyle(active ? pal.selectedFg : pal.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(RoundedRectangle(cornerRadius: 5).fill(active ? pal.selectedBg : Color.clear))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Tree Table

    private func treeTableView(pal: ThemePalette) -> some View {
        GeometryReader { geo in
            let showItemsCol = geo.size.width >= 540
            let showFilesFoldersCols = geo.size.width >= 660

            VStack(spacing: 0) {
                // Sortable Column Headers
                HStack(spacing: 6) {
                    Spacer().frame(width: 16) // Queue checkbox alignment
                    sortableHeader(title: store.t("DiskColName"), column: .name, alignment: .leading, pal: pal)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    sortableHeader(title: store.t("DiskColParentPct"), column: .parentPercent, alignment: .leading, pal: pal)
                        .frame(width: 96, alignment: .leading)
                    sortableHeader(title: store.t("DiskColSize"), column: .size, alignment: .trailing, pal: pal)
                        .frame(width: 72, alignment: .trailing)
                    sortableHeader(title: store.t("DiskColAllocated"), column: .allocated, alignment: .trailing, pal: pal)
                        .frame(width: 78, alignment: .trailing)
                    if showItemsCol {
                        sortableHeader(title: store.t("DiskColItems"), column: .items, alignment: .trailing, pal: pal)
                            .frame(width: 66, alignment: .trailing)
                    }
                    if showFilesFoldersCols {
                        sortableHeader(title: store.t("DiskColFiles"), column: .files, alignment: .trailing, pal: pal)
                            .frame(width: 64, alignment: .trailing)
                        sortableHeader(title: store.t("DiskColFolders"), column: .folders, alignment: .trailing, pal: pal)
                            .frame(width: 60, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: Self.columnHeaderHeight)
                .background(pal.bgPrimary.opacity(0.65))

                Divider().overlay(pal.borderSubtle)

                if model.tree == nil && model.isScanning {
                    scanningPlaceholder(pal: pal)
                } else if model.tree == nil {
                    idleScanPromptPlaceholder(pal: pal)
                } else if model.visibleTreeRows.isEmpty {
                    emptyPlaceholder(
                        text: store.t("DiskNoMatches"),
                        pal: pal
                    )
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            ForEach(model.visibleTreeRows) { row in
                                treeRowView(
                                    row: row,
                                    showItemsCol: showItemsCol,
                                    showFilesFoldersCols: showFilesFoldersCols,
                                    pal: pal
                                )
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func treeRowView(
        row: DiskTreeRowItem,
        showItemsCol: Bool,
        showFilesFoldersCols: Bool,
        pal: ThemePalette
    ) -> some View {
        switch row.kind {
        case .showMore(let parentIndex, let depth, let remaining):
            HStack(spacing: 6) {
                Spacer().frame(width: CGFloat(depth) * 14 + 26)
                Button {
                    model.uncapParent(parentIndex)
                } label: {
                    Text(store.tf("DiskShowMoreFmt", model.formatCount(Int64(remaining))))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(pal.accentText)
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)

        case .node(
            let nodeIndex,
            let depth,
            let name,
            let isDirectory,
            let hasChildren,
            let isExpanded,
            let parentPercent,
            let size,
            let allocated,
            let itemCount,
            let fileCount,
            let folderCount,
            let colorHex
        ):
            let isSelected = model.selectedNodeId == nodeIndex
            let isQueued = model.queuedNodeIds.contains(nodeIndex)
            let nodePath = model.tree?.fullPath(of: nodeIndex) ?? ""
            let isProtected = DiskDeletionService.isProtectedPath(nodePath)

            HStack(spacing: 6) {
                // Batch Queue Checkbox
                Button {
                    model.toggleQueue(nodeIndex: nodeIndex)
                } label: {
                    Image(systemName: isQueued ? "checkmark.square.fill" : "square")
                        .font(.system(size: 11))
                        .foregroundStyle(isProtected ? pal.textMuted.opacity(0.25) : (isQueued ? pal.accentPrimary : pal.textMuted.opacity(0.6)))
                }
                .buttonStyle(.plain)
                .disabled(isProtected)
                .frame(width: 16)

                // Name + Indentation + Disclosure + Icon
                HStack(spacing: 4) {
                    if depth > 0 {
                        Spacer().frame(width: CGFloat(min(depth, 10)) * 14)
                    }

                    if isDirectory && hasChildren {
                        Button {
                            model.toggleExpand(nodeIndex)
                        } label: {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(pal.textMuted)
                                .frame(width: 14, height: 14)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Spacer().frame(width: 14)
                    }

                    Image(systemName: isDirectory ? "folder.fill" : "doc.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(isDirectory ? pal.textSecondary : Color(hex: colorHex))
                        .frame(width: 15)

                    Text(name)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? pal.selectedFg : pal.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // PARENT % bar (DuckDisk signature look)
                percentBar(percent: parentPercent, fillColor: Color(hex: "#4B97C9"), pal: pal)
                    .frame(width: 96)

                // SIZE
                Text(model.formatBytes(size))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(pal.textPrimary)
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)

                // ALLOCATED
                Text(model.formatBytes(allocated))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(pal.textPrimary)
                    .lineLimit(1)
                    .frame(width: 78, alignment: .trailing)

                if showItemsCol {
                    Text(model.formatCount(itemCount))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(pal.textSecondary)
                        .lineLimit(1)
                        .frame(width: 66, alignment: .trailing)
                }

                if showFilesFoldersCols {
                    Text(model.formatCount(fileCount))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(pal.textSecondary)
                        .lineLimit(1)
                        .frame(width: 64, alignment: .trailing)

                    Text(model.formatCount(folderCount))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(pal.textSecondary)
                        .lineLimit(1)
                        .frame(width: 60, alignment: .trailing)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(isSelected ? pal.selectedBg : Color.clear)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(pal.borderSubtle.opacity(0.35))
                    .frame(height: 0.5)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                model.selectNode(nodeIndex)
                if isDirectory && hasChildren {
                    model.toggleExpand(nodeIndex)
                } else {
                    model.revealInFinder(nodeIndex: nodeIndex)
                }
            }
            .onTapGesture(count: 1) {
                model.selectNode(nodeIndex)
            }
            .contextMenu {
                rowContextMenu(nodeIndex: nodeIndex, isDirectory: isDirectory, isProtected: isProtected, isQueued: isQueued)
            }
        }
    }

    // MARK: - Large Files Table

    private func largeFilesTableView(pal: ThemePalette) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Spacer().frame(width: 16)
                Text(store.t("DiskColName"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("%")
                    .frame(width: 76, alignment: .leading)
                Text(store.t("DiskColSize"))
                    .frame(width: 72, alignment: .trailing)
                Text(store.t("DiskColAllocated"))
                    .frame(width: 76, alignment: .trailing)
                Spacer().frame(width: 54)
            }
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(pal.textMuted)
            .padding(.horizontal, 8)
            .frame(height: Self.columnHeaderHeight)
            .background(pal.bgPrimary.opacity(0.65))

            Divider().overlay(pal.borderSubtle)

            if model.tree == nil && model.isScanning {
                scanningPlaceholder(pal: pal)
            } else if model.tree == nil {
                idleScanPromptPlaceholder(pal: pal)
            } else if model.largeFiles.isEmpty {
                emptyPlaceholder(
                    text: store.t("DiskNoMatches"),
                    pal: pal
                )
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 0) {
                        ForEach(model.largeFiles) { entry in
                            largeFileRow(entry: entry, pal: pal)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func largeFileRow(entry: DiskLargeFileEntry, pal: ThemePalette) -> some View {
        let isSelected = model.selectedNodeId == entry.id
        let isQueued = model.queuedNodeIds.contains(entry.id)
        let isProtected = DiskDeletionService.isProtectedPath(entry.path)

        return HStack(spacing: 6) {
            Button {
                model.toggleQueue(nodeIndex: entry.id)
            } label: {
                Image(systemName: isQueued ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11))
                    .foregroundStyle(isProtected ? pal.textMuted.opacity(0.25) : (isQueued ? pal.accentPrimary : pal.textMuted.opacity(0.6)))
            }
            .buttonStyle(.plain)
            .disabled(isProtected)
            .frame(width: 16)

            RoundedRectangle(cornerRadius: 2.5)
                .fill(Color(hex: entry.colorHex))
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? pal.selectedFg : pal.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(entry.relativePath)
                    .font(.system(size: 10))
                    .foregroundStyle(pal.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            percentBar(percent: entry.shareOfScope, fillColor: Color(hex: entry.colorHex), pal: pal)
                .frame(width: 76)

            Text(model.formatBytes(entry.size))
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(pal.textPrimary)
                .frame(width: 72, alignment: .trailing)

            Text(model.formatBytes(entry.allocated))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(pal.textPrimary)
                .frame(width: 76, alignment: .trailing)

            HStack(spacing: 4) {
                Button {
                    model.revealInFinder(nodeIndex: entry.id)
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 11))
                        .foregroundStyle(pal.secondaryButtonFg)
                        .frame(width: 24, height: 22)
                        .background(RoundedRectangle(cornerRadius: 4).fill(pal.secondaryButtonBg))
                }
                .buttonStyle(.plain)
                .help(store.t("DiskReveal"))

                Button {
                    Task { await model.deleteNodes([entry.id], mode: .moveToTrash, store: store) }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(isProtected ? pal.textMuted : Color(hex: store.config.performance.colorCritical))
                        .frame(width: 24, height: 22)
                        .background(RoundedRectangle(cornerRadius: 4).fill(pal.secondaryButtonBg))
                }
                .buttonStyle(.plain)
                .disabled(isProtected || model.isDeleting || model.isScanning)
                .help(store.t("DiskMoveToTrash"))
            }
            .frame(width: 54, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(isSelected ? pal.selectedBg : Color.clear)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(pal.borderSubtle.opacity(0.35))
                .frame(height: 0.5)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            model.openLargeFileDetail(entry.id)
        }
        .contextMenu {
            rowContextMenu(nodeIndex: entry.id, isDirectory: false, isProtected: isProtected, isQueued: isQueued)
        }
    }

    // MARK: - Large File Detail View (with Back to List)

    @ViewBuilder
    private func largeFileDetailView(nodeIndex: Int, pal: ThemePalette) -> some View {
        if let tree = model.tree, let node = tree.nodeSummary(at: nodeIndex) {
            let fullPath = tree.fullPath(of: nodeIndex)
            let extKey = tree.extensionKey(for: node.extId)
            let colorHex = DiskScanTree.colorHex(forExtension: extKey)
            let isProtected = DiskDeletionService.isProtectedPath(fullPath)
            let scopeNode = tree.nodeSummary(at: model.largeFilesScopeId) ?? tree.nodeSummary(at: tree.rootIndex) ?? tree.rootNode
            let scopeTotal = scopeNode.allocated > 0 ? scopeNode.allocated : scopeNode.size
            let fileMetric = node.allocated > 0 ? node.allocated : node.size
            let sharePct = scopeTotal > 0 ? min(100.0, (Double(fileMetric) / Double(scopeTotal)) * 100.0) : 0.0
            let parentNode = node.parentIndex >= 0 ? tree.nodeSummary(at: node.parentIndex) : nil
            let parentPath = node.parentIndex >= 0 ? tree.fullPath(of: node.parentIndex) : ""
            let parentProtected = parentPath.isEmpty || DiskDeletionService.isProtectedPath(parentPath)
            let siblings = model.siblingFiles(of: nodeIndex, limit: 30)

            VStack(spacing: 0) {
                // Detail Sub-Header (aligned with right pane column header height)
                HStack(spacing: 8) {
                    Button {
                        model.closeLargeFileDetail()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .bold))
                            Text(store.t("DiskBackToList"))
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(pal.selectedFg)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 5).fill(pal.selectedBg))
                    }
                    .buttonStyle(.plain)

                    Text(store.t("DiskFileDetail"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(pal.textMuted)

                    Spacer()

                    Button {
                        model.locateInTree(nodeIndex)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "list.bullet.indent")
                                .font(.system(size: 10))
                            Text(store.t("DiskLocateInTree"))
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(pal.secondaryButtonFg)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(pal.secondaryButtonBg))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .frame(height: Self.columnHeaderHeight)
                .background(pal.bgPrimary.opacity(0.65))

                Divider().overlay(pal.borderSubtle)

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 12) {
                        // File Title + Primary Actions
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color(hex: colorHex))
                                    .frame(width: 14, height: 14)
                                    .padding(.top, 3)

                                Text(node.name)
                                    .font(.system(size: 13.5, weight: .bold))
                                    .foregroundStyle(pal.textPrimary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            HStack(spacing: 8) {
                                Button {
                                    model.revealInFinder(nodeIndex: nodeIndex)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "folder")
                                        Text(store.t("DiskReveal"))
                                    }
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(pal.secondaryButtonFg)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    model.copyPath(nodeIndex: nodeIndex, store: store)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "doc.on.doc")
                                        Text(store.t("DiskCopyPath"))
                                    }
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(pal.secondaryButtonFg)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
                                }
                                .buttonStyle(.plain)

                                Spacer()

                                Button {
                                    Task { await model.deleteNodes([nodeIndex], mode: .moveToTrash, store: store) }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "trash")
                                        Text(store.t("DiskTrashAction"))
                                    }
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(isProtected ? pal.textMuted : pal.onAccent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(isProtected ? pal.secondaryButtonBg : pal.accentPrimary))
                                }
                                .buttonStyle(.plain)
                                .disabled(isProtected || model.isDeleting || model.isScanning)

                                Button {
                                    Task { await model.deleteNodes([nodeIndex], mode: .deletePermanently, store: store) }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "trash.slash")
                                        Text(store.t("DiskPermAction"))
                                    }
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(isProtected ? pal.textMuted : Color.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(isProtected ? pal.secondaryButtonBg : Color(hex: store.config.performance.colorCritical)))
                                }
                                .buttonStyle(.plain)
                                .disabled(isProtected || model.isDeleting || model.isScanning)
                            }
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(pal.bgPrimary)
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.borderSubtle, lineWidth: 1))
                        )

                        // Key Metrics Strip
                        HStack(spacing: 8) {
                            detailStatBox(label: store.t("DiskStatSize"), value: model.formatBytes(node.size), pal: pal)
                            detailStatBox(label: store.t("DiskStatAllocated"), value: model.formatBytes(node.allocated), pal: pal)
                            detailStatBox(label: "%", value: String(format: "%.2f%%", sharePct), pal: pal)
                            detailStatBox(label: store.t("DiskModifiedAt"), value: model.formatDate(node.modifiedAt), pal: pal)
                        }

                        // Full Untruncated Path
                        VStack(alignment: .leading, spacing: 4) {
                            Text(store.t("DiskFullPath"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(pal.textMuted)
                            Text(fullPath)
                                .font(.system(size: 11.5).monospaced())
                                .foregroundStyle(pal.textPrimary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(pal.bgPrimary)
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.borderSubtle, lineWidth: 1))
                        )

                        // Parent Folder Quick Inspection & Action
                        if let parentNode {
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(pal.accentPrimary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(store.t("DiskParentFolder"))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(pal.textMuted)
                                    Text("\(parentNode.name) • \(model.formatBytes(parentNode.allocated > 0 ? parentNode.allocated : parentNode.size)) (\(model.formatCount(parentNode.fileCount)))")
                                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                        .foregroundStyle(pal.textPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button {
                                    model.locateInTree(parentNode.id)
                                } label: {
                                    Text(store.t("DiskLocateInTree"))
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(pal.secondaryButtonFg)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: 5).fill(pal.secondaryButtonBg))
                                }
                                .buttonStyle(.plain)

                                if !parentProtected && parentNode.id != tree.rootIndex {
                                    Button {
                                        Task { await model.deleteNodes([parentNode.id], mode: .moveToTrash, store: store) }
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 11))
                                            .foregroundStyle(Color(hex: store.config.performance.colorCritical))
                                            .frame(width: 24, height: 22)
                                            .background(RoundedRectangle(cornerRadius: 5).fill(pal.secondaryButtonBg))
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(model.isDeleting || model.isScanning)
                                    .help(store.t("DiskMoveToTrash"))
                                }
                            }
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(pal.bgPrimary)
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.borderSubtle, lineWidth: 1))
                            )
                        }

                        // Sibling Files in Same Folder
                        if !siblings.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("\(store.t("DiskSiblingFiles")) (\(siblings.count))")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(pal.textMuted)

                                VStack(spacing: 0) {
                                    ForEach(siblings, id: \.id) { sib in
                                        let sibExt = tree.extensionKey(for: sib.extId)
                                        let sibPath = tree.fullPath(of: sib.id)
                                        let sibProtected = DiskDeletionService.isProtectedPath(sibPath)
                                        HStack(spacing: 8) {
                                            RoundedRectangle(cornerRadius: 2)
                                                .fill(Color(hex: DiskScanTree.colorHex(forExtension: sibExt)))
                                                .frame(width: 8, height: 8)
                                            Text(sib.name)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(pal.textPrimary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer()
                                            Text(model.formatBytes(sib.allocated > 0 ? sib.allocated : sib.size))
                                                .font(.system(size: 11).monospacedDigit())
                                                .foregroundStyle(pal.textSecondary)
                                            Button {
                                                Task { await model.deleteNodes([sib.id], mode: .moveToTrash, store: store) }
                                            } label: {
                                                Image(systemName: "trash")
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(sibProtected ? pal.textMuted : Color(hex: store.config.performance.colorCritical))
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(sibProtected || model.isDeleting || model.isScanning)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            model.openLargeFileDetail(sib.id)
                                        }
                                        .overlay(alignment: .bottom) {
                                            Rectangle()
                                                .fill(pal.borderSubtle.opacity(0.35))
                                                .frame(height: 0.5)
                                        }
                                    }
                                }
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(pal.bgPrimary)
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.borderSubtle, lineWidth: 1))
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private func detailStatBox(label: String, value: String, pal: ThemePalette) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(pal.textMuted)
            Text(value)
                .font(.system(size: 12, weight: .bold).monospacedDigit())
                .foregroundStyle(pal.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(pal.bgPrimary)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(pal.borderSubtle, lineWidth: 1))
        )
    }

    // MARK: - Right Pane: FILE TYPES (DuckDisk Style)

    private func rightFileTypesPane(pal: ThemePalette) -> some View {
        GeometryReader { geo in
            let showTypeCol = geo.size.width >= 310

            VStack(spacing: 0) {
                // Header
                HStack(spacing: 6) {
                    Text(store.t("DiskFileTypes"))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(pal.textSecondary)

                    if !model.scopeNameForRightPane.isEmpty {
                        Text(model.scopeNameForRightPane)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(pal.textMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(RoundedRectangle(cornerRadius: 4).fill(pal.bgPrimary))
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .frame(height: Self.paneHeaderHeight)

                Divider().overlay(pal.borderSubtle)

                // Column Headers
                HStack(spacing: 6) {
                    Text(store.t("DiskColExt"))
                        .frame(width: 78, alignment: .leading)
                    if showTypeCol {
                        Text(store.t("DiskColType"))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Spacer(minLength: 2)
                    }
                    Text("%")
                        .frame(width: 68, alignment: .leading)
                    Text(store.t("DiskColSize"))
                        .frame(width: 62, alignment: .trailing)
                    Text(store.t("DiskColFiles"))
                        .frame(width: 50, alignment: .trailing)
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(pal.textMuted)
                .padding(.horizontal, 8)
                .frame(height: Self.columnHeaderHeight)
                .background(pal.bgPrimary.opacity(0.65))

                Divider().overlay(pal.borderSubtle)

                if model.fileTypeStats.isEmpty {
                    emptyPlaceholder(
                        text: model.isScanning ? store.t("CleanupScanning") : "—",
                        pal: pal
                    )
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            ForEach(model.fileTypeStats) { stat in
                                let isActive = model.activeExtFilter == stat.extKey
                                HStack(spacing: 6) {
                                    HStack(spacing: 5) {
                                        RoundedRectangle(cornerRadius: 2.5)
                                            .fill(Color(hex: stat.colorHex))
                                            .frame(width: 10, height: 10)
                                        Text(stat.extDisplay)
                                            .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                                            .foregroundStyle(isActive ? pal.selectedFg : pal.textPrimary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                    .frame(width: 78, alignment: .leading)

                                    if showTypeCol {
                                        Text(stat.typeLabel)
                                            .font(.system(size: 11))
                                            .foregroundStyle(pal.textSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    } else {
                                        Spacer(minLength: 2)
                                    }

                                    percentBar(percent: stat.sharePercent, fillColor: Color(hex: "#4B97C9"), pal: pal)
                                        .frame(width: 68)

                                    Text(model.formatBytes(stat.size))
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(pal.textPrimary)
                                        .lineLimit(1)
                                        .frame(width: 62, alignment: .trailing)

                                    Text(model.formatCount(stat.fileCount))
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(pal.textSecondary)
                                        .lineLimit(1)
                                        .frame(width: 50, alignment: .trailing)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4.5)
                                .background(isActive ? pal.selectedBg : Color.clear)
                                .overlay(alignment: .bottom) {
                                    Rectangle()
                                        .fill(pal.borderSubtle.opacity(0.35))
                                        .frame(height: 0.5)
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    model.toggleExtFilter(stat.extKey)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(pal.bgCard)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.borderSubtle, lineWidth: 1))
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Batch Delete Queue Bar

    private func deleteQueueBar(pal: ThemePalette) -> some View {
        let summary = model.queuedSummary
        return HStack(spacing: 10) {
            Image(systemName: "checklist")
                .foregroundStyle(pal.accentPrimary)
            Text(store.tf("DiskQueueSummaryFmt", summary.count, model.formatBytes(summary.bytes)))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(pal.textPrimary)

            Spacer()

            Button {
                model.clearQueue()
            } label: {
                Text(store.t("DiskQueueClear"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(pal.secondaryButtonFg)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(pal.secondaryButtonBg))
            }
            .buttonStyle(.plain)
            .disabled(model.isDeleting)

            Button {
                let ids = Array(model.queuedNodeIds)
                Task { await model.deleteNodes(ids, mode: .moveToTrash, store: store) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "trash")
                    Text(store.t("DiskMoveToTrash"))
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(pal.onAccent)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(pal.accentPrimary))
            }
            .buttonStyle(.plain)
            .disabled(model.isDeleting || model.isScanning)

            Button {
                let ids = Array(model.queuedNodeIds)
                Task { await model.deleteNodes(ids, mode: .deletePermanently, store: store) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "trash.slash")
                    Text(store.t("DiskDeletePermanently"))
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: store.config.performance.colorCritical)))
            }
            .buttonStyle(.plain)
            .disabled(model.isDeleting || model.isScanning)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(pal.bgCard)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(pal.accentPrimary.opacity(0.45), lineWidth: 1))
        )
    }

    // MARK: - Scan Issues Popover

    private func scanIssuesPopover(pal: ThemePalette) -> some View {
        let issues = model.tree?.issues ?? []
        let totalCount = model.tree?.totalIssueCount ?? 0

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(store.t("DiskScanIssuesTitle"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(pal.textPrimary)
                Spacer()
                Text("\(totalCount)")
                    .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(totalCount > 0 ? pal.badgeWarnFg : pal.textMuted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(totalCount > 0 ? pal.badgeWarnBg : pal.bgPrimary))
            }

            Text(store.t("DiskScanIssuesHint"))
                .font(.system(size: 11.5))
                .foregroundStyle(pal.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "lock.shield")
                    Text(store.t("DiskOpenFullDiskAccess"))
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(pal.onAccent)
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(RoundedRectangle(cornerRadius: 6).fill(pal.accentPrimary))
            }
            .buttonStyle(.plain)

            if !issues.isEmpty {
                Divider().overlay(pal.borderSubtle)
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(issues) { issue in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(issue.path)
                                    .font(.system(size: 11).monospaced())
                                    .foregroundStyle(pal.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(issue.reason)
                                    .font(.system(size: 10))
                                    .foregroundStyle(pal.badgeWarnFg)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(14)
        .frame(width: 400)
        .background(pal.bgCard)
    }

    // MARK: - Shared UI Helpers

    @ViewBuilder
    private func rowContextMenu(nodeIndex: Int, isDirectory: Bool, isProtected: Bool, isQueued: Bool) -> some View {
        Button {
            model.revealInFinder(nodeIndex: nodeIndex)
        } label: {
            Label(store.t("DiskReveal"), systemImage: "folder")
        }

        Button {
            model.copyPath(nodeIndex: nodeIndex, store: store)
        } label: {
            Label(store.t("DiskCopyPath"), systemImage: "doc.on.doc")
        }

        if isDirectory {
            Button {
                Task { await model.rescanFolder(nodeIndex: nodeIndex, store: store) }
            } label: {
                Label(store.t("DiskRescanFolder"), systemImage: "arrow.clockwise")
            }
            .disabled(model.isScanning || model.isDeleting)
        }

        if !isProtected {
            Divider()

            Button {
                model.toggleQueue(nodeIndex: nodeIndex)
            } label: {
                Label(
                    store.t(isQueued ? "DiskQueueRemove" : "DiskQueueAdd"),
                    systemImage: isQueued ? "minus.circle" : "plus.circle"
                )
            }

            Button {
                Task { await model.deleteNodes([nodeIndex], mode: .moveToTrash, store: store) }
            } label: {
                Label(store.t("DiskMoveToTrash"), systemImage: "trash")
            }
            .disabled(model.isScanning || model.isDeleting)

            Button(role: .destructive) {
                Task { await model.deleteNodes([nodeIndex], mode: .deletePermanently, store: store) }
            } label: {
                Label(store.t("DiskDeletePermanently"), systemImage: "trash.slash")
            }
            .disabled(model.isScanning || model.isDeleting)
        }
    }

    private func sortableHeader(title: String, column: DiskSortColumn, alignment: Alignment, pal: ThemePalette) -> some View {
        let active = model.sortColumn == column
        return Button {
            model.toggleSort(column: column)
        } label: {
            HStack(spacing: 3) {
                if alignment == .trailing { Spacer(minLength: 0) }
                Text(title)
                    .font(.system(size: 10.5, weight: active ? .bold : .semibold))
                    .foregroundStyle(active ? pal.textPrimary : pal.textMuted)
                if active {
                    Image(systemName: model.sortAscending ? "arrow.up" : "arrow.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(pal.accentPrimary)
                }
                if alignment == .leading { Spacer(minLength: 0) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func percentBar(percent: Double, fillColor: Color, pal: ThemePalette) -> some View {
        let clamped = min(max(percent / 100.0, 0), 1)
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 3)
                .fill(pal.bgPrimary)
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(pal.borderSubtle, lineWidth: 0.8))

            GeometryReader { geo in
                if clamped > 0.002 {
                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(fillColor.opacity(pal.isDark ? 0.72 : 0.42))
                        .frame(width: max(2, geo.size.width * CGFloat(clamped)))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))

            HStack {
                Spacer(minLength: 0)
                Text(String(format: "%.1f%%", percent))
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(pal.textPrimary)
                    .padding(.trailing, 5)
            }
        }
        .frame(height: 17)
    }

    private func scanningPlaceholder(pal: ThemePalette) -> some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            if let prog = model.scanProgress {
                Text(store.tf(
                    "DiskScanningFmt",
                    prog.currentPath,
                    model.formatCount(prog.scannedFiles),
                    model.formatCount(prog.scannedFolders),
                    model.formatBytes(prog.scannedAllocated > 0 ? prog.scannedAllocated : prog.scannedBytes)
                ))
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(pal.textSecondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            } else {
                Text(store.t("CleanupScanning"))
                    .font(.system(size: 12))
                    .foregroundStyle(pal.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func idleScanPromptPlaceholder(pal: ThemePalette) -> some View {
        VStack(spacing: 10) {
            Text(store.t("DiskEmptyHint"))
                .font(.system(size: 12))
                .foregroundStyle(pal.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Button {
                Task { await model.startScan(path: model.targetPath, store: store) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("\(store.t("DiskScan"))  (\(model.targetPath))")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(pal.onAccent)
                .padding(.horizontal, 14)
                .padding(.vertical, 6.5)
                .background(RoundedRectangle(cornerRadius: 7).fill(pal.accentPrimary))
            }
            .buttonStyle(.plain)
            .disabled(model.isDeleting)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyPlaceholder(text: String, pal: ThemePalette) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(pal.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chooseFolderToScan() {
        let panel = NSOpenPanel()
        panel.title = store.t("DiskChooseFolder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: model.targetPath)

        if panel.runModal() == .OK, let url = panel.url {
            Task { await model.startScan(path: url.path, store: store) }
        }
    }
}
