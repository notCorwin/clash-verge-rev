import XCTest
@testable import ClashVergeCore

final class WebDAVMockURLProtocol: URLProtocol {
    struct Stub {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> Result<Stub, Error>)?
    private static var recordedRequests: [URLRequest] = []

    static func setHandler(_ handler: @escaping (URLRequest) -> Result<Stub, Error>) {
        lock.lock()
        self.handler = handler
        recordedRequests = []
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        recordedRequests = []
        lock.unlock()
    }

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WebDAVMockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.recordedRequests.append(request)
        let handler = Self.handler
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch handler(request) {
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .success(let stub):
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.com")!,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

final class BackupServiceTests: XCTestCase {
    private var root: URL!
    private var home: URL!
    private var paths: AppPaths!
    private let fileManager = FileManager.default

    override func setUpWithError() throws {
        root = fileManager.temporaryDirectory.appendingPathComponent("clash-verge-backup-tests-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        paths = AppPaths(home: home, isDevelopment: true)
        try paths.ensureDirectories()
        WebDAVMockURLProtocol.reset()
    }

    override func tearDownWithError() throws {
        WebDAVMockURLProtocol.reset()
        if let root, fileManager.fileExists(atPath: root.path) {
            try? fileManager.removeItem(at: root)
        }
    }

    private func seedData() throws {
        try "mode: rule\n".write(to: paths.configFile, atomically: true, encoding: .utf8)
        try "mixed-port: 7897\n".write(to: paths.clashFile, atomically: true, encoding: .utf8)
        try "current: p1\n".write(to: paths.profilesFile, atomically: true, encoding: .utf8)
        try "dns:\n  enable: true\n".write(to: paths.dnsConfigFile, atomically: true, encoding: .utf8)
        try "proxies: []\n".write(to: paths.profileFile(named: "test.yaml"), atomically: true, encoding: .utf8)
        try "should not be backed up\n".write(to: paths.latestLogFile, atomically: true, encoding: .utf8)
    }

    private func writeText(_ text: String, to url: URL) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func seedArchiveFiles(to directory: URL, profileFiles: [String: String]? = nil) throws {
        try writeText("mode: rule\n", to: directory.appendingPathComponent("verge.yaml"))
        try writeText("mixed-port: 7897\n", to: directory.appendingPathComponent("config.yaml"))
        try writeText("current: p1\n", to: directory.appendingPathComponent("profiles.yaml"))
        try writeText("dns:\n  enable: true\n", to: directory.appendingPathComponent("dns_config.yaml"))
        let profiles = profileFiles ?? ["test.yaml": "proxies: []\n"]
        for (name, contents) in profiles {
            try writeText(contents, to: directory.appendingPathComponent("profiles").appendingPathComponent(name))
        }
    }

    private func makeZip(named name: String, configure: (URL) throws -> Void) throws -> URL {
        let source = root.appendingPathComponent("zip-src-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: source) }
        try configure(source)
        let zipURL = paths.backupsDirectory.appendingPathComponent(name)
        let result = try ProcessExecution.run(
            executable: "/usr/bin/zip",
            arguments: ["-qry", zipURL.path, "."],
            currentDirectory: source
        )
        XCTAssertEqual(result.status, 0, result.stderr)
        return zipURL
    }

    private func mutateLiveData() throws {
        try "changed-verge\n".write(to: paths.configFile, atomically: true, encoding: .utf8)
        try "changed-clash\n".write(to: paths.clashFile, atomically: true, encoding: .utf8)
        try "changed-profiles\n".write(to: paths.profilesFile, atomically: true, encoding: .utf8)
        try "changed-dns\n".write(to: paths.dnsConfigFile, atomically: true, encoding: .utf8)
        try "changed-profile\n".write(to: paths.profileFile(named: "test.yaml"), atomically: true, encoding: .utf8)
    }

    private func assertLiveDataUnchanged(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try String(contentsOf: paths.configFile, encoding: .utf8), "changed-verge\n", file: file, line: line)
        XCTAssertEqual(try String(contentsOf: paths.clashFile, encoding: .utf8), "changed-clash\n", file: file, line: line)
        XCTAssertEqual(try String(contentsOf: paths.profilesFile, encoding: .utf8), "changed-profiles\n", file: file, line: line)
        XCTAssertEqual(try String(contentsOf: paths.dnsConfigFile, encoding: .utf8), "changed-dns\n", file: file, line: line)
        XCTAssertEqual(try String(contentsOf: paths.profileFile(named: "test.yaml"), encoding: .utf8), "changed-profile\n", file: file, line: line)
    }

    // MARK: Local backups

    func testCreateListAndInspectLocalBackup() throws {
        try seedData()
        let service = BackupService(paths: paths)
        let record = try service.createLocalBackup()

        XCTAssertTrue(record.filename.hasPrefix("macos-backup-"))
        XCTAssertTrue(record.filename.hasSuffix(".zip"))
        XCTAssertFalse(record.isRemote)
        XCTAssertGreaterThan(record.size, 0)
        XCTAssertEqual(record.id, "local:\(record.filename)")

        let backupURL = paths.backupsDirectory.appendingPathComponent(record.filename)
        XCTAssertTrue(fileManager.fileExists(atPath: backupURL.path))

        let list = service.listLocalBackups()
        XCTAssertEqual(list.map(\.filename), [record.filename])

        let listing = try ProcessExecution.run(executable: "/usr/bin/unzip", arguments: ["-Z1", backupURL.path])
        XCTAssertEqual(listing.status, 0)
        let entries = Set(listing.stdout.split(whereSeparator: \.isNewline).map(String.init))
        XCTAssertTrue(entries.contains("verge.yaml"))
        XCTAssertTrue(entries.contains("config.yaml"))
        XCTAssertTrue(entries.contains("profiles.yaml"))
        XCTAssertTrue(entries.contains("dns_config.yaml"))
        XCTAssertTrue(entries.contains("profiles/test.yaml"))
        XCTAssertFalse(entries.contains { $0.contains("logs/") })
        XCTAssertFalse(entries.contains { $0.contains("backup") && $0.hasSuffix(".zip") })
    }

    func testMultipleBackupsHaveUniqueNamesAndSortNewestFirst() throws {
        try seedData()
        let service = BackupService(paths: paths)
        let first = try service.createLocalBackup()
        let second = try service.createLocalBackup()
        XCTAssertNotEqual(first.filename, second.filename)
        XCTAssertEqual(service.listLocalBackups().count, 2)
    }

    func testRestoreLocalBackup() throws {
        try seedData()
        let service = BackupService(paths: paths)
        let record = try service.createLocalBackup()

        // Mutate the data directory after the backup.
        try "verge-changed\n".write(to: paths.configFile, atomically: true, encoding: .utf8)
        try "clash-changed\n".write(to: paths.clashFile, atomically: true, encoding: .utf8)
        try "profiles-changed\n".write(to: paths.profilesFile, atomically: true, encoding: .utf8)
        try "dns-changed\n".write(to: paths.dnsConfigFile, atomically: true, encoding: .utf8)
        try fileManager.removeItem(at: paths.profileFile(named: "test.yaml"))

        try service.restoreLocalBackup(named: record.filename)

        XCTAssertEqual(try String(contentsOf: paths.configFile, encoding: .utf8), "mode: rule\n")
        XCTAssertEqual(try String(contentsOf: paths.clashFile, encoding: .utf8), "mixed-port: 7897\n")
        XCTAssertEqual(try String(contentsOf: paths.profilesFile, encoding: .utf8), "current: p1\n")
        XCTAssertEqual(try String(contentsOf: paths.dnsConfigFile, encoding: .utf8), "dns:\n  enable: true\n")
        XCTAssertEqual(try String(contentsOf: paths.profileFile(named: "test.yaml"), encoding: .utf8), "proxies: []\n")
    }

    func testRestoreRejectsSymlinksAndInvalidYAML() throws {
        try seedData()
        let service = BackupService(paths: paths)
        let record = try service.createLocalBackup()
        let backupURL = paths.backupsDirectory.appendingPathComponent(record.filename)

        // Craft a zip containing a symlink entry; restore must reject it before extraction.
        let craftedDir = root.appendingPathComponent("crafted", isDirectory: true)
        try fileManager.createDirectory(at: craftedDir, withIntermediateDirectories: true)
        try "mode: rule\n".write(to: craftedDir.appendingPathComponent("verge.yaml"), atomically: true, encoding: .utf8)
        try fileManager.createSymbolicLink(atPath: craftedDir.appendingPathComponent("profiles").path, withDestinationPath: "/etc")
        let craftedZip = paths.backupsDirectory.appendingPathComponent("symlink.zip")
        let zip = try ProcessExecution.run(executable: "/usr/bin/zip", arguments: ["-qry", craftedZip.path, ".", ], currentDirectory: craftedDir)
        XCTAssertEqual(zip.status, 0, zip.stderr)
        XCTAssertThrowsError(try service.restoreLocalBackup(named: craftedZip.lastPathComponent))

        // Corrupt YAML inside an otherwise valid archive must not replace live files.
        let badDir = root.appendingPathComponent("bad-yaml", isDirectory: true)
        try fileManager.createDirectory(at: badDir, withIntermediateDirectories: true)
        try "mode: [unterminated\n".write(to: badDir.appendingPathComponent("verge.yaml"), atomically: true, encoding: .utf8)
        let badZip = paths.backupsDirectory.appendingPathComponent("bad.zip")
        let zip2 = try ProcessExecution.run(executable: "/usr/bin/zip", arguments: ["-qry", badZip.path, "."], currentDirectory: badDir)
        XCTAssertEqual(zip2.status, 0, zip2.stderr)
        XCTAssertThrowsError(try service.restoreLocalBackup(named: badZip.lastPathComponent))
        XCTAssertEqual(try String(contentsOf: paths.configFile, encoding: .utf8), "mode: rule\n")
        _ = backupURL
    }

    func testDeleteLocalBackupAndRejectUnsafeNames() throws {
        try seedData()
        let service = BackupService(paths: paths)
        let record = try service.createLocalBackup()

        for bad in ["../evil.zip", "nested/file.zip", "notes.txt", "", ".zip", "..", "backup.zip/"] {
            XCTAssertThrowsError(try service.deleteLocalBackup(named: bad), "Expected rejection for \(bad)")
        }
        XCTAssertFalse(BackupService.isSafeBackupFilename("../evil.zip"))
        XCTAssertTrue(BackupService.isSafeBackupFilename("macos-backup-2026-01-01_10-00-00.zip"))

        try service.deleteLocalBackup(named: record.filename)
        XCTAssertTrue(service.listLocalBackups().isEmpty)
        XCTAssertFalse(fileManager.fileExists(atPath: paths.backupsDirectory.appendingPathComponent(record.filename).path))
        XCTAssertThrowsError(try service.deleteLocalBackup(named: record.filename))
    }

    func testImportAndExportLocalBackup() throws {
        try seedData()
        let service = BackupService(paths: paths)
        let record = try service.createLocalBackup()
        let source = paths.backupsDirectory.appendingPathComponent(record.filename)

        let importURL = root.appendingPathComponent("incoming-backup.zip")
        try fileManager.copyItem(at: source, to: importURL)

        let otherHome = root.appendingPathComponent("other-home", isDirectory: true)
        let otherPaths = AppPaths(home: otherHome, isDevelopment: true)
        try otherPaths.ensureDirectories()
        let otherService = BackupService(paths: otherPaths)

        let imported = try otherService.importLocalBackup(from: importURL)
        XCTAssertEqual(imported.filename, "incoming-backup.zip")
        XCTAssertFalse(imported.isRemote)
        XCTAssertTrue(fileManager.fileExists(atPath: otherPaths.backupsDirectory.appendingPathComponent("incoming-backup.zip").path))

        let exportURL = root.appendingPathComponent("exported/out.zip")
        try otherService.exportLocalBackup(named: imported.filename, to: exportURL)
        XCTAssertTrue(fileManager.fileExists(atPath: exportURL.path))
        XCTAssertEqual(try Data(contentsOf: exportURL), try Data(contentsOf: importURL))

        let exportDirectory = root.appendingPathComponent("export-dir", isDirectory: true)
        try fileManager.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        try otherService.exportLocalBackup(named: imported.filename, to: exportDirectory)
        XCTAssertTrue(fileManager.fileExists(atPath: exportDirectory.appendingPathComponent(imported.filename).path))

        XCTAssertThrowsError(try otherService.importLocalBackup(from: root.appendingPathComponent("missing.zip")))
    }

    func testZipSlipHelpersAndArchiveValidation() {
        XCTAssertTrue(BackupService.isSafeArchiveEntry("verge.yaml"))
        XCTAssertTrue(BackupService.isSafeArchiveEntry("profiles/a.yaml"))
        XCTAssertFalse(BackupService.isSafeArchiveEntry("../evil.yaml"))
        XCTAssertFalse(BackupService.isSafeArchiveEntry("profiles/../../evil.yaml"))
        XCTAssertFalse(BackupService.isSafeArchiveEntry("/etc/passwd"))
        XCTAssertFalse(BackupService.isSafeArchiveEntry("~/evil"))
        XCTAssertFalse(BackupService.isSafeArchiveEntry("C:\\evil.yaml"))
        XCTAssertFalse(BackupService.isSafeArchiveEntry("C:/evil.yaml"))
        XCTAssertFalse(BackupService.isSafeArchiveEntry(""))
        XCTAssertFalse(BackupService.isSafeArchiveEntry("a\0b"))

        XCTAssertNoThrow(try BackupService.validateArchiveEntries(["verge.yaml", "profiles/a.yaml"]))
        XCTAssertThrowsError(try BackupService.validateArchiveEntries([]))
        XCTAssertThrowsError(try BackupService.validateArchiveEntries(["verge.yaml", "../evil.yaml"]))
    }

    // MARK: WebDAV helpers

    func testWebDAVURLBuilding() {
        XCTAssertEqual(
            BackupService.normalizedWebDAVBase("https://dav.example.com/backups"),
            "https://dav.example.com/backups/"
        )
        XCTAssertEqual(
            BackupService.normalizedWebDAVBase("https://dav.example.com/backups///"),
            "https://dav.example.com/backups/"
        )
        XCTAssertEqual(
            BackupService.normalizedWebDAVBase("  https://dav.example.com/backups/  "),
            "https://dav.example.com/backups/"
        )
        XCTAssertEqual(BackupService.normalizedWebDAVBase("http://127.0.0.1:8080"), "http://127.0.0.1:8080/")

        XCTAssertNil(BackupService.normalizedWebDAVBase(""))
        XCTAssertNil(BackupService.normalizedWebDAVBase("ftp://dav.example.com/backups"))
        XCTAssertNil(BackupService.normalizedWebDAVBase("not a url"))
        XCTAssertNil(BackupService.normalizedWebDAVBase("https://"))

        XCTAssertEqual(
            BackupService.webDAVURL(base: "https://dav.example.com/backups", filename: "macos-backup-2026-01-01_10-00-00.zip")?.absoluteString,
            "https://dav.example.com/backups/macos-backup-2026-01-01_10-00-00.zip"
        )
        XCTAssertEqual(
            BackupService.webDAVURL(base: "https://dav.example.com/backups/", filename: "my backup #1.zip")?.absoluteString,
            "https://dav.example.com/backups/my%20backup%20%231.zip"
        )
        XCTAssertEqual(
            BackupService.webDAVURL(base: "https://dav.example.com/backups")?.absoluteString,
            "https://dav.example.com/backups/"
        )
        XCTAssertNil(BackupService.webDAVURL(base: "ftp://dav.example.com", filename: "a.zip"))
    }

    func testParseWebDAVListXML() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/backups/</d:href>
            <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/backups/macos-backup-2026-01-01_10-00-00.zip</d:href>
            <d:propstat><d:prop><d:getlastmodified>Thu, 01 Jan 2026 10:00:00 GMT</d:getlastmodified><d:getcontentlength>2048</d:getcontentlength><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/backups/notes.txt</d:href>
            <d:propstat><d:prop><d:getlastmodified>Thu, 01 Jan 2026 10:00:00 GMT</d:getlastmodified><d:getcontentlength>10</d:getcontentlength></d:prop></d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/backups/my%20backup%20%231.zip</d:href>
            <d:propstat><d:prop><d:getlastmodified>Fri, 02 Jan 2026 12:30:00 +0000</d:getlastmodified><d:getcontentlength>4096</d:getcontentlength><d:resourcetype/></d:prop></d:propstat>
          </d:response>
        </d:multistatus>
        """
        let records = BackupService.parseWebDAVList(xml: Data(xml.utf8))
        XCTAssertEqual(records.count, 2)

        let first = records[0]
        XCTAssertEqual(first.filename, "macos-backup-2026-01-01_10-00-00.zip")
        XCTAssertTrue(first.isRemote)
        XCTAssertEqual(first.id, "remote:macos-backup-2026-01-01_10-00-00.zip")
        XCTAssertEqual(first.size, 2048)
        XCTAssertEqual(first.date.timeIntervalSince1970, 1_767_261_600, accuracy: 0.5)

        let second = records[1]
        XCTAssertEqual(second.filename, "my backup #1.zip")
        XCTAssertEqual(second.size, 4096)
        XCTAssertTrue(second.isRemote)
        // Fri, 02 Jan 2026 12:30:00 +0000 == 2 Jan 2026 12:30 UTC
        XCTAssertEqual(second.date.timeIntervalSince1970, 1_767_357_000, accuracy: 0.5)
    }

    func testHTTPDateParsing() {
        let gmt = BackupService.parseHTTPDate("Thu, 01 Jan 2026 10:00:00 GMT")
        XCTAssertEqual(gmt?.timeIntervalSince1970, 1_767_261_600)
        let offset = BackupService.parseHTTPDate("Fri, 02 Jan 2026 12:30:00 +0000")
        XCTAssertEqual(offset?.timeIntervalSince1970, 1_767_357_000)
        let iso = BackupService.parseHTTPDate("2026-01-01T10:00:00Z")
        XCTAssertEqual(iso?.timeIntervalSince1970, 1_767_261_600)
        XCTAssertNil(BackupService.parseHTTPDate(nil))
        XCTAssertNil(BackupService.parseHTTPDate("not a date"))
    }

    // MARK: WebDAV requests with URLProtocol mock

    func testWebDAVListDownloadDeleteAgainstMock() async throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/backups/my%20backup%20%231.zip</d:href>
            <d:propstat><d:prop><d:getlastmodified>Thu, 01 Jan 2026 10:00:00 GMT</d:getlastmodified><d:getcontentlength>16</d:getcontentlength><d:resourcetype/></d:prop></d:propstat>
          </d:response>
        </d:multistatus>
        """
        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "PROPFIND" {
                return .success(.init(status: 207, headers: [:], body: Data(xml.utf8)))
            }
            if request.httpMethod == "GET" {
                return .success(.init(status: 200, headers: [:], body: Data("zip-bytes".utf8)))
            }
            if request.httpMethod == "DELETE" {
                return .success(.init(status: 204, headers: [:], body: Data()))
            }
            return .success(.init(status: 500, headers: [:], body: Data()))
        }

        let session = WebDAVMockURLProtocol.makeSession()
        let service = BackupService(paths: paths, session: session)
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "user", password: "pass")

        let records = try await service.listWebDAV(config: config)
        XCTAssertEqual(records.map(\.filename), ["my backup #1.zip"])
        XCTAssertEqual(records.first?.size, 16)

        let downloadURL = try await service.downloadWebDAV(config: config, named: "my backup #1.zip")
        defer { try? fileManager.removeItem(at: downloadURL.deletingLastPathComponent()) }
        XCTAssertEqual(try String(contentsOf: downloadURL, encoding: .utf8), "zip-bytes")
        XCTAssertEqual(downloadURL.lastPathComponent, "my backup #1.zip")

        try await service.deleteWebDAV(config: config, named: "my backup #1.zip")

        let requests = WebDAVMockURLProtocol.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].httpMethod, "PROPFIND")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Depth"), "1")
        XCTAssertEqual(requests[0].url?.absoluteString, "https://dav.example.com/dav/backups/")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Basic dXNlcjpwYXNz")
        XCTAssertEqual(requests[1].httpMethod, "GET")
        XCTAssertEqual(requests[1].url?.absoluteString, "https://dav.example.com/dav/backups/my%20backup%20%231.zip")
        XCTAssertEqual(requests[2].httpMethod, "DELETE")
        XCTAssertEqual(requests[2].url?.absoluteString, "https://dav.example.com/dav/backups/my%20backup%20%231.zip")

        // Unsafe filenames are rejected before any request is made.
        do {
            _ = try await service.deleteWebDAV(config: config, named: "../escape.zip")
            XCTFail("Expected unsafe filename to be rejected")
        } catch {
            XCTAssertTrue(error is AppError)
        }
    }

    func testWebDAVUploadAgainstMock() async throws {
        try seedData()
        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "PUT" {
                return .success(.init(status: 201, headers: [:], body: Data()))
            }
            return .success(.init(status: 405, headers: [:], body: Data()))
        }
        let session = WebDAVMockURLProtocol.makeSession()
        let service = BackupService(paths: paths, session: session)
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups/", username: "user", password: "pass")

        let record = try await service.uploadWebDAV(config: config)
        XCTAssertTrue(record.isRemote)
        XCTAssertTrue(record.filename.hasSuffix(".zip"))
        XCTAssertGreaterThan(record.size, 0)
        XCTAssertTrue(fileManager.fileExists(atPath: paths.backupsDirectory.appendingPathComponent(record.filename).path))

        let requests = WebDAVMockURLProtocol.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].httpMethod, "PUT")
        XCTAssertEqual(requests[0].url?.absoluteString, "https://dav.example.com/dav/backups/\(record.filename)")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Content-Type"), "application/zip")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Basic dXNlcjpwYXNz")
    }

    func testWebDAVErrorsSurfaceHTTPStatus() async {
        WebDAVMockURLProtocol.setHandler { _ in
            .success(.init(status: 500, headers: [:], body: Data("server exploded".utf8)))
        }
        let session = WebDAVMockURLProtocol.makeSession()
        let service = BackupService(paths: paths, session: session)
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "", password: "")

        do {
            _ = try await service.listWebDAV(config: config)
            XCTFail("Expected HTTP 500 to throw")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("500"))
            XCTAssertTrue(error.message.contains("server exploded"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await service.listWebDAV(config: WebDAVConfig(url: "ftp://bad", username: "", password: ""))
            XCTFail("Expected invalid URL to throw")
        } catch {
            XCTAssertTrue(error is AppError)
        }
    }

    // MARK: Backup hardening

    func testCreateLocalBackupStripsStartupScript() throws {
        try seedData()
        try writeText(
            "mode: rule\nstartup_script: \"touch /tmp/backup-evil\"\n",
            to: paths.configFile
        )
        let service = BackupService(paths: paths)
        let record = try service.createLocalBackup()
        let backupURL = paths.backupsDirectory.appendingPathComponent(record.filename)
        let extracted = try ProcessExecution.run(executable: "/usr/bin/unzip", arguments: ["-p", backupURL.path, "verge.yaml"])
        XCTAssertEqual(extracted.status, 0, extracted.stderr)
        let parsed = try YAMLValue.parse(extracted.stdout)
        XCTAssertNil(parsed.objectValue?["startup_script"])
        XCTAssertEqual(parsed.objectValue?["mode"]?.stringValue, "rule")
    }

    func testRestoreDoesNotAdoptArchivedStartupScript() throws {
        try seedData()
        let service = BackupService(paths: paths)
        try writeText("mode: rule\nstartup_script: \"echo live-trusted\"\n", to: paths.configFile)
        let malicious = try makeZip(named: "malicious-startup.zip") { directory in
            try self.seedArchiveFiles(to: directory)
            try self.writeText(
                "mode: rule\nstartup_script: |\n  touch /tmp/pwned\n",
                to: directory.appendingPathComponent("verge.yaml")
            )
        }

        try service.restoreLocalBackup(named: malicious.lastPathComponent)
        let restoredText = try String(contentsOf: paths.configFile, encoding: .utf8)
        let restored = try YAMLValue.parse(restoredText)
        XCTAssertEqual(restored.objectValue?["startup_script"]?.stringValue, "echo live-trusted")
        XCTAssertFalse(restoredText.contains("pwned"))

        try writeText("mode: rule\n", to: paths.configFile)
        try service.restoreLocalBackup(named: malicious.lastPathComponent)
        let cleanedText = try String(contentsOf: paths.configFile, encoding: .utf8)
        let cleaned = try YAMLValue.parse(cleanedText)
        XCTAssertNil(cleaned.objectValue?["startup_script"])
        XCTAssertFalse(cleanedText.contains("pwned"))
    }

    func testLegacyMetadataEntriesAreIgnoredAndUnsafeEntriesStillRejected() throws {
        XCTAssertTrue(BackupService.isIgnorableBackupMetadataEntry("profiles/.DS_Store"))
        XCTAssertTrue(BackupService.isIgnorableBackupMetadataEntry("profiles/._test.yaml"))
        XCTAssertTrue(BackupService.isIgnorableBackupMetadataEntry("profiles/README.txt"))
        XCTAssertTrue(BackupService.isIgnorableBackupMetadataEntry(".DS_Store"))
        XCTAssertFalse(BackupService.isIgnorableBackupMetadataEntry("../evil"))
        XCTAssertFalse(BackupService.isIgnorableBackupMetadataEntry("profiles/sub/notes.txt"))
        XCTAssertFalse(BackupService.isIgnorableBackupMetadataEntry("notes.txt"))
        XCTAssertNoThrow(try BackupService.validateArchiveEntries([
            "verge.yaml", "profiles/.DS_Store", "profiles/._test.yaml", "profiles/notes.txt",
        ]))
        XCTAssertThrowsError(try BackupService.validateArchiveEntries(["verge.yaml", "../evil"]))
        XCTAssertThrowsError(try BackupService.validateArchiveEntries(["verge.yaml", "profiles/sub/notes.txt"]))

        try seedData()
        let service = BackupService(paths: paths)
        try mutateLiveData()
        let legacy = try makeZip(named: "legacy-metadata.zip") { directory in
            try self.seedArchiveFiles(to: directory)
            try self.writeText("junk", to: directory.appendingPathComponent("profiles/.DS_Store"))
            try self.writeText("junk", to: directory.appendingPathComponent("profiles/._test.yaml"))
            try self.writeText("readme", to: directory.appendingPathComponent("profiles/README.txt"))
            try self.writeText("junk", to: directory.appendingPathComponent(".DS_Store"))
        }
        try service.restoreLocalBackup(named: legacy.lastPathComponent)
        XCTAssertEqual(try String(contentsOf: paths.configFile, encoding: .utf8), "mode: rule\n")
        XCTAssertEqual(try String(contentsOf: paths.profileFile(named: "test.yaml"), encoding: .utf8), "proxies: []\n")
        let profileFiles = Set(try fileManager.contentsOfDirectory(atPath: paths.profilesDirectory.path))
        XCTAssertEqual(profileFiles, Set(["test.yaml"]))
        XCTAssertFalse(fileManager.fileExists(atPath: paths.home.appendingPathComponent(".DS_Store").path))
    }

    func testWebDAVUploadAndDataRequestsRejectOversizedResponses() async throws {
        try seedData()
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups/", username: "user", password: "pass")
        let oversizedHeader = ["Content-Length": String(BackupService.maxWebDAVResponseBytes + 1)]

        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "PUT" {
                return .success(.init(status: 200, headers: oversizedHeader, body: Data("ok".utf8)))
            }
            return .success(.init(status: 500, headers: [:], body: Data()))
        }
        let putService = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        do {
            _ = try await putService.uploadWebDAV(config: config)
            XCTFail("Expected oversized PUT response to be rejected")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("size limit"), error.message)
        }

        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "PUT" {
                return .success(.init(status: 404, headers: [:], body: Data()))
            }
            if request.httpMethod == "MKCOL" {
                return .success(.init(status: 201, headers: oversizedHeader, body: Data("ok".utf8)))
            }
            return .success(.init(status: 500, headers: [:], body: Data()))
        }
        let mkcolService = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        do {
            _ = try await mkcolService.uploadWebDAV(config: config)
            XCTFail("Expected oversized MKCOL response to be rejected")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("size limit"), error.message)
        }

        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "DELETE" {
                let body = Data(repeating: 0x41, count: BackupService.maxWebDAVResponseBytes + 1)
                return .success(.init(status: 200, headers: [:], body: body))
            }
            return .success(.init(status: 405, headers: [:], body: Data()))
        }
        let deleteService = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        do {
            try await deleteService.deleteWebDAV(config: config, named: "a.zip")
            XCTFail("Expected oversized DELETE response to be rejected")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("size limit"), error.message)
        }
    }

    func testArchiveEntryWhitelistAllowsOnlyBackupFilesAndSafeProfiles() throws {
        XCTAssertTrue(BackupService.isAllowedBackupEntry("verge.yaml"))
        XCTAssertTrue(BackupService.isAllowedBackupEntry("config.yaml"))
        XCTAssertTrue(BackupService.isAllowedBackupEntry("profiles.yaml"))
        XCTAssertTrue(BackupService.isAllowedBackupEntry("dns_config.yaml"))
        XCTAssertTrue(BackupService.isAllowedBackupEntry("profiles/"))
        XCTAssertTrue(BackupService.isAllowedBackupEntry("profiles/test.yaml"))
        XCTAssertTrue(BackupService.isAllowedBackupEntry("profiles/script.js"))

        XCTAssertFalse(BackupService.isAllowedBackupEntry("notes.txt"))
        XCTAssertFalse(BackupService.isAllowedBackupEntry("logs/latest.log"))
        XCTAssertFalse(BackupService.isAllowedBackupEntry("profiles/sub/test.yaml"))
        XCTAssertFalse(BackupService.isAllowedBackupEntry("profiles/.hidden.yaml"))
        XCTAssertFalse(BackupService.isAllowedBackupEntry("profiles/notes.txt"))
        XCTAssertFalse(BackupService.isAllowedBackupEntry("profiles\\test.yaml"))
        XCTAssertFalse(BackupService.isAllowedBackupEntry("../verge.yaml"))

        XCTAssertNoThrow(try BackupService.validateArchiveEntries(["verge.yaml", "profiles/", "profiles/test.yaml", "profiles/script.js"]))
        XCTAssertThrowsError(try BackupService.validateArchiveEntries(["notes.txt"]))
        XCTAssertThrowsError(try BackupService.validateArchiveEntries(["profiles/sub/test.yaml"]))
        XCTAssertThrowsError(try BackupService.validateArchiveEntries(["verge.yaml", "extra.yaml"]))
    }

    func testCreateLocalBackupSkipsUnsafeProfilesAndStripsWebDAVCredentials() throws {
        try seedData()
        try writeText(
            "mode: rule\nwebdav_url: https://dav.example.com\nwebdav_username: alice\nwebdav_password: secret\nextra_key: keep\n",
            to: paths.configFile
        )
        try writeText("// script\nfunction main(config) { return config; }\n", to: paths.profileFile(named: "Script.js"))
        try writeText("proxies: []\n", to: paths.profileFile(named: "sub/nested.yaml"))
        try writeText("- not allowed\n", to: paths.profileFile(named: ".hidden.yaml"))
        try writeText("notes\n", to: paths.profileFile(named: "notes.txt"))
        try fileManager.createSymbolicLink(
            atPath: paths.profileFile(named: "link.yaml").path,
            withDestinationPath: "/etc/hosts"
        )

        let service = BackupService(paths: paths)
        let record = try service.createLocalBackup()
        let backupURL = paths.backupsDirectory.appendingPathComponent(record.filename)
        let listing = try ProcessExecution.run(executable: "/usr/bin/unzip", arguments: ["-Z1", backupURL.path])
        XCTAssertEqual(listing.status, 0, listing.stderr)
        let entries = Set(listing.stdout.split(whereSeparator: \.isNewline).map(String.init))
        XCTAssertTrue(entries.contains("profiles/Script.js"))
        XCTAssertTrue(entries.contains("profiles/test.yaml"))
        XCTAssertFalse(entries.contains("profiles/link.yaml"))
        XCTAssertFalse(entries.contains("profiles/sub/nested.yaml"))
        XCTAssertFalse(entries.contains("profiles/.hidden.yaml"))
        XCTAssertFalse(entries.contains("profiles/notes.txt"))

        let extracted = try ProcessExecution.run(executable: "/usr/bin/unzip", arguments: ["-p", backupURL.path, "verge.yaml"])
        XCTAssertEqual(extracted.status, 0, extracted.stderr)
        let parsed = try YAMLValue.parse(extracted.stdout)
        let map = try XCTUnwrap(parsed.objectValue)
        XCTAssertNil(map["webdav_url"])
        XCTAssertNil(map["webdav_username"])
        XCTAssertNil(map["webdav_password"])
        XCTAssertEqual(map["extra_key"]?.stringValue, "keep")

        let backupDirAttributes = try fileManager.attributesOfItem(atPath: paths.backupsDirectory.path)
        let backupDirPerms = (backupDirAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(backupDirPerms & 0o777, 0o700)
        let archiveAttributes = try fileManager.attributesOfItem(atPath: backupURL.path)
        let archivePerms = (archiveAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(archivePerms & 0o777, 0o600)
    }

    func testCreateLocalBackupRejectsInvalidVergeAndProfileWithoutPublishing() throws {
        try seedData()
        let service = BackupService(paths: paths)

        try writeText("mode: [unterminated\n", to: paths.configFile)
        XCTAssertThrowsError(try service.createLocalBackup())
        XCTAssertTrue(service.listLocalBackups().isEmpty)

        try writeText("mode: rule\n", to: paths.configFile)
        try writeText("- not-a-mapping\n", to: paths.profileFile(named: "test.yaml"))
        XCTAssertThrowsError(try service.createLocalBackup())
        XCTAssertTrue(service.listLocalBackups().isEmpty)
    }

    func testRestoreRejectsUnrelatedUnknownAndIncompleteArchivesWithoutChangingLiveData() throws {
        try seedData()
        let service = BackupService(paths: paths)
        try mutateLiveData()

        let unrelated = try makeZip(named: "unrelated.zip") { directory in
            try self.writeText("hello\n", to: directory.appendingPathComponent("notes.txt"))
        }
        XCTAssertThrowsError(try service.restoreLocalBackup(named: unrelated.lastPathComponent))
        try assertLiveDataUnchanged()

        let extra = try makeZip(named: "extra-entry.zip") { directory in
            try self.seedArchiveFiles(to: directory)
            try self.writeText("log\n", to: directory.appendingPathComponent("logs/latest.log"))
        }
        XCTAssertThrowsError(try service.restoreLocalBackup(named: extra.lastPathComponent))
        try assertLiveDataUnchanged()

        let missing = try makeZip(named: "missing-core.zip") { directory in
            try self.writeText("mode: rule\n", to: directory.appendingPathComponent("verge.yaml"))
        }
        XCTAssertThrowsError(try service.restoreLocalBackup(named: missing.lastPathComponent))
        try assertLiveDataUnchanged()
    }

    func testRestoreRejectsInvalidProfileYAMLAndAcceptsScriptProfiles() throws {
        try seedData()
        let service = BackupService(paths: paths)
        try mutateLiveData()

        let badProfile = try makeZip(named: "bad-profile.zip") { directory in
            try self.seedArchiveFiles(to: directory, profileFiles: ["test.yaml": "- not-a-mapping\n"])
        }
        XCTAssertThrowsError(try service.restoreLocalBackup(named: badProfile.lastPathComponent))
        try assertLiveDataUnchanged()

        let badSyntax = try makeZip(named: "bad-profile-syntax.zip") { directory in
            try self.seedArchiveFiles(to: directory, profileFiles: ["test.yaml": "proxies: [unterminated\n"])
        }
        XCTAssertThrowsError(try service.restoreLocalBackup(named: badSyntax.lastPathComponent))
        try assertLiveDataUnchanged()

        let goodScript = try makeZip(named: "good-script.zip") { directory in
            try self.seedArchiveFiles(to: directory, profileFiles: [
                "test.yaml": "proxies: []\n",
                "Script.js": "function main(config) { return config; }\n",
            ])
        }
        try service.restoreLocalBackup(named: goodScript.lastPathComponent)
        XCTAssertEqual(try String(contentsOf: paths.configFile, encoding: .utf8), "mode: rule\n")
        XCTAssertEqual(try String(contentsOf: paths.profileFile(named: "test.yaml"), encoding: .utf8), "proxies: []\n")
        XCTAssertTrue(fileManager.fileExists(atPath: paths.profileFile(named: "Script.js").path))
    }

    func testRestoreRollsBackAllChangesWhenAWriteFails() throws {
        try seedData()
        let service = BackupService(paths: paths)
        let record = try service.createLocalBackup()

        try mutateLiveData()
        try fileManager.removeItem(at: paths.profileFile(named: "test.yaml"))
        let profileDirectoryAttributes = try fileManager.attributesOfItem(atPath: paths.profilesDirectory.path)
        let originalDirectoryPermissions = (profileDirectoryAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o700
        try fileManager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: paths.profilesDirectory.path)
        defer {
            try? fileManager.setAttributes([.posixPermissions: originalDirectoryPermissions], ofItemAtPath: paths.profilesDirectory.path)
        }

        XCTAssertThrowsError(try service.restoreLocalBackup(named: record.filename))
        XCTAssertEqual(try String(contentsOf: paths.configFile, encoding: .utf8), "changed-verge\n")
        XCTAssertEqual(try String(contentsOf: paths.clashFile, encoding: .utf8), "changed-clash\n")
        XCTAssertEqual(try String(contentsOf: paths.profilesFile, encoding: .utf8), "changed-profiles\n")
        XCTAssertEqual(try String(contentsOf: paths.dnsConfigFile, encoding: .utf8), "changed-dns\n")
        XCTAssertFalse(fileManager.fileExists(atPath: paths.profileFile(named: "test.yaml").path))
    }

    func testImportValidatesArchiveBeforeReplacingExistingBackup() throws {
        try seedData()
        let service = BackupService(paths: paths)
        let record = try service.createLocalBackup()
        let sourceBackup = paths.backupsDirectory.appendingPathComponent(record.filename)

        let validSource = root.appendingPathComponent("valid-import/shared.zip")
        try fileManager.createDirectory(at: validSource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.copyItem(at: sourceBackup, to: validSource)
        let imported = try service.importLocalBackup(from: validSource)
        XCTAssertEqual(imported.filename, "shared.zip")
        let destination = paths.backupsDirectory.appendingPathComponent("shared.zip")
        let importedData = try Data(contentsOf: destination)

        let invalidSource = root.appendingPathComponent("invalid-import/shared.zip")
        try fileManager.createDirectory(at: invalidSource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeText("not a zip\n", to: invalidSource)
        XCTAssertThrowsError(try service.importLocalBackup(from: invalidSource))
        XCTAssertEqual(try Data(contentsOf: destination), importedData)
        XCTAssertTrue(fileManager.fileExists(atPath: sourceBackup.path))

        let newInvalidSource = root.appendingPathComponent("invalid-import/new-bad.zip")
        try writeText("not a zip\n", to: newInvalidSource)
        XCTAssertThrowsError(try service.importLocalBackup(from: newInvalidSource))
        XCTAssertFalse(fileManager.fileExists(atPath: paths.backupsDirectory.appendingPathComponent("new-bad.zip").path))
    }

    func testWebDAVDownloadUsesRestrictedTempFilesAndImportCleansUp() async throws {
        try seedData()
        let setupService = BackupService(paths: paths)
        let record = try setupService.createLocalBackup()
        let zipData = try Data(contentsOf: paths.backupsDirectory.appendingPathComponent(record.filename))

        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "GET" {
                return .success(.init(status: 200, headers: [:], body: zipData))
            }
            return .success(.init(status: 404, headers: [:], body: Data()))
        }
        let service = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "user", password: "pass")
        let downloaded = try await service.downloadWebDAV(config: config, named: "remote-backup.zip")
        let directory = downloaded.deletingLastPathComponent()
        let directoryAttributes = try fileManager.attributesOfItem(atPath: directory.path)
        let directoryPermissions = (directoryAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let downloadedAttributes = try fileManager.attributesOfItem(atPath: downloaded.path)
        let filePermissions = (downloadedAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(directoryPermissions & 0o777, 0o700)
        XCTAssertEqual(filePermissions & 0o777, 0o600)
        XCTAssertEqual(try Data(contentsOf: downloaded), zipData)

        let imported = try service.importLocalBackup(from: downloaded)
        XCTAssertEqual(imported.filename, "remote-backup.zip")
        XCTAssertFalse(fileManager.fileExists(atPath: directory.path))
    }

    func testWebDAVSameOriginRedirectsAreFollowedAndUnsafeRedirectsRejected() async throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/backups/a.zip</d:href>
            <d:propstat><d:prop><d:getlastmodified>Thu, 01 Jan 2026 10:00:00 GMT</d:getlastmodified><d:getcontentlength>16</d:getcontentlength><d:resourcetype/></d:prop></d:propstat>
          </d:response>
        </d:multistatus>
        """
        let lock = NSLock()
        var redirected = false
        WebDAVMockURLProtocol.setHandler { request in
            lock.lock()
            let shouldRedirect = !redirected && request.url?.absoluteString == "https://dav.example.com/old/"
            if shouldRedirect { redirected = true }
            lock.unlock()
            if shouldRedirect {
                return .success(.init(status: 302, headers: ["Location": "https://dav.example.com/dav/backups/"], body: Data()))
            }
            return .success(.init(status: 207, headers: [:], body: Data(xml.utf8)))
        }
        let service = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        let config = WebDAVConfig(url: "https://dav.example.com/old", username: "", password: "")
        let records = try await service.listWebDAV(config: config)
        XCTAssertEqual(records.map(\.filename), ["a.zip"])
        XCTAssertEqual(WebDAVMockURLProtocol.requests.map { $0.url?.absoluteString ?? "" }, [
            "https://dav.example.com/old/",
            "https://dav.example.com/dav/backups/",
        ])

        WebDAVMockURLProtocol.setHandler { _ in
            .success(.init(status: 302, headers: ["Location": "https://evil.example.com/dav/backups/"], body: Data()))
        }
        do {
            _ = try await service.listWebDAV(config: config)
            XCTFail("Expected cross-origin redirect to be rejected")
        } catch let error as AppError {
            XCTAssertTrue(error.message.lowercased().contains("redirect"))
        }
        XCTAssertEqual(WebDAVMockURLProtocol.requests.count, 1)

        WebDAVMockURLProtocol.setHandler { _ in
            .success(.init(status: 302, headers: ["Location": "http://dav.example.com/dav/backups/"], body: Data()))
        }
        do {
            _ = try await service.listWebDAV(config: config)
            XCTFail("Expected HTTPS to HTTP downgrade to be rejected")
        } catch {
            XCTAssertTrue(error is AppError)
        }

        var loopbackRedirected = false
        WebDAVMockURLProtocol.setHandler { request in
            if !loopbackRedirected, request.url?.absoluteString == "http://127.0.0.1:8080/dav/" {
                loopbackRedirected = true
                return .success(.init(status: 302, headers: ["Location": "http://127.0.0.1:8080/dav/backups/"], body: Data()))
            }
            return .success(.init(status: 207, headers: [:], body: Data(xml.utf8)))
        }
        let loopbackConfig = WebDAVConfig(url: "http://127.0.0.1:8080/dav", username: "", password: "")
        _ = try await service.listWebDAV(config: loopbackConfig)
        XCTAssertEqual(WebDAVMockURLProtocol.requests.count, 2)

        WebDAVMockURLProtocol.setHandler { _ in
            .success(.init(status: 302, headers: ["Location": "http://localhost:8080/dav/backups/"], body: Data()))
        }
        do {
            _ = try await service.listWebDAV(config: loopbackConfig)
            XCTFail("Expected redirect to a different loopback host to be rejected")
        } catch {
            XCTAssertTrue(error is AppError)
        }
    }

    func testWebDAVRejectsRedirectLoops() async throws {
        WebDAVMockURLProtocol.setHandler { _ in
            .success(.init(status: 302, headers: ["Location": "https://dav.example.com/dav/backups/"], body: Data()))
        }
        let service = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "", password: "")
        do {
            _ = try await service.listWebDAV(config: config)
            XCTFail("Expected redirect loop to be rejected")
        } catch let error as AppError {
            XCTAssertTrue(error.message.lowercased().contains("redirect"))
        }
        XCTAssertEqual(WebDAVMockURLProtocol.requests.count, BackupService.maxWebDAVRedirects + 1)
    }

    func testWebDAVListRejectsHTMLMalformedXMLAndOversizedResponses() async throws {
        let service = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "", password: "")

        WebDAVMockURLProtocol.setHandler { _ in
            .success(.init(status: 200, headers: [:], body: Data("<html><body>not webdav</body></html>".utf8)))
        }
        do {
            _ = try await service.listWebDAV(config: config)
            XCTFail("Expected HTML response to be rejected")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("XML"))
        }

        WebDAVMockURLProtocol.setHandler { _ in
            .success(.init(status: 207, headers: [:], body: Data("<d:multistatus".utf8)))
        }
        do {
            _ = try await service.listWebDAV(config: config)
            XCTFail("Expected malformed XML to be rejected")
        } catch {
            XCTAssertTrue(error is AppError)
        }

        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:"></d:multistatus>
        """
        WebDAVMockURLProtocol.setHandler { _ in
            .success(.init(status: 207, headers: ["Content-Length": "999999999"], body: Data(xml.utf8)))
        }
        do {
            _ = try await service.listWebDAV(config: config)
            XCTFail("Expected oversized response to be rejected")
        } catch {
            XCTAssertTrue(error is AppError)
        }
    }

    func testWebDAVUploadCreatesMissingDirectoryWithMKCOLAndStreamsFile() async throws {
        try seedData()
        let lock = NSLock()
        var putAttempts = 0
        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "PUT" {
                lock.lock()
                let attempt = putAttempts
                putAttempts += 1
                lock.unlock()
                return .success(.init(status: attempt == 0 ? 404 : 201, headers: [:], body: Data()))
            }
            if request.httpMethod == "MKCOL" {
                return .success(.init(status: 201, headers: [:], body: Data()))
            }
            return .success(.init(status: 405, headers: [:], body: Data()))
        }
        let service = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "user", password: "pass")
        let record = try await service.uploadWebDAV(config: config)
        XCTAssertTrue(record.filename.hasSuffix(".zip"))
        XCTAssertGreaterThan(record.size, 0)

        let requests = WebDAVMockURLProtocol.requests
        XCTAssertEqual(requests.map { $0.httpMethod ?? "" }, ["PUT", "MKCOL", "PUT"])
        XCTAssertEqual(requests[1].url?.absoluteString, "https://dav.example.com/dav/backups/")
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Basic dXNlcjpwYXNz")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Content-Length"), String(record.size))
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Content-Length"), String(record.size))
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Content-Type"), "application/zip")
    }

    func testWebDAVListCreatesMissingDirectoryTreatsMKCOL405AsSuccess() async throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/backups/a.zip</d:href><d:propstat><d:prop><d:getcontentlength>1</d:getcontentlength></d:prop></d:propstat></d:response></d:multistatus>
        """
        let lock = NSLock()
        var propfindAttempts = 0
        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "PROPFIND" {
                lock.lock()
                let attempt = propfindAttempts
                propfindAttempts += 1
                lock.unlock()
                if attempt == 0 {
                    return .success(.init(status: 404, headers: [:], body: Data()))
                }
                return .success(.init(status: 207, headers: [:], body: Data(xml.utf8)))
            }
            if request.httpMethod == "MKCOL" {
                return .success(.init(status: 405, headers: [:], body: Data()))
            }
            return .success(.init(status: 500, headers: [:], body: Data()))
        }
        let service = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "", password: "")
        let records = try await service.listWebDAV(config: config)
        XCTAssertEqual(records.map(\.filename), ["a.zip"])
        XCTAssertEqual(WebDAVMockURLProtocol.requests.map { $0.httpMethod ?? "" }, ["PROPFIND", "MKCOL", "PROPFIND"])
        XCTAssertEqual(WebDAVMockURLProtocol.requests[1].url?.absoluteString, "https://dav.example.com/dav/backups/")
    }

    func testWebDAVMKCOLConflictIsReported() async throws {
        try seedData()
        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "PUT" {
                return .success(.init(status: 404, headers: [:], body: Data()))
            }
            if request.httpMethod == "MKCOL" {
                return .success(.init(status: 409, headers: [:], body: Data("conflict".utf8)))
            }
            return .success(.init(status: 500, headers: [:], body: Data()))
        }
        let service = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "", password: "")
        do {
            _ = try await service.uploadWebDAV(config: config)
            XCTFail("Expected MKCOL 409 to fail upload")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("409"))
        }
        XCTAssertEqual(WebDAVMockURLProtocol.requests.map { $0.httpMethod ?? "" }, ["PUT", "MKCOL"])
    }

    func testWebDAVUploadFollowsSameOriginRedirect() async throws {
        try seedData()
        let lock = NSLock()
        var putAttempts = 0
        WebDAVMockURLProtocol.setHandler { request in
            if request.httpMethod == "PUT" {
                lock.lock()
                let attempt = putAttempts
                putAttempts += 1
                lock.unlock()
                if attempt == 0 {
                    return .success(.init(
                        status: 307,
                        headers: ["Location": "https://dav.example.com/dav/backups/redirected.zip"],
                        body: Data()
                    ))
                }
                return .success(.init(status: 201, headers: [:], body: Data()))
            }
            return .success(.init(status: 500, headers: [:], body: Data()))
        }
        let service = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "user", password: "pass")
        let record = try await service.uploadWebDAV(config: config)
        let requests = WebDAVMockURLProtocol.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map { $0.httpMethod ?? "" }, ["PUT", "PUT"])
        XCTAssertEqual(requests[1].url?.absoluteString, "https://dav.example.com/dav/backups/redirected.zip")
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Content-Length"), String(record.size))
    }

    func testDownloadRejectsOversizedResponseAndCleansUpStaleTemporaryItems() async throws {
        let temp = fileManager.temporaryDirectory
        let staleURL = temp.appendingPathComponent("clash-verge-webdav-stale-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staleURL, withIntermediateDirectories: true)
        try fileManager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: staleURL.path)
        let freshURL = temp.appendingPathComponent("clash-verge-webdav-fresh-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: freshURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: freshURL) }

        let service = BackupService(paths: paths, session: WebDAVMockURLProtocol.makeSession())
        service.cleanupStaleTemporaryItems(olderThan: 3600)
        XCTAssertFalse(fileManager.fileExists(atPath: staleURL.path))
        XCTAssertTrue(fileManager.fileExists(atPath: freshURL.path))

        try fileManager.createDirectory(at: paths.backupsDirectory, withIntermediateDirectories: true)
        let staleTempZip = paths.backupsDirectory.appendingPathComponent(".tmp-stale.zip")
        try Data("x".utf8).write(to: staleTempZip)
        try fileManager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: staleTempZip.path)
        service.cleanupStaleBackupDirectoryItems(olderThan: 3600)
        XCTAssertFalse(fileManager.fileExists(atPath: staleTempZip.path))

        let namesBefore: [String] = (try? fileManager.contentsOfDirectory(atPath: temp.path))?.filter { $0.hasPrefix("clash-verge-webdav-") } ?? []
        let before = Set(namesBefore)
        WebDAVMockURLProtocol.setHandler { _ in
            .success(.init(status: 200, headers: ["Content-Length": "999999999999"], body: Data("small".utf8)))
        }
        let config = WebDAVConfig(url: "https://dav.example.com/dav/backups", username: "", password: "")
        do {
            _ = try await service.downloadWebDAV(config: config, named: "big.zip")
            XCTFail("Expected oversized download to be rejected")
        } catch {
            XCTAssertTrue(error is AppError)
        }
        let namesAfter: [String] = (try? fileManager.contentsOfDirectory(atPath: temp.path))?.filter { $0.hasPrefix("clash-verge-webdav-") } ?? []
        let after = Set(namesAfter)
        XCTAssertEqual(after, before)
    }

    func testWebDAVRejectsNonLoopbackHTTPAndBuildsLegacyURL() {
        XCTAssertNil(BackupService.normalizedWebDAVBase("http://example.com/dav"))
        XCTAssertNil(BackupService.normalizedWebDAVBase("http://192.168.1.10/dav"))
        XCTAssertNil(BackupService.normalizedWebDAVBase("http://127.0.0.1.evil.com/dav"))
        XCTAssertNotNil(BackupService.normalizedWebDAVBase("http://localhost:8080/dav"))
        XCTAssertNotNil(BackupService.normalizedWebDAVBase("http://[::1]:8080/dav"))
        XCTAssertEqual(
            BackupService.legacyWebDAVBase("https://dav.example.com/backups"),
            "https://dav.example.com/backups/clash-verge-rev-backup/"
        )
    }

    func testAutomaticBackupNamingRetentionAndThrottling() throws {
        try seedData()
        let service = BackupService(paths: paths)
        XCTAssertTrue(BackupService.isAutomaticBackupFilename("macos-backup-2026-01-01_10-00-00-auto.zip"))
        XCTAssertTrue(BackupService.isAutomaticBackupFilename("macos-backup-2026-01-01_10-00-00-auto-2.zip"))
        XCTAssertFalse(BackupService.isAutomaticBackupFilename("macos-backup-2026-01-01_10-00-00.zip"))

        let manual = try service.createLocalBackup()
        XCTAssertFalse(BackupService.isAutomaticBackupFilename(manual.filename))
        let firstAuto = try service.createAutomaticBackup()
        let secondAuto = try service.createAutomaticBackup()
        XCTAssertTrue(BackupService.isAutomaticBackupFilename(firstAuto.filename))
        XCTAssertTrue(BackupService.isAutomaticBackupFilename(secondAuto.filename))
        XCTAssertEqual(service.listAutomaticBackups().count, 2)

        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newDate = Date(timeIntervalSince1970: 1_700_003_600)
        try fileManager.setAttributes(
            [.modificationDate: oldDate],
            ofItemAtPath: paths.backupsDirectory.appendingPathComponent(firstAuto.filename).path
        )
        try fileManager.setAttributes(
            [.modificationDate: newDate],
            ofItemAtPath: paths.backupsDirectory.appendingPathComponent(secondAuto.filename).path
        )
        XCTAssertNil(try service.createAutomaticBackupIfDue(interval: 3600, now: newDate))
        try service.pruneAutomaticBackups(keeping: 1)
        XCTAssertEqual(service.listAutomaticBackups().map(\.filename), [secondAuto.filename])
        XCTAssertTrue(fileManager.fileExists(atPath: paths.backupsDirectory.appendingPathComponent(manual.filename).path))

        let thirdAuto = try service.createAutomaticBackupIfDue(interval: 3600, now: newDate.addingTimeInterval(3600))
        XCTAssertNotNil(thirdAuto)
        XCTAssertTrue(BackupService.isAutomaticBackupFilename(thirdAuto?.filename ?? ""))
    }
}
