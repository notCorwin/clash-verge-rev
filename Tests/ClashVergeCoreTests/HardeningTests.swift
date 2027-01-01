import XCTest
import Foundation
@testable import ClashVergeCore

final class HardeningTests: XCTestCase {
    func testOversizedUsageMetadataIsClampedAndSafeToSum() throws {
        let headers = [
            "Subscription-Userinfo": "upload=9223372036854775807; download=9223372036854775807; total=9223372036854775807; expire=9223372036854775807",
        ]
        let result = try SubscriptionDecoder.decode(
            data: Data("proxies: []\nrules: []\n".utf8),
            headers: headers,
            url: URL(string: "https://example.com/sub")!
        )
        let extra = try XCTUnwrap(result.extra)
        XCTAssertEqual(extra.upload, ProfileExtra.maxUsageValue)
        XCTAssertEqual(extra.download, ProfileExtra.maxUsageValue)
        XCTAssertEqual(extra.total, ProfileExtra.maxUsageValue)
        XCTAssertEqual(extra.expire, ProfileExtra.maxExpireValue)
        let sum = extra.upload.addingReportingOverflow(extra.download)
        XCTAssertFalse(sum.overflow)
        XCTAssertGreaterThanOrEqual(sum.partialValue, 0)
        let difference = extra.total.subtractingReportingOverflow(extra.download)
        XCTAssertFalse(difference.overflow)

        let fromYAML = ProfileExtra(yaml: try YAMLValue.parse("upload: 9223372036854775807\ndownload: 9223372036854775807\ntotal: 9223372036854775807\nexpire: 9223372036854775807\n"))
        XCTAssertEqual(fromYAML.upload, ProfileExtra.maxUsageValue)
        XCTAssertEqual(fromYAML.expire, ProfileExtra.maxExpireValue)
    }

    func testVergeConfigClampsBackupInterval() {
        let config = VergeConfig(yaml: try? YAMLValue.parse("auto_backup_interval_hours: 9223372036854775807\n"))
        XCTAssertEqual(config.autoBackupIntervalHours, 24 * 365)
        let negative = VergeConfig(yaml: try? YAMLValue.parse("auto_backup_interval_hours: -5\n"))
        XCTAssertEqual(negative.autoBackupIntervalHours, 1)
    }

    func testArchiveEntryValidationRejectsControlCharacters() {
        XCTAssertFalse(BackupService.isSafeArchiveEntry("profiles/evil\nname.yaml"))
        XCTAssertFalse(BackupService.isSafeArchiveEntry("profiles/evil\rname.yaml"))
        XCTAssertFalse(BackupService.isSafeArchiveEntry("profiles/evil\u{7F}name.yaml"))
        XCTAssertTrue(BackupService.isSafeArchiveEntry("profiles/good-name.yaml"))
    }

    func testProfileServiceRestoreModeBlocksWritesUntilExited() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("restore-mode-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConfigStore(paths: AppPaths(home: root, isDevelopment: true))
        try store.bootstrap()
        let service = ProfileService(store: store)
        let item = try await service.createLocal(name: "Original")
        await service.enterRestoreMode()
        do {
            try await service.saveFile(uid: item.uid, contents: "proxies: []\n")
            XCTFail("saveFile must be rejected during restore")
        } catch let error as ProfileServiceError {
            XCTAssertEqual(error, .restoreInProgress)
        }
        do {
            _ = try await service.globalCompanion(.merge)
            XCTFail("globalCompanion must not mutate profiles.yaml during restore")
        } catch let error as ProfileServiceError {
            XCTAssertEqual(error, .restoreInProgress)
        }
        // Reads/reloads remain available during restore.
        let snapshot = await service.reload()
        XCTAssertEqual(snapshot.current, item.uid)
        await service.exitRestoreMode()
        try await service.saveFile(uid: item.uid, contents: "proxies: []\nrules: []\n")
    }

    func testRestoreModeBlocksEveryMutatorWithoutChangingDiskOrMemory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("restore-barrier-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConfigStore(paths: AppPaths(home: root, isDevelopment: true))
        try store.bootstrap()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MihomoMockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = ProfileService(store: store, fetcher: SubscriptionFetcher(session: session))

        MihomoMockURLProtocol.handler = { request in
            let body = "proxies:\n  - name: Remote Node\n    type: ss\n    server: example.com\n    port: 443\n    cipher: aes-128-gcm\n    password: secret\nrules:\n  - MATCH,DIRECT\n"
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(body.utf8))
        }
        defer { MihomoMockURLProtocol.handler = nil }

        let first = try await service.createLocal(name: "First")
        let second = try await service.createLocal(name: "Second")
        let importFile = root.appendingPathComponent("import.yaml")
        try "proxies: []\nrules: []\n".write(to: importFile, atomically: true, encoding: .utf8)
        let mergeUID = try XCTUnwrap(first.option?.merge)

