import Foundation

public struct DiagnosticsSnapshot: Sendable {
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

/// Builds and exports a redacted diagnostics report for troubleshooting.
public final class DiagnosticsService: @unchecked Sendable {
    public static let shared = DiagnosticsService()

    private let paths: AppPaths
    private let desktopDirectory: URL?

    private static let maxLogTailBytes = 512 * 1024
    private static let maxDirectoryEntries = 2000
    private static let maxDirectoryDepth = 3
    private static let maxListedTopLevelItems = 200
    private static let maxListedProfileItems = 200

    /// - Parameters:
    ///   - paths: Data directory to inspect.
    ///   - desktopDirectory: Override for the export destination (defaults to `~/Desktop`).
    public init(paths: AppPaths = .standard, desktopDirectory: URL? = nil) {
        self.paths = paths
        self.desktopDirectory = desktopDirectory
    }

    public func snapshot(
        coreVersion: String?,
        corePath: String?,
        coreState: String,
        profileCount: Int,
        runningMode: String
    ) -> DiagnosticsSnapshot {
        DiagnosticsSnapshot(
            text: makeReport(
                coreVersion: coreVersion,
                corePath: corePath,
                coreState: coreState,
                profileCount: profileCount,
                runningMode: runningMode
            )
        )
    }

    /// Async variant that builds the report off the calling thread. `snapshot`/`makeReport`
    /// remain synchronous for compatibility; prefer this from UI callers.
    public func makeReportAsync(
        coreVersion: String?,
        corePath: String?,
        coreState: String,
        profileCount: Int,
        runningMode: String
    ) async -> String {
        let paths = self.paths
        return await Task.detached(priority: .utility) {
            DiagnosticsService(paths: paths, desktopDirectory: nil).makeReport(
                coreVersion: coreVersion,
                corePath: corePath,
                coreState: coreState,
                profileCount: profileCount,
                runningMode: runningMode
            )
        }.value
    }

    public func snapshotAsync(
        coreVersion: String?,
        corePath: String?,
        coreState: String,
        profileCount: Int,
        runningMode: String
    ) async -> DiagnosticsSnapshot {
        let text = await makeReportAsync(
            coreVersion: coreVersion,
            corePath: corePath,
            coreState: coreState,
            profileCount: profileCount,
            runningMode: runningMode
        )
        return DiagnosticsSnapshot(text: text)
    }

    public func makeReport(
        coreVersion: String?,
        corePath: String?,
        coreState: String,
        profileCount: Int,
        runningMode: String
    ) -> String {
        let system = NetworkInfoService.systemInformation()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        var lines: [String] = []
        lines.append("Clash Verge Diagnostics Report")
        lines.append("==============================")
        lines.append("Generated: \(formatter.string(from: Date()))")
        lines.append("App Version: \(system.appVersion)")
        lines.append("Operating System: \(system.osVersion) (\(system.architecture))")
        lines.append("Hostname: \(system.hostname)")
        lines.append("")
        lines.append("Core Version: \(nonEmpty(coreVersion) ?? "unknown")")
        lines.append("Core Path: \(nonEmpty(corePath) ?? "not found")")
        lines.append("Core State: \(coreState)")
        lines.append("Running Mode: \(runningMode)")
        lines.append("Data Directory: \(paths.home.path)")
        lines.append("Profile Count: \(profileCount)")
        lines.append("")
        lines.append("Data Files:")
        lines.append(contentsOf: dataFileLines())
        lines.append("")
        lines.append("Recent App Log (last 80 lines):")
        lines.append(contentsOf: logTail(maxLines: 80))
        lines.append("")
        lines.append("Recent Core Log (last 80 lines):")
        lines.append(contentsOf: coreLogTail(maxLines: 80))
        return Self.redact(lines.joined(separator: "\n")) + "\n"
    }

    /// Writes the report to a timestamped text file on the Desktop (falling back to the temp directory).
    public func exportReport(_ report: String) throws -> URL {
        let fileManager = FileManager.default
        let filename = "clash-verge-diagnostics-\(Self.fileTimestamp(Date())).txt"
        // Defense in depth: reports passed directly to export are redacted as well.
        let safeReport = Self.redact(report)
        guard let data = safeReport.data(using: .utf8) else {
            throw AppError("Unable to encode diagnostics report as UTF-8.")
        }

        let desktop = desktopDirectory
            ?? fileManager.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)

        var candidates: [URL] = []
        if desktopDirectory != nil {
            try? fileManager.createDirectory(at: desktop, withIntermediateDirectories: true)
        }
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: desktop.path, isDirectory: &isDirectory), isDirectory.boolValue {
            candidates.append(desktop)
        }
        candidates.append(fileManager.temporaryDirectory)

