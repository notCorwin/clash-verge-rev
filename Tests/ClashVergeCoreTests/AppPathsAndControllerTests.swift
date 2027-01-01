import XCTest
import Foundation
import NetworkExtension
import SystemExtensions
@testable import ClashVergeCore
import ClashVergeTunnelShared

final class AppPathsAndControllerTests: XCTestCase {
    func testLocateCorePrefersUserChosenBinaryOverDownloadedBuilds() throws {
        guard ProcessInfo.processInfo.environment["CLASH_VERGE_CORE"] == nil else {
            throw XCTSkip("CLASH_VERGE_CORE is set in the test environment")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-paths-tests-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let paths = AppPaths(home: home, isDevelopment: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: paths.coreDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.downloadedCoresDirectory, withIntermediateDirectories: true)
        let chosen = paths.coreDirectory.appendingPathComponent("mihomo")
        let downloaded = paths.downloadedCoresDirectory.appendingPathComponent("verge-mihomo")
        for url in [chosen, downloaded] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let located = try XCTUnwrap(paths.locateCore(named: "verge-mihomo"))
        XCTAssertEqual(located.resolvingSymlinksInPath().path, chosen.resolvingSymlinksInPath().path)
    }

    func testControllerAddressParsingAndNormalisation() {
        let colonOnly = ClashConfig.parseControllerAddress(":9097")
        XCTAssertEqual(colonOnly?.host, "127.0.0.1")
        XCTAssertEqual(colonOnly?.port, 9097)

        let ipv6 = ClashConfig.parseControllerAddress("[::1]:9097")
        XCTAssertEqual(ipv6?.host, "::1")
        XCTAssertEqual(ipv6?.port, 9097)
        XCTAssertEqual(ClashConfig.normalizedControllerAddress(host: "::1", port: 9097), "[::1]:9097")

        let lan = ClashConfig.parseControllerAddress("0.0.0.0:9097")
        XCTAssertEqual(lan?.host, "0.0.0.0")
        XCTAssertEqual(lan?.port, 9097)

        for invalid in ["", "9097", "http://127.0.0.1:9097", "host:0", "host:70000", "host:abc", "bad host:9097", "host/path:9097", "user@host:9097"] {
            XCTAssertNil(ClashConfig.parseControllerAddress(invalid), invalid)
        }

        let config = ClashConfig(yaml: try? YAMLValue.parse("external-controller: \":9097\"\nsecret: \"\"\n"))
        XCTAssertEqual(config.controllerHost, "127.0.0.1")
        XCTAssertEqual(config.controllerPort, 9097)
        XCTAssertEqual(config.secret.count, 20)

        let ipv6Config = ClashConfig(yaml: try? YAMLValue.parse("external-controller: \"[::1]:9191\"\n"))
        XCTAssertEqual(ipv6Config.controllerHost, "::1")
        XCTAssertEqual(ipv6Config.controllerPort, 9191)
    }

    func testCorruptExistingConfigIsNeverOverwrittenByBootstrap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corrupt-config-tests-\(UUID().uuidString)", isDirectory: true)
        let paths = AppPaths(home: root, isDevelopment: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: paths.home, withIntermediateDirectories: true)
        let corruptProfiles = "current: [unterminated\n"
        try corruptProfiles.write(to: paths.profilesFile, atomically: true, encoding: .utf8)
        let store = ConfigStore(paths: paths)
        try store.bootstrap()
        XCTAssertEqual(try String(contentsOf: paths.profilesFile, encoding: .utf8), corruptProfiles)
        XCTAssertThrowsError(try store.tryLoadProfiles())

        let corruptVerge = "theme_mode: [broken\n"
        try corruptVerge.write(to: paths.configFile, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try store.tryLoadVerge())
        // bootstrap does not touch an existing config file either
        try store.bootstrap()
        XCTAssertEqual(try String(contentsOf: paths.configFile, encoding: .utf8), corruptVerge)
    }

    func testProfileFilePathsAreConfinedAndUnknownItemFieldsSurvive() throws {
        let yaml = """
        current: p1
        items:
          - uid: p1
            type: remote
            name: Safe
            file: p1.yaml
            proxy_chains:
              Proxy:
                name: chain-1
                nodes: [A, B]
            custom_field: kept
          - uid: p2
            type: local
            name: Escape
            file: "../../evil.yaml"
            option:
              update_interval: 999999999999
        """
        let index = ProfileIndex(yaml: try YAMLValue.parse(yaml))
        let safe = try XCTUnwrap(index.item(uid: "p1"))
        XCTAssertEqual(safe.file, "p1.yaml")
        XCTAssertNotNil(safe.unknownFields["proxy_chains"])
        XCTAssertEqual(safe.unknownFields["custom_field"]?.stringValue, "kept")
        let escape = try XCTUnwrap(index.item(uid: "p2"))
        XCTAssertNil(escape.file)
        XCTAssertEqual(escape.option?.updateInterval, ProfileUpdateLimits.maxIntervalMinutes)
        let reparsed = ProfileIndex(yaml: index.yaml())
        XCTAssertNotNil(reparsed.item(uid: "p1")?.unknownFields["proxy_chains"])

        for invalid in ["../evil.yaml", "nested/file.yaml", "..", ".", "", "~/evil.yaml", "a\\\\b.yaml"] {
            XCTAssertFalse(ConfigStore.isSafeProfileFileName(invalid), invalid)
        }
        XCTAssertTrue(ConfigStore.isSafeProfileFileName("R123.yaml"))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-path-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConfigStore(paths: AppPaths(home: root, isDevelopment: true))
        XCTAssertNil(store.safeProfileURL(named: "../escape.yaml"))
        XCTAssertThrowsError(try store.writeProfileFile("../escape.yaml", contents: "x"))
    }

