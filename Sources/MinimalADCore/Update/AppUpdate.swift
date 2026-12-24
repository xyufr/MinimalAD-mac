import Foundation
import CryptoKit

public struct SemanticVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let build: Int

    public init(_ major: Int, _ minor: Int, _ patch: Int = 0, _ build: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.build = build
    }

    public init?(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        let parts = stripped.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 && parts.count <= 4 else { return nil }
        self.major = parts[0]
        self.minor = parts[1]
        self.patch = parts.count > 2 ? parts[2] : 0
        self.build = parts.count > 3 ? parts[3] : 0
    }

    public var description: String {
        build > 0 ? "\(major).\(minor).\(patch).\(build)" : "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        return lhs.build < rhs.build
    }
}

public struct AppRelease: Equatable, Sendable {
    public let version: SemanticVersion
    public let htmlURL: URL
    public let downloadURL: URL?
    public let assetSize: Int64?
    public let sha256: String?

    public init(
        version: SemanticVersion,
        htmlURL: URL,
        downloadURL: URL? = nil,
        assetSize: Int64? = nil,
        sha256: String? = nil
    ) {
        self.version = version
        self.htmlURL = htmlURL
        self.downloadURL = downloadURL
        self.assetSize = assetSize
        self.sha256 = sha256
    }

    public static let repoDownloadPrefix = "https://github.com/xyufr/MinimalAD-mac/releases/download/"
    public static let repoReleasePagePrefix = "https://github.com/xyufr/MinimalAD-mac/releases/"

    public enum ParseError: LocalizedError {
        case invalidJSON
        case unknownVersion(String)
        case unsafeURL

        public var errorDescription: String? {
            switch self {
            case .invalidJSON: return "Unexpected answer from GitHub."
            case .unknownVersion(let tag): return "Unknown version: \(tag)"
            case .unsafeURL: return "Release URL is outside the official repository."
            }
        }
    }

    /// Parses GitHub `/releases/latest` JSON. Returns `nil` when not newer than `current`.
    public static func parse(json: Data, current: SemanticVersion) throws -> AppRelease? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let tag = root["tag_name"] as? String else {
            throw ParseError.invalidJSON
        }
        guard let version = SemanticVersion(parsing: tag) else {
            throw ParseError.unknownVersion(tag)
        }
        guard version > current else {
            return nil
        }

        let htmlStr = (root["html_url"] as? String) ?? "\(repoReleasePagePrefix)tag/\(tag)"
        guard htmlStr.hasPrefix(repoReleasePagePrefix), let htmlURL = URL(string: htmlStr) else {
            throw ParseError.unsafeURL
        }

        var matchedDownload: URL?
        var matchedSize: Int64?
        var matchedSha: String?

        if let assets = root["assets"] as? [[String: Any]] {
            for asset in assets {
                guard let name = asset["name"] as? String,
                      name.hasSuffix(".dmg") || name.hasSuffix(".zip") else {
                    continue
                }
                guard let urlStr = asset["browser_download_url"] as? String,
                      urlStr.hasPrefix(repoDownloadPrefix),
                      let dlURL = URL(string: urlStr) else {
                    continue
                }
                matchedDownload = dlURL
                if let sizeNum = asset["size"] as? NSNumber {
                    matchedSize = sizeNum.int64Value
                }
                if let digest = asset["digest"] as? String,
                   digest.hasPrefix("sha256:"),
                   digest.count == 7 + 64 {
                    matchedSha = String(digest.dropFirst(7))
                }
                break
            }
        }

        return AppRelease(
            version: version,
            htmlURL: htmlURL,
            downloadURL: matchedDownload,
            assetSize: matchedSize,
            sha256: matchedSha
        )
    }
}

public enum AppUpdater {
    public static let currentVersion = SemanticVersion(1, 0, 10)
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/xyufr/MinimalAD-mac/releases/latest")!

    public static func checkLatest(current: SemanticVersion = currentVersion) async throws -> AppRelease? {
        var req = URLRequest(url: latestReleaseURL, timeoutInterval: 20)
        req.setValue("MinimalAD-mac/\(current)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 {
            // No GitHub Releases published yet
            return nil
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "AppUpdater", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"
            ])
        }
        return try AppRelease.parse(json: data, current: current)
    }

    public static func verifySha256(data: Data, expectedHex: String) -> Bool {
        let digest = SHA256.hash(data: data)
        let actual = digest.map { String(format: "%02x", $0) }.joined()
        return actual.caseInsensitiveCompare(expectedHex) == .orderedSame
    }
}