        var lastError: Error?
        for directory in candidates {
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = Self.uniqueURL(in: directory, filename: filename, fileManager: fileManager)
                // Create with owner-only permissions from the start (no world-readable window).
                guard fileManager.createFile(
                    atPath: url.path,
                    contents: nil,
                    attributes: [.posixPermissions: 0o600]
                ) else {
                    throw AppError("Unable to create diagnostics report at \(url.path).")
                }
                do {
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.write(contentsOf: data)
                    try handle.close()
                    try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    return url
                } catch {
                    try? fileManager.removeItem(at: url)
                    throw error
                }
            } catch {
                lastError = error
            }
        }
        throw AppError("Unable to export diagnostics report: \(lastError?.localizedDescription ?? "unknown error")")
    }

    public func exportReportAsync(_ report: String) async throws -> URL {
        let desktopDirectory = self.desktopDirectory
        let paths = self.paths
        return try await Task.detached(priority: .utility) {
            try DiagnosticsService(paths: paths, desktopDirectory: desktopDirectory).exportReport(report)
        }.value
    }

    // MARK: - Report sections

    private func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func dataFileLines() -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: paths.home, includingPropertiesForKeys: nil, options: []) else {
            return ["  (data directory not readable)"]
        }
        let sorted = items.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        var lines: [String] = []
        for item in sorted.prefix(Self.maxListedTopLevelItems) {
            let name = item.lastPathComponent
            var isDirectory: ObjCBool = false
            let exists = fm.fileExists(atPath: item.path, isDirectory: &isDirectory)
            if exists && isDirectory.boolValue {
                let childCount = Self.boundedItemCount(item, limit: 1000)
                let size = Self.directorySize(item)
                let sizeText = size.truncated ? "\(Self.formatBytes(size.bytes))+" : Self.formatBytes(size.bytes)
                let countText = childCount.truncated ? "\(childCount.count)+" : "\(childCount.count)"
                lines.append("  \(name)/ — \(countText) items, \(sizeText)")
                if name == "profiles" {
                    let children = (try? fm.contentsOfDirectory(
                        at: item,
                        includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles]
                    )) ?? []
                    let sortedChildren = children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                    for child in sortedChildren.prefix(Self.maxListedProfileItems) {
                        let attrs = try? fm.attributesOfItem(atPath: child.path)
                        let childSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                        lines.append("    profiles/\(child.lastPathComponent) — \(Self.formatBytes(childSize))")
                    }
                    if sortedChildren.count > Self.maxListedProfileItems {
                        lines.append("    profiles/ … \(sortedChildren.count - Self.maxListedProfileItems) more items")
                    }
                }
            } else {
                let attrs = try? fm.attributesOfItem(atPath: item.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                lines.append("  \(name) — \(Self.formatBytes(size))")
            }
        }
        if sorted.count > Self.maxListedTopLevelItems {
            lines.append("  … \(sorted.count - Self.maxListedTopLevelItems) more items")
        }
        return lines.isEmpty ? ["  (no data files)"] : lines
    }

    private func logTail(maxLines: Int) -> [String] {
        let fm = FileManager.default
        var candidates: [URL] = [paths.latestLogFile]
        let coreName = paths.coreLogFile.lastPathComponent
        if let logs = try? fm.contentsOfDirectory(
            at: paths.logsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            let others = logs
                .filter {
                    $0.pathExtension.lowercased() == "log"
                        && $0.lastPathComponent != "latest.log"
                        && $0.lastPathComponent != coreName
                }
                .sorted { lhs, rhs in
                    let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    return l > r
                }
            candidates.append(contentsOf: others)
        }

        for url in candidates {
            guard let tail = Self.tailLines(of: url, maxLines: maxLines), !tail.isEmpty else { continue }
            return tail.map { "  \($0)" }
        }
        return ["  (no application log available)"]
    }

    private func coreLogTail(maxLines: Int) -> [String] {
        guard let tail = Self.tailLines(of: paths.coreLogFile, maxLines: maxLines), !tail.isEmpty else {
            return ["  (no core log available)"]
        }
        return tail.map { "  \($0)" }
    }

    /// Reads only a bounded tail of a log file instead of loading the whole file.
    private static func tailLines(of url: URL, maxLines: Int, maxBytes: Int = maxLogTailBytes) -> [String]? {
        guard maxLines > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size: UInt64
        do {
            size = try handle.seekToEnd()
        } catch {
            return nil
        }
        guard size > 0 else { return nil }

        let chunkSize: UInt64 = 16 * 1024
        var data = Data()
        var offset = size
        while offset > 0 && data.count < maxBytes {
            let toRead = min(chunkSize, offset, UInt64(maxBytes - data.count))
            let start = offset - toRead
            do {
                try handle.seek(toOffset: start)
                guard let chunk = try handle.read(upToCount: Int(toRead)), !chunk.isEmpty else { break }
                data = chunk + data
                offset = start
            } catch {
                return nil
            }
            let newlineCount = data.reduce(0) { $1 == 10 ? $0 + 1 : $0 }
            if newlineCount > maxLines { break }
        }

        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if offset > 0 && lines.count > 1 { lines.removeFirst() }
        if lines.last == "" { lines.removeLast() }
        return Array(lines.suffix(maxLines))
    }

    private static func boundedItemCount(_ url: URL, limit: Int) -> (count: Int, truncated: Bool) {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, false)
        }
        var count = 0
        for case let item as URL in enumerator {
            if count >= limit { return (count, true) }
            count += 1
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                enumerator.skipDescendants()
            }
        }
        return (count, false)
    }

    private static func directorySize(_ url: URL) -> (bytes: Int64, truncated: Bool) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey, .isDirectoryKey]
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: []) else {
            return (0, false)
        }
        let baseDepth = url.pathComponents.count
        var total: Int64 = 0
        var visited = 0
        for case let item as URL in enumerator {
            if visited >= maxDirectoryEntries {
                return (total, true)
            }
            visited += 1
            let values = try? item.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true {
                if values?.isDirectory != false { enumerator.skipDescendants() }
                continue
            }
            if values?.isDirectory == true {
                if item.pathComponents.count - baseDepth >= maxDirectoryDepth {
                    enumerator.skipDescendants()
                }
                continue
            }
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return (total, false)
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: bytes)
    }

    private static func fileTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: date)
    }

    private static func uniqueURL(in directory: URL, filename: String, fileManager: FileManager) -> URL {
        var candidate = directory.appendingPathComponent(filename)
        guard fileManager.fileExists(atPath: candidate.path) else { return candidate }
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var index = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base)-\(index).\(ext)")
            index += 1
        }
        return candidate
    }

    // MARK: - Redaction

    /// Matches `sensitive_name: value`, `sensitive_name = value`, URL query parameters and
    /// JSON/quoted assignments. The value is replaced up to the next `&` or end of line.
    private static let sensitiveKeyRegex = try! NSRegularExpression(
        pattern: #"(?i)(?<![A-Za-z0-9_.-])(["']?(?:[A-Za-z0-9_.-]*[_.-])?(?:secret|password|passwd|token|api[_-]?key|apikey|authorization|auth|private[_-]?key|uuid|cookie|credential|session|signature|sig|startup[_-]?script|access[_-]?token|access[_-]?key|webdav[_-]?password|pass|pwd|key|code)(?:[A-Za-z0-9_.-]*)?["']?\s*[:=]\s*)(?:"[^"\r\n]*"|'[^'\r\n]*'|[^&\r\n]+)"#,
        options: []
    )

    private static let credentialURLRegex = try! NSRegularExpression(
        pattern: "://[^/@\\s]+@",
        options: []
    )

    private static let urlRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z][A-Za-z0-9+.-]*://[^\s"'<>]+"#,
        options: []
    )

    private static let jwtRegex = try! NSRegularExpression(
        pattern: #"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b"#,
        options: []
    )

    private static let sensitivePathSegmentRegex = try! NSRegularExpression(
        pattern: #"(?i)(/(?:token|tokens|key|keys|apikey|api-key|api_key|auth|authorize|authorization|code|sig|signature|pass|password|passwd|secret|secrets|credential|credentials|session|access_token|access-token|refresh_token|refresh-token)(?:=|/))([^/?#\s"'&]+)"#,
        options: []
    )

    private static let startupScriptKeyRegex = try! NSRegularExpression(
        pattern: #"(?i)^[ \t]*(?:-[ \t]+)?["']?startup[_-]?script["']?[ \t]*[:=]"#,
        options: []
    )

    private static let sensitivePathKeys: Set<String> = [
        "token", "tokens", "key", "keys", "apikey", "api-key", "api_key",
        "auth", "authorize", "authorization", "code", "sig", "signature",
        "pass", "password", "passwd", "secret", "secrets", "credential",
        "credentials", "session", "access_token", "access-token",
        "refresh_token", "refresh-token", "webdav",
    ]

    /// Removes secret/password/token values from log lines and YAML snippets.
    public static func redact(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var output: [String] = []
        output.reserveCapacity(lines.count)
        var blockIndent: Int?

        for line in lines {
            let leadingWhitespace = String(line.prefix { $0 == " " || $0 == "\t" })
            let leadingCount = leadingWhitespace.count

            if let indent = blockIndent {
                if line.trimmingCharacters(in: .whitespaces).isEmpty {
                    output.append(line)
                    continue
                }
                if leadingCount > indent {
                    output.append(leadingWhitespace + "[REDACTED]")
                    continue
                }
                blockIndent = nil
            }

            output.append(redactLine(line))
            if isStartupScriptBlockStart(line) {
                blockIndent = leadingCount
            }
        }
        return output.joined(separator: "\n")
    }

    private static func isStartupScriptBlockStart(_ line: String) -> Bool {
        let range = NSRange(location: 0, length: (line as NSString).length)
        return startupScriptKeyRegex.firstMatch(in: line, options: [], range: range) != nil
    }

    static func redactLine(_ line: String) -> String {
        var result = line

        result = replaceMatches(sensitiveKeyRegex, in: result, template: "$1[REDACTED]")

        if !result.contains("[REDACTED]") {
            let lower = result.lowercased()
            if lower.contains("secret:") || lower.contains("secret=")
                || lower.contains("token:") || lower.contains("token=")
                || lower.contains("password") || lower.contains("passwd") {
                let leading = result.prefix { $0 == " " || $0 == "\t" }
                result = String(leading) + "[REDACTED]"
            }
        }

        result = replaceMatches(credentialURLRegex, in: result, template: "://[REDACTED]@")
        result = replaceMatches(jwtRegex, in: result, template: "[REDACTED]")
        result = replaceMatches(sensitivePathSegmentRegex, in: result, template: "$1[REDACTED]")
        result = redactURLLongPathSegments(in: result)
        return result
    }

    private static func replaceMatches(_ regex: NSRegularExpression, in text: String, template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func redactURLLongPathSegments(in text: String) -> String {
        let matches = urlRegex.matches(in: text, options: [], range: NSRange(location: 0, length: (text as NSString).length))
        guard !matches.isEmpty else { return text }
        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let url = String(result[range])
            let redacted = redactURLPath(url)
            if redacted != url {
                result.replaceSubrange(range, with: redacted)
            }
        }
        return result
    }

    private static func redactURLPath(_ url: String) -> String {
        guard let schemeRange = url.range(of: "://") else { return url }
        let afterScheme = url[schemeRange.upperBound...]
        guard let pathStart = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }),
              afterScheme[pathStart] == "/"
        else {
            return url
        }
        let pathTail = url[pathStart...]
        let pathEnd = pathTail.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? url.endIndex
        let path = String(url[pathStart..<pathEnd])
        let prefix = String(url[..<pathStart])
        let suffix = String(url[pathEnd...])

        var components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var previousSensitive = false
        if components.count > 1 {
            for index in 1..<components.count {
                let segment = components[index]
                if segment.isEmpty {
                    previousSensitive = false
                    continue
                }
                let lower = segment.lowercased()
                if sensitivePathKeys.contains(lower) {
                    previousSensitive = true
                    continue
                }
                if previousSensitive || isOpaqueTokenSegment(segment) {
                    components[index] = "[REDACTED]"
                }
                previousSensitive = false
            }
        }
        return prefix + components.joined(separator: "/") + suffix
    }

    private static func isOpaqueTokenSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~%+=-")
        guard segment.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        if segment.hasPrefix("eyJ") { return segment.count >= 12 }
        guard segment.count >= 8 else { return false }
        var hasLetter = false
        var hasDigit = false
        var hasUppercase = false
        var hasLowercase = false
        var digitCount = 0
        var uniqueScalars = Set<UInt32>()
        for scalar in segment.unicodeScalars {
            uniqueScalars.insert(scalar.value)
            if CharacterSet.letters.contains(scalar) { hasLetter = true }
            if CharacterSet.decimalDigits.contains(scalar) {
                hasDigit = true
                digitCount += 1
            }
            if CharacterSet.uppercaseLetters.contains(scalar) { hasUppercase = true }
            if CharacterSet.lowercaseLetters.contains(scalar) { hasLowercase = true }
        }
        let hasDot = segment.contains(".")
        let hasSeparator = segment.contains("-") || segment.contains("_")
        // Short opaque tokens are usually plain base64url/hex blobs without dots or
        // word-like separators. Keep ordinary path segments such as report.pdf,
        // generate_204, or internationalization readable.
        if hasDot && segment.count < 20 { return false }
        if hasLetter && hasDigit {
            if hasSeparator && segment.count <= 16 && digitCount < 4 { return false }
            return true
        }
        guard hasLetter, !hasDigit, segment.count >= 16 else { return false }
        if hasDot || hasSeparator { return false }
        if hasUppercase && hasLowercase { return true }
        return uniqueScalars.count >= 12 && uniqueScalars.count * 2 >= segment.count
    }
}
