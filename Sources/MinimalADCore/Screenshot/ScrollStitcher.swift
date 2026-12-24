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

/// Why a frame does not continue the stitched image.
public enum ScrollMismatch: Equatable, Sendable {
    /// Scrolled too far in either direction, or something else is shown.
    case unknown
    /// The content is slightly above the end of the joined image.
    case scrolledUp
    /// Nothing scrolled, but part of the content changed (menu, animation, lazy-loaded image).
    case contentChanged
}

/// Joins frames of a scrolling region into one tall image.
/// Frames are 32-bit RGBA (4 bytes/pixel, top-down, no row padding).
/// Handles fixed headers, footers, sidebars, floating banners, semi-transparent overlays,
/// sub-pixel scrolling, dynamic bottom-edge resize, and compresses older slices with zlib.
public final class ScrollStitcher: @unchecked Sendable {
    private static let colorTolerance = 10
    private static let edgeContrast = 24
    private static let maxSamples = 6000
    private static let minSamples = 30
    private static let minScore = 0.75

    // A large floating or animated ad hides much of what both frames show. A clear unique peak still matches cleanly.
    private static let minClearScore = 0.10
    private static let minClearMatches = 45
    private static let minClearRows = 10
    private static let cellsPerSide = 8
    private static let minSameCells = 0.6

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
    /// Rows of `previous` above this are not in the joined image; older frames show them better.
    private var previousSeam: Int = 0
    /// Same position as `previous`, but with changed content. Never part of the result itself.
    private var changed: [UInt8]? = nil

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
        var step = addFrame(from: previous, frame: frame, expectedShift: expectedShift, maxStillPart: maxStillPart)
        if step == .noOverlap, let fallback = changed {
            step = addFrame(from: fallback, frame: frame, expectedShift: expectedShift, maxStillPart: maxStillPart)
        }
        return step
    }

    /// Explains `.noOverlap`. After `.contentChanged`, subsequent frames can also continue from `frame`.
    public func explain(_ frame: [UInt8], maxStillPart: Double) -> ScrollMismatch {
        precondition(frame.count == previous.count)
        let limit = max(Self.minSameCells, maxStillPart)
        if measureSameCells(before: previous, after: frame) > limit ||
            (changed != nil && measureSameCells(before: changed!, after: frame) > limit) {
            changed = frame
            return .contentChanged
        }

        let savedStill = lastStillPart
        // Seen backwards, scrolling up is scrolling down.
        let (step, _) = findShift(
            before: frame,
            after: previous,
            footer: countUnchangedRows(before: previous, after: frame, fromTop: false),
            expected: 0
        )
        lastStillPart = savedStill
        return step == .added ? .scrolledUp : .unknown
    }

    /// Fraction of cells with content that look identical between `before` and `after`.
    private func measureSameCells(before: [UInt8], after: [UInt8]) -> Double {
        let w = width
        let top = fixedTop
        let rows = frameHeight - fixedBottom - top
        guard rows > 1 else { return 0 }

        let totalCells = Self.cellsPerSide * Self.cellsPerSide
        var hasContent = [Bool](repeating: false, count: totalCells)
        var differs = [Bool](repeating: false, count: totalCells)

        before.withUnsafeBytes { aRaw in
            after.withUnsafeBytes { bRaw in
                let a = aRaw.bindMemory(to: UInt32.self)
                let b = bRaw.bindMemory(to: UInt32.self)

                for y in 1..<rows {
                    let row = (top + y) * w
                    let cellRow = (y * Self.cellsPerSide / rows) * Self.cellsPerSide
                    for x in 0..<w {
                        let cell = cellRow + (x * Self.cellsPerSide / w)
                        if !Self.same(b[row + x], b[row + x - w], tolerance: Self.edgeContrast) {
                            hasContent[cell] = true
                        }
                        if !Self.same(a[row + x], b[row + x], tolerance: Self.colorTolerance) {
                            differs[cell] = true
                        }
                    }
                }
            }
        }

        var sameCount = 0
        var total = 0
        for i in 0..<totalCells {
            if hasContent[i] || differs[i] { total += 1 }
            if hasContent[i] && !differs[i] { sameCount += 1 }
        }
        return total == 0 ? 0.0 : Double(sameCount) / Double(total)
    }

    private func addFrame(from before: [UInt8], frame: [UInt8], expectedShift: Int, maxStillPart: Double) -> ScrollStep {
        let footer = countUnchangedRows(before: before, after: frame, fromTop: false)
        let header = countUnchangedRows(before: before, after: frame, fromTop: true)
        let (step, shift) = findShift(before: before, after: frame, footer: footer, expected: expectedShift)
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
        let seam = findSeam(before: before, after: frame, shift: shift, first: first, last: last)
        previousSeam = seam
        removeBottomRows(overlap - seam)

        let stride = width * 4
        let added = frameHeight - seam
        let startByte = (frameHeight - added) * stride
        let slice = Array(frame[startByte..<(startByte + added * stride)])
        append(pixels: slice, rows: added)

        previous = frame
        changed = nil
        lastShift = shift
        return .added
    }

    /// Middle of the largest band that matches cleanly in both frames, avoiding floating banners and translucent headers.
    private func findSeam(before: [UInt8], after: [UInt8], shift: Int, first: Int, last: Int) -> Int {
        guard last > first else { return first }
        let w = width
        let rows = last - first
        var different = [Int](repeating: 0, count: rows)
        var banner = [Int](repeating: 0, count: rows)
        var header = [Int](repeating: 0, count: rows)

        before.withUnsafeBytes { aRaw in
            after.withUnsafeBytes { bRaw in
                let a = aRaw.bindMemory(to: UInt32.self)
                let b = bRaw.bindMemory(to: UInt32.self)

                for y in 0..<rows {
                    let row = (first + y) * w
                    let source = row + shift * w
                    for x in 0..<w {
                        if Self.same(a[source + x], b[row + x], tolerance: Self.colorTolerance) {
                            continue
                        }
                        different[y] += 1
                        if first + y + shift >= previousSeam {
                            banner[y] += Self.fixedOverlayWeight(before: a, after: b, index: source + x, width: w)
                        }
                        header[y] += Self.fixedOverlayWeight(before: a, after: b, index: row + x, width: w)
                    }
                }
            }
        }

        var kept = [Int64](repeating: 0, count: rows + 1)
        var totalHeader: Int64 = 0
        for h in header { totalHeader += Int64(h) }
        kept[0] = totalHeader
        for y in 0..<rows {
            kept[y + 1] = kept[y] + Int64(banner[y]) - Int64(header[y])
        }

        let minKept = kept.min() ?? 0
        let fewest = minKept + Int64(w / 50)

        let sortedDiff = different.sorted()
        let allowed = sortedDiff[sortedDiff.count / 10] + w / 50

        var bestStart = 0
        var bestLength = 0
        var start = 0
        for i in 0...different.count {
            if i < different.count && different[i] <= allowed && kept[i] <= fewest {
                continue
            }
            if i - start > bestLength {
                bestStart = start
                bestLength = i - start
            }
            start = i + 1
        }
        if bestLength > 0 {
            return first + bestStart + bestLength / 2
        }
        let minIdx = kept.firstIndex(of: minKept) ?? 0
        return first + minIdx
    }

    @inline(__always)
    private static func fixedOverlayWeight(
        before: UnsafeBufferPointer<UInt32>,
        after: UnsafeBufferPointer<UInt32>,
        index: Int,
        width: Int
    ) -> Int {
        guard index >= width,
              same(before[index], after[index], tolerance: colorTolerance),
              same(before[index - width], after[index - width], tolerance: colorTolerance) else {
            return 0
        }
        // Sharp fixed edges count strongly; flat unchanged overlay pixels (e.g. solid bottom ad boxes) also count
        // so the seam stays strictly above fixed bottom ads and below fixed headers.
        return !same(after[index], after[index - width], tolerance: edgeContrast) ? 4 : 1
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
        changed = nil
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
                    let bands: [(Int, Int, Int, Bool)] = [
                        (margin, end - margin * w, end - margin * w, false),
                        (0, end, end, false),
                        // Band-restricted fallbacks isolate clean scrolling text in `after` when a horizontal
                        // marquee or animated/sticky ad dominates another part of the viewport.
                        (margin, min(end, (h * 5 / 8) * w), end, true),
                        (h * 3 / 8, end, end, true),
                        (0, min(end, (h * 2 / 5) * w), end, true),
                        (h * 3 / 5, end, end, true)
                    ]
                    for exact in [true, false] {
                        for (firstRow, afterEnd, beforeEnd, isRestrictedBand) in bands {
                            guard afterEnd > (firstRow + 16) * w else { continue }
                            let shift = Self.matchShift(
                                before: a,
                                after: b,
                                width: w,
                                height: h,
                                changed: changed,
                                firstRow: firstRow,
                                afterEnd: afterEnd,
                                beforeEnd: beforeEnd,
                                exact: exact,
                                expected: expected,
                                isRestrictedBand: isRestrictedBand
                            )
                            if shift > 0 {
                                self.lastStillPart = self.measureStillPart(before: a, after: b, changed: changed, still: still, shift: shift)
                                return (.added, shift)
                            }
                        }
                        // Per-row consensus fallback: handles sparse white pages where a single heading line
                        // or button is the only static content alongside a huge horizontal marquee or animated ad.
                        let consensusShift = Self.matchShiftByRowConsensus(
                            before: a,
                            after: b,
                            width: w,
                            height: h,
                            changed: changed,
                            end: end,
                            exact: exact,
                            expected: expected
                        )
                        if consensusShift > 0 {
                            self.lastStillPart = self.measureStillPart(before: a, after: b, changed: changed, still: still, shift: consensusShift)
                            return (.added, consensusShift)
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
        afterEnd: Int,
        beforeEnd: Int,
        exact: Bool,
        expected: Int,
        isRestrictedBand: Bool = false
    ) -> Int {
        let bandStart = firstRow * width
        let stride: Int
        let needed: Int
        if isRestrictedBand {
            // Compute density strictly inside this band so a noisy horizontal marquee outside the band
            // cannot inflate `stride` or `needed` and starve sparse clean text inside the band.
            var bandSamples = 0
            for i in changed {
                if i < bandStart { continue }
                if i >= afterEnd { break }
                bandSamples += 1
            }
            guard bandSamples >= minSamples / 2 else { return 0 }
            stride = max(1, bandSamples / maxSamples)
            needed = max(minSamples / 2, min(bandSamples / stride / 12, 40))
        } else {
            stride = max(1, changed.count / maxSamples)
            needed = max(minSamples / 2, changed.count / stride / 20)
        }
        var scores = [Double](repeating: 0, count: height)
        var matches = [Int](repeating: 0, count: height)
        var best = 0.0

        for shift in 1..<height {
            let offset = shift * width
            var tested = 0
            var matched = 0
            var n = 0
            while n < changed.count {
                let i = changed[n]
                n += stride
                if i < bandStart { continue }
                if i >= afterEnd || i + offset >= beforeEnd { break }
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
                matches[shift] = matched
                if score > best { best = score }
            }
        }

        if best < minScore {
            return exact ? findClearShift(
                before: before,
                after: after,
                width: width,
                changed: changed,
                stride: stride,
                firstRow: firstRow,
                afterEnd: afterEnd,
                beforeEnd: beforeEnd,
                scores: scores,
                matches: matches,
                expected: expected
            ) : 0
        }

        var found = 0
        for shift in 1..<height {
            if scores[shift] >= best - 0.02 && (found == 0 || abs(shift - expected) < abs(found - expected)) {
                found = shift
            }
        }
        // Being close to expected must not cost a row.
        let low = max(1, found - 3)
        let high = min(found + 3, height - 1)
        if low <= high {
            for shift in low...high {
                if scores[shift] > scores[found] {
                    found = shift
                }
            }
        }

        if isRestrictedBand && matches[found] < 20 {
            return 0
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

    private static func findClearShift(
        before: UnsafeBufferPointer<UInt32>,
        after: UnsafeBufferPointer<UInt32>,
        width: Int,
        changed: [Int],
        stride: Int,
        firstRow: Int,
        afterEnd: Int,
        beforeEnd: Int,
        scores: [Double],
        matches: [Int],
        expected: Int
    ) -> Int {
        func countMatchingRows(_ shift: Int) -> Int {
            var rows = Set<Int>()
            let offset = shift * width
            var n = 0
            while n < changed.count {
                let i = changed[n]
                n += stride
                if i >= firstRow * width && i < afterEnd && i + offset < beforeEnd &&
                    same(after[i], before[i + offset], tolerance: colorTolerance) &&
                    same(after[i - width], before[i + offset - width], tolerance: colorTolerance) {
                    rows.insert(i / width)
                }
            }
            return rows.count
        }

        guard let maxMatches = matches.max(), let found = matches.firstIndex(of: maxMatches) else {
            return 0
        }

        if expected > 0 {
            // Sections or ads that expand/collapse can create two shifts; prefer a strong match near expected scroll velocity.
            let window = max(6, expected / 8)
            var nearby = min(expected, scores.count - 1)
            let lo = max(1, expected - window)
            let hi = min(expected + window, scores.count - 1)
            if lo <= hi {
                for shift in lo...hi {
                    if matches[shift] > matches[nearby] {
                        nearby = shift
                    }
                }
            }
            let sortedMatches = matches.sorted()
            let median = sortedMatches[sortedMatches.count / 2]
            if nearby < scores.count &&
                matches[nearby] >= max(minClearMatches, 5 * median) &&
                matches[nearby] >= matches[found] / 3 &&
                scores[nearby] >= minClearScore &&
                countMatchingRows(nearby) >= minClearRows {
                return nearby
            }
            // Do not reject `found` merely for differing from `expected`: on macOS smooth scrolling
            // and dynamic ad layout shifts routinely vary the shift by 20-50%. Fall through to the
            // global uniqueness check below so an unambiguous peak still stitches cleanly.
        }

        guard matches[found] >= minClearMatches && scores[found] >= minClearScore else {
            return 0
        }
        let minCompetingMatches = max(12, minClearMatches / 3)
        for shift in 1..<scores.count {
            guard abs(shift - found) > 3 else { continue }
            if matches[shift] > matches[found] / 2 {
                return 0
            }
            if matches[shift] >= minCompetingMatches && scores[shift] > scores[found] / 2.0 {
                return 0
            }
        }
        return countMatchingRows(found) >= minClearRows ? found : 0
    }

    /// Evaluates each row independently so horizontally-scrolling marquees and animated ads (whose rows
    /// match 0% vertically) cast zero votes and cannot drown out a single clean heading or button row.
    private static func matchShiftByRowConsensus(
        before: UnsafeBufferPointer<UInt32>,
        after: UnsafeBufferPointer<UInt32>,
        width: Int,
        height: Int,
        changed: [Int],
        end: Int,
        exact: Bool,
        expected: Int
    ) -> Int {
        // Group changed edge indices by row, subsampling overly dense rows so execution stays fast.
        var rows: [(y: Int, indices: [Int])] = []
        var curY = -1
        var curIndices: [Int] = []
        for idx in changed {
            let y = idx / width
            if y != curY {
                if curIndices.count >= 3 {
                    rows.append((curY, subsampleRow(curIndices, maxCount: 90)))
                }
                curY = y
                curIndices = [idx]
            } else {
                curIndices.append(idx)
            }
        }
        if curIndices.count >= 3 {
            rows.append((curY, subsampleRow(curIndices, maxCount: 90)))
        }
        guard rows.count >= 5 else { return 0 }

        var rowVotes = [Int](repeating: 0, count: height)
        var edgeVotes = [Int](repeating: 0, count: height)
        var bestShift = 0
        var bestEdges = 0

        for shift in 1..<height {
            let offset = shift * width
            var matchedRows = 0
            var matchedEdges = 0
            for row in rows {
                if (row.y + shift) * width >= end { break }
                var hits = 0
                let count = row.indices.count
                for i in row.indices {
                    let ok: Bool
                    if exact {
                        ok = same(after[i], before[i + offset], tolerance: colorTolerance) &&
                            same(after[i - width], before[i + offset - width], tolerance: colorTolerance)
                    } else {
                        ok = isBetweenRows(pixels: before, index: i + offset, width: width, color: after[i]) &&
                            isBetweenRows(pixels: before, index: i + offset - width, width: width, color: after[i - width])
                    }
                    if ok { hits += 1 }
                }
                // Only rows where >= 80% of edges match at this vertical shift cast a vote.
                if hits * 5 >= count * 4 {
                    matchedRows += 1
                    matchedEdges += hits
                }
            }
            rowVotes[shift] = matchedRows
            edgeVotes[shift] = matchedEdges
            if matchedEdges > bestEdges || (matchedEdges == bestEdges && matchedRows > rowVotes[bestShift]) {
                bestEdges = matchedEdges
                bestShift = shift
            }
        }

        guard bestShift > 0, rowVotes[bestShift] >= 5, edgeVotes[bestShift] >= 24 else {
            return 0
        }

        // Refine to the strongest exact shift within +-3 rows.
        let lo = max(1, bestShift - 3)
        let hi = min(height - 1, bestShift + 3)
        for s in lo...hi {
            if edgeVotes[s] > edgeVotes[bestShift] {
                bestShift = s
            }
        }

        // Ensure `bestShift` clearly stands out from all non-adjacent shifts.
        let nearExpected = expected > 0 && abs(bestShift - expected) <= max(10, expected / 6)
        let maxRunnerRatio = nearExpected ? 0.70 : 0.50
        for s in 1..<height where abs(s - bestShift) > 3 {
            if Double(edgeVotes[s]) > Double(edgeVotes[bestShift]) * maxRunnerRatio &&
                Double(rowVotes[s]) > Double(rowVotes[bestShift]) * maxRunnerRatio {
                return 0
            }
        }
        return bestShift
    }

    private static func subsampleRow(_ indices: [Int], maxCount: Int) -> [Int] {
        guard indices.count > maxCount else { return indices }
        let step = max(1, indices.count / maxCount)
        var out: [Int] = []
        out.reserveCapacity(maxCount)
        var i = 0
        while i < indices.count {
            out.append(indices[i])
            i += step
        }
        return out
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

    private func countUnchangedRows(before: [UInt8], after: [UInt8], fromTop: Bool) -> Int {
        let allowed = width / 50
        return before.withUnsafeBytes { aRaw in
            after.withUnsafeBytes { bRaw in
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
