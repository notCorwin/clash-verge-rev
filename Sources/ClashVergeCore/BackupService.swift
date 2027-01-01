import Foundation
import Darwin

public struct WebDAVConfig: Equatable, Sendable {
    public var url: String
    public var username: String
    public var password: String

    public init(url: String, username: String, password: String) {
        self.url = url
        self.username = username
        self.password = password
    }
}

public struct BackupRecord: Identifiable, Equatable, Sendable {
    public let filename: String
    public let date: Date
    public let size: Int64
    public let isRemote: Bool

    public var id: String { (isRemote ? "remote:" : "local:") + filename }

    public init(filename: String, date: Date, size: Int64, isRemote: Bool) {
        self.filename = filename
        self.date = date
        self.size = size
        self.isRemote = isRemote
    }
}

/// Creates, restores, and synchronises local zip backups of the Clash Verge data directory.
public final class BackupService: @unchecked Sendable {
    public static let shared = BackupService()

    /// The files at the root of the data directory that are included in a backup.
    public static let backupFileNames = ["verge.yaml", "config.yaml", "profiles.yaml", "dns_config.yaml"]
    public static let profilesDirectoryName = "profiles"
    /// Remote directory used by older Clash Verge builds. Kept as a helper for manual migration.
    public static let legacyWebDAVDirectoryName = "clash-verge-rev-backup"
    public static let maxAutomaticBackupCount = 20
    public static let automaticBackupSuffix = "-auto"
    static let maxArchiveEntries = 10_000
    static let maxArchiveUncompressedBytes = 512 * 1024 * 1024
    static let maxArchiveBytes = 512 * 1024 * 1024
    static let maxRestoredFileBytes = 64 * 1024 * 1024
    static let maxWebDAVListBytes = 8 * 1024 * 1024
    static let maxWebDAVResponseBytes = 8 * 1024 * 1024
    static let maxErrorResponseBytes = 64 * 1024
    static let maxWebDAVRedirects = 5
    static let staleTemporaryItemAge: TimeInterval = 3600
    static let staleTemporaryDirectoryPrefixes = [
        "clash-verge-webdav-",
        "clash-verge-backup-stage-",
        "clash-verge-backup-restore-",
        "clash-verge-backup-rollback-",
    ]
    static let redirectStatusCodes: Set<Int> = [301, 302, 303, 307, 308]
    static let requiredRootFiles = ["verge.yaml", "config.yaml", "profiles.yaml"]

    private let paths: AppPaths
    private let session: URLSession
    private let fileManager: FileManager

