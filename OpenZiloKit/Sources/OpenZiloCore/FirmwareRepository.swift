import Foundation

/// The official production firmware signing key (same key as Android Connect).
public let firmwarePublicKey = """
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEeVBEk5+DbzTU0Q2uYVrDsHQ47fdU
Y30Te+RhhLDF7PXOXDem9y9l+mFQ8jBVB5F4Od67kT+r7ktOiVP3EGvLyA==
-----END PUBLIC KEY-----
"""

public struct FirmwareRelease: Equatable, Hashable, Identifiable, Sendable {
    public let id: Int64
    public let version: String
    public let publishedAt: String
    public let notes: String
    public let downloadUrl: String
    public let size: Int

    public init(id: Int64, version: String, publishedAt: String, notes: String, downloadUrl: String, size: Int) {
        self.id = id
        self.version = version
        self.publishedAt = publishedAt
        self.notes = notes
        self.downloadUrl = downloadUrl
        self.size = size
    }

    /// Release notes are English, then `---`, then Chinese. Markdown markers are stripped.
    public func releaseNotes(chinese: Bool) -> String {
        let selected: String
        if let separator = Self.separator.firstMatch(in: notes, range: NSRange(notes.startIndex..., in: notes)),
           let range = Range(separator.range, in: notes) {
            selected = chinese ? String(notes[range.upperBound...]) : String(notes[..<range.lowerBound])
        } else {
            selected = notes
        }
        let text = Self.plain(selected)
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.plain(notes) : text
    }

    private static let separator = try! NSRegularExpression(pattern: "^\\s*---[ \\t]*\\r?$", options: [.anchorsMatchLines])
    private static let heading = try! NSRegularExpression(pattern: "^#{1,6}\\s+")
    private static let bullet = try! NSRegularExpression(pattern: "^(?:[-+*]|[0-9]+[.)])\\s+")
    private static let closingHashes = try! NSRegularExpression(pattern: "\\s+#+$")

    private static func plain(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { line -> String in
                var value = line.trimmingCharacters(in: .whitespacesAndNewlines)
                for expression in [heading, bullet, closingHashes] {
                    value = expression.stringByReplacingMatches(
                        in: value, range: NSRange(value.startIndex..., in: value), withTemplate: ""
                    )
                }
                return value
            }
            .filter { $0 != "---" }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Numeric comparison of `V<a>.<b>.<c>.<d>[-prod-<hash>]` versions; never guesses.
public func firmwareVersionIsNewer(_ candidate: String, than current: String) -> Bool {
    func parts(_ value: String) -> [Int64]? {
        guard let match = value.wholeMatch(of: versionPattern) else { return nil }
        var numbers: [Int64] = []
        for index in 1...4 {
            guard let text = match.output[index].substring, let number = Int64(text) else { return nil }
            numbers.append(number)
        }
        return numbers
    }
    guard let next = parts(candidate), let running = parts(current) else { return false }
    for (a, b) in zip(next, running) where a != b { return a > b }
    return false
}

private let versionPattern = try! Regex("V([0-9]+)\\.([0-9]+)\\.([0-9]+)\\.([0-9]+)(?:-(?:debug|prod)-[0-9a-fA-F]{8})?")
private let tagPattern = try! Regex("firmware-(V[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+-prod-[0-9a-fA-F]{8})")
private let otaFilePattern = try! Regex("[A-Za-z0-9_-][A-Za-z0-9._-]*\\.ota\\.zip")

public enum FirmwareDownloadError: LocalizedError {
    case http(Int)
    case untrustedRedirect
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .http(let status): return "HTTP \(status)"
        case .untrustedRedirect: return "Untrusted redirect"
        case .invalidResponse(let detail): return detail
        }
    }
}

