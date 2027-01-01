import Darwin
import Foundation
import XCTest
@testable import ClashVergeCore

private final class MockURLProtocol: URLProtocol {
    struct Stub {
        let statusCode: Int
        let body: Data
    }

    private static let lock = NSLock()
    private static var stub: Stub?
    private static var capturedRequest: URLRequest?

    static func set(_ stub: Stub?) {
        lock.lock()
        self.stub = stub
        capturedRequest = nil
        lock.unlock()
    }

    static var lastRequest: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return capturedRequest
    }

    private static func currentStub() -> Stub? {
        lock.lock()
        defer { lock.unlock() }
        return stub
    }

    private static func capture(_ request: URLRequest) {
        lock.lock()
        capturedRequest = request
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.capture(request)
        guard let stub = Self.currentStub(),
              let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: stub.statusCode,
                  httpVersion: "HTTP/1.1",
                  headerFields: [
                      "Content-Type": "application/json",
                      "Content-Length": "\(stub.body.count)",
                  ]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class ServicesMiscTests: XCTestCase {
    private let fileManager = FileManager.default

    private func makeTemporaryDirectory(_ label: String) throws -> URL {
        let url = fileManager.temporaryDirectory.appendingPathComponent("clash-verge-\(label)-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - LaunchAtLogin

    func testLaunchAgentPlistIsValidPropertyList() throws {
        let plist = LaunchAgentPlist.make(
            bundleID: "io.github.clash-verge-rev.clash-verge-rev",
            executablePath: "/Applications/Clash Verge.app/Contents/MacOS/ClashVerge",
            labelSuffix: "login"
        )
        let data = Data(plist.utf8)
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dictionary = try XCTUnwrap(object as? [String: Any])
        XCTAssertEqual(dictionary["Label"] as? String, "io.github.clash-verge-rev.clash-verge-rev.login")
        XCTAssertEqual(dictionary["ProgramArguments"] as? [String], ["/Applications/Clash Verge.app/Contents/MacOS/ClashVerge"])
        XCTAssertEqual(dictionary["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(dictionary["KeepAlive"] as? Bool, nil)
    }

    func testLaunchAgentPlistEscapesXML() throws {
        let path = "/Users/a&b/<App> \"Quoted\"/Contents/MacOS/Clash"
        let plist = LaunchAgentPlist.make(bundleID: "io.example.test", executablePath: path)
        let object = try PropertyListSerialization.propertyList(from: Data(plist.utf8), options: [], format: nil)
        let dictionary = try XCTUnwrap(object as? [String: Any])
        XCTAssertEqual(dictionary["Label"] as? String, "io.example.test")
        XCTAssertEqual(dictionary["ProgramArguments"] as? [String], [path])
        XCTAssertEqual(dictionary["RunAtLoad"] as? Bool, true)
        XCTAssertFalse(plist.contains("<App>"))
        XCTAssertTrue(plist.contains("&amp;"))
    }

    func testLaunchAtLoginServiceManagesPlistInInjectedHome() throws {
        let home = try makeTemporaryDirectory("launch-home")
        defer { try? fileManager.removeItem(at: home) }

        let service = LaunchAtLoginService(
            homeDirectory: home,
            useServiceManagement: false,
            bundleID: "io.example.launch-test",
            executablePath: "/tmp/Example App"
        )
        let expectedURL = home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("io.example.launch-test.plist")
        XCTAssertEqual(service.launchAgentURL.standardizedFileURL, expectedURL.standardizedFileURL)
        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(fileManager.fileExists(atPath: expectedURL.path))

        try service.setEnabled(true)
        XCTAssertTrue(service.isEnabled)
        XCTAssertTrue(fileManager.fileExists(atPath: expectedURL.path))

        let data = try Data(contentsOf: expectedURL)
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dictionary = try XCTUnwrap(object as? [String: Any])
        XCTAssertEqual(dictionary["Label"] as? String, "io.example.launch-test")
        XCTAssertEqual(dictionary["ProgramArguments"] as? [String], ["/tmp/Example App"])
        XCTAssertEqual(dictionary["RunAtLoad"] as? Bool, true)

        // Only the injected temp directory was touched.
        XCTAssertFalse(fileManager.fileExists(atPath: fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/io.example.launch-test.plist").path))

        try service.setEnabled(false)
        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(fileManager.fileExists(atPath: expectedURL.path))

        // Disabling again is idempotent.
        try service.setEnabled(false)
        XCTAssertFalse(service.isEnabled)
    }

    func testLaunchAgentFilenameMatchesLabelWithSuffix() throws {
        let home = try makeTemporaryDirectory("launch-suffix-home")
        defer { try? fileManager.removeItem(at: home) }

        let service = LaunchAtLoginService(
            homeDirectory: home,
            useServiceManagement: false,
            bundleID: "io.example.launch-suffix",
            executablePath: "/tmp/Example App",
            labelSuffix: "login"
        )
        let expectedURL = home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("io.example.launch-suffix.login.plist")
        XCTAssertEqual(service.launchAgentURL.standardizedFileURL, expectedURL.standardizedFileURL)

        try service.setEnabled(true)
        XCTAssertTrue(service.isEnabled)
        XCTAssertTrue(fileManager.fileExists(atPath: expectedURL.path))
        let contents = try XCTUnwrap(LaunchAgentPlist.parse(try Data(contentsOf: expectedURL)))
        XCTAssertEqual(contents.label, "io.example.launch-suffix.login")
        XCTAssertEqual(contents.programArguments, ["/tmp/Example App"])
        XCTAssertEqual(contents.runAtLoad, true)

        try service.setEnabled(false)
        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(fileManager.fileExists(atPath: expectedURL.path))
    }

    func testLaunchAgentOwnershipValidation() {
        let contents = LaunchAgentPlist.parse(LaunchAgentPlist.make(
            bundleID: "io.example.app",
            executablePath: "/Applications/Example.app/Contents/MacOS/Example"
        ))
        let parsed = try? XCTUnwrap(contents)
        XCTAssertNotNil(parsed)
        guard let valid = parsed else { return }
        XCTAssertTrue(LaunchAtLoginService.legacyLaunchAgentBelongsToApplication(
            valid,
            bundleID: "io.example.app",
            executablePath: "/Applications/Example.app/Contents/MacOS/Example"
        ))
        // Relocated app bundle with the same executable name is still ours.
        XCTAssertTrue(LaunchAtLoginService.legacyLaunchAgentBelongsToApplication(
            valid,
            bundleID: "io.example.app",
            executablePath: "/Users/me/Applications/Example.app/Contents/MacOS/Example"
        ))
        // Exact matching refuses moved paths.
        XCTAssertFalse(LaunchAtLoginService.legacyLaunchAgentBelongsToApplication(
            valid,
            bundleID: "io.example.app",
            executablePath: "/Users/me/Applications/Example.app/Contents/MacOS/Example",
            requireExactExecutable: true
        ))
        XCTAssertFalse(LaunchAtLoginService.legacyLaunchAgentBelongsToApplication(
            valid,
            bundleID: "com.other.app",
            executablePath: "/Applications/Example.app/Contents/MacOS/Example"
        ))
        XCTAssertFalse(LaunchAtLoginService.legacyLaunchAgentBelongsToApplication(
            valid,
            bundleID: "io.example.app",
            executablePath: "/Applications/Other.app/Contents/MacOS/Other"
        ))
        XCTAssertNil(LaunchAgentPlist.parse("not a plist"))
    }

    func testLaunchAtLoginIsEnabledValidatesPlistAndCleansLegacyDevelopmentAgent() throws {
        let home = try makeTemporaryDirectory("launch-legacy-home")
        defer { try? fileManager.removeItem(at: home) }
        let launchAgents = home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
        try fileManager.createDirectory(at: launchAgents, withIntermediateDirectories: true)

        let service = LaunchAtLoginService(
            homeDirectory: home,
            useServiceManagement: false,
            bundleID: "io.example.launch-legacy",
            executablePath: "/tmp/Example App"
        )

        // A foreign/malformed plist at our URL is not reported as enabled.
        let foreign = LaunchAgentPlist.make(bundleID: "com.other.app", executablePath: "/tmp/Other")
        try Data(foreign.utf8).write(to: service.launchAgentURL)
        XCTAssertFalse(service.isEnabled)
        try Data("garbage".utf8).write(to: service.launchAgentURL)
        XCTAssertFalse(service.isEnabled)

        // Old development builds polluted the release bundle identifier's plist.
        let releaseLegacyURL = launchAgents.appendingPathComponent("\(AppPaths.releaseBundleID).plist")
        let foreignRelease = LaunchAgentPlist.make(
            bundleID: AppPaths.releaseBundleID,
            executablePath: "/Applications/Clash Verge.app/Contents/MacOS/ClashVerge"
        )
        try Data(foreignRelease.utf8).write(to: releaseLegacyURL)
        XCTAssertFalse(service.isEnabled)
        XCTAssertTrue(fileManager.fileExists(atPath: releaseLegacyURL.path), "Foreign app plist must not be removed")

        let ownReleaseLegacy = LaunchAgentPlist.make(
            bundleID: AppPaths.releaseBundleID,
            executablePath: "/tmp/Example App"
        )
        try Data(ownReleaseLegacy.utf8).write(to: releaseLegacyURL)
        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(fileManager.fileExists(atPath: releaseLegacyURL.path))

        try service.setEnabled(true)
        XCTAssertTrue(service.isEnabled)
    }

    // MARK: - NetworkInfo

    func testSystemInformationIsPopulated() {
        let info = NetworkInfoService.systemInformation()
        XCTAssertFalse(info.osVersion.isEmpty)
        XCTAssertTrue(info.osVersion.contains("."))
        XCTAssertFalse(info.hostname.isEmpty)
        XCTAssertFalse(info.architecture.isEmpty)
        XCTAssertFalse(info.appVersion.isEmpty)
    }

    func testInterfacesAreUniqueAndWellFormed() {
        let interfaces = NetworkInfoService.interfaces()
        let ids = interfaces.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        for interface in interfaces {
            XCTAssertEqual(interface.id, interface.name)
            XCTAssertFalse(interface.addresses.isEmpty, "Interface \(interface.name) has no addresses")
            XCTAssertNotEqual(interface.name, "lo0")
            XCTAssertEqual(Set(interface.addresses).count, interface.addresses.count)
        }
    }

    func testParsePublicIPPayloads() {
        let ipinfo = """
        {"ip":"203.0.113.9","city":"Tokyo","region":"Tokyo","country":"JP","loc":"35.68,139.76","org":"AS9009 Example ISP","timezone":"Asia/Tokyo"}
        """
        let info = NetworkInfoService.parsePublicIP(Data(ipinfo.utf8))
        XCTAssertEqual(info, PublicIPInfo(
            ip: "203.0.113.9",
            city: "Tokyo",
            region: "Tokyo",
            country: "JP",
            org: "AS9009 Example ISP",
            timezone: "Asia/Tokyo"
        ))

        let ipSB = """
        {"ip":"198.51.100.4","city":"Singapore","region":"Singapore","country":"SG","organization":"Example Cloud","timezone":"Asia/Singapore"}
        """
        let sbInfo = NetworkInfoService.parsePublicIP(Data(ipSB.utf8))
        XCTAssertEqual(sbInfo?.ip, "198.51.100.4")
        XCTAssertEqual(sbInfo?.org, "Example Cloud")
        XCTAssertEqual(sbInfo?.country, "SG")
        XCTAssertEqual(sbInfo?.city, "Singapore")

        XCTAssertNil(NetworkInfoService.parsePublicIP(Data("not json".utf8)))
        XCTAssertNil(NetworkInfoService.parsePublicIP(Data("{}".utf8)))
        XCTAssertNil(NetworkInfoService.parsePublicIP(Data(#"{"ip":""}"#.utf8)))
        XCTAssertNil(NetworkInfoService.parsePublicIP(Data(#"{"city":"Nowhere"}"#.utf8)))

        for invalid in ["not-an-ip", "1.2.3", "999.1.1.1", "203.0.113.9/24", "203.0.113.9 ok", "fe80::1%en0"] {
            XCTAssertFalse(NetworkInfoService.isValidIPAddress(invalid), invalid)
            XCTAssertNil(NetworkInfoService.parsePublicIP(Data(#"{"ip":"\#(invalid)"}"#.utf8)), invalid)
        }
        XCTAssertTrue(NetworkInfoService.isValidIPAddress("203.0.113.9"))
        XCTAssertTrue(NetworkInfoService.isValidIPAddress("2001:db8::1"))
        let oversized = Data(repeating: 0x20, count: NetworkInfoService.maxPublicIPResponseBytes + 1)
        XCTAssertNil(NetworkInfoService.parsePublicIP(oversized))
    }

    func testMacAddressParserUsesSdlLengthForLongInterfaceNames() {
        let name = Array("bridge0".utf8)
        let mac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x01]
        let headerLength = 8
        let total = headerLength + name.count + mac.count
        let storage = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: MemoryLayout<sockaddr_dl>.alignment)
        defer { storage.deallocate() }
        let bytes = storage.assumingMemoryBound(to: UInt8.self)
        for index in 0..<total { bytes[index] = 0 }
        bytes[0] = UInt8(total) // sdl_len
        bytes[1] = UInt8(AF_LINK)
        bytes[5] = UInt8(name.count) // sdl_nlen
        bytes[6] = UInt8(mac.count) // sdl_alen
        for (index, byte) in name.enumerated() { bytes[headerLength + index] = byte }
        for (index, byte) in mac.enumerated() { bytes[headerLength + name.count + index] = byte }

        XCTAssertEqual(
            NetworkInfoService.macAddress(rawLinkLayerAddress: UnsafeRawPointer(storage)),
            "02:00:00:00:00:01"
        )

        bytes[0] = UInt8(total - 1)
        XCTAssertNil(NetworkInfoService.macAddress(rawLinkLayerAddress: UnsafeRawPointer(storage)))

        bytes[0] = UInt8(total)
        bytes[6] = 5
        XCTAssertNil(NetworkInfoService.macAddress(rawLinkLayerAddress: UnsafeRawPointer(storage)))

        bytes[6] = 6
        for index in 0..<6 { bytes[headerLength + name.count + index] = 0 }
        XCTAssertNil(NetworkInfoService.macAddress(rawLinkLayerAddress: UnsafeRawPointer(storage)))
    }

    private func makeMockSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    func testFetchPublicIPOfflineUsesTimeoutAndParsesResponse() async {
        defer { MockURLProtocol.set(nil) }
        MockURLProtocol.set(.init(statusCode: 200, body: Data(#"{"ip":"203.0.113.9","city":"Tokyo"}"#.utf8)))
        let endpoint = URL(string: "https://mock.invalid/geo")!
        let service = NetworkInfoService(session: makeMockSession(), endpoints: [endpoint])
        let info = await service.fetchPublicIP()
        XCTAssertEqual(info?.ip, "203.0.113.9")
        XCTAssertEqual(info?.city, "Tokyo")
        XCTAssertLessThanOrEqual(MockURLProtocol.lastRequest?.timeoutInterval ?? 0, 5)
    }

    func testFetchPublicIPOfflineRejectsOversizedResponseAndInvalidIP() async {
        defer { MockURLProtocol.set(nil) }
        let endpoint = URL(string: "https://mock.invalid/geo")!
        let session = makeMockSession()

        let padding = String(repeating: "a", count: NetworkInfoService.maxPublicIPResponseBytes)
        let largeBody = Data(#"{"ip":"203.0.113.9","padding":"\#(padding)"}"#.utf8)
        MockURLProtocol.set(.init(statusCode: 200, body: largeBody))
        let largeService = NetworkInfoService(session: session, endpoints: [endpoint])
        let largeResult = await largeService.fetchPublicIP()
        XCTAssertNil(largeResult)

        MockURLProtocol.set(.init(statusCode: 200, body: Data(#"{"ip":"not-an-ip"}"#.utf8)))
        let invalidService = NetworkInfoService(session: session, endpoints: [endpoint])
        let invalidResult = await invalidService.fetchPublicIP()
        XCTAssertNil(invalidResult)
    }

    // MARK: - UpdateService

    func testVersionComparison() {
        XCTAssertTrue(UpdateService.isVersion("2.6.1", newerThan: "2.6.0"))
        XCTAssertFalse(UpdateService.isVersion("2.6.0", newerThan: "2.6.1"))
        XCTAssertFalse(UpdateService.isVersion("2.6.1", newerThan: "2.6.1"))
        XCTAssertFalse(UpdateService.isVersion("2.6.1", newerThan: "2.6.2"))

        XCTAssertTrue(UpdateService.isVersion("v2.6.1", newerThan: "2.6.0"))
        XCTAssertFalse(UpdateService.isVersion("v2.6.1", newerThan: "v2.6.1"))

        XCTAssertTrue(UpdateService.isVersion("2.10.0", newerThan: "2.9.9"))
        XCTAssertFalse(UpdateService.isVersion("2.9.9", newerThan: "2.10.0"))

        XCTAssertTrue(UpdateService.isVersion("2.6.1", newerThan: "2.6.1-alpha"))
        XCTAssertFalse(UpdateService.isVersion("2.6.1-alpha", newerThan: "2.6.1"))
        XCTAssertTrue(UpdateService.isVersion("2.6.1-beta", newerThan: "2.6.1-alpha"))
        XCTAssertTrue(UpdateService.isVersion("2.6.1-beta.2", newerThan: "2.6.1-beta.1"))
        XCTAssertTrue(UpdateService.isVersion("2.6.1-alpha.10", newerThan: "2.6.1-alpha.2"))
        XCTAssertTrue(UpdateService.isVersion("2.6.1-alpha.1", newerThan: "2.6.1-alpha"))
        XCTAssertFalse(UpdateService.isVersion("2.6.1-alpha", newerThan: "2.6.1-alpha.1"))

        // Release > prerelease
        XCTAssertTrue(UpdateService.isVersion("2.6.1", newerThan: "2.6.1-rc.1"))
        // Numeric identifiers sort before alphanumeric identifiers
        XCTAssertTrue(UpdateService.isVersion("2.6.1-alpha.beta", newerThan: "2.6.1-alpha.1"))
        // Trailing zero components are equivalent
        XCTAssertFalse(UpdateService.isVersion("2.6", newerThan: "2.6.0"))
        XCTAssertTrue(UpdateService.isVersion("2.7", newerThan: "2.6.9"))
        // Build metadata ignored
        XCTAssertFalse(UpdateService.isVersion("2.6.1+build.5", newerThan: "2.6.1"))
        XCTAssertTrue(UpdateService.isVersion("2.6.2+build.5", newerThan: "2.6.1"))

        // Current native build version comparison: `-native` is a build label, not a prerelease.
        XCTAssertTrue(UpdateService.isVersion("2.6.2", newerThan: "2.6.1-native"))
        XCTAssertFalse(UpdateService.isVersion("2.6.0", newerThan: "2.6.1-native"))
        XCTAssertFalse(UpdateService.isVersion("2.6.1", newerThan: "2.6.1-native"))
        XCTAssertFalse(UpdateService.isVersion("2.6.1-native", newerThan: "2.6.1"))
        XCTAssertTrue(UpdateService.isVersion("2.6.1-native", newerThan: "2.6.1-alpha"))
    }

    func testParseReleaseJSON() throws {
        let json = """
        {
          "tag_name": "v2.7.0",
          "name": "Clash Verge v2.7.0",
          "body": "## Changes\\n- Something new",
          "html_url": "https://github.com/clash-verge-rev/clash-verge-rev/releases/tag/v2.7.0",
          "published_at": "2026-02-01T12:00:00Z",
          "draft": false,
          "prerelease": false,
          "assets": [
            {"name": "notes.txt", "browser_download_url": "https://example.com/notes.txt"},
            {"name": "Clash.Verge_2.7.0_x64.dmg", "browser_download_url": "https://example.com/x64.dmg"},
            {"name": "Clash.Verge_2.7.0_aarch64.dmg", "browser_download_url": "https://example.com/arm64.dmg"}
          ]
        }
        """
        let info = try XCTUnwrap(try UpdateService.parseRelease(Data(json.utf8)))
        XCTAssertEqual(info.version, "2.7.0")
        XCTAssertEqual(info.name, "Clash Verge v2.7.0")
        XCTAssertTrue(info.notes.contains("Something new"))
        XCTAssertEqual(info.htmlURL.absoluteString, "https://github.com/clash-verge-rev/clash-verge-rev/releases/tag/v2.7.0")
        XCTAssertNotNil(info.publishedAt)
        XCTAssertEqual(info.publishedAt?.timeIntervalSince1970, 1_769_947_200)
        XCTAssertEqual(info.downloadURL?.absoluteString, "https://example.com/arm64.dmg")
    }

    func testParseReleaseAssetFallbackAndErrors() throws {
        let zipOnly = """
        {
          "tag_name": "2.8.0",
          "name": "",
          "body": "",
          "html_url": "https://example.com/release",
          "assets": [
            {"name": "app.zip", "browser_download_url": "https://example.com/app.zip"}
          ]
        }
        """
        let zipInfo = try XCTUnwrap(try UpdateService.parseRelease(Data(zipOnly.utf8)))
        XCTAssertEqual(zipInfo.version, "2.8.0")
        XCTAssertEqual(zipInfo.name, "2.8.0")
        XCTAssertEqual(zipInfo.notes, "")
        XCTAssertNil(zipInfo.publishedAt)
        XCTAssertEqual(zipInfo.downloadURL?.absoluteString, "https://example.com/app.zip")

        let noAssets = """
        {"tag_name": "v2.9.0", "name": "No assets", "body": "x", "html_url": "https://example.com/r"}
        """
        let noAssetsInfo = try XCTUnwrap(try UpdateService.parseRelease(Data(noAssets.utf8)))
        XCTAssertNil(noAssetsInfo.downloadURL)

        let draft = """
        {"tag_name": "v3.0.0", "name": "Draft", "body": "", "html_url": "https://example.com/r", "draft": true}
        """
        XCTAssertNil(try UpdateService.parseRelease(Data(draft.utf8)))

        let prerelease = """
        {"tag_name": "v3.0.0-beta.1", "name": "Beta", "body": "", "html_url": "https://example.com/r", "prerelease": true}
        """
        XCTAssertNil(try UpdateService.parseRelease(Data(prerelease.utf8)))

        XCTAssertThrowsError(try UpdateService.parseRelease(Data("not json".utf8)))
        XCTAssertThrowsError(try UpdateService.parseRelease(Data(#"{"tag_name":"v1.0.0"}"#.utf8)))
    }

    // MARK: - Diagnostics

    func testRedactRemovesSecrets() {
        let input = """
        secret: abc123
        webdav_password: hunter2
          password = "letmein"
        normal line stays
        2026-01-01 [INFO] Authorization: Bearer sk-secret-token
        url https://dav.example.com/ https://user:pass@dav.example.com/path
        """
        let output = DiagnosticsService.redact(input)
        XCTAssertFalse(output.contains("abc123"))
        XCTAssertFalse(output.contains("hunter2"))
        XCTAssertFalse(output.contains("letmein"))
        XCTAssertFalse(output.contains("sk-secret-token"))
        XCTAssertFalse(output.contains("user:pass"))
        XCTAssertTrue(output.contains("normal line stays"))
        XCTAssertTrue(output.contains("[REDACTED]"))
        XCTAssertTrue(output.contains("://[REDACTED]@dav.example.com/path"))
    }

    func testRedactCoversQueryParametersPathTokensUserinfoAndStartupScript() {
        let input = """
        https://example.com/api?key=querykey&token=querytoken&auth=queryauth&code=querycode&sig=querysig&pass=querypass&foo=bar
        https://example.com/api/v1/token/pathsecret/rest
        https://example.com/files/AbCdEf1234567890XyZ98765/report.pdf
        https://user:mysecretpass@example.com/private
        startup_script: |
          curl -H "Authorization: Bearer script-token" https://example.com/?token=scriptquery
          echo done
        startup_script: "echo inline-secret"
        """
        let output = DiagnosticsService.redact(input)
        for secret in [
            "querykey", "querytoken", "queryauth", "querycode", "querysig", "querypass",
            "pathsecret", "AbCdEf1234567890XyZ98765", "mysecretpass", "user:mysecretpass",
            "script-token", "scriptquery", "inline-secret", "echo done",
        ] {
            XCTAssertFalse(output.contains(secret), "Secret leaked: \(secret)\n\(output)")
        }
        XCTAssertTrue(output.contains("foo=bar"))
        XCTAssertTrue(output.contains("https://[REDACTED]@example.com/private"))
        XCTAssertTrue(output.contains("/token/[REDACTED]"))
        XCTAssertTrue(output.contains("/files/[REDACTED]/report.pdf"))
        XCTAssertEqual(DiagnosticsService.redact(output), output, "Redaction should be idempotent")
    }

    func testRedactHandlesBlockScalarVariantsShortTokensAndMultilinePlainScalars() {
        let input = """
        startup_script: |2
          echo secret-one
        startup_script: |2- # trailing comment
          echo secret-two
        startup_script: |+2
          echo secret-three
        startup_script: >2-
          echo secret-four
        startup_script: echo secret-five
          secret-five-continuation
        https://example.com/api/aB3dE7f9/rest
        https://example.com/files/QwErTyUiOpAsDfGhJkLzXcVbNm/report
        https://example.com/files/qwertyuiopasdfghjklzxcvbnm/info
        https://example.com/normal/path/static/report.pdf
        """
        let output = DiagnosticsService.redact(input)
        for secret in [
            "secret-one", "secret-two", "secret-three", "secret-four",
            "secret-five", "secret-five-continuation",
        ] {
            XCTAssertFalse(output.contains(secret), "Secret leaked: \(secret)\n\(output)")
        }
        XCTAssertTrue(output.contains("https://example.com/api/[REDACTED]/rest"))
        XCTAssertTrue(output.contains("https://example.com/files/[REDACTED]/report"))
        XCTAssertTrue(output.contains("https://example.com/files/[REDACTED]/info"))
        XCTAssertTrue(output.contains("https://example.com/normal/path/static/report.pdf"))
        XCTAssertEqual(DiagnosticsService.redact(output), output, "Redaction should be idempotent")
    }

    func testMakeReportRedactsCoreLogAndExportWritesOwnerOnlyFile() throws {
        let home = try makeTemporaryDirectory("diag-core-home")
        defer { try? fileManager.removeItem(at: home) }
        let paths = AppPaths(home: home, isDevelopment: true)
        try paths.ensureDirectories()
        try """
        2026-01-01 [INFO] core-normal-line
        2026-01-01 [WARN] fetch https://example.com/api?token=core-secret
        2026-01-01 [INFO] Authorization: Bearer core-bearer
        """.write(to: paths.coreLogFile, atomically: true, encoding: .utf8)

        let desktop = try makeTemporaryDirectory("diag-core-desktop")
        defer { try? fileManager.removeItem(at: desktop) }
        let service = DiagnosticsService(paths: paths, desktopDirectory: desktop)
        let report = service.makeReport(
            coreVersion: nil,
            corePath: nil,
            coreState: "stopped",
            profileCount: 0,
            runningMode: "Rule"
        )
        XCTAssertTrue(report.contains("Recent Core Log"))
        XCTAssertTrue(report.contains("core-normal-line"))
        XCTAssertFalse(report.contains("core-secret"))
        XCTAssertFalse(report.contains("core-bearer"))

        let exported = try service.exportReport("secret: exported-secret\nkeep me\n")
        defer { try? fileManager.removeItem(at: exported) }
        let contents = try String(contentsOf: exported, encoding: .utf8)
        XCTAssertFalse(contents.contains("exported-secret"))
        XCTAssertTrue(contents.contains("keep me"))
        let attributes = try fileManager.attributesOfItem(atPath: exported.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testMakeReportContainsKeyFieldsAndRedactsLogs() throws {
        let home = try makeTemporaryDirectory("diag-home")
        defer { try? fileManager.removeItem(at: home) }
        let paths = AppPaths(home: home, isDevelopment: true)
        try paths.ensureDirectories()

        try "secret: abc123\nwebdav_password: hunter2\nmode: rule\n".write(to: paths.configFile, atomically: true, encoding: .utf8)
        try "mixed-port: 7897\nsecret: topsecret\n".write(to: paths.clashFile, atomically: true, encoding: .utf8)
        try "current: null\n".write(to: paths.profilesFile, atomically: true, encoding: .utf8)
        try "profile-data\n".write(to: paths.profileFile(named: "work.yaml"), atomically: true, encoding: .utf8)

        var logLines: [String] = []
        for index in 1...100 {
            if index == 50 {
                logLines.append("2026-01-01 [INFO] secret: logsecret")
            } else if index == 60 {
                logLines.append("2026-01-01 [INFO] Authorization: Bearer sk-12345")
            } else {
                logLines.append(String(format: "2026-01-01 [INFO] line-%03d", index))
            }
        }
        logLines.append("last-log-line")
        try (logLines.joined(separator: "\n") + "\n").write(to: paths.latestLogFile, atomically: true, encoding: .utf8)

        let desktop = try makeTemporaryDirectory("diag-desktop")
        defer { try? fileManager.removeItem(at: desktop) }
        let service = DiagnosticsService(paths: paths, desktopDirectory: desktop)
        let report = service.makeReport(
            coreVersion: "1.19.1",
            corePath: "/opt/homebrew/bin/mihomo",
            coreState: "running",
            profileCount: 2,
            runningMode: "Rule"
        )

        XCTAssertTrue(report.contains("1.19.1"))
        XCTAssertTrue(report.contains("/opt/homebrew/bin/mihomo"))
        XCTAssertTrue(report.contains("Core State: running"))
        XCTAssertTrue(report.contains("Running Mode: Rule"))
        XCTAssertTrue(report.contains(home.path))
        XCTAssertTrue(report.contains("Profile Count: 2"))
        XCTAssertTrue(report.contains("verge.yaml"))
        XCTAssertTrue(report.contains("verge.yaml") && report.contains("config.yaml") && report.contains("profiles.yaml"))
        XCTAssertTrue(report.contains("profiles/work.yaml"))
        XCTAssertTrue(report.contains("last-log-line"))
        // 101 log lines total; the report keeps only the last 80 (lines 22...100 plus last-log-line).
        XCTAssertTrue(report.contains("line-022"))
        XCTAssertFalse(report.contains("line-021"))
        XCTAssertFalse(report.contains("line-001"))
        XCTAssertTrue(report.contains("[REDACTED]"))

        XCTAssertFalse(report.contains("abc123"))
        XCTAssertFalse(report.contains("hunter2"))
        XCTAssertFalse(report.contains("topsecret"))
        XCTAssertFalse(report.contains("logsecret"))
        XCTAssertFalse(report.contains("sk-12345"))

        // Export to injected directory
        let exported = try service.exportReport(report)
        defer { try? fileManager.removeItem(at: exported) }
        XCTAssertTrue(exported.path.hasPrefix(desktop.path))
        XCTAssertTrue(exported.lastPathComponent.hasPrefix("clash-verge-diagnostics-"))
        XCTAssertTrue(exported.lastPathComponent.hasSuffix(".txt"))
        XCTAssertEqual(try String(contentsOf: exported, encoding: .utf8), report)

        let secondExport = try service.exportReport(report)
        defer { try? fileManager.removeItem(at: secondExport) }
        XCTAssertNotEqual(exported, secondExport)
    }

    func testMakeReportWithoutLogsOrFiles() throws {
        let home = try makeTemporaryDirectory("diag-empty")
        defer { try? fileManager.removeItem(at: home) }
        let paths = AppPaths(home: home.appendingPathComponent("missing"), isDevelopment: true)
        let service = DiagnosticsService(paths: paths)
        let report = service.makeReport(coreVersion: nil, corePath: nil, coreState: "stopped", profileCount: 0, runningMode: "Rule")
        XCTAssertTrue(report.contains("Core Version: unknown"))
        XCTAssertTrue(report.contains("Core Path: not found"))
        XCTAssertTrue(report.contains("Core State: stopped"))
        XCTAssertTrue(report.contains("Profile Count: 0"))
        XCTAssertTrue(report.contains("no application log available") || report.contains("data directory not readable"))
    }

    func testExportReportFallsBackToTemporaryDirectory() throws {
        let bogusDesktop = try makeTemporaryDirectory("diag-file")
        defer { try? fileManager.removeItem(at: bogusDesktop) }
        // Make the "desktop" path a regular file so it cannot be used as a directory.
        let filePath = bogusDesktop.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: filePath)
        let paths = AppPaths(home: try makeTemporaryDirectory("diag-home2"), isDevelopment: true)
        defer { try? fileManager.removeItem(at: paths.home) }
        let service = DiagnosticsService(paths: paths, desktopDirectory: filePath)
        let exported = try service.exportReport("hello report")
        defer { try? fileManager.removeItem(at: exported) }
        XCTAssertTrue(exported.path.hasPrefix(fileManager.temporaryDirectory.path))
        XCTAssertEqual(try String(contentsOf: exported, encoding: .utf8), "hello report")
    }
}
