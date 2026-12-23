import Foundation
import zlib

/// Writes an image as a lossless multi-page A4 PDF (FlateDecode + PNG Up predictor).
/// Tall pictures split cleanly across pages at the plainest row in the last quarter of each page.
public enum PdfImageWriter {
    // PDF units are 1/72 inch.
    private static let a4Short: Double = 595.28
    private static let a4Long: Double = 841.89
    private static let margin: Double = 24.0
    private static let maxScale: Double = 0.75

    /// - Parameters:
    ///   - width: Image width in pixels.
    ///   - height: Image height in pixels.
    ///   - readRgbRow: Fills the `width * 3` byte buffer with 24-bit RGB pixels for row `y` (0 = top).
    public static func encode(
        width: Int,
        height: Int,
        readRgbRow: (Int, inout [UInt8]) -> Void
    ) throws -> Data {
        precondition(width > 0 && height > 0)

        let landscape = width > height
        let pageWidth = landscape ? a4Long : a4Short
        let pageHeight = landscape ? a4Short : a4Long
        var scale = min(maxScale, (pageWidth - 2 * margin) / Double(width))
        var rowsPerPage = max(1, Int((pageHeight - 2 * margin) / scale))
        if landscape && height > rowsPerPage {
            scale = (pageHeight - 2 * margin) / Double(height)
            rowsPerPage = height
        }

        var rowBuf = [UInt8](repeating: 0, count: width * 3)
        let pages = splitRows(height: height, rowsPerPage: rowsPerPage) { y in
            readRgbRow(y, &rowBuf)
            return countColorChanges(rowBuf)
        }

        var output = Data()
        var offsets: [Int] = []

        func appendASCII(_ s: String) {
            output.append(contentsOf: s.utf8)
        }

        func beginObj() {
            offsets.append(output.count)
            appendASCII("\(offsets.count) 0 obj\n")
        }

        appendASCII("%PDF-1.4\n")
        output.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])

        // 1: Catalog
        beginObj()
        appendASCII("<</Type/Catalog/Pages 2 0 R>>\nendobj\n")

        // 2: Pages
        beginObj()
        let kids = pages.indices.map { "\(3 + $0 * 3) 0 R" }.joined(separator: " ")
        appendASCII("<</Type/Pages/Count \(pages.count)/Kids[\(kids)]>>\nendobj\n")

        for (i, page) in pages.enumerated() {
            let id = 3 + i * 3
            let w = Double(width) * scale
            let h = Double(page.rows) * scale

            // Page object
            beginObj()
            appendASCII("<</Type/Page/Parent 2 0 R/MediaBox[0 0 \(fmt(pageWidth)) \(fmt(pageHeight))]" +
                        "/Resources<</XObject<</I \(id + 2) 0 R>>>>/Contents \(id + 1) 0 R>>\nendobj\n")

            // Content stream
            let content = "q \(fmt(w)) 0 0 \(fmt(h)) \(fmt((pageWidth - w) / 2)) \(fmt(pageHeight - margin - h)) cm /I Do Q"
            beginObj()
            appendASCII("<</Length \(content.utf8.count)>>\nstream\n\(content)\nendstream\nendobj\n")

            // Image XObject
            let compressed = try compressSlice(
                width: width,
                startRow: page.start,
                rows: page.rows,
                readRgbRow: readRgbRow
            )
            beginObj()
            appendASCII("<</Type/XObject/Subtype/Image/Width \(width)/Height \(page.rows)/ColorSpace/DeviceRGB/BitsPerComponent 8" +
                        "/Filter/FlateDecode/DecodeParms<</Predictor 15/Colors 3/Columns \(width)>>/Length \(compressed.count)>>\nstream\n")
            output.append(compressed)
            appendASCII("\nendstream\nendobj\n")
        }

        let xrefOffset = output.count
        appendASCII("xref\n0 \(offsets.count + 1)\n0000000000 65535 f \n")
        for off in offsets {
            appendASCII(String(format: "%010d 00000 n \n", off))
        }
        appendASCII("trailer\n<</Size \(offsets.count + 1)/Root 1 0 R>>\nstartxref\n\(xrefOffset)\n%%EOF\n")
        return output
    }

    public static func write(
        to url: URL,
        width: Int,
        height: Int,
        readRgbRow: (Int, inout [UInt8]) -> Void
    ) throws {
        let data = try encode(width: width, height: height, readRgbRow: readRgbRow)
        try data.write(to: url, options: .atomic)
    }

    /// Splits rows into pages, ending each page at the plainest row in its last quarter so text lines are not cut.
    public static func splitRows(
        height: Int,
        rowsPerPage: Int,
        getDetail: (Int) -> Int
    ) -> [(start: Int, rows: Int)] {
        var pages: [(start: Int, rows: Int)] = []
        var start = 0
        while height - start > rowsPerPage {
            var end = start + rowsPerPage
            var least = Int.max
            let first = start + (rowsPerPage * 3) / 4
            var y = end
            while y > first && least > 0 {
                let detail = getDetail(y - 1)
                if detail < least {
                    least = detail
                    end = y
                }
                y -= 1
            }
            pages.append((start, end - start))
            start = end
        }
        pages.append((start, height - start))
        return pages
    }

    private static func countColorChanges(_ row: [UInt8]) -> Int {
        var count = 0
        var x = 3
        while x + 2 < row.count {
            let diff = abs(Int(row[x]) - Int(row[x - 3])) +
                abs(Int(row[x + 1]) - Int(row[x - 2])) +
                abs(Int(row[x + 2]) - Int(row[x - 1]))
            if diff > 30 {
                count += 1
            }
            x += 3
        }
        return count
    }

    private static func compressSlice(
        width: Int,
        startRow: Int,
        rows: Int,
        readRgbRow: (Int, inout [UInt8]) -> Void
    ) throws -> Data {
        let stride = width * 3
        var raw = Data(capacity: rows * (stride + 1))
        var above = [UInt8](repeating: 0, count: stride)
        var current = [UInt8](repeating: 0, count: stride)
        var line = [UInt8](repeating: 0, count: stride + 1)
        line[0] = 2 // PNG Up filter

        for y in startRow..<(startRow + rows) {
            readRgbRow(y, &current)
            for x in 0..<stride {
                line[x + 1] = current[x] &- above[x]
            }
            raw.append(contentsOf: line)
            swap(&above, &current)
        }

        return try ZlibCodec.compress(raw, level: Z_DEFAULT_COMPRESSION)
    }

    private static func fmt(_ value: Double) -> String {
        let rounded = (value * 1000.0).rounded() / 1000.0
        if rounded == floor(rounded) {
            return String(Int(rounded))
        }
        return String(format: "%.3f", rounded)
            .replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)
    }
}

