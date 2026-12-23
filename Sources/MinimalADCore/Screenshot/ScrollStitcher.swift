import Foundation
import zlib

public enum ScrollStep: Equatable, Sendable {
    /// Content moved up and the new part was appended.
    case added
    /// Content did not move.
    case unchanged
    /// Picture changed, but does not overlap the previous one.
    case noOverlap
    /// Only an inner area scrolled (e.g. a code box). Nothing was added.
    case partial
}

/// Joins frames of a scrolling region into one tall image.
/// Frames are 32-bit RGBA (4 bytes/pixel, top-down, no row padding).
/// Handles fixed headers, footers, sidebars, sub-pixel scrolling, dynamic bottom-edge resize,
/// and compresses older slices with zlib to keep memory usage low.
public final class ScrollStitcher: @unchecked Sendable {
    private static let colorTolerance = 10
    private static let edgeContrast = 24
    private static let maxSamples = 6000
    private static let minSamples = 30
    private static let minScore = 0.75

    private final class Part {
        var start: Int
        var rows: Int
        var pixels: [UInt8]?
        var packed: Data?
        var end: Int { start + rows }

        init(start: Int, rows: Int, pixels: [UInt8]) {
            self.start = start
            self.rows = rows
            self.pixels = pixels
        }
    }

    private let lock = NSLock()
    private var parts: [Part] = []
    private var unpackedCache: (part: Part, pixels: [UInt8])?
    private var packedCount: Int = 0

    private var fixedTop: Int = 0
    private var fixedBottom: Int = 0
    private var hasFixedRows: Bool = false

    public let width: Int
    public private(set) var frameHeight: Int
    public private(set) var height: Int = 0
    public private(set) var lastShift: Int = 0
    public private(set) var lastStillPart: Double = 0

    private var previous: [UInt8]

    public init(width: Int, height: Int, first: [UInt8]) {
        precondition(width > 0 && height > 0 && first.count == width * height * 4)
        self.width = width
        self.frameHeight = height
        self.previous = first
        append(pixels: first, rows: height)
    }

    @discardableResult
    public func add(_ frame: [UInt8], expectedShift: Int = 0, maxStillPart: Double = 1.0) -> ScrollStep {
        precondition(frame.count == previous.count)

        let footer = countUnchangedRows(frame, fromTop: false)
        let header = countUnchangedRows(frame, fromTop: true)
        let (step, shift) = findShift(before: previous, after: frame, footer: footer, expected: expectedShift)
        guard step == .added else { return step }
        if lastStillPart > maxStillPart {
            return .partial
        }

        fixedTop = hasFixedRows ? min(fixedTop, header) : header
        fixedBottom = hasFixedRows ? min(fixedBottom, footer) : footer
        hasFixedRows = true

        let overlap = frameHeight - shift
        let last = overlap - min(footer, overlap)
        let first = min(header, last)
        let seam = (first + last) / 2
        removeBottomRows(overlap - seam)

        let stride = width * 4
        let added = frameHeight - seam
        let startByte = (frameHeight - added) * stride
        let slice = Array(frame[startByte..<(startByte + added * stride)])
        append(pixels: slice, rows: added)

        previous = frame
        lastShift = shift
        return .added
    }

    public func resize(_ frame: [UInt8], height newHeight: Int) {
        precondition(newHeight > 0 && frame.count == width * newHeight * 4)
        hasFixedRows = false
        fixedTop = 0
        fixedBottom = 0

        let seam = min(frameHeight, newHeight) / 2
        removeBottomRows(frameHeight - seam)

        let stride = width * 4
        let slice = Array(frame[(seam * stride)...])
        append(pixels: slice, rows: newHeight - seam)

        frameHeight = newHeight
        previous = frame
    }

    public func copyRows(firstRow: Int, rows: Int, into target: inout [UInt8]) {
        let stride = width * 4
        precondition(target.count >= rows * stride)

        lock.lock()
        defer { lock.unlock() }

        var index = findPartLocked(row: firstRow)
        var done = 0
        while done < rows && index < parts.count {
            let part = parts[index]
            let skip = firstRow + done - part.start
            let count = min(part.rows - skip, rows - done)
            let src = unpackLocked(part)
            let srcStart = skip * stride
            let dstStart = done * stride
            let byteCount = count * stride
            target.replaceSubrange(dstStart..<(dstStart + byteCount), with: src[srcStart..<(srcStart + byteCount)])
            done += count
            index += 1
        }
    }

