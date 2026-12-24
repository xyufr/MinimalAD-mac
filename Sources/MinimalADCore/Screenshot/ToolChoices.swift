import Foundation

/// The annotation options the user chose, kept for the next screenshot.
/// Anything not chosen is nil or absent and keeps its default.
public struct ToolChoices: Codable, Equatable, Sendable {
    /// 0 to 2 (small, medium, large), keyed by tool raw name.
    public var sizes: [String: Int] = [:]
    /// "#RRGGBB", keyed by tool raw name.
    public var colors: [String: String] = [:]
    public var shapeKind: Int? = nil
    public var lineKind: Int? = nil
    public var mosaicKind: Int? = nil
    public var mosaicStrength: Int? = nil

    public init(
        sizes: [String: Int] = [:],
        colors: [String: String] = [:],
        shapeKind: Int? = nil,
        lineKind: Int? = nil,
        mosaicKind: Int? = nil,
        mosaicStrength: Int? = nil
    ) {
        self.sizes = sizes
        self.colors = colors
        self.shapeKind = shapeKind
        self.lineKind = lineKind
        self.mosaicKind = mosaicKind
        self.mosaicStrength = mosaicStrength
    }

    public mutating func normalize() {
        sizes = sizes.filter { (0...2).contains($0.value) }
        var validColors: [String: String] = [:]
        for (k, v) in colors where Self.isValidHexColor(v) {
            validColors[k] = v.uppercased()
        }
        colors = validColors
        shapeKind = Self.inRange(shapeKind, count: 2)
        lineKind = Self.inRange(lineKind, count: 3)
        mosaicKind = Self.inRange(mosaicKind, count: 7)
        mosaicStrength = Self.inRange(mosaicStrength, count: 3)
    }

    public func toJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// Parses saved JSON text. Out-of-range or malformed entries are discarded.
    public static func parse(_ text: String?) -> ToolChoices {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = text.data(using: .utf8),
              var decoded = try? JSONDecoder().decode(ToolChoices.self, from: data) else {
            return ToolChoices()
        }
        decoded.normalize()
        return decoded
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sizes = (try? container.decodeIfPresent([String: Int].self, forKey: .sizes)) ?? [:]
        self.colors = (try? container.decodeIfPresent([String: String].self, forKey: .colors)) ?? [:]
        self.shapeKind = try? container.decodeIfPresent(Int.self, forKey: .shapeKind)
        self.lineKind = try? container.decodeIfPresent(Int.self, forKey: .lineKind)
        self.mosaicKind = try? container.decodeIfPresent(Int.self, forKey: .mosaicKind)
        self.mosaicStrength = try? container.decodeIfPresent(Int.self, forKey: .mosaicStrength)
    }

    private static func inRange(_ value: Int?, count: Int) -> Int? {
        guard let v = value, v >= 0 && v < count else { return nil }
        return v
    }

    private static func isValidHexColor(_ text: String) -> Bool {
        guard text.count == 7, text.first == "#" else { return false }
        let hex = text.dropFirst()
        return hex.allSatisfy { $0.isHexDigit }
    }
}
