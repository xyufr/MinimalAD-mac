import Foundation
import Vision
import CoreGraphics
import MinimalADCore

struct OcrLanguageOption: Identifiable, Hashable, Sendable {
    let tag: String
    let displayName: String
    var id: String { tag }
}

enum VisionOcrService {
    static let autoTag = "auto"

    static func availableLanguages(lang: AppLanguage) -> [OcrLanguageOption] {
        var options: [OcrLanguageOption] = [
            OcrLanguageOption(tag: autoTag, displayName: L10n.text("ShotOcrLangAuto", lang: lang))
        ]
        let supported: [String]
        do {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            supported = try req.supportedRecognitionLanguages()
        } catch {
            supported = ["zh-Hans", "zh-Hant", "en-US", "fr-FR", "ja-JP", "ko-KR", "de-DE", "es-ES"]
        }

        let preferredOrder = ["zh-Hans", "zh-Hant", "en-US", "fr-FR", "ja-JP", "ko-KR", "de-DE", "es-ES", "it-IT", "pt-BR"]
        let sorted = supported.sorted { a, b in
            let ia = preferredOrder.firstIndex(of: a) ?? Int.max
            let ib = preferredOrder.firstIndex(of: b) ?? Int.max
            if ia != ib { return ia < ib }
            return a < b
        }

        let locale = Locale.current
        for tag in sorted {
            let localized = locale.localizedString(forIdentifier: tag) ?? tag
            options.append(OcrLanguageOption(tag: tag, displayName: localized))
        }
        return options
    }

    static func recognizeText(in image: CGImage, languageTag: String) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true

            if languageTag == autoTag {
                request.automaticallyDetectsLanguage = true
                request.recognitionLanguages = ["zh-Hans", "en-US", "fr-FR", "zh-Hant", "ja-JP"]
            } else {
                request.automaticallyDetectsLanguage = false
                request.recognitionLanguages = [languageTag]
            }

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([request])

            let observations = request.results ?? []
            var lines: [String] = []
            lines.reserveCapacity(observations.count)
            for obs in observations {
                if let top = obs.topCandidates(1).first?.string {
                    let cleaned = OcrText.cleanLine(top).trimmingCharacters(in: .whitespaces)
                    if !cleaned.isEmpty {
                        lines.append(cleaned)
                    }
                }
            }
            return lines.joined(separator: "\n")
        }.value
    }
}