/// Lists and downloads official production firmware from GitHub Releases.
/// Port of Connect's `FirmwareRepository`, with the same validation rules.
public final class FirmwareRepository: @unchecked Sendable {
    static let apiURL = URL(string: "https://api.github.com/repos/ziloai/OpenZilo-Hardware/releases?per_page=30")!
    static let maxJSONSize = 2 * 1024 * 1024
    public static let maxFirmwareSize = 614_400

    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
    }

    public func releases() async throws -> [FirmwareRelease] {
        let data = try await fetch(Self.apiURL, limit: Self.maxJSONSize, expectedSize: nil, tag: nil)
        return try Self.parseReleases(String(decoding: data, as: UTF8.self))
    }

    public func download(_ release: FirmwareRelease) async throws -> Data {
        guard (1...Self.maxFirmwareSize).contains(release.size) else { throw FirmwareDownloadError.invalidResponse("Invalid firmware size") }
        let tag = "firmware-\(release.version)"
        guard Self.validVersion(tag) != nil, Self.validateDownloadUrl(release.downloadUrl, tag: tag),
              let url = URL(string: release.downloadUrl) else {
            throw FirmwareDownloadError.invalidResponse("Invalid firmware download URL")
        }
        return try await fetch(url, limit: Self.maxFirmwareSize, expectedSize: release.size, tag: tag)
    }

    private func fetch(_ url: URL, limit: Int, expectedSize: Int?, tag: String?) async throws -> Data {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 30
        request.setValue("OpenZiloConnect-iOS/0.1", forHTTPHeaderField: "User-Agent")
        if tag == nil {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        } else {
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        let policy = RedirectPolicy(tag: tag)
        let (bytes, response) = try await session.bytes(for: request, delegate: policy)
        guard let http = response as? HTTPURLResponse else { throw FirmwareDownloadError.invalidResponse("Unexpected response") }
        if policy.rejected { throw FirmwareDownloadError.untrustedRedirect }
        guard http.statusCode == 200 else { throw FirmwareDownloadError.http(http.statusCode) }
        let declared = http.expectedContentLength
        if expectedSize != nil, declared >= 0, declared > Int64(limit) || declared != Int64(expectedSize!) {
            throw FirmwareDownloadError.invalidResponse("Unexpected response size")
        }
        var data = Data()
        data.reserveCapacity(min(expectedSize ?? 64 * 1024, limit))
        for try await byte in bytes {
            data.append(byte)
            if data.count > limit { throw FirmwareDownloadError.invalidResponse("Response exceeds size limit") }
            if let expectedSize, data.count > expectedSize {
                throw FirmwareDownloadError.invalidResponse("Firmware exceeds declared asset size")
            }
        }
        if let expectedSize, data.count != expectedSize { throw FirmwareDownloadError.invalidResponse("Truncated response") }
        try Task.checkCancellation()
        return data
    }

    /// Only firmware downloads may redirect, and only to the official asset URL or GitHub's
    /// signed CDN hosts. The API request must never leave the fixed official endpoint.
    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let tag: String?
        private let lock = NSLock()
        private var redirects = 0
        private var wasRejected = false

        init(tag: String?) { self.tag = tag }

        var rejected: Bool { lock.withLock { wasRejected } }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            let allowed: Bool = lock.withLock {
                guard let tag, redirects < 5, let url = request.url, FirmwareRepository.validRedirect(url, tag: tag) else {
                    wasRejected = true
                    return false
                }
                redirects += 1
                return true
            }
            completionHandler(allowed ? request : nil)
        }
    }

    // MARK: Validation (internal for tests)

    static func parseReleases(_ json: String) throws -> [FirmwareRelease] {
        guard json.utf8.count <= maxJSONSize else { throw FirmwareDownloadError.invalidResponse("Release JSON too large") }
        guard let array = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any] else {
            throw FirmwareDownloadError.invalidResponse("Release JSON must be an array")
        }
        var releases: [FirmwareRelease] = []
        for element in array {
            guard let item = element as? [String: Any],
                  isFalse(item["draft"]), isFalse(item["prerelease"]),
                  let tag = item["tag_name"] as? String,
                  let version = validVersion(tag),
                  let assets = item["assets"] as? [Any] else { continue }
            let otaAssets = assets.compactMap { $0 as? [String: Any] }
                .filter { ($0["name"] as? String)?.hasSuffix(".ota.zip") == true }
            guard otaAssets.count == 1, let asset = otaAssets.first,
                  let size = integer(asset["size"]), (1...Int64(maxFirmwareSize)).contains(size),
                  let downloadUrl = asset["browser_download_url"] as? String,
                  validateDownloadUrl(downloadUrl, tag: tag),
                  let id = integer(item["id"]), id > 0,
                  let publishedAt = item["published_at"] as? String else { continue }
            releases.append(FirmwareRelease(
                id: id, version: version, publishedAt: publishedAt,
                notes: item["body"] as? String ?? "", downloadUrl: downloadUrl, size: Int(size)
            ))
        }
        return releases.sorted { left, right in
            let a = versionParts(left.version)
            let b = versionParts(right.version)
            if a != b { return a.lexicographicallyPrecedes(b) == false }
            return left.publishedAt > right.publishedAt
        }
    }

    static func validateDownloadUrl(_ url: String, tag: String) -> Bool {
        guard validVersion(tag) != nil else { return false }
        let prefix = "https://github.com/ziloai/OpenZilo-Hardware/releases/download/\(tag)/"
        guard url.hasPrefix(prefix) else { return false }
        return url.dropFirst(prefix.count).wholeMatch(of: otaFilePattern) != nil
    }

    static func validRedirect(_ url: URL, tag: String) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https", let host = components.host,
              components.user == nil, components.password == nil,
              components.port == nil, components.fragment == nil else { return false }
        switch host {
        case "github.com": return validateDownloadUrl(url.absoluteString, tag: tag)
        // GitHub's short-lived signed CDN URLs necessarily contain query parameters.
        case "release-assets.githubusercontent.com", "objects.githubusercontent.com": return true
        default: return false
        }
    }

    static func validVersion(_ tag: String) -> String? {
        guard tag.count <= "firmware-".count + 63,
              let match = tag.wholeMatch(of: tagPattern),
              let version = match.output[1].substring.map(String.init) else { return nil }
        let numbers = version.dropFirst().components(separatedBy: "-prod-")[0].split(separator: ".")
        guard numbers.count == 4, numbers.allSatisfy({ Int64($0) != nil }) else { return nil }
        return version
    }

    private static func versionParts(_ version: String) -> [Int64] {
        version.dropFirst().components(separatedBy: "-prod-")[0].split(separator: ".").map { Int64($0) ?? 0 }
    }

    private static func isFalse(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return !number.boolValue
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number as CFNumber) else { return nil }
        return number.int64Value
    }
}