        let before = await service.snapshot()
        let profilesBefore = try String(contentsOf: store.paths.profilesFile, encoding: .utf8)
        let firstBodyBefore = try await service.readFile(uid: first.uid)
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: store.paths.profilesDirectory.path).sorted()

        await service.enterRestoreMode()

        func expectRestore(_ label: String, _ operation: () async throws -> Void) async {
            do {
                try await operation()
                XCTFail("\(label) must be rejected during restore")
            } catch let error as ProfileServiceError {
                XCTAssertEqual(error, .restoreInProgress, label)
            } catch {
                XCTFail("\(label): unexpected error \(error)")
            }
        }

        await expectRestore("importRemote") { _ = try await service.importRemote(urlString: "https://example.com/sub") }
        await expectRestore("createLocal") { _ = try await service.createLocal(name: "Blocked") }
        await expectRestore("importLocal") { _ = try await service.importLocal(fileURL: importFile) }
        await expectRestore("updateRemote") { _ = try await service.updateRemote(uid: first.uid) }
        await expectRestore("setCurrent") { _ = try await service.setCurrent(uid: second.uid) }
        await expectRestore("patch") { _ = try await service.patch(uid: first.uid, name: "Changed") }
        await expectRestore("delete") { _ = try await service.delete(uid: first.uid) }
        await expectRestore("reorder") { _ = try await service.reorder(uid: first.uid, before: second.uid) }
        await expectRestore("move") { _ = try await service.move(uid: first.uid, toUserIndex: 1) }
        await expectRestore("ensureCompanions") { _ = try await service.ensureCompanions(for: first.uid) }
        await expectRestore("companion") { _ = try await service.companion(for: first.uid, kind: .merge) }
        await expectRestore("globalCompanion") { _ = try await service.globalCompanion(.merge) }
        await expectRestore("saveFile") { try await service.saveFile(uid: first.uid, contents: "proxies: []\n") }
        await expectRestore("saveRawFile") { try await service.saveRawFile(uid: mergeUID, contents: "dns:\n  enable: true\n") }
        await expectRestore("recordSelection") { _ = try await service.recordSelection(uid: first.uid, group: "Proxy", node: "Node") }

        let updateAllResult = await service.updateAll()
        XCTAssertTrue(updateAllResult.isEmpty)
        let dueDuringRestore = await service.profilesDueForUpdate(now: Date().addingTimeInterval(365 * 24 * 3_600))
        XCTAssertTrue(dueDuringRestore.isEmpty)

        let after = await service.snapshot()
        XCTAssertEqual(after, before)
        let profilesAfter = try String(contentsOf: store.paths.profilesFile, encoding: .utf8)
        XCTAssertEqual(profilesAfter, profilesBefore)
        let firstBodyAfter = try await service.readFile(uid: first.uid)
        XCTAssertEqual(firstBodyAfter, firstBodyBefore)
        let filesAfter = try FileManager.default.contentsOfDirectory(atPath: store.paths.profilesDirectory.path).sorted()
        XCTAssertEqual(filesAfter, filesBefore)

        await service.exitRestoreMode()
        try await service.saveFile(uid: first.uid, contents: "proxies: []\nrules: []\n")
    }

    func testProfileRollbackRestoresOwnerOnlyPermissionsWhenProfilesSaveFails() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-rollback-perm-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(home: root, isDevelopment: true)
        let store = ConfigStore(paths: paths)
        try store.bootstrap()
        let service = ProfileService(store: store)
        let item = try await service.createLocal(name: "Original")
        let file = try XCTUnwrap(item.file)
        let profileURL = paths.profileFile(named: file)
        let original = try String(contentsOf: profileURL, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: profileURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.profilesDirectory.path)

        let backupProfiles = root.appendingPathComponent("profiles.yaml.bak")
        try FileManager.default.moveItem(at: paths.profilesFile, to: backupProfiles)
        let decoy = root.appendingPathComponent("decoy.yaml")
        try "current: decoy\n".write(to: decoy, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: paths.profilesFile, withDestinationURL: decoy)

        do {
            try await service.saveFile(uid: item.uid, contents: "proxies: []\nrules:\n  - MATCH,DIRECT\n")
            XCTFail("Expected profiles.yaml symlink to fail the commit")
        } catch {
            // Expected: the index write fails and the profile file is rolled back.
        }

        XCTAssertEqual(try String(contentsOf: profileURL, encoding: .utf8), original)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: profileURL.path)
        let filePermissions = (fileAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(filePermissions & 0o777, 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: paths.profilesDirectory.path)
        let directoryPermissions = (directoryAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(directoryPermissions & 0o777, 0o700)
    }

    func testUpdateRemoteDoesNotWriteWhenRestoreBeginsDuringFetch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("restore-update-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConfigStore(paths: AppPaths(home: root, isDevelopment: true))
        try store.bootstrap()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MihomoMockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = ProfileService(store: store, fetcher: SubscriptionFetcher(session: session))

        func configBody(_ node: String) -> String {
            "proxies:\n  - name: \(node)\n    type: ss\n    server: example.com\n    port: 443\n    cipher: aes-128-gcm\n    password: secret\nrules:\n  - MATCH,DIRECT\n"
        }
        MihomoMockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(configBody("Initial").utf8))
        }
        defer { MihomoMockURLProtocol.handler = nil }

        let item = try await service.importRemote(urlString: "https://example.com/sub")
        let before = await service.snapshot()
        let bodyBefore = try await service.readFile(uid: item.uid)

        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        MihomoMockURLProtocol.handler = { request in
            started.signal()
            _ = release.wait(timeout: .now() + 5)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(configBody("Updated").utf8))
        }

        let task = Task { try await service.updateRemote(uid: item.uid) }
        guard waitForHardeningSignal(started, timeout: 5) else {
            release.signal()
            XCTFail("update fetch did not start")
            return
        }
        await service.enterRestoreMode()
        release.signal()
        do {
            _ = try await task.value
            XCTFail("updateRemote must not commit while restore mode is active")
        } catch let error as ProfileServiceError {
            XCTAssertEqual(error, .restoreInProgress)
        }
        await service.exitRestoreMode()

        let after = await service.snapshot()
        XCTAssertEqual(after, before)
        let bodyAfter = try await service.readFile(uid: item.uid)
        XCTAssertEqual(bodyAfter, bodyBefore)
        XCTAssertEqual(store.loadProfiles(), before)
        let failure = await service.updateFailure(for: item.uid)
        XCTAssertNil(failure)

        MihomoMockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(configBody("Updated").utf8))
        }
        let updated = try await service.updateRemote(uid: item.uid)
        XCTAssertGreaterThanOrEqual(updated.updated ?? 0, item.updated ?? 0)
        let refreshed = try await service.readFile(uid: item.uid)
        XCTAssertTrue(refreshed.contains("Updated"))
    }

    func testUpdateServiceRateLimitRetryAfterAndSanitizedErrors() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MihomoMockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            MihomoMockURLProtocol.handler = nil
            session.invalidateAndCancel()
        }
        let service = UpdateService(session: session)

        MihomoMockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 429,
                httpVersion: "HTTP/1.1",
                headerFields: ["Retry-After": "120", "Content-Type": "application/json"]
            )!
            return (response, Data("{\"message\":\"rate limited\"}".utf8))
        }
        do {
            _ = try await service.checkForUpdate(currentVersion: "2.6.1")
            XCTFail("expected rate limit error")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("rate limit"))
            XCTAssertTrue(error.message.contains("429"))
            XCTAssertTrue(error.message.contains("120"))
            XCTAssertFalse(error.message.contains("\n"))
        }

        MihomoMockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: ["X-RateLimit-Remaining": "0", "Retry-After": "60"]
            )!
            return (response, Data("forbidden".utf8))
        }
        do {
            _ = try await service.checkForUpdate(currentVersion: "2.6.1")
            XCTFail("expected 403 rate limit error")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("rate limit"))
            XCTAssertTrue(error.message.contains("403"))
            XCTAssertTrue(error.message.contains("60"))
        }

        let longBody = "line1\nline2\t" + String(repeating: "x", count: 500)
        MihomoMockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(longBody.utf8))
        }
        do {
            _ = try await service.checkForUpdate(currentVersion: "2.6.1")
            XCTFail("expected HTTP error")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("HTTP 500"))
            XCTAssertFalse(error.message.contains("\n"))
            XCTAssertTrue(error.message.contains("line1 line2"))
            XCTAssertLessThanOrEqual(error.message.count, 260)
            XCTAssertFalse(error.message.contains(String(repeating: "x", count: 201)))
        }

        XCTAssertEqual(UpdateService.parseRetryAfter("120"), 120)
        XCTAssertNil(UpdateService.parseRetryAfter("not-a-date"))
        XCTAssertNil(UpdateService.parseRetryAfter(""))

        for url in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,hi", "ftp://example.com/release"] {
            let json = """
            {"tag_name":"v2.7.0","name":"x","body":"","html_url":"\(url)"}
            """
            XCTAssertThrowsError(try UpdateService.parseRelease(Data(json.utf8)), "expected rejection for \(url)")
        }
        let httpsRelease = """
        {"tag_name":"v2.7.0","name":"x","body":"","html_url":"https://example.com/release"}
        """
        let info = try XCTUnwrap(try UpdateService.parseRelease(Data(httpsRelease.utf8)))
        XCTAssertEqual(info.htmlURL.absoluteString, "https://example.com/release")
    }
}

private func waitForHardeningSignal(_ semaphore: DispatchSemaphore, timeout: TimeInterval) -> Bool {
    semaphore.wait(timeout: .now() + timeout) == .success
}
