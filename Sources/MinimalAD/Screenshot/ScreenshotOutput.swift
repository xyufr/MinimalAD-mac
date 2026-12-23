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
        panel.allowedContentTypes = [.png, .jpeg, .bmp]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        panel.nameFieldStringValue = "MinimalAD_\(fmt.string(from: Date())).png"
        panel.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first

        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        let ext = url.pathExtension.lowercased()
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
}
