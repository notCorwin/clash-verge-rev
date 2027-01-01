import Foundation

public struct UpdateInfo: Equatable, Sendable {
    public let version: String
    public let name: String
    public let notes: String
    public let htmlURL: URL
    public let publishedAt: Date?
    public let downloadURL: URL?

    public init(
        version: String,
        name: String,
        notes: String,
        htmlURL: URL,
        publishedAt: Date? = nil,
        downloadURL: URL? = nil
    ) {
        self.version = version
        self.name = name
        self.notes = notes
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.downloadURL = downloadURL
    }
}

/// Checks GitHub Releases for a newer version of Clash Verge.
public final class UpdateService: @unchecked Sendable {
    public static let shared = UpdateService()

    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/clash-verge-rev/clash-verge-rev/releases/latest")!

    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 30
            configuration.waitsForConnectivity = false
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            self.session = URLSession(configuration: configuration)
        }
    }

    public func checkForUpdate(currentVersion: String) async throws -> UpdateInfo? {
        var request = URLRequest(url: Self.latestReleaseURL, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("ClashVerge/\(ClashDefaults.appVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AppError("Update check failed: \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw AppError("Update check failed: invalid server response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let preview = Self.sanitizeErrorBody(data) ?? ""
            let retryAfter = Self.retryAfterInterval(from: http)
            let remaining = Self.headerValue("X-RateLimit-Remaining", in: http)
            let loweredBody = preview.lowercased()
            let isRateLimited = http.statusCode == 429
                || (http.statusCode == 403 && (retryAfter != nil
                    || remaining?.trimmingCharacters(in: .whitespaces) == "0"
                    || loweredBody.contains("rate limit")
                    || loweredBody.contains("rate-limit")
                    || loweredBody.contains("abuse detection")))
            if isRateLimited {
                var message = "Update check failed: GitHub API rate limit exceeded (HTTP \(http.statusCode))."
                if let retryAfter {
                    message += " Retry after \(Int(ceil(retryAfter))) seconds."
                }
                throw AppError(message)
            }
            let suffix = preview.isEmpty ? "" : ": \(preview)"
            throw AppError("Update check failed with HTTP \(http.statusCode)\(suffix)")
        }

        guard let info = try Self.parseRelease(data) else { return nil }
        return Self.isVersion(info.version, newerThan: currentVersion) ? info : nil
    }

    // MARK: Error and rate-limit helpers

    static func sanitizeErrorBody(_ data: Data, limit: Int = 200) -> String? {
        guard !data.isEmpty, limit > 0 else { return nil }
        // Bound the amount of untrusted data decoded before truncation.
        let bound = max(limit * 8, 1024)
        let text = String(decoding: data.prefix(bound), as: UTF8.self)
        var cleaned = ""
        cleaned.reserveCapacity(min(text.count, limit))
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.value < 0x20 || scalar.value == 0x7F {
                if !cleaned.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                cleaned.unicodeScalars.append(" ")
                pendingSpace = false
            }
            cleaned.unicodeScalars.append(scalar)
            if cleaned.count >= limit { break }
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }

    private static func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        if let direct = response.value(forHTTPHeaderField: name) { return direct }
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, key.caseInsensitiveCompare(name) == .orderedSame {
                return (value as? String) ?? String(describing: value)
            }
        }
        return nil
    }

    static func retryAfterInterval(from response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        parseRetryAfter(headerValue("Retry-After", in: response), now: now)
    }

    static func parseRetryAfter(_ raw: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let seconds = Int(raw) {
            return TimeInterval(max(0, seconds))
        }
        if let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }

    // MARK: Release parsing

    /// Parses a GitHub release payload. Returns `nil` for draft or prerelease entries.
    public static func parseRelease(_ data: Data) throws -> UpdateInfo? {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw AppError("Invalid release response: \(error.localizedDescription)")
        }
        guard let dictionary = object as? [String: Any] else {
            throw AppError("Invalid release response: expected a JSON object.")
        }
        if (dictionary["draft"] as? Bool) == true || (dictionary["prerelease"] as? Bool) == true {
            return nil
        }
        guard var tag = dictionary["tag_name"] as? String else {
            throw AppError("Release metadata is missing tag_name.")
        }
        tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        if tag.hasPrefix("v") || tag.hasPrefix("V") {
            tag.removeFirst()
        }
        guard !tag.isEmpty else {
            throw AppError("Release tag is empty.")
        }

        let rawName = (dictionary["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = rawName.isEmpty ? tag : rawName
        let notes = dictionary["body"] as? String ?? ""

        guard let htmlString = dictionary["html_url"] as? String,
              !htmlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AppError("Release metadata is missing html_url.")
        }
        guard let htmlURL = safeHTTPURL(htmlString) else {
            throw AppError("Release metadata has invalid html_url.")
        }

        let publishedAt = parseDate(dictionary["published_at"] as? String)
            ?? parseDate(dictionary["created_at"] as? String)

        var downloadURL: URL?
        if let assets = dictionary["assets"] as? [[String: Any]] {
            let filters: [(String) -> Bool] = [
                { name in name.lowercased().hasSuffix(".dmg") && (name.lowercased().contains("arm64") || name.lowercased().contains("aarch64")) },
                { name in name.lowercased().hasSuffix(".dmg") },
                { name in name.lowercased().hasSuffix(".zip") && (name.lowercased().contains("arm64") || name.lowercased().contains("aarch64")) },
                { name in name.lowercased().hasSuffix(".zip") },
            ]
            outer: for matches in filters {
                for asset in assets {
                    let assetName = asset["name"] as? String ?? ""
                    guard matches(assetName),
                          let urlString = asset["browser_download_url"] as? String,
                          let url = safeHTTPURL(urlString)
                    else {
                        continue
                    }
                    downloadURL = url
                    break outer
                }
            }
        }

        return UpdateInfo(
            version: tag,
            name: name,
            notes: notes,
            htmlURL: htmlURL,
            publishedAt: publishedAt,
            downloadURL: downloadURL
        )
    }

    static func parseDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) { return date }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: value)
    }

    private static func safeHTTPURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }

    // MARK: Version comparison

    /// Returns true when `candidate` is a newer semantic version than `current`.
    /// Supports numeric components, optional `v` prefix, prerelease suffixes like `-alpha.1`, and ignores build metadata.
    public static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        compareVersions(candidate, current) == .orderedDescending
    }

    public static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = parseVersion(lhs)
        let b = parseVersion(rhs)
        let componentCount = max(a.core.count, b.core.count)
        for index in 0..<componentCount {
            let x = index < a.core.count ? a.core[index] : 0
            let y = index < b.core.count ? b.core[index] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }

        if a.prerelease.isEmpty && b.prerelease.isEmpty { return .orderedSame }
        if a.prerelease.isEmpty { return .orderedDescending }
        if b.prerelease.isEmpty { return .orderedAscending }

        let identifierCount = max(a.prerelease.count, b.prerelease.count)
        for index in 0..<identifierCount {
            if index >= a.prerelease.count { return .orderedAscending }
            if index >= b.prerelease.count { return .orderedDescending }
            let x = a.prerelease[index]
            let y = b.prerelease[index]
            switch (Int(x), Int(y)) {
            case let (xn?, yn?):
                if xn != yn { return xn < yn ? .orderedAscending : .orderedDescending }
            case (_?, nil):
                return .orderedAscending
            case (nil, _?):
                return .orderedDescending
            case (nil, nil):
                if x != y { return x < y ? .orderedAscending : .orderedDescending }
            }
        }
        return .orderedSame
    }

    private struct VersionParts {
        let core: [Int]
        let prerelease: [String]
    }

    private static func parseVersion(_ raw: String) -> VersionParts {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        if let plus = text.firstIndex(of: "+") {
            text = String(text[..<plus])
        }
        // The native rewrite appends `-native` to the upstream version it is based on; treat it
        // as a build label rather than a prerelease so upstream 2.6.1 is not "newer" than 2.6.1-native.
        if text.lowercased().hasSuffix("-native") {
            text = String(text.dropLast("-native".count))
        }
        var coreText = text
        var prereleaseText: String?
        if let dash = text.firstIndex(of: "-") {
            coreText = String(text[..<dash])
            prereleaseText = String(text[text.index(after: dash)...])
        }
        let core = coreText.split(separator: ".").map { component -> Int in
            let digits = component.prefix { $0.isNumber }
            return Int(digits) ?? 0
        }
        let prerelease = prereleaseText?
            .split(separator: ".")
            .map(String.init)
            .filter { !$0.isEmpty } ?? []
        return VersionParts(core: core, prerelease: prerelease)
    }
}
