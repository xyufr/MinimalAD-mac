import AppKit
import UniformTypeIdentifiers
import MinimalADCore

@MainActor
enum ScreenshotOutput {
    @discardableResult
    static func copyImage(_ cgImage: CGImage) -> Bool {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let pb = NSPasteboard.general
        pb.clearContents()

        var wrote = false
        if let png = rep.representation(using: .png, properties: [:]) {
            pb.setData(png, forType: .png)
            wrote = true
        }
        if let tiff = rep.tiffRepresentation {
            pb.setData(tiff, forType: .tiff)
            wrote = true
        }
        return wrote
    }

    @discardableResult
    static func copyText(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(text, forType: .string)
    }

    @discardableResult
    static func saveImage(_ cgImage: CGImage, lang: AppLanguage) -> Bool {
        let panel = NSSavePanel()
        panel.title = L10n.text("ShotSaveTitle", lang: lang)
        panel.allowedContentTypes = [.png, .jpeg, .bmp, .pdf]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        panel.nameFieldStringValue = "MinimalAD_\(fmt.string(from: Date())).png"
        panel.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first

        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }

        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            return writePdf(cgImage, to: url)
        }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        let data: Data?
        switch ext {
        case "jpg", "jpeg":
            data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.95])
        case "bmp":
            data = rep.representation(using: .bmp, properties: [:])
        default:
            data = rep.representation(using: .png, properties: [:])
        }

        guard let bytes = data else { return false }
        do {
            try bytes.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func askPdfURL(lang: AppLanguage) -> URL? {
        let panel = NSSavePanel()
        panel.title = L10n.text("ShotSavePdf", lang: lang)
        panel.allowedContentTypes = [.pdf]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        panel.nameFieldStringValue = "MinimalAD_\(fmt.string(from: Date())).pdf"
        panel.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first

        return panel.runModal() == .OK ? panel.url : nil
    }

    @discardableResult
    static func writePdf(_ cgImage: CGImage, to url: URL) -> Bool {
        let (rgba, bpr) = ScreenCaptureService.extractRGBA(from: cgImage)
        let w = cgImage.width
        let h = cgImage.height
        do {
            try PdfImageWriter.write(to: url, width: w, height: h) { y, rgbRow in
                let srcBase = y * bpr
                var dst = 0
                var src = srcBase
                while dst + 2 < rgbRow.count {
                    rgbRow[dst] = rgba[src]
                    rgbRow[dst + 1] = rgba[src + 1]
                    rgbRow[dst + 2] = rgba[src + 2]
                    src += 4
                    dst += 3
                }
            }
            return true
        } catch {
            return false
        }
    }
}
