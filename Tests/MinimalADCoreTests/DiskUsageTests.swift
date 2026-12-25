import XCTest
import Foundation
import Darwin
@testable import MinimalADCore

final class DiskUsageTests: XCTestCase {
    func testExtensionExtraction() {
        XCTAssertEqual(DiskScanTree.extractExtension(from: "movie.MP4"), ".mp4")
        XCTAssertEqual(DiskScanTree.extractExtension(from: "archive.tar.gz"), ".gz")
        XCTAssertEqual(DiskScanTree.extractExtension(from: ".VolumeIcon.icns"), ".icns")
        XCTAssertEqual(DiskScanTree.extractExtension(from: ".gitignore"), "")
        XCTAssertEqual(DiskScanTree.extractExtension(from: ".file"), "")
        XCTAssertEqual(DiskScanTree.extractExtension(from: "Makefile"), "")
        XCTAssertEqual(DiskScanTree.extractExtension(from: "trailing."), "")
    }

    func testScanHierarchySymlinksHardlinksFileTypesAndLargeFiles() throws {
        let fm = FileManager.default
        let rootDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MinimalAD-DiskTest-\(UUID().uuidString)")
        let externalDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MinimalAD-DiskExternal-\(UUID().uuidString)")

        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: rootDir)
            try? fm.removeItem(at: externalDir)
        }

        // Subfolder A with big .mp4 and small .txt
        let folderA = rootDir.appendingPathComponent("Videos")
        try fm.createDirectory(at: folderA, withIntermediateDirectories: true)
        let bigVideo = folderA.appendingPathComponent("clip.mp4")
        try Data(repeating: 0xAA, count: 65_536).write(to: bigVideo)
        let notes = folderA.appendingPathComponent("readme") // no extension
        try Data(repeating: 0x41, count: 4_096).write(to: notes)

        // Subfolder B with .zip and a hardlink to bigVideo
        let folderB = rootDir.appendingPathComponent("Archives")
        try fm.createDirectory(at: folderB, withIntermediateDirectories: true)
        let zipFile = folderB.appendingPathComponent("backup.zip")
        try Data(repeating: 0x55, count: 16_384).write(to: zipFile)
        let hardlinkVideo = folderB.appendingPathComponent("clip_link.mp4")
        XCTAssertEqual(link(bigVideo.path, hardlinkVideo.path), 0)

        // External large file referenced via symlink (must NOT be counted!)
        let extBig = externalDir.appendingPathComponent("huge.iso")
        try Data(repeating: 0x77, count: 131_072).write(to: extBig)
        let symlinkInRoot = rootDir.appendingPathComponent("link_to_ext")
        try fm.createSymbolicLink(atPath: symlinkInRoot.path, withDestinationPath: externalDir.path)

        let scanner = DiskUsageScanner()
        let tree = scanner.scan(rootPath: rootDir.path, excludedPaths: [], maxConcurrency: 2)

        XCTAssertFalse(tree.wasCancelled)
        XCTAssertEqual(tree.rootPath, DiskUsageScanner.normalizePath(rootDir.path))

        // Hardlink deduplication: bigVideo (65536) + notes (4096) + zipFile (16384) = 86016;
        // hardlinkVideo is deduplicated (0), symlink is not followed (0).
        XCTAssertEqual(tree.rootNode.size, 65_536 + 4_096 + 16_384)
        XCTAssertEqual(tree.rootNode.folderCount, 3) // root + Videos + Archives
        XCTAssertEqual(tree.rootNode.fileCount, 5) // clip.mp4, readme, backup.zip, clip_link.mp4, symlink
        XCTAssertEqual(tree.rootNode.itemCount, tree.rootNode.fileCount + tree.rootNode.folderCount)

        // File types aggregation at root
        let types = tree.fileTypeStats(under: tree.rootIndex, byAllocated: false, limit: 20)
        let mp4Stat = try XCTUnwrap(types.first { $0.extKey == ".mp4" })
        XCTAssertEqual(mp4Stat.size, 65_536)
        XCTAssertEqual(mp4Stat.fileCount, 2)

        let zipStat = try XCTUnwrap(types.first { $0.extKey == ".zip" })
        XCTAssertEqual(zipStat.size, 16_384)
        XCTAssertEqual(zipStat.fileCount, 1)

        let noExtStat = try XCTUnwrap(types.first { $0.extKey == "" })
        XCTAssertEqual(noExtStat.size, 4_096)

        // Largest files list
        let largest = tree.largestFiles(under: tree.rootIndex, byAllocated: false, limit: 10)
        XCTAssertEqual(largest.first?.size, 65_536)
        XCTAssertEqual(largest.dropFirst().first?.name, "backup.zip")

        // Filter largest files by extension
        let onlyZips = tree.largestFiles(under: tree.rootIndex, extFilter: ".zip", byAllocated: false, limit: 10)
        XCTAssertEqual(onlyZips.count, 1)
        XCTAssertEqual(onlyZips.first?.name, "backup.zip")

        // Mark deleted updates ancestor totals immediately
        let zipNodeIdx = try XCTUnwrap(onlyZips.first?.id)
        let rootSizeBefore = tree.rootNode.size
        let rootFilesBefore = tree.rootNode.fileCount
        tree.markDeleted(nodeIndex: zipNodeIdx)
        XCTAssertNil(tree.node(at: zipNodeIdx))
        XCTAssertEqual(tree.rootNode.size, rootSizeBefore - 16_384)
        XCTAssertEqual(tree.rootNode.fileCount, rootFilesBefore - 1)

        // Targeted subtree rescan after adding a new file in Archives
        let extraFile = folderB.appendingPathComponent("extra.bin")
        try Data(repeating: 0x99, count: 8_192).write(to: extraFile)
        try fm.removeItem(at: zipFile)

        let archivesIdx = try XCTUnwrap(tree.children(of: tree.rootIndex).first { tree.nodeName(at: $0) == "Archives" })
        let freshArchives = scanner.scan(rootPath: folderB.path, excludedPaths: [], maxConcurrency: 1)
        tree.replaceSubtree(at: archivesIdx, with: freshArchives)
        XCTAssertEqual(tree.nodeSummary(at: archivesIdx)?.size, 8_192 + 65_536) // single-subtree scan sees clip_link.mp4 alone
    }

    func testCompactNodeMemoryLayoutAndSlotReuse() throws {
        // Verify 48-byte trivial compact node layout (no padding, no per-node String/Array allocations)
        XCTAssertEqual(MemoryLayout<CompactDiskNode>.size, 48)
        XCTAssertEqual(MemoryLayout<CompactDiskNode>.stride, 48)

        let fm = FileManager.default
        let rootDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MinimalAD-CompactTest-\(UUID().uuidString)")
        let subDir = rootDir.appendingPathComponent("SubFolder")
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: rootDir) }

        for i in 0..<20 {
            let file = subDir.appendingPathComponent("Document_\(i)_测试.txt")
            try Data(repeating: UInt8(i), count: 1024).write(to: file)
        }

        let scanner = DiskUsageScanner()
        let tree = scanner.scan(rootPath: rootDir.path, excludedPaths: [], maxConcurrency: 2)
        let initialNodeCount = tree.nodeCount
        XCTAssertEqual(initialNodeCount, 22) // root + SubFolder + 20 files

        let subIdx = try XCTUnwrap(tree.children(of: tree.rootIndex).first { tree.nodeName(at: $0) == "SubFolder" })
        let firstChild = try XCTUnwrap(tree.children(of: subIdx).first)
        XCTAssertTrue(tree.isDescendant(firstChild, of: subIdx))
        XCTAssertTrue(tree.isDescendant(firstChild, of: tree.rootIndex))
        XCTAssertFalse(tree.isDescendant(subIdx, of: subIdx))

        // Verify ASCII case-insensitive & Unicode search paths
        XCTAssertTrue(tree.nameContainsLowercased(at: firstChild, lowercasedQuery: "document_"))
        XCTAssertTrue(tree.nameContainsLowercased(at: firstChild, lowercasedQuery: "测试"))
        XCTAssertFalse(tree.nameContainsLowercased(at: firstChild, lowercasedQuery: "nonexistent"))

        // Repeatedly rescan the same folder: node slots must be reused instead of growing unboundedly
        for _ in 0..<5 {
            let fresh = scanner.scan(rootPath: subDir.path, excludedPaths: [], maxConcurrency: 1)
            tree.replaceSubtree(at: subIdx, with: fresh)
        }
        XCTAssertEqual(tree.nodeCount, initialNodeCount)
        XCTAssertEqual(tree.nodeSummary(at: subIdx)?.fileCount, 20)
        XCTAssertEqual(tree.nodeSummary(at: subIdx)?.size, 20 * 1024)
        XCTAssertEqual(tree.rootNode.size, 20 * 1024)
    }

    func testProtectedPathsAndSafeDeletion() throws {
        let fakeHome = "/Users/tester"
        XCTAssertTrue(DiskDeletionService.isProtectedPath("/", homeDirectory: fakeHome))
        XCTAssertTrue(DiskDeletionService.isProtectedPath("/System", homeDirectory: fakeHome))
        XCTAssertTrue(DiskDeletionService.isProtectedPath("/System/Library", homeDirectory: fakeHome))
        XCTAssertTrue(DiskDeletionService.isProtectedPath("/Applications", homeDirectory: fakeHome))
        XCTAssertTrue(DiskDeletionService.isProtectedPath("/Users", homeDirectory: fakeHome))
        XCTAssertTrue(DiskDeletionService.isProtectedPath(fakeHome, homeDirectory: fakeHome))
        XCTAssertFalse(DiskDeletionService.isProtectedPath("/Users/tester/Downloads/huge.iso", homeDirectory: fakeHome))
        XCTAssertFalse(DiskDeletionService.isProtectedPath("/Applications/OldApp.app", homeDirectory: fakeHome))

        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MinimalAD-DelTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let target = tmpDir.appendingPathComponent("deleteme.bin")
        try Data(repeating: 1, count: 2048).write(to: target)

        let outcome = DiskDeletionService.delete(
            paths: ["/", target.path],
            mode: .deletePermanently,
            homeDirectory: fakeHome
        )
        XCTAssertEqual(outcome.deletedPaths, [DiskUsageScanner.normalizePath(target.path)])
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertEqual(outcome.failures.first?.path, "/")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
}