    public init(paths: AppPaths = .standard, session: URLSession? = nil) {
        self.paths = paths
        self.fileManager = .default
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 330
            configuration.waitsForConnectivity = false
            self.session = URLSession(configuration: configuration)
        }
    }

    // MARK: Local backups

    public func createLocalBackup() throws -> BackupRecord {
        try createLocalBackupInternal(automatic: false)
    }

    /// Creates a backup with the `-auto` suffix and keeps only the newest 20 automatic backups.
    public func createAutomaticBackup() throws -> BackupRecord {
        try createLocalBackupInternal(automatic: true)
    }

    /// Creates an automatic backup only when the configured interval has elapsed since the
    /// newest automatic backup. Intended for AppModel's scheduled/on-change backup hooks.
    @discardableResult
    public func createAutomaticBackupIfDue(interval: TimeInterval, now: Date = Date()) throws -> BackupRecord? {
        guard isAutomaticBackupDue(interval: interval, now: now) else { return nil }
        return try createAutomaticBackup()
    }

    public func isAutomaticBackupDue(interval: TimeInterval, now: Date = Date()) -> Bool {
        guard interval > 0 else { return true }
        guard let latest = listAutomaticBackups().first?.date else { return true }
        return now.timeIntervalSince(latest) >= interval
    }

    public func listAutomaticBackups() -> [BackupRecord] {
        listLocalBackups().filter { Self.isAutomaticBackupFilename($0.filename) }
    }

    public func pruneAutomaticBackups(keeping limit: Int = BackupService.maxAutomaticBackupCount) throws {
        let automatic = listAutomaticBackups()
        let keep = max(0, limit)
        guard automatic.count > keep else { return }
        for record in automatic.dropFirst(keep) {
            try deleteLocalBackup(named: record.filename)
        }
    }

    public func listLocalBackups() -> [BackupRecord] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: paths.backupsDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let records = urls.compactMap { url -> BackupRecord? in
            guard url.pathExtension.lowercased() == "zip" else { return nil }
            guard !Self.isSymbolicLink(at: url), Self.isRegularFile(at: url) else { return nil }
            return Self.makeLocalRecord(url: url, fileManager: fileManager)
        }
        return records.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.filename > rhs.filename
        }
    }

    public func deleteLocalBackup(named: String) throws {
        let url = try localBackupURL(named: named)
        guard fileManager.fileExists(atPath: url.path) else {
            throw AppError("Backup not found: \(named)")
        }
        do {
            try fileManager.removeItem(at: url)
        } catch {
            throw AppError("Failed to delete backup: \(error.localizedDescription)")
        }
    }

    public func restoreLocalBackup(named: String) throws {
        let url = try localBackupURL(named: named)
        guard fileManager.fileExists(atPath: url.path) || Self.isSymbolicLink(at: url) else {
            throw AppError("Backup not found: \(named)")
        }
        try restoreArchive(at: url)
    }

    public func importLocalBackup(from url: URL) throws -> BackupRecord {
        let name = url.lastPathComponent
        guard Self.isSafeBackupFilename(name) else {
            throw AppError("Invalid backup filename: \(name)")
        }
        let source = url.standardizedFileURL
        let managedDirectory = managedDownloadDirectory(containing: source)
        defer {
            if let managedDirectory {
                try? fileManager.removeItem(at: managedDirectory)
            }
        }
        guard fileManager.fileExists(atPath: source.path) else {
            throw AppError("Backup file not found at \(url.path).")
        }
        guard !Self.isSymbolicLink(at: source), Self.isRegularFile(at: source) else {
            throw AppError("Backup file is not a regular file.")
        }
        guard let sourceSize = Self.fileSize(at: source), sourceSize > 0, sourceSize <= Int64(Self.maxArchiveBytes) else {
            throw AppError("Backup file is empty or too large.")
        }
        let destination = paths.backupsDirectory.appendingPathComponent(name).standardizedFileURL
        cleanupStaleTemporaryItems()

        // Validate the archive completely before touching an existing backup with the same name.
        let validated = try prepareRestoreStaging(for: source)
        try? fileManager.removeItem(at: validated.staging)

        if source == destination {
            return Self.makeLocalRecord(url: destination, fileManager: fileManager)
                ?? BackupRecord(filename: name, date: Date(), size: 0, isRemote: false)
        }

        do {
            try fileManager.createDirectory(at: paths.backupsDirectory, withIntermediateDirectories: true)
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.backupsDirectory.path)
            cleanupStaleBackupDirectoryItems()
            let tempURL = paths.backupsDirectory.appendingPathComponent(".import-\(UUID().uuidString).zip")
            defer { try? fileManager.removeItem(at: tempURL) }
            try fileManager.copyItem(at: source, to: tempURL)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            try atomicReplaceItem(at: destination, with: tempURL)
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError("Failed to import backup: \(error.localizedDescription)")
        }
        return Self.makeLocalRecord(url: destination, fileManager: fileManager)
            ?? BackupRecord(filename: name, date: Date(), size: 0, isRemote: false)
    }

    public func exportLocalBackup(named: String, to url: URL) throws {
        let source = try localBackupURL(named: named)
        guard fileManager.fileExists(atPath: source.path), !Self.isSymbolicLink(at: source), Self.isRegularFile(at: source) else {
            throw AppError("Backup not found: \(named)")
        }

        var destination = url
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: destination.path, isDirectory: &isDirectory), isDirectory.boolValue {
            destination = destination.appendingPathComponent(named)
        }
        guard destination.standardizedFileURL != source.standardizedFileURL else { return }

        do {
            let directory = destination.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let tempURL = directory.appendingPathComponent(".export-\(UUID().uuidString).tmp")
            defer { try? fileManager.removeItem(at: tempURL) }
            try fileManager.copyItem(at: source, to: tempURL)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            try atomicReplaceItem(at: destination, with: tempURL)
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError("Failed to export backup: \(error.localizedDescription)")
        }
    }

    // MARK: WebDAV

    public func listWebDAV(config: WebDAVConfig) async throws -> [BackupRecord] {
        guard let url = Self.webDAVURL(base: config.url) else {
            throw AppError("Invalid or insecure WebDAV URL.")
        }
        guard let origin = WebDAVOrigin(url: url) else {
            throw AppError("Invalid or insecure WebDAV URL.")
        }
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:getlastmodified/><d:getcontentlength/><d:resourcetype/></d:prop></d:propfind>
        """
        var didCreateDirectory = false
        while true {
            let request = makeRequest(
                url: url,
                method: "PROPFIND",
                config: config,
                timeout: 30,
                body: body.data(using: .utf8),
                headers: ["Depth": "1", "Content-Type": "application/xml; charset=utf-8"]
            )
            let (fileURL, http) = try await downloadResponse(
                request: request,
                origin: origin,
                maxBytes: Int64(Self.maxWebDAVListBytes),
                operation: "list"
            )
            defer { try? fileManager.removeItem(at: fileURL) }
            if (http.statusCode == 404 || http.statusCode == 409), !didCreateDirectory {
                try await ensureWebDAVDirectory(config: config, origin: origin)
                didCreateDirectory = true
                continue
            }
            guard http.statusCode == 200 || http.statusCode == 207 else {
                let data = Self.readPrefix(of: fileURL, maxBytes: Self.maxErrorResponseBytes) ?? Data()
                throw httpFailure("list", status: http.statusCode, data: data)
            }
            let data: Data
            do {
                data = try Data(contentsOf: fileURL)
            } catch {
                throw AppError("WebDAV list failed: unable to read response.")
            }
            guard data.count <= Self.maxWebDAVListBytes else {
                throw AppError("WebDAV list failed: response was too large.")
            }
            let records = try Self.parseWebDAVListThrowing(xml: data)
            return records.sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.filename > rhs.filename
            }
        }
    }

    public func uploadWebDAV(config: WebDAVConfig) async throws -> BackupRecord {
        guard Self.normalizedWebDAVBase(config.url) != nil else {
            throw AppError("Invalid or insecure WebDAV URL.")
        }
        let record = try createLocalBackup()
        guard let url = Self.webDAVURL(base: config.url, filename: record.filename),
              let origin = WebDAVOrigin(url: url) else {
            throw AppError("Invalid or insecure WebDAV URL.")
        }
        let localURL = paths.backupsDirectory.appendingPathComponent(record.filename)
        guard !Self.isSymbolicLink(at: localURL), Self.isRegularFile(at: localURL),
              let fileSize = Self.fileSize(at: localURL), fileSize > 0 else {
            throw AppError("Failed to read local backup.")
        }
        guard fileSize <= Int64(Self.maxArchiveBytes) else {
            throw AppError("Local backup archive is too large to upload.")
        }

        var (data, http) = try await uploadFileWithRedirects(
            fileURL: localURL,
            initialURL: url,
            origin: origin,
            config: config,
            fileSize: fileSize,
            operation: "upload"
        )
        if http.statusCode == 404 || http.statusCode == 409 {
            try await ensureWebDAVDirectory(config: config, origin: origin)
            (data, http) = try await uploadFileWithRedirects(
                fileURL: localURL,
                initialURL: url,
                origin: origin,
                config: config,
                fileSize: fileSize,
                operation: "upload"
            )
        }
        guard [200, 201, 204].contains(http.statusCode) else {
            throw httpFailure("upload", status: http.statusCode, data: data)
        }
        return BackupRecord(filename: record.filename, date: record.date, size: fileSize, isRemote: true)
    }

    public func downloadWebDAV(config: WebDAVConfig, named: String) async throws -> URL {
        guard Self.isSafeBackupFilename(named) else {
            throw AppError("Invalid backup filename: \(named)")
        }
        guard let url = Self.webDAVURL(base: config.url, filename: named) else {
            throw AppError("Invalid or insecure WebDAV URL.")
        }
        guard let origin = WebDAVOrigin(url: url) else {
            throw AppError("Invalid or insecure WebDAV URL.")
        }
        cleanupStaleTemporaryItems()

        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("clash-verge-webdav-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw AppError("Failed to prepare download directory: \(error.localizedDescription)")
        }
        var keepDirectory = false
        defer {
            if !keepDirectory {
                try? fileManager.removeItem(at: directory)
            }
        }

        let request = makeRequest(url: url, method: "GET", config: config, timeout: 300)
        let (tempURL, http) = try await downloadResponse(
            request: request,
            origin: origin,
            maxBytes: Int64(Self.maxArchiveBytes),
            operation: "download"
        )
        defer { try? fileManager.removeItem(at: tempURL) }
        guard http.statusCode == 200 else {
            let data = Self.readPrefix(of: tempURL, maxBytes: Self.maxErrorResponseBytes) ?? Data()
            throw httpFailure("download", status: http.statusCode, data: data)
        }
        let fileSize = Self.fileSize(at: tempURL) ?? 0
        guard fileSize > 0 else {
            throw AppError("WebDAV download failed: empty response.")
        }
        guard fileSize <= Int64(Self.maxArchiveBytes) else {
            throw AppError("WebDAV download failed: response exceeded the size limit.")
        }

        let destination = directory.appendingPathComponent(named)
        do {
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            do {
                try fileManager.moveItem(at: tempURL, to: destination)
            } catch {
                try fileManager.copyItem(at: tempURL, to: destination)
                try? fileManager.removeItem(at: tempURL)
            }
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            throw AppError("Failed to save downloaded backup: \(error.localizedDescription)")
        }
        keepDirectory = true
        return destination
    }

    public func deleteWebDAV(config: WebDAVConfig, named: String) async throws {
        guard Self.isSafeBackupFilename(named) else {
            throw AppError("Invalid backup filename: \(named)")
        }
        guard let url = Self.webDAVURL(base: config.url, filename: named) else {
            throw AppError("Invalid or insecure WebDAV URL.")
        }
        guard let origin = WebDAVOrigin(url: url) else {
            throw AppError("Invalid or insecure WebDAV URL.")
        }
        let (data, http) = try await performDataRequest(
            makeRequest: { requestURL in
                self.makeRequest(url: requestURL, method: "DELETE", config: config, timeout: 30)
            },
            initialURL: url,
            origin: origin,
            operation: "delete"
        )
        guard http.statusCode == 200 || http.statusCode == 204 else {
            throw httpFailure("delete", status: http.statusCode, data: data)
        }
    }

    // MARK: WebDAV helpers

    private func makeRequest(
        url: URL,
        method: String,
        config: WebDAVConfig,
        timeout: TimeInterval,
        body: Data? = nil,
        headers: [String: String] = [:]
    ) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("ClashVerge/\(ClashDefaults.appVersion) (macOS WebDAV-Client)", forHTTPHeaderField: "User-Agent")
        if !config.username.isEmpty || !config.password.isEmpty {
            let token = Data("\(config.username):\(config.password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func httpFailure(_ operation: String, status: Int, data: Data) -> AppError {
        let body = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if body.isEmpty {
            return AppError("WebDAV \(operation) failed with HTTP \(status).")
        }
        return AppError("WebDAV \(operation) failed with HTTP \(status): \(String(body.prefix(200)))")
    }

    private func ensureWebDAVDirectory(config: WebDAVConfig, origin: WebDAVOrigin) async throws {
        guard let baseURL = Self.webDAVURL(base: config.url) else {
            throw AppError("Invalid or insecure WebDAV URL.")
        }
        let (data, http) = try await performDataRequest(
            makeRequest: { requestURL in
                self.makeRequest(url: requestURL, method: "MKCOL", config: config, timeout: 30)
            },
            initialURL: baseURL,
            origin: origin,
            operation: "create directory"
        )
        switch http.statusCode {
        case 200, 201, 204, 405:
            return
        case 409:
            throw AppError("WebDAV create directory failed with HTTP 409: parent collection does not exist.")
        default:
            throw httpFailure("create directory", status: http.statusCode, data: data)
        }
    }

    private func uploadFileWithRedirects(
        fileURL: URL,
        initialURL: URL,
        origin: WebDAVOrigin,
        config: WebDAVConfig,
        fileSize: Int64,
        operation: String
    ) async throws -> (Data, HTTPURLResponse) {
        func makeUploadRequest(url: URL) -> URLRequest {
            var request = makeRequest(
                url: url,
                method: "PUT",
                config: config,
                timeout: 300,
                headers: [
                    "Content-Type": "application/zip",
                    "Content-Length": String(fileSize),
                ]
            )
            request.httpBody = nil
            return request
        }

        var current = makeUploadRequest(url: initialURL)
        var redirects = 0
        while true {
            let delegate = WebDAVLimitedDataDelegate(maxBytes: Self.maxWebDAVResponseBytes)
            let result: (Data, URLResponse)
            do {
                result = try await session.upload(for: current, fromFile: fileURL, delegate: delegate)
            } catch {
                if delegate.exceeded {
                    throw AppError("WebDAV \(operation) failed: response exceeded the size limit.")
                }
                throw AppError("WebDAV \(operation) failed: \(error.localizedDescription)")
            }
            let data = result.0
            guard let http = result.1 as? HTTPURLResponse else {
                throw AppError("WebDAV \(operation) failed: invalid server response.")
            }
            if Self.isRedirectStatus(http.statusCode) {
                guard let location = http.value(forHTTPHeaderField: "Location"),
                      !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AppError("WebDAV \(operation) failed: redirect response is missing a Location header.")
                }
                guard redirects < Self.maxWebDAVRedirects else {
                    throw AppError("WebDAV \(operation) failed: too many redirects.")
                }
                let fromURL = current.url ?? initialURL
                let nextURL = try Self.resolveValidatedRedirect(from: fromURL, location: location, origin: origin)
                redirects += 1
                current = makeUploadRequest(url: nextURL)
                continue
            }
            if delegate.exceeded || data.count > Self.maxWebDAVResponseBytes {
                throw AppError("WebDAV \(operation) failed: response exceeded the size limit.")
            }
            if let declared = Self.declaredContentLength(of: http),
               declared > Int64(Self.maxWebDAVResponseBytes) {
                throw AppError("WebDAV \(operation) failed: response exceeded the size limit.")
            }
            return (data, http)
        }
    }

    private func performDataRequest(
        makeRequest: (URL) -> URLRequest,
        initialURL: URL,
        origin: WebDAVOrigin,
        operation: String
    ) async throws -> (Data, HTTPURLResponse) {
        var current = makeRequest(initialURL)
        var redirects = 0
        while true {
            let delegate = WebDAVLimitedDataDelegate(maxBytes: Self.maxWebDAVResponseBytes)
            let result: (Data, URLResponse)
            do {
                result = try await session.data(for: current, delegate: delegate)
            } catch {
                if delegate.exceeded {
                    throw AppError("WebDAV \(operation) failed: response exceeded the size limit.")
                }
                throw AppError("WebDAV \(operation) failed: \(error.localizedDescription)")
            }
            let data = result.0
            guard let http = result.1 as? HTTPURLResponse else {
                throw AppError("WebDAV \(operation) failed: invalid server response.")
            }
            if Self.isRedirectStatus(http.statusCode) {
                guard let location = http.value(forHTTPHeaderField: "Location"),
                      !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AppError("WebDAV \(operation) failed: redirect response is missing a Location header.")
                }
                guard redirects < Self.maxWebDAVRedirects else {
                    throw AppError("WebDAV \(operation) failed: too many redirects.")
                }
                let fromURL = current.url ?? initialURL
                let nextURL = try Self.resolveValidatedRedirect(from: fromURL, location: location, origin: origin)
                redirects += 1
                current = makeRequest(nextURL)
                continue
            }
            if delegate.exceeded || data.count > Self.maxWebDAVResponseBytes {
                throw AppError("WebDAV \(operation) failed: response exceeded the size limit.")
            }
            if let declared = Self.declaredContentLength(of: http),
               declared > Int64(Self.maxWebDAVResponseBytes) {
                throw AppError("WebDAV \(operation) failed: response exceeded the size limit.")
            }
            return (data, http)
        }
    }

    private func downloadResponse(
        request: URLRequest,
        origin: WebDAVOrigin,
        maxBytes: Int64,
        operation: String
    ) async throws -> (fileURL: URL, response: HTTPURLResponse) {
        guard let initialURL = request.url else {
            throw AppError("WebDAV \(operation) failed: invalid request URL.")
        }
        var current = request
        var redirects = 0
        while true {
            let delegate = WebDAVDownloadDelegate(maxBytes: maxBytes)
            let result: (URL, URLResponse)
            do {
                result = try await session.download(for: current, delegate: delegate)
            } catch {
                if delegate.exceeded {
                    throw AppError("WebDAV \(operation) failed: response exceeded the size limit.")
                }
                throw AppError("WebDAV \(operation) failed: \(error.localizedDescription)")
            }
            let tempURL = result.0
            guard let http = result.1 as? HTTPURLResponse else {
                try? fileManager.removeItem(at: tempURL)
                throw AppError("WebDAV \(operation) failed: invalid server response.")
            }
            let actualSize = Self.fileSize(at: tempURL) ?? 0
            if delegate.exceeded || actualSize > maxBytes {
                try? fileManager.removeItem(at: tempURL)
                throw AppError("WebDAV \(operation) failed: response exceeded the size limit.")
            }
            if Self.isRedirectStatus(http.statusCode) {
                let location = http.value(forHTTPHeaderField: "Location")
                try? fileManager.removeItem(at: tempURL)
                guard let location, !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AppError("WebDAV \(operation) failed: redirect response is missing a Location header.")
                }
                guard redirects < Self.maxWebDAVRedirects else {
                    throw AppError("WebDAV \(operation) failed: too many redirects.")
                }
                let fromURL = current.url ?? initialURL
                let nextURL = try Self.resolveValidatedRedirect(from: fromURL, location: location, origin: origin)
                redirects += 1
                current.url = nextURL
                continue
            }
            if let declared = Self.declaredContentLength(of: http) {
                if declared > maxBytes {
                    try? fileManager.removeItem(at: tempURL)
                    throw AppError("WebDAV \(operation) failed: response exceeded the size limit.")
                }
                let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                if encoding.isEmpty || encoding == "identity", actualSize != declared {
                    try? fileManager.removeItem(at: tempURL)
                    throw AppError("WebDAV \(operation) failed: response size did not match Content-Length.")
                }
            }
            return (tempURL, http)
        }
    }

    private static func declaredContentLength(of response: HTTPURLResponse) -> Int64? {
        guard let raw = response.value(forHTTPHeaderField: "Content-Length")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let value = Int64(raw),
              value >= 0 else { return nil }
        return value
    }

    private static func isRedirectStatus(_ status: Int) -> Bool {
        redirectStatusCodes.contains(status)
    }

    private static func resolveValidatedRedirect(from currentURL: URL, location: String, origin: WebDAVOrigin) throws -> URL {
        let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let resolved = URL(string: trimmed, relativeTo: currentURL)?.absoluteURL,
              let components = URLComponents(url: resolved, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              let targetOrigin = WebDAVOrigin(scheme: scheme, host: host, port: components.port ?? (scheme == "https" ? 443 : 80)),
              targetOrigin == origin
        else {
            throw AppError("WebDAV redirect to a different or insecure origin is not allowed.")
        }
        if origin.scheme == "https" && scheme != "https" {
            throw AppError("WebDAV redirect attempted to downgrade HTTPS.")
        }
        if scheme == "http" && !isLoopbackHost(host) {
            throw AppError("WebDAV redirect to a non-loopback HTTP origin is not allowed.")
        }
        return resolved
    }

    /// Normalises a WebDAV base URL so it always has a scheme, host, and trailing slash.
    public static func normalizedWebDAVBase(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil
        else {
            return nil
        }
        // Basic auth over cleartext is only acceptable on the local machine.
        if scheme == "http" && !isLoopbackHost(host) { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/"
        return components.string
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if lower == "localhost" || lower == "::1" { return true }
        let parts = lower.split(separator: ".")
        return parts.count == 4 && parts.first == "127" && parts.allSatisfy { Int($0).map { $0 >= 0 && $0 <= 255 } ?? false }
    }

    private static let unreservedCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    /// Builds a URL for the WebDAV directory or a specific file inside it.
    public static func webDAVURL(base: String, filename: String? = nil) -> URL? {
        guard let normalized = normalizedWebDAVBase(base),
              var components = URLComponents(string: normalized) else { return nil }
        guard let filename, !filename.isEmpty else {
            return components.url
        }
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) ?? filename
        let basePath = components.percentEncodedPath.hasSuffix("/") ? components.percentEncodedPath : components.percentEncodedPath + "/"
        components.percentEncodedPath = basePath + encoded
        return components.url
    }

    /// Legacy Clash Verge releases stored backups in `<base>/clash-verge-rev-backup/`.
    /// The app keeps using the base directory by default; callers can point config.url here to migrate.
    public static func legacyWebDAVBase(_ raw: String) -> String? {
        guard let normalized = normalizedWebDAVBase(raw),
              var components = URLComponents(string: normalized) else { return nil }
        let basePath = components.percentEncodedPath.hasSuffix("/") ? components.percentEncodedPath : components.percentEncodedPath + "/"
        components.percentEncodedPath = basePath + legacyWebDAVDirectoryName + "/"
        return components.url?.absoluteString
    }

    public static func isSafeBackupFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        guard !name.contains("/"), !name.contains("\\"), !name.contains("\0") else { return false }
        guard name != ".", name != ".." else { return false }
        guard name.lowercased().hasSuffix(".zip"), name.count > 4 else { return false }
        return true
    }

    public static func isAutomaticBackupFilename(_ name: String) -> Bool {
        guard isSafeBackupFilename(name) else { return false }
        let stem = String(name.dropLast(4))
        if stem.hasSuffix(automaticBackupSuffix) { return true }
        guard let range = stem.range(of: "\(automaticBackupSuffix)-", options: .backwards) else { return false }
        let suffix = stem[range.upperBound...]
        return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
    }

    /// Returns false for archive paths that could escape the extraction directory (zip-slip).
    public static func isSafeArchiveEntry(_ rawPath: String) -> Bool {
        guard !rawPath.isEmpty, !rawPath.contains("\0") else { return false }
        let path = rawPath.replacingOccurrences(of: "\\", with: "/")
        if path.hasPrefix("/") { return false }
        if path.hasPrefix("~") { return false }
        if path.count >= 2 {
            let first = path[path.startIndex]
            let second = path[path.index(after: path.startIndex)]
            if first.isLetter && second == ":" { return false }
        }
        // Reject control characters (including newlines) so entry names cannot confuse
        // the archive listings used for pre-extraction validation.
        if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains("..") { return false }
        return true
    }

    public static func isAllowedProfileFileName(_ name: String) -> Bool {
        guard ConfigStore.isSafeProfileFileName(name), !name.hasPrefix(".") else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "yaml" || ext == "yml" || ext == "js"
    }

    /// Only root configuration files and top-level regular profile files are permitted in an archive.
    public static func isAllowedBackupEntry(_ rawPath: String) -> Bool {
        guard isSafeArchiveEntry(rawPath), !rawPath.contains("\\") else { return false }
        if backupFileNames.contains(rawPath) { return true }
        if rawPath == profilesDirectoryName + "/" { return true }
        let prefix = profilesDirectoryName + "/"
        guard rawPath.hasPrefix(prefix) else { return false }
        let remainder = String(rawPath.dropFirst(prefix.count))
        guard !remainder.isEmpty, !remainder.contains("/"), isAllowedProfileFileName(remainder) else { return false }
        return true
    }

    /// Safe, non-restored metadata files written by older Clash Verge / macOS versions.
    static func isIgnorableBackupMetadataEntry(_ rawPath: String) -> Bool {
        guard isSafeArchiveEntry(rawPath), !rawPath.contains("\\"), !rawPath.hasSuffix("/") else {
            return false
        }
        let prefix = profilesDirectoryName + "/"
        if rawPath.hasPrefix(prefix) {
            let remainder = String(rawPath.dropFirst(prefix.count))
            guard !remainder.isEmpty, !remainder.contains("/") else { return false }
            if remainder == ".DS_Store" || remainder.hasPrefix("._") { return true }
            if remainder.hasPrefix(".") { return false }
            return !isAllowedProfileFileName(remainder)
        }
        if rawPath.contains("/") { return false }
        return rawPath == ".DS_Store" || rawPath.hasPrefix("._")
    }

    static func validateArchiveEntries(_ entries: [String]) throws {
        guard !entries.isEmpty else {
            throw AppError("Backup archive is empty.")
        }
        for entry in entries {
            guard isSafeArchiveEntry(entry) else {
                throw AppError("Backup archive contains an unsafe path: \(entry)")
            }
            guard isAllowedBackupEntry(entry) || isIgnorableBackupMetadataEntry(entry) else {
                throw AppError("Backup archive contains an unexpected entry: \(entry)")
            }
        }
    }

    public static func parseHTTPDate(_ value: String?) -> Date? {
        guard var raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.hasSuffix(" +0000") {
            raw = String(raw.dropLast(6)) + " GMT"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: raw) { return date }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: raw)
    }

    /// Parses a WebDAV PROPFIND multistatus XML document into backup records for `.zip` files.
    /// Kept non-throwing for compatibility; `listWebDAV` uses the throwing variant.
    public static func parseWebDAVList(xml: Data) -> [BackupRecord] {
        (try? parseWebDAVListThrowing(xml: xml)) ?? []
    }

    static func parseWebDAVListThrowing(xml: Data) throws -> [BackupRecord] {
        guard !xml.isEmpty else {
            throw AppError("WebDAV list failed: empty XML response.")
        }
        guard xml.count <= maxWebDAVListBytes else {
            throw AppError("WebDAV list failed: response was too large.")
        }
        let parser = XMLParser(data: xml)
        let delegate = WebDAVListParserDelegate()
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        let parsed = parser.parse()
        guard parsed, !delegate.parseFailed, delegate.rootElementName?.lowercased() == "multistatus" else {
            throw AppError("WebDAV list failed: invalid XML response.")
        }

        var records: [BackupRecord] = []
        for entry in delegate.entries {
            guard let href = entry.href, !href.isEmpty else { continue }
            let path = href.components(separatedBy: "?").first ?? href
            if path.hasSuffix("/") || entry.isCollection { continue }
            let decoded = path.removingPercentEncoding ?? path
            let filename = (decoded as NSString).lastPathComponent
            guard isSafeBackupFilename(filename) else { continue }

            let date = parseHTTPDate(entry.lastModified) ?? Date(timeIntervalSince1970: 0)
            let sizeText = entry.contentLength?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let size = Int64(sizeText) ?? 0
            records.append(BackupRecord(filename: filename, date: date, size: size, isRemote: true))
        }
        return records
    }

    // MARK: Local helpers

    private func localBackupURL(named: String) throws -> URL {
        guard Self.isSafeBackupFilename(named) else {
            throw AppError("Invalid backup filename: \(named)")
        }
        return paths.backupsDirectory.appendingPathComponent(named)
    }

    private func uniqueLocalFilename(automatic: Bool) -> String {
        let stamp = Self.timestampString(Date())
        let base = "macos-backup-\(stamp)\(automatic ? Self.automaticBackupSuffix : "")"
        var candidate = "\(base).zip"
        var index = 2
        while fileManager.fileExists(atPath: paths.backupsDirectory.appendingPathComponent(candidate).path) {
            candidate = "\(base)-\(index).zip"
            index += 1
        }
        return candidate
    }

    private static func timestampString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: date)
    }

    private static func makeLocalRecord(url: URL, fileManager: FileManager) -> BackupRecord? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let date = (attributes[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
        return BackupRecord(filename: url.lastPathComponent, date: date, size: size, isRemote: false)
    }

    private func makeTemporaryDirectory(prefix: String) throws -> URL {
        let url = fileManager.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            throw AppError("Unable to create temporary directory: \(error.localizedDescription)")
        }
        return url
    }

    private func writeRestrictedData(_ data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw AppError("Failed to write \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func readRestrictedFile(at url: URL) throws -> Data {
        guard let size = Self.fileSize(at: url) else {
            throw AppError("Backup archive contains a missing or unreadable file.")
        }
        if size > Int64(Self.maxRestoredFileBytes) {
            throw AppError("Backup archive contains a file that is too large to restore.")
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw AppError("Backup archive contains an unreadable file: \(url.lastPathComponent).")
        }
    }

    private static func readPrefix(of url: URL, maxBytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            return try handle.read(upToCount: maxBytes) ?? Data()
        } catch {
            return nil
        }
    }

    private static func isSymbolicLink(at url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func isRegularFile(at url: URL) -> Bool {
        guard !isSymbolicLink(at: url) else { return false }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeRegular
    }

    private static func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.size] as? NSNumber else { return nil }
        return number.int64Value
    }

    private func atomicReplaceItem(at destination: URL, with source: URL) throws {
        let result = source.path.withCString { sourcePath in
            destination.path.withCString { destinationPath in
                Darwin.rename(sourcePath, destinationPath)
            }
        }
        if result != 0 {
            let code = errno
            throw AppError("Failed to replace file: \(String(cString: strerror(code)))")
        }
    }

    private func managedDownloadDirectory(containing url: URL) -> URL? {
        let tempRoot = fileManager.temporaryDirectory.standardizedFileURL
        let parent = url.standardizedFileURL.deletingLastPathComponent()
        guard parent.deletingLastPathComponent().standardizedFileURL.path == tempRoot.path else { return nil }
        guard parent.lastPathComponent.hasPrefix("clash-verge-webdav-") else { return nil }
        return parent
    }

    /// Removes the temporary directory created by `downloadWebDAV` for a downloaded file.
    public func cleanupDownloadedBackup(at url: URL) {
        if let directory = managedDownloadDirectory(containing: url) {
            try? fileManager.removeItem(at: directory)
        }
    }

    func cleanupStaleTemporaryItems(olderThan maxAge: TimeInterval = BackupService.staleTemporaryItemAge, now: Date = Date()) {
        let fm = fileManager
        guard let urls = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else { return }
        for url in urls {
            let name = url.lastPathComponent
            guard Self.staleTemporaryDirectoryPrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
            var modified: Date?
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey]) {
                if values.isSymbolicLink == true { continue }
                modified = values.contentModificationDate
            }
            if modified == nil, let attributes = try? fm.attributesOfItem(atPath: url.path) {
                modified = attributes[.modificationDate] as? Date
            }
            guard let modified, now.timeIntervalSince(modified) >= maxAge else { continue }
            try? fm.removeItem(at: url)
        }
    }

    func cleanupStaleBackupDirectoryItems(olderThan maxAge: TimeInterval = BackupService.staleTemporaryItemAge, now: Date = Date()) {
        let fm = fileManager
        guard let urls = try? fm.contentsOfDirectory(
            at: paths.backupsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else { return }
        for url in urls {
            let name = url.lastPathComponent
            guard name.hasPrefix(".tmp-") || name.hasPrefix(".import-") || name.hasPrefix(".export-") else { continue }
            var modified: Date?
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]) {
                modified = values.contentModificationDate
            }
            if modified == nil, let attributes = try? fm.attributesOfItem(atPath: url.path) {
                modified = attributes[.modificationDate] as? Date
            }
            guard let modified, now.timeIntervalSince(modified) >= maxAge else { continue }
            try? fm.removeItem(at: url)
        }
    }

    // MARK: Backup creation

    private func createLocalBackupInternal(automatic: Bool) throws -> BackupRecord {
        let fm = fileManager
        guard fm.fileExists(atPath: paths.home.path) else {
            throw AppError("Data directory does not exist at \(paths.home.path).")
        }
        do {
            try fm.createDirectory(at: paths.backupsDirectory, withIntermediateDirectories: true)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.backupsDirectory.path)
        } catch {
            throw AppError("Unable to create backup directory: \(error.localizedDescription)")
        }
        cleanupStaleTemporaryItems()
        cleanupStaleBackupDirectoryItems()

        let staging = try makeTemporaryDirectory(prefix: "clash-verge-backup-stage")
        defer { try? fm.removeItem(at: staging) }

        for name in Self.backupFileNames {
            let source = paths.home.appendingPathComponent(name)
            if Self.isSymbolicLink(at: source) { continue }
            guard Self.isRegularFile(at: source) else { continue }
            guard let size = Self.fileSize(at: source), size <= Int64(Self.maxRestoredFileBytes) else {
                throw AppError("\(name) is too large to include in a backup.")
            }
            let data: Data
            do {
                data = try Data(contentsOf: source)
            } catch {
                throw AppError("Failed to read \(name): \(error.localizedDescription)")
            }
            let destination = staging.appendingPathComponent(name)
            if name == "verge.yaml" {
                guard let text = String(data: data, encoding: .utf8) else {
                    throw AppError("Unable to read verge.yaml as UTF-8.")
                }
                let parsed: YAMLValue
                do {
                    parsed = try YAMLValue.parse(text)
                } catch {
                    throw AppError("Unable to parse verge.yaml: \(error.localizedDescription)")
                }
                guard parsed.isNull || parsed.objectValue != nil else {
                    throw AppError("verge.yaml must be a YAML mapping.")
                }
                var value = parsed
                if var map = value.objectValue {
                    // Keep the live WebDAV endpoint and startup script out of archives;
                    // the password is in the Keychain and startup scripts are host-local.
                    for key in ["webdav_url", "webdav_username", "webdav_password", "startup_script"] {
                        map.removeValue(forKey: key)
                    }
                    value = .object(map)
                }
                try writeRestrictedData(Data(value.serialize().utf8), to: destination)
            } else {
                try Self.validateRootYAMLData(data, name: name)
                try writeRestrictedData(data, to: destination)
            }
        }

        let profilesURL = paths.profilesDirectory
        if !Self.isSymbolicLink(at: profilesURL),
           let values = try? profilesURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
           values.isDirectory == true, values.isSymbolicLink != true {
            let destProfiles = staging.appendingPathComponent(Self.profilesDirectoryName, isDirectory: true)
            do {
                try fm.createDirectory(at: destProfiles, withIntermediateDirectories: false)
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destProfiles.path)
            } catch {
                throw AppError("Failed to stage profiles: \(error.localizedDescription)")
            }
            let items: [URL]
            do {
                items = try fm.contentsOfDirectory(
                    at: profilesURL,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                    options: []
                )
            } catch {
                throw AppError("Failed to read profiles: \(error.localizedDescription)")
            }
            for item in items {
                let name = item.lastPathComponent
                guard Self.isAllowedProfileFileName(name) else { continue }
                if Self.isSymbolicLink(at: item) { continue }
                let resourceValues = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard resourceValues?.isRegularFile == true, resourceValues?.isSymbolicLink != true else { continue }
                guard let size = Self.fileSize(at: item), size <= Int64(Self.maxRestoredFileBytes) else {
                    throw AppError("Profile file \(name) is too large to include in a backup.")
                }
                let data: Data
                do {
                    data = try Data(contentsOf: item)
                } catch {
                    throw AppError("Failed to read profile \(name): \(error.localizedDescription)")
                }
                try Self.validateProfileData(data, name: name)
                try writeRestrictedData(data, to: destProfiles.appendingPathComponent(name))
            }
        }

        let filename = uniqueLocalFilename(automatic: automatic)
        let destination = paths.backupsDirectory.appendingPathComponent(filename)
        let temporaryZip = paths.backupsDirectory.appendingPathComponent(".tmp-\(UUID().uuidString).zip")
        defer { try? fm.removeItem(at: temporaryZip) }

        let result: CommandResult
        do {
            result = try ProcessExecution.run(
                executable: "/usr/bin/ditto",
                arguments: ["-c", "-k", "--norsrc", "--noqtn", staging.path, temporaryZip.path]
            )
        } catch {
            throw AppError("Failed to create backup archive: \(error.localizedDescription)")
        }
        guard result.status == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppError("Failed to create backup archive\(detail.isEmpty ? "" : ": \(detail)")")
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporaryZip.path)

        // Self-check with the exact validator used before restoring; never publish a bad archive.
        do {
            let check = try prepareRestoreStaging(for: temporaryZip)
            try? fm.removeItem(at: check.staging)
        } catch {
            throw AppError("Backup validation failed: \(error.localizedDescription)")
        }

        do {
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: temporaryZip, to: destination)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            throw AppError("Failed to save backup archive: \(error.localizedDescription)")
        }

        if automatic {
            try pruneAutomaticBackups()
        }
        return Self.makeLocalRecord(url: destination, fileManager: fm)
            ?? BackupRecord(filename: filename, date: Date(), size: 0, isRemote: false)
    }

    // MARK: Archive validation and restore

    private struct RestoreManifest {
        let rootFiles: [String]
        let profileFiles: [String]
        let ignoredEntries: [String]
    }

    private struct RestoreSnapshot {
        let target: URL
        let backup: URL?
        let existed: Bool
    }

    private static func validateRootYAMLData(_ data: Data, name: String) throws {
        guard let text = String(data: data, encoding: .utf8) else {
            throw AppError("Backup contains an unreadable \(name).")
        }
        do {
            let parsed = try YAMLValue.parse(text)
            guard parsed.isNull || parsed.objectValue != nil else {
                throw AppError("Backup contains an invalid \(name).")
            }
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError("Backup contains an invalid \(name).")
        }
    }

    private static func validateProfileData(_ data: Data, name: String) throws {
        guard let text = String(data: data, encoding: .utf8) else {
            throw AppError("Backup contains an unreadable profile: \(name).")
        }
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "js" { return }
        do {
            let parsed = try YAMLValue.parse(text)
            guard parsed.isNull || parsed.objectValue != nil else {
                throw AppError("Backup contains an invalid profile: \(name).")
            }
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError("Backup contains an invalid profile: \(name).")
        }
    }

    private func validateRootYAMLFile(at url: URL, name: String) throws {
        let data = try readRestrictedFile(at: url)
        try Self.validateRootYAMLData(data, name: name)
    }

    private func validateProfileFile(at url: URL, name: String) throws {
        let data = try readRestrictedFile(at: url)
        try Self.validateProfileData(data, name: name)
    }

    /// Rejects symlinks, special files, oversized archives, non-Unix archives, and zip
    /// bombs before extraction. Every entry name must be accounted for exactly once.
    private func validateArchiveMetadata(at zipURL: URL, expectedEntries: [String]) throws {
        if let zipSize = Self.fileSize(at: zipURL), zipSize > Int64(Self.maxArchiveBytes) {
            throw AppError("Backup archive is too large to restore safely.")
        }
        let result: CommandResult
        do {
            result = try ProcessExecution.run(executable: "/usr/bin/unzip", arguments: ["-Z", "-l", zipURL.path])
        } catch {
            throw AppError("Failed to inspect backup archive: \(error.localizedDescription)")
        }
        guard result.status == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppError("Invalid backup archive\(detail.isEmpty ? "" : ": \(detail)")")
        }
        let pattern = #"^([-dlbcps?][rwxStTs-]{9})\s+\S+\s+(\S+)\s+(\d+)\s+\S+\s+\d+\s+\S+\s+\S+\s+\S+\s+(.*)$"#
        let regex = try NSRegularExpression(pattern: pattern)
        let summaryRegex = try NSRegularExpression(pattern: #"^\d+ files?,.*$"#)
        var entryCount = 0
        var totalUncompressed = 0
        var parsedNames = Set<String>()
        for rawLine in result.stdout.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.isEmpty { continue }
            if line.hasPrefix("Archive:") || line.hasPrefix("Zip file size:") || line.hasPrefix("There is no zipfile comment") {
                continue
            }
            let range = NSRange(location: 0, length: (line as NSString).length)
            if summaryRegex.firstMatch(in: line, range: range) != nil { continue }
            guard let match = regex.firstMatch(in: line, range: range),
                  let modeRange = Range(match.range(at: 1), in: line),
                  let originRange = Range(match.range(at: 2), in: line),
                  let sizeRange = Range(match.range(at: 3), in: line),
                  let nameRange = Range(match.range(at: 4), in: line) else {
                throw AppError("Backup archive contains an unsupported or malformed entry.")
            }
            let mode = String(line[modeRange])
            let origin = String(line[originRange]).lowercased()
            let name = String(line[nameRange])
            if origin != "unx" {
                throw AppError("Backup archive uses an unsupported non-Unix format.")
            }
            guard let kind = mode.first else {
                throw AppError("Backup archive contains an unreadable entry.")
            }
            if kind == "l" {
                throw AppError("Backup archive contains a symbolic link, which is not allowed.")
            }
            guard kind == "-" || kind == "d" else {
                throw AppError("Backup archive contains an unsupported file type.")
            }
            if Self.isIgnorableBackupMetadataEntry(name), kind != "-" {
                throw AppError("Backup archive contains an unsupported metadata entry type.")
            }
            guard let size = Int(line[sizeRange]), size >= 0 else {
                throw AppError("Backup archive contains an unreadable entry.")
            }
            if kind == "-", size > Self.maxRestoredFileBytes {
                throw AppError("Backup archive contains a file that is too large to restore.")
            }
            guard size <= Self.maxArchiveUncompressedBytes,
                  totalUncompressed <= Self.maxArchiveUncompressedBytes - size else {
                throw AppError("Backup archive is too large to restore safely.")
            }
            guard parsedNames.insert(name).inserted else {
                throw AppError("Backup archive contains duplicate entry names.")
            }
            entryCount += 1
            totalUncompressed += size
            if entryCount > Self.maxArchiveEntries {
                throw AppError("Backup archive is too large to restore safely.")
            }
        }
        guard entryCount > 0 else {
            throw AppError("Backup archive is empty.")
        }
        guard entryCount == expectedEntries.count, parsedNames == Set(expectedEntries) else {
            throw AppError("Backup archive entries could not be verified.")
        }
    }

    /// Fully validates and extracts an archive into a fresh 0700 staging directory.
    /// The caller owns the returned staging directory and must remove it.
    private func prepareRestoreStaging(for zipURL: URL) throws -> (staging: URL, manifest: RestoreManifest) {
        guard !Self.isSymbolicLink(at: zipURL), Self.isRegularFile(at: zipURL) else {
            throw AppError("Backup file is missing or is not a regular file.")
        }
        guard let zipSize = Self.fileSize(at: zipURL), zipSize > 0, zipSize <= Int64(Self.maxArchiveBytes) else {
            throw AppError("Backup file is empty or too large.")
        }

        let listResult: CommandResult
        do {
            listResult = try ProcessExecution.run(executable: "/usr/bin/unzip", arguments: ["-Z1", zipURL.path])
        } catch {
            throw AppError("Failed to inspect backup archive: \(error.localizedDescription)")
        }
        guard listResult.status == 0 else {
            let detail = listResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppError("Invalid backup archive\(detail.isEmpty ? "" : ": \(detail)")")
        }

        let entries = listResult.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.isEmpty }
        try Self.validateArchiveEntries(entries)
        let entrySet = Set(entries)
        try validateArchiveMetadata(at: zipURL, expectedEntries: entries)

        let rootSet = Set(entries.filter { Self.backupFileNames.contains($0) })
        let profilePrefix = Self.profilesDirectoryName + "/"
        let manifest = RestoreManifest(
            rootFiles: Self.backupFileNames.filter { rootSet.contains($0) },
            profileFiles: entries
                .filter {
                    $0.hasPrefix(profilePrefix)
                        && !$0.hasSuffix("/")
                        && !Self.isIgnorableBackupMetadataEntry($0)
                }
                .map { String($0.dropFirst(profilePrefix.count)) }
                .sorted(),
            ignoredEntries: entries
                .filter { Self.isIgnorableBackupMetadataEntry($0) }
                .sorted()
        )

        let staging = try makeTemporaryDirectory(prefix: "clash-verge-backup-restore")
        do {
            let extractResult: CommandResult
            do {
                extractResult = try ProcessExecution.run(
                    executable: "/usr/bin/unzip",
                    arguments: ["-q", "-o", zipURL.path, "-d", staging.path]
                )
            } catch {
                throw AppError("Failed to extract backup archive: \(error.localizedDescription)")
            }
            guard extractResult.status == 0 else {
                let detail = extractResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw AppError("Failed to extract backup archive\(detail.isEmpty ? "" : ": \(detail)")")
            }

            // Defence in depth: verify every extracted item stays inside staging, has the
            // expected type, and corresponds to an allowed archive entry.
            let stagingPath = staging.standardizedFileURL.path
            guard let enumerator = fileManager.enumerator(
                at: staging,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey],
                options: []
            ) else {
                throw AppError("Unable to inspect the extracted backup archive.")
            }
            var expectedFiles = Set<String>()
            for name in manifest.rootFiles { expectedFiles.insert(name) }
            for name in manifest.profileFiles {
                expectedFiles.insert(Self.profilesDirectoryName + "/" + name)
            }
            let expectedIgnored = Set(manifest.ignoredEntries)
            var extractedIgnored = Set<String>()
            var extractedFiles = Set<String>()
            for case let item as URL in enumerator {
                let itemPath = item.standardizedFileURL.path
                guard itemPath.hasPrefix(stagingPath + "/") else {
                    throw AppError("Backup archive contains an unsafe path.")
                }
                if Self.isSymbolicLink(at: item) {
                    throw AppError("Backup archive contains a symbolic link, which is not allowed.")
                }
                let relative = String(itemPath.dropFirst(stagingPath.count + 1))
                let values = try? item.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
                if values?.isSymbolicLink == true {
                    throw AppError("Backup archive contains a symbolic link, which is not allowed.")
                }
                if values?.isDirectory == true {
                    guard relative == Self.profilesDirectoryName else {
                        throw AppError("Backup archive contains an unexpected directory: \(relative)")
                    }
                    continue
                }
                guard values?.isRegularFile == true else {
                    throw AppError("Backup archive contains an unsupported file type.")
                }
                if expectedIgnored.contains(relative) {
                    let size = Self.fileSize(at: item) ?? 0
                    guard size <= Int64(Self.maxRestoredFileBytes) else {
                        throw AppError("Backup archive contains a file that is too large to restore.")
                    }
                    try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: item.path)
                    extractedIgnored.insert(relative)
                    continue
                }
                guard expectedFiles.contains(relative) else {
                    throw AppError("Backup archive contains an unexpected entry: \(relative)")
                }
                let size = Self.fileSize(at: item) ?? 0
                guard size <= Int64(Self.maxRestoredFileBytes) else {
                    throw AppError("Backup archive contains a file that is too large to restore.")
                }
                extractedFiles.insert(relative)
                try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: item.path)
            }
            // Ignored metadata may be skipped or folded away by the extractor; all
            // real configuration/profile entries must be present and nothing else.
            guard extractedFiles == expectedFiles, extractedIgnored.isSubset(of: expectedIgnored) else {
                throw AppError("Backup archive entries could not be verified.")
            }
            for relative in manifest.ignoredEntries {
                try? fileManager.removeItem(at: staging.appendingPathComponent(relative))
            }

            for name in manifest.rootFiles {
                try validateRootYAMLFile(at: staging.appendingPathComponent(name), name: name)
            }
            let extractedProfiles = staging.appendingPathComponent(Self.profilesDirectoryName, isDirectory: true)
            for name in manifest.profileFiles {
                try validateProfileFile(at: extractedProfiles.appendingPathComponent(name), name: name)
            }
            guard Self.requiredRootFiles.allSatisfy({ entrySet.contains($0) }) else {
                throw AppError("Backup archive is missing required configuration files.")
            }
            return (staging, manifest)
        } catch let error as AppError {
            try? fileManager.removeItem(at: staging)
            throw error
        } catch {
            try? fileManager.removeItem(at: staging)
            throw AppError("Failed to extract backup archive: \(error.localizedDescription)")
        }
    }

    /// Validates an archive with the exact rules used by restore without touching live files.
    func validateBackupArchive(at zipURL: URL) throws {
        let prepared = try prepareRestoreStaging(for: zipURL)
        try? fileManager.removeItem(at: prepared.staging)
    }

    private func restoreArchive(at zipURL: URL) throws {
        cleanupStaleTemporaryItems()
        let prepared = try prepareRestoreStaging(for: zipURL)
        defer { try? fileManager.removeItem(at: prepared.staging) }
        try applyPreparedRestore(staging: prepared.staging, manifest: prepared.manifest)
    }

    private func applyPreparedRestore(staging: URL, manifest: RestoreManifest) throws {
        let fm = fileManager
        let rootTargets = manifest.rootFiles.map { paths.home.appendingPathComponent($0) }
        let profileTargets = manifest.profileFiles.map { paths.profilesDirectory.appendingPathComponent($0) }
        let allTargets = rootTargets + profileTargets

        // Preflight: never follow or replace symlinks and never clobber directories.
        for target in allTargets {
            if Self.isSymbolicLink(at: target) {
                throw AppError("Restore target is a symbolic link: \(target.lastPathComponent).")
            }
            if fm.fileExists(atPath: target.path), !Self.isRegularFile(at: target) {
                throw AppError("Restore target is not a regular file: \(target.lastPathComponent).")
            }
        }
        if Self.isSymbolicLink(at: paths.profilesDirectory) {
            throw AppError("profiles directory is a symbolic link.")
        }
        var profilesDirectoryExisted = false
        if fm.fileExists(atPath: paths.profilesDirectory.path) {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: paths.profilesDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw AppError("profiles path is not a directory.")
            }
            profilesDirectoryExisted = true
        }
        if !fm.fileExists(atPath: paths.home.path) {
            do {
                try fm.createDirectory(at: paths.home, withIntermediateDirectories: true)
            } catch {
                throw AppError("Failed to prepare data directory for restore: \(error.localizedDescription)")
            }
        }

        let liveStartupScript = Self.liveStartupScript(at: paths.configFile)

        let snapshotDirectory = try makeTemporaryDirectory(prefix: "clash-verge-backup-rollback")
        defer { try? fm.removeItem(at: snapshotDirectory) }
        var snapshots: [RestoreSnapshot] = []
        for (index, target) in allTargets.enumerated() {
            if fm.fileExists(atPath: target.path) {
                let snapshotURL = snapshotDirectory.appendingPathComponent("\(index).snapshot")
                do {
                    try fm.copyItem(at: target, to: snapshotURL)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshotURL.path)
                } catch {
                    throw AppError("Failed to snapshot existing files before restore: \(error.localizedDescription)")
                }
                snapshots.append(RestoreSnapshot(target: target, backup: snapshotURL, existed: true))
            } else {
                snapshots.append(RestoreSnapshot(target: target, backup: nil, existed: false))
            }
        }

        var createdProfilesDirectory = false
        do {
            if !profilesDirectoryExisted && !manifest.profileFiles.isEmpty {
                try fm.createDirectory(at: paths.profilesDirectory, withIntermediateDirectories: true)
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.profilesDirectory.path)
                createdProfilesDirectory = true
            }
            for name in manifest.rootFiles {
                var data = try readRestrictedFile(at: staging.appendingPathComponent(name))
                if name == "verge.yaml" {
                    data = try Self.sanitizedRestoredVergeData(data, liveStartupScript: liveStartupScript)
                }
                try writeRestoredFile(data, to: paths.home.appendingPathComponent(name))
            }
            if !manifest.profileFiles.isEmpty {
                if !fm.fileExists(atPath: paths.profilesDirectory.path) {
                    try fm.createDirectory(at: paths.profilesDirectory, withIntermediateDirectories: true)
                    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.profilesDirectory.path)
                    createdProfilesDirectory = true
                }
                for name in manifest.profileFiles {
                    let source = staging
                        .appendingPathComponent(Self.profilesDirectoryName, isDirectory: true)
                        .appendingPathComponent(name)
                    let data = try readRestrictedFile(at: source)
                    try writeRestoredFile(data, to: paths.profilesDirectory.appendingPathComponent(name))
                }
            }
        } catch {
            rollbackRestore(snapshots: snapshots, createdProfilesDirectory: createdProfilesDirectory)
            if let appError = error as? AppError {
                throw appError
            }
            throw AppError("Failed to restore backup: \(error.localizedDescription)")
        }
    }

    /// Reads the host-local startup script from the live configuration. Backups never
    /// include it, and a restored archive must never be able to install one.
    private static func liveStartupScript(at url: URL) -> YAMLValue? {
        guard !isSymbolicLink(at: url), isRegularFile(at: url),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8),
              let parsed = try? YAMLValue.parse(text) else {
            return nil
        }
        return parsed.objectValue?["startup_script"]
    }

    /// Strips `startup_script` from restored verge.yaml and re-applies the live value
    /// when one exists. Leaves untouched files byte-identical.
    private static func sanitizedRestoredVergeData(_ data: Data, liveStartupScript: YAMLValue?) throws -> Data {
        guard let text = String(data: data, encoding: .utf8) else {
            throw AppError("Backup contains an unreadable verge.yaml.")
        }
        let parsed: YAMLValue
        do {
            parsed = try YAMLValue.parse(text)
        } catch {
            throw AppError("Backup contains an invalid verge.yaml.")
        }
        if parsed.isNull {
            if let liveStartupScript {
                return Data(YAMLValue.object(["startup_script": liveStartupScript]).serialize().utf8)
            }
            return data
        }
        guard var map = parsed.objectValue else {
            throw AppError("Backup contains an invalid verge.yaml.")
        }
        let hadStartupScript = map.removeValue(forKey: "startup_script") != nil
        if let liveStartupScript {
            map["startup_script"] = liveStartupScript
        }
        if !hadStartupScript && liveStartupScript == nil {
            return data
        }
        return Data(YAMLValue.object(map).serialize().utf8)
    }

    private func writeRestoredFile(_ data: Data, to target: URL) throws {
        do {
            try data.write(to: target, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        } catch {
            throw AppError("Failed to restore \(target.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func rollbackRestore(snapshots: [RestoreSnapshot], createdProfilesDirectory: Bool) {
        let fm = fileManager
        for snapshot in snapshots.reversed() {
            if snapshot.existed, let backup = snapshot.backup {
                if let current = try? Data(contentsOf: snapshot.target),
                   let original = try? Data(contentsOf: backup),
                   current == original {
                    continue
                }
                do {
                    let data = try Data(contentsOf: backup)
                    try fm.createDirectory(at: snapshot.target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: snapshot.target, options: .atomic)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshot.target.path)
                } catch {
                    try? fm.removeItem(at: snapshot.target)
                    try? fm.copyItem(at: backup, to: snapshot.target)
                }
            } else {
                try? fm.removeItem(at: snapshot.target)
            }
        }
        if createdProfilesDirectory {
            if let contents = try? fm.contentsOfDirectory(atPath: paths.profilesDirectory.path), contents.isEmpty {
                try? fm.removeItem(at: paths.profilesDirectory)
            }
        }
    }
}

// MARK: - WebDAV URL origin and delegates

private struct WebDAVOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              components.user == nil,
              components.password == nil,
              let normalizedHost = Self.normalizedHost(host) else {
            return nil
        }
        self.scheme = scheme
        self.host = normalizedHost
        self.port = components.port ?? (scheme == "https" ? 443 : 80)
    }

    init?(scheme: String, host: String, port: Int) {
        guard let normalizedHost = Self.normalizedHost(host) else { return nil }
        self.scheme = scheme.lowercased()
        self.host = normalizedHost
        self.port = port
    }

    private static func normalizedHost(_ host: String) -> String? {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return lower.isEmpty ? nil : lower
    }
}

private final class WebDAVRedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Bounds response bodies for uploads and data requests without buffering arbitrarily
/// large server replies; redirects are returned to the caller for manual validation.
private final class WebDAVLimitedDataDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var exceededFlag = false
    private var receivedBytes = 0

    init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
    }

    var exceeded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return exceededFlag
    }

    private func markExceeded() {
        lock.lock()
        exceededFlag = true
        lock.unlock()
    }

    private static func declaredContentLength(of response: HTTPURLResponse) -> Int64? {
        guard let raw = response.value(forHTTPHeaderField: "Content-Length")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let value = Int64(raw),
              value >= 0 else { return nil }
        return value
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse,
           let declared = Self.declaredContentLength(of: http),
           declared > Int64(maxBytes) {
            markExceeded()
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if data.count > maxBytes || receivedBytes > maxBytes - data.count {
            exceededFlag = true
            lock.unlock()
            dataTask.cancel()
            return
        }
        receivedBytes += data.count
        lock.unlock()
    }
}

private final class WebDAVDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let maxBytes: Int64
    private let lock = NSLock()
    private var exceededFlag = false

    init(maxBytes: Int64) {
        self.maxBytes = maxBytes
    }

    var exceeded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return exceededFlag
    }

    private func markExceeded() {
        lock.lock()
        exceededFlag = true
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > maxBytes || totalBytesExpectedToWrite > maxBytes {
            markExceeded()
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

// MARK: - WebDAV XML parsing

private final class WebDAVListParserDelegate: NSObject, XMLParserDelegate {
    struct Entry {
        var href: String?
        var lastModified: String?
        var contentLength: String?
        var isCollection = false
    }

    var entries: [Entry] = []
    var rootElementName: String?
    var parseFailed = false
    private var current: Entry?
    private var captureElement: String?
    private var buffer = ""

    private func localName(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init)?.lowercased() ?? name.lowercased()
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        parseFailed = true
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = localName(elementName)
        if rootElementName == nil {
            rootElementName = name
        }
        if name == "response" {
            current = Entry()
            captureElement = nil
            buffer = ""
            return
        }
        guard current != nil else { return }
        switch name {
        case "collection":
            current?.isCollection = true
            captureElement = nil
        case "href", "getlastmodified", "getcontentlength":
            captureElement = name
            buffer = ""
        default:
            captureElement = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard captureElement != nil else { return }
        buffer += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = localName(elementName)
        if name == "response" {
            if let current {
                entries.append(current)
            }
            current = nil
            captureElement = nil
            buffer = ""
            return
        }
        guard current != nil, let captureElement else { return }
        guard name == captureElement else { return }
        let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch captureElement {
        case "href":
            if current?.href == nil { current?.href = value }
        case "getlastmodified":
            if current?.lastModified == nil, !value.isEmpty { current?.lastModified = value }
        case "getcontentlength":
            if current?.contentLength == nil, !value.isEmpty { current?.contentLength = value }
        default:
            break
        }
        self.captureElement = nil
        buffer = ""
    }
}