    private func append(pixels: [UInt8], rows: Int) {
        lock.lock()
        defer { lock.unlock() }

        parts.append(Part(start: height, rows: rows, pixels: pixels))
        height += rows

        while packedCount < parts.count && parts[packedCount].end <= height - 2 * frameHeight {
            let part = parts[packedCount]
            let byteCount = part.rows * width * 4
            if let raw = part.pixels, byteCount > 0,
               let compressed = try? ZlibCodec.compress(Data(raw.prefix(byteCount)), level: Z_BEST_SPEED) {
                part.packed = compressed
                part.pixels = nil
            }
            packedCount += 1
        }
    }

    private func findPartLocked(row: Int) -> Int {
        var low = 0
        var high = max(0, parts.count - 1)
        while low < high {
            let mid = (low + high + 1) / 2
            if parts[mid].start <= row {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }

    private func unpackLocked(_ part: Part) -> [UInt8] {
        if let pixels = part.pixels {
            return pixels
        }
        if let cached = unpackedCache, cached.part === part {
            return cached.pixels
        }
        let expected = part.rows * width * 4
        let decoded = (try? part.packed.map { try ZlibCodec.decompress($0, expectedSize: expected) }) ?? [UInt8](repeating: 0, count: expected)
        unpackedCache = (part, decoded)
        return decoded
    }

    private func removeBottomRows(_ rows: Int) {
        lock.lock()
        defer { lock.unlock() }

        height -= rows
        while let last = parts.last, last.start >= height {
            parts.removeLast()
        }
        if let last = parts.last {
            last.rows = min(last.rows, height - last.start)
            let keepBytes = max(0, last.rows * width * 4)
            if var px = last.pixels, px.count > keepBytes {
                px.removeLast(px.count - keepBytes)
                last.pixels = px
            }
        }
        packedCount = min(packedCount, parts.count)
    }

    // MARK: - Shift Matching

    private func findShift(before: [UInt8], after: [UInt8], footer: Int, expected: Int) -> (ScrollStep, Int) {
        let w = width
        let h = frameHeight

        return before.withUnsafeBytes { aRaw in
            after.withUnsafeBytes { bRaw in
                let a = aRaw.bindMemory(to: UInt32.self)
                let b = bRaw.bindMemory(to: UInt32.self)

                var changed: [Int] = []
                var still: [Int] = []
                var edges = 0
                let columnStep = max(1, w / 400)

                for y in 1..<h {
                    let row = y * w
                    var x = y % columnStep
                    while x < w {
                        let i = row + x
                        if Self.same(b[i], b[i - w], tolerance: Self.edgeContrast) {
                            x += columnStep
                            continue
                        }
                        edges += 1
                        if !Self.same(a[i], b[i], tolerance: Self.colorTolerance) ||
                            !Self.same(a[i - w], b[i - w], tolerance: Self.colorTolerance) {
                            changed.append(i)
                        } else {
                            still.append(i)
                        }
                        x += columnStep
                    }
                }

                if changed.count >= Self.minSamples {
                    let end = a.count - footer * w
                    let margin = h / 8
                    for exact in [true, false] {
                        for ignored in [margin, 0] {
                            let shift = Self.matchShift(
                                before: a,
                                after: b,
                                width: w,
                                height: h,
                                changed: changed,
                                firstRow: ignored,
                                end: end - ignored * w,
                                exact: exact,
                                expected: expected
                            )
                            if shift > 0 {
                                self.lastStillPart = self.measureStillPart(before: a, after: b, changed: changed, still: still, shift: shift)
                                return (.added, shift)
                            }
                        }
                    }
                }

                let isUnchanged = changed.count < Self.minSamples || Double(changed.count) < Double(edges) * 0.05
                return (isUnchanged ? .unchanged : .noOverlap, 0)
            }
        }
    }

    private func measureStillPart(
        before: UnsafeBufferPointer<UInt32>,
        after: UnsafeBufferPointer<UInt32>,
        changed: [Int],
        still: [Int],
        shift: Int
    ) -> Double {
        let first = fixedTop * width
        let end = (frameHeight - max(fixedBottom, shift)) * width
        let offset = shift * width
        var moved = 0
        var stayed = 0

        for i in changed where i >= first && i < end {
            moved += 1
        }
        for i in still {
            if i < first || i >= end { continue }
            let fits = Self.same(before[i + offset], after[i], tolerance: Self.colorTolerance) &&
                Self.same(before[i + offset - width], after[i - width], tolerance: Self.colorTolerance)
            if !fits { stayed += 1 }
        }
        return (moved + stayed == 0) ? 0.0 : Double(stayed) / Double(moved + stayed)
    }

    private static func matchShift(
        before: UnsafeBufferPointer<UInt32>,
        after: UnsafeBufferPointer<UInt32>,
        width: Int,
        height: Int,
        changed: [Int],
        firstRow: Int,
        end: Int,
        exact: Bool,
        expected: Int
    ) -> Int {
        let stride = max(1, changed.count / maxSamples)
        let needed = max(minSamples / 2, changed.count / stride / 20)
        var scores = [Double](repeating: 0, count: height)
        var best = 0.0

        for shift in 1..<height {
            let offset = shift * width
            var tested = 0
            var matched = 0
            var n = 0
            while n < changed.count {
                let i = changed[n]
                n += stride
                if i < firstRow * width { continue }
                if i + offset >= end { break }
                tested += 1
                let ok: Bool
                if exact {
                    ok = same(after[i], before[i + offset], tolerance: colorTolerance) &&
                        same(after[i - width], before[i + offset - width], tolerance: colorTolerance)
                } else {
                    ok = isBetweenRows(pixels: before, index: i + offset, width: width, color: after[i]) &&
                        isBetweenRows(pixels: before, index: i + offset - width, width: width, color: after[i - width])
                }
                if ok { matched += 1 }
            }
            if tested >= needed {
                let score = Double(matched) / Double(tested)
                scores[shift] = score
                if score > best { best = score }
            }
        }

        guard best >= minScore else { return 0 }

        var found = 0
        for shift in 1..<height {
            if scores[shift] >= best - 0.02 && (found == 0 || abs(shift - expected) < abs(found - expected)) {
                found = shift
            }
        }

        if !exact {
            for shift in 1..<height {
                if abs(shift - found) > 4 && (1.0 - scores[shift]) < 0.1 + 2.5 * (1.0 - best) {
                    return 0
                }
            }
        }
        return found
    }

    private static func isBetweenRows(pixels: UnsafeBufferPointer<UInt32>, index: Int, width: Int, color: UInt32) -> Bool {
        let middle = pixels[index]
        let above = index >= width ? pixels[index - width] : middle
        let below = index + width < pixels.count ? pixels[index + width] : middle
        for bits in stride(from: 0, to: 24, by: 8) {
            let m = Int((middle >> bits) & 0xFF)
            let u = Int((above >> bits) & 0xFF)
            let d = Int((below >> bits) & 0xFF)
            let v = Int((color >> bits) & 0xFF)
            if v < min(m, min(u, d)) - colorTolerance || v > max(m, max(u, d)) + colorTolerance {
                return false
            }
        }
        return true
    }

    private func countUnchangedRows(_ frame: [UInt8], fromTop: Bool) -> Int {
        let allowed = width / 50
        return previous.withUnsafeBytes { aRaw in
            frame.withUnsafeBytes { bRaw in
                let a = aRaw.bindMemory(to: UInt32.self)
                let b = bRaw.bindMemory(to: UInt32.self)
                for rows in 0..<frameHeight {
                    var different = 0
                    let start = (fromTop ? rows : (frameHeight - 1 - rows)) * width
                    for i in start..<(start + width) {
                        if !Self.same(a[i], b[i], tolerance: Self.colorTolerance) {
                            different += 1
                            if different > allowed {
                                return rows
                            }
                        }
                    }
                }
                return frameHeight
            }
        }
    }

    @inline(__always)
    private static func same(_ p: UInt32, _ q: UInt32, tolerance: Int) -> Bool {
        if ((p ^ q) & 0x00FF_FFFF) == 0 { return true }
        return abs(Int(p & 0xFF) - Int(q & 0xFF)) <= tolerance &&
            abs(Int((p >> 8) & 0xFF) - Int((q >> 8) & 0xFF)) <= tolerance &&
            abs(Int((p >> 16) & 0xFF) - Int((q >> 16) & 0xFF)) <= tolerance
    }
}
