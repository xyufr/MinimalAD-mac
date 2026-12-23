import Foundation

/// Language selection and text clean-up for OCR text recognition.
public enum OcrText {
    /// Returns the remembered language if installed; otherwise prefers Chinese/Japanese
    /// (which also recognize Latin letters), then falls back to the first available language.
    public static func chooseLanguage(installed: [String], saved: String?) -> String? {
        if let saved,
           let match = installed.first(where: { $0.caseInsensitiveCompare(saved) == .orderedSame }) {
            return match
        }
        if let zh = installed.first(where: { $0.lowercased().hasPrefix("zh") }) {
            return zh
        }
        if let ja = installed.first(where: { $0.lowercased().hasPrefix("ja") }) {
            return ja
        }
        return installed.first
    }

    /// Removes spurious spaces between adjacent CJK characters or around full-width punctuation.
    public static func cleanLine(_ line: String) -> String {
        let scalars = Array(line.unicodeScalars)
        guard scalars.count >= 3 else { return line }

        var result = String.UnicodeScalarView()
        result.reserveCapacity(scalars.count)

        for i in 0..<scalars.count {
            let cur = scalars[i]
            let isExtraSpace = cur == " " && i > 0 && i < scalars.count - 1 &&
                (isWidePunctuation(scalars[i - 1]) || isWidePunctuation(scalars[i + 1]) ||
                 (isCjk(scalars[i - 1]) && isCjk(scalars[i + 1])))
            if !isExtraSpace {
                result.append(cur)
            }
        }
        return String(result)
    }

    private static func isWidePunctuation(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x3001 && v <= 0x3003) ||
            (v >= 0x3008 && v <= 0x3011) ||
            (v >= 0xFF01 && v <= 0xFF0F) ||
            (v >= 0xFF1A && v <= 0xFF20)
    }

    private static func isCjk(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x3005 && v <= 0x30FF) ||
            (v >= 0x3400 && v <= 0x4DBF) ||
            (v >= 0x4E00 && v <= 0x9FFF) ||
            (v >= 0xF900 && v <= 0xFAFF)
    }
}