    func testNetworkExtensionStatusMapping() {
        XCTAssertEqual(NetworkExtensionController.mapStatus(.connected, isEnabled: true), .active)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.reasserting, isEnabled: true), .active)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.connecting, isEnabled: true), .activating)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.disconnecting, isEnabled: true), .activating)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.disconnected, isEnabled: true), .inactive)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.invalid, isEnabled: true), .inactive)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.connected, isEnabled: false), .inactive)
    }

    func testNetworkExtensionErrorMapping() {
        func map(_ code: OSSystemExtensionError.Code) -> NetworkExtensionError {
            let error = NSError(domain: OSSystemExtensionErrorDomain, code: code.rawValue, userInfo: nil)
            return NetworkExtensionController.mapActivationError(error)
        }
        XCTAssertEqual(map(.missingEntitlement), .missingEntitlement)
        XCTAssertEqual(map(.unsupportedParentBundleLocation), .unsupportedBundleLocation)
        XCTAssertEqual(map(.extensionNotFound), .extensionNotFound)
        XCTAssertEqual(map(.codeSignatureInvalid), .invalidSignature)
        XCTAssertEqual(map(.validationFailed), .invalidSignature)
        XCTAssertEqual(map(.forbiddenBySystemPolicy), .forbiddenByPolicy)
        XCTAssertEqual(map(.authorizationRequired), .needsApproval)
        if case .activationFailed = map(.requestCanceled) {} else {
            XCTFail("requestCanceled should map to activationFailed")
        }
        if case .activationFailed = map(.requestSuperseded) {} else {
            XCTFail("requestSuperseded should map to activationFailed")
        }
        if case .activationFailed = map(.unknown) {} else {
            XCTFail("unknown should map to activationFailed")
        }
        let passthrough = NetworkExtensionController.mapActivationError(NetworkExtensionError.activationTimedOut)
        XCTAssertEqual(passthrough, .activationTimedOut)
    }

    func testNetworkExtensionErrorStates() {
        XCTAssertEqual(NetworkExtensionController.state(for: .needsApproval), .needsApproval)
        if case .failed(let message) = NetworkExtensionController.state(for: .activationTimedOut) {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("activation timeout must map to a failed state, not needsApproval")
        }
        XCTAssertTrue(NetworkExtensionState.active.isActive)
        XCTAssertFalse(NetworkExtensionState.activating.isActive)
        XCTAssertTrue(NetworkExtensionState.activating.isBusy)
        XCTAssertTrue(NetworkExtensionState.needsApproval.isBusy)
        XCTAssertFalse(NetworkExtensionState.inactive.isBusy)
        XCTAssertFalse(NetworkExtensionError.needsApproval.errorDescription?.isEmpty ?? true)
        XCTAssertFalse(NetworkExtensionError.activationTimedOut.errorDescription?.isEmpty ?? true)
    }

    func testNetworkExtensionControllerStartsAtGenerationZero() {
        let controller = NetworkExtensionController(extensionBundleIdentifier: "test.extension")
        XCTAssertEqual(controller.currentGeneration, 0)
        XCTAssertEqual(controller.extensionBundleIdentifier, "test.extension")
    }

    func testNetworkExtensionActivationTimeoutIsNotApproval() {
        XCTAssertEqual(NetworkExtensionController.timeoutError(awaitingApproval: false), .activationTimedOut)
        XCTAssertEqual(NetworkExtensionController.timeoutError(awaitingApproval: true), .needsApproval)
        if case .failed = NetworkExtensionController.state(for: NetworkExtensionController.timeoutError(awaitingApproval: false)) {
            // expected
        } else {
            XCTFail("plain activation timeout must map to .failed")
        }
        XCTAssertEqual(
            NetworkExtensionController.state(for: NetworkExtensionController.timeoutError(awaitingApproval: true)),
            .needsApproval
        )
    }

    func testNetworkExtensionInvalidStartAdvancesGeneration() async {
        let controller = NetworkExtensionController(extensionBundleIdentifier: "test.extension")
        let invalid = TransparentProxyConfiguration(proxyPort: 0)
        XCTAssertFalse(invalid.isValid)
        do {
            try await controller.start(configuration: invalid)
            XCTFail("invalid configuration should throw")
        } catch let error as NetworkExtensionError {
            XCTAssertEqual(error, .invalidConfiguration)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(controller.currentGeneration, 1)
        do {
            try await controller.start(configuration: invalid)
            XCTFail("invalid configuration should throw")
        } catch let error as NetworkExtensionError {
            XCTAssertEqual(error, .invalidConfiguration)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(controller.currentGeneration, 2)
    }

    private final class FakeNEConnectionState: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 0)
        private var connectionStatus: NEVPNStatus = .disconnected
        private var stops = 0

        var now: Date {
            lock.lock(); defer { lock.unlock() }
            return current
        }

        var status: NEVPNStatus {
            get {
                lock.lock(); defer { lock.unlock() }
                return connectionStatus
            }
            set {
                lock.lock(); connectionStatus = newValue; lock.unlock()
            }
        }

        var stopCalls: Int {
            lock.lock(); defer { lock.unlock() }
            return stops
        }

        @discardableResult
        func recordStop() -> Int {
            lock.lock(); defer { lock.unlock() }
            stops += 1
            return stops
        }

        func advance(_ seconds: TimeInterval) -> Date {
            lock.lock(); defer { lock.unlock() }
            current = current.addingTimeInterval(seconds)
            return current
        }
    }

    func testStopStartedConnectionStopsRacingStartAfterTransientDisconnect() async {
        let state = FakeNEConnectionState()
        let result = await NetworkExtensionController.stopStartedConnection(
            status: { state.status },
            stop: {
                let count = state.recordStop()
                if count == 1 {
                    // Immediately after startVPNTunnel + stop the old status is still visible.
                    state.status = .disconnected
                } else if count == 2 {
                    state.status = .disconnecting
                } else {
                    state.status = .disconnected
                }
            },
            now: { state.now },
            sleep: { _ in
                let now = state.advance(0.1)
                let elapsed = now.timeIntervalSince1970
                if state.stopCalls >= 2 && elapsed >= 0.4 {
                    state.status = .disconnected
                } else if state.stopCalls >= 2 && elapsed >= 0.3 {
                    state.status = .disconnecting
                } else if state.stopCalls >= 1 && elapsed >= 0.2 {
                    state.status = .connecting
                }
            },
            timeout: 2,
            gracePeriod: 1
        )
        XCTAssertTrue(result)
        XCTAssertGreaterThanOrEqual(state.stopCalls, 2)
        XCTAssertEqual(state.status, .disconnected)
    }

    func testStopStartedConnectionCallsStopEvenWhenInitiallyDisconnected() async {
        let state = FakeNEConnectionState()
        let result = await NetworkExtensionController.stopStartedConnection(
            status: { state.status },
            stop: { state.recordStop() },
            now: { state.now },
            sleep: { _ in _ = state.advance(0.1) },
            timeout: 2,
            gracePeriod: 0.3
        )
        XCTAssertTrue(result)
        XCTAssertGreaterThanOrEqual(state.stopCalls, 1)
        XCTAssertGreaterThanOrEqual(state.now.timeIntervalSince1970, 0.3)
    }

    func testStopStartedConnectionTimesOutWhenConnectedNeverStops() async {
        let state = FakeNEConnectionState()
        state.status = .connected
        let result = await NetworkExtensionController.stopStartedConnection(
            status: { state.status },
            stop: { state.recordStop() },
            now: { state.now },
            sleep: { _ in _ = state.advance(0.1) },
            timeout: 0.5,
            gracePeriod: 1
        )
        XCTAssertFalse(result)
        XCTAssertGreaterThanOrEqual(state.stopCalls, 1)
    }

    func testProviderConfigurationSanitizationRemovesCredentials() {
        let raw: [String: Any] = [
            "proxyHost": "127.0.0.1",
            "proxyPort": 7897,
            "proxyUsername": "user",
            "proxyPassword": "secret",
            "dnsPort": 10553,
        ]
        let sanitized = NetworkExtensionController.sanitizedProviderConfiguration(raw)
        XCTAssertNil(sanitized["proxyUsername"])
        XCTAssertNil(sanitized["proxyPassword"])
        XCTAssertEqual(sanitized["proxyHost"] as? String, "127.0.0.1")
        XCTAssertEqual(sanitized["proxyPort"] as? Int, 7897)
        XCTAssertEqual(sanitized["dnsPort"] as? Int, 10553)
    }

    func testSchedulingDateArithmeticDoesNotOverflow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("schedule-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConfigStore(paths: AppPaths(home: root, isDevelopment: true))
        try store.bootstrap()
        let service = ProfileService(store: store)
        var item = ProfileItem(uid: "p", type: .remote, name: "P")
        item.updated = 1_700_000_000
        item.option = ProfileOption()
        item.option?.updateInterval = Int.max
        let date = await service.nextUpdateDate(for: item)
        let clamped = try XCTUnwrap(date)
        XCTAssertEqual(clamped.timeIntervalSince1970, 1_700_000_000 + Double(ProfileUpdateLimits.maxIntervalMinutes) * 60, accuracy: 1)
    }
}