/// Thin zlib compress/decompress wrapper used by PdfImageWriter and ScrollStitcher.
public enum ZlibCodec {
    public enum ZlibError: Error {
        case compressionFailed(Int32)
        case decompressionFailed(Int32)
    }

    public static func compress(_ input: Data, level: Int32 = Z_BEST_SPEED) throws -> Data {
        guard !input.isEmpty else { return Data() }
        var destLen = compressBound(uLong(input.count))
        var out = Data(count: Int(destLen))
        let status: Int32 = input.withUnsafeBytes { srcBuf in
            out.withUnsafeMutableBytes { dstBuf in
                guard let src = srcBuf.bindMemory(to: Bytef.self).baseAddress,
                      let dst = dstBuf.bindMemory(to: Bytef.self).baseAddress else {
                    return Z_MEM_ERROR
                }
                return compress2(dst, &destLen, src, uLong(input.count), level)
            }
        }
        guard status == Z_OK else {
            throw ZlibError.compressionFailed(status)
        }
        out.count = Int(destLen)
        return out
    }

    public static func decompress(_ input: Data, expectedSize: Int) throws -> [UInt8] {
        guard expectedSize > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: expectedSize)
        var destLen = uLong(expectedSize)
        let status: Int32 = input.withUnsafeBytes { srcBuf in
            out.withUnsafeMutableBytes { dstBuf in
                guard let src = srcBuf.bindMemory(to: Bytef.self).baseAddress,
                      let dst = dstBuf.bindMemory(to: Bytef.self).baseAddress else {
                    return Z_MEM_ERROR
                }
                return uncompress(dst, &destLen, src, uLong(input.count))
            }
        }
        guard status == Z_OK else {
            throw ZlibError.decompressionFailed(status)
        }
        return out
    }
}
