import XCTest
@testable import ClashVergeCore

final class SystemProxyFakeRunner: CommandRunning, @unchecked Sendable {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
        let administrator: Bool
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private let handler: @Sendable (String, [String], Bool) throws -> CommandResult

    init(handler: @escaping @Sendable (String, [String], Bool) throws -> CommandResult) {
        self.handler = handler
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private func record(_ call: Call) {
        lock.lock()
        recorded.append(call)
        lock.unlock()
    }

    func run(executable: String, arguments: [String], administrator: Bool) async throws -> CommandResult {
        record(Call(executable: executable, arguments: arguments, administrator: administrator))
        return try handler(executable, arguments, administrator)
    }
}

private final class TestStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ initial: Int = 0) {
        self.value = initial
    }

    func get() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Int) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private final class DelayedShellRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var maxActive = 0
    private var recorded: [SystemProxyFakeRunner.Call] = []
    private let listOutput: String

    init(listOutput: String) {
        self.listOutput = listOutput
    }

    var peakConcurrentShellCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxActive
    }

    var calls: [SystemProxyFakeRunner.Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(executable: String, arguments: [String], administrator: Bool) async throws -> CommandResult {
        lock.lock()
        recorded.append(SystemProxyFakeRunner.Call(executable: executable, arguments: arguments, administrator: administrator))
        lock.unlock()
        if executable == "/bin/sh" {
            lock.lock()
            active += 1
            if active > maxActive { maxActive = active }
            lock.unlock()
            try? await Task.sleep(nanoseconds: 30_000_000)
            lock.lock()
            active -= 1
            lock.unlock()
            return CommandResult(status: 0)
        }
        if arguments == ["-listallnetworkservices"] {
            return CommandResult(status: 0, stdout: listOutput)
        }
        if arguments == ["-n", "get", "default"] {
            return CommandResult(status: 1, stderr: "no route")
        }
        return CommandResult(status: 0)
    }
}

final class SystemProxyTests: XCTestCase {
    private let listAll = """
    An asterisk (*) denotes that a network service is disabled.
    *Thunderbolt Bridge
    Wi-Fi
    USB 10/100/1000 LAN
    """

    private let serviceOrder = """
    An asterisk (*) denotes that a network service is disabled.
    (1) Wi-Fi
    (Hardware Port: Wi-Fi, Device: en0)

    (2) USB 10/100/1000 LAN
    (Hardware Port: USB 10/100/1000 LAN, Device: en5)

    (*) Thunderbolt Bridge
    (Hardware Port: Thunderbolt Bridge, Device: bridge0)
    """

    private let routeOutput = """
       route to: default
    destination: default
           mask: default
        interface: en5
          flags: <UP,DONE,CLONE,STATIC,GLOBAL>
    """

    private func makeSnapshotURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clash-verge-sp-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir.appendingPathComponent("system-proxy-backup.json")
    }

    private func makeService(_ runner: any CommandRunning) -> SystemProxyService {
        SystemProxyService(runner: runner, snapshotURL: makeSnapshotURL())
    }

    private func shellCalls(_ runner: any CommandRunning) -> [SystemProxyFakeRunner.Call] {
        guard let fake = runner as? SystemProxyFakeRunner else { return [] }
        return fake.calls.filter { $0.executable == "/bin/sh" }
    }

    private func script(of call: SystemProxyFakeRunner.Call) -> String {
        call.arguments.count > 1 ? call.arguments[1] : ""
    }

    // MARK: Parsing / bypass

    func testBypassFormatting() {
        let defaults = ClashDefaults.defaultBypass.split(separator: ",").map(String.init)

        XCTAssertEqual(SystemProxyService.bypassList(useDefault: true, custom: ""), defaults)
        XCTAssertEqual(SystemProxyService.bypassList(useDefault: false, custom: ""), defaults)

        let customOnly = SystemProxyService.bypassList(useDefault: false, custom: "example.com, *.test.org\nfoo.bar")
        XCTAssertEqual(customOnly, ["example.com", "*.test.org", "foo.bar"])

        let combined = SystemProxyService.bypassList(useDefault: true, custom: "example.com, localhost, 127.0.0.1")
        XCTAssertTrue(combined.contains("example.com"))
        XCTAssertTrue(combined.contains("<local>"))
        XCTAssertEqual(combined.filter { $0.lowercased() == "localhost" }.count, 1)
        XCTAssertEqual(combined.filter { $0 == "127.0.0.1" }.count, 1)

        let string = SystemProxyService.bypassString(useDefault: true, custom: "example.com")
        XCTAssertTrue(string.contains("127.0.0.1"))
        XCTAssertTrue(string.contains("example.com"))
        XCTAssertTrue(string.contains(","))
        XCTAssertFalse(string.contains("\n"))
    }

    func testParseNetworkServicesAndPreference() {
        let services = SystemProxyService.parseNetworkServices(listAll)
        XCTAssertEqual(services, ["Wi-Fi", "USB 10/100/1000 LAN"])
        XCTAssertEqual(SystemProxyService.preferredService(from: services), "Wi-Fi")
        XCTAssertEqual(SystemProxyService.preferredService(from: ["USB 10/100/1000 LAN", "Ethernet"]), "Ethernet")
        XCTAssertEqual(SystemProxyService.preferredService(from: ["USB 10/100/1000 LAN", "Ethernet", "Wi-Fi"]), "Wi-Fi")
        XCTAssertEqual(SystemProxyService.preferredService(from: ["Thunderbolt Ethernet", "USB 10/100/1000 LAN"]), "Thunderbolt Ethernet")
        XCTAssertNil(SystemProxyService.preferredService(from: ["iPhone USB", "Thunderbolt Bridge"]))
        XCTAssertNil(SystemProxyService.preferredService(from: []))
    }

    func testParseServiceOrderAndRoute() {
        XCTAssertEqual(SystemProxyService.parseDefaultInterface(routeOutput), "en5")
        XCTAssertNil(SystemProxyService.parseDefaultInterface("no interface here"))

        let entries = SystemProxyService.parseServiceOrder(serviceOrder)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0], .init(service: "Wi-Fi", device: "en0", disabled: false))
        XCTAssertEqual(entries[1], .init(service: "USB 10/100/1000 LAN", device: "en5", disabled: false))
        XCTAssertEqual(entries[2], .init(service: "Thunderbolt Bridge", device: "bridge0", disabled: true))
        XCTAssertEqual(SystemProxyService.serviceName(forDevice: "en5", in: entries), "USB 10/100/1000 LAN")
        XCTAssertEqual(SystemProxyService.serviceName(forDevice: "EN0", in: entries), "Wi-Fi")
        XCTAssertNil(SystemProxyService.serviceName(forDevice: "en9", in: entries))
    }

    func testParseProxyOutput() {
        let enabled = SystemProxyService.parseProxyOutput("""
        Enabled: Yes
        Server: 127.0.0.1
        Port: 7897
        Authenticated Proxy Enabled: 0
        """)
        XCTAssertEqual(enabled, ParsedProxyEndpoint(enabled: true, host: "127.0.0.1", port: 7897))

        let disabled = SystemProxyService.parseProxyOutput("""
        Enabled: No
        Server: 
        Port: 0
        Authenticated Proxy Enabled: 0
        """)
        XCTAssertEqual(disabled, ParsedProxyEndpoint(enabled: false, host: "", port: 0))

        let ipv6 = SystemProxyService.parseProxyOutput("""
        Enabled: Yes
        Server: ::1
        Port: 7890
        """)
        XCTAssertEqual(ipv6.host, "::1")
        XCTAssertEqual(ipv6.port, 7890)
    }

    func testParseBypass() {
        XCTAssertEqual(
            SystemProxyService.parseBypass("localhost\n*.local\n192.168.0.0/16\n"),
            ["localhost", "*.local", "192.168.0.0/16"]
        )
        XCTAssertEqual(
            SystemProxyService.parseBypass("There aren't any bypass domains set on Wi-Fi.\n"),
            []
        )
    }

    // MARK: Service discovery

    func testPrimaryNetworkServicePrefersWiFi() async {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            return CommandResult(status: 1, stderr: "unexpected")
        }
        let service = makeService(runner)
        let name = await service.primaryNetworkService()
        XCTAssertEqual(name, "Wi-Fi")
        // The default-route probe is attempted first; when it fails, Wi-Fi is preferred.
        XCTAssertEqual(runner.calls.map(\.arguments), [["-listallnetworkservices"], ["-n", "get", "default"]])
        XCTAssertEqual(runner.calls.first?.executable, "/usr/sbin/networksetup")
    }

    func testPrimaryNetworkServicePrefersActiveDefaultRouteOverWiFi() async {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: "An asterisk (*) denotes that a network service is disabled.\nWi-Fi\nUSB 10/100/1000 LAN\n")
            }
            if arguments == ["-n", "get", "default"] {
                return CommandResult(status: 0, stdout: self.routeOutput)
            }
            if arguments == ["-listnetworkserviceorder"] {
                return CommandResult(status: 0, stdout: self.serviceOrder)
            }
            return CommandResult(status: 1, stderr: "unexpected")
        }
        let service = makeService(runner)
        let name = await service.primaryNetworkService()
        XCTAssertEqual(name, "USB 10/100/1000 LAN")
    }

    func testPrimaryNetworkServiceFallsBackToDefaultRoute() async {
        let runner = SystemProxyFakeRunner { executable, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(
                    status: 0,
                    stdout: "An asterisk (*) denotes that a network service is disabled.\n*Wi-Fi\niPhone USB\n"
                )
            }
            if arguments == ["-n", "get", "default"] {
                return CommandResult(status: 0, stdout: self.routeOutput)
            }
            if arguments == ["-listnetworkserviceorder"] {
                return CommandResult(status: 0, stdout: self.serviceOrder)
            }
            return CommandResult(status: 1, stderr: "unexpected \(executable) \(arguments)")
        }
        let service = makeService(runner)
        let name = await service.primaryNetworkService()
        XCTAssertEqual(name, "USB 10/100/1000 LAN")
        XCTAssertTrue(runner.calls.contains { $0.arguments == ["-n", "get", "default"] })
        XCTAssertTrue(runner.calls.contains { $0.executable == "/sbin/route" })
    }

    func testPrimaryNetworkServiceLastResortUsesFirstEnabledService() async {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: "An asterisk (*) denotes that a network service is disabled.\nSurfshark\n")
            }
            if arguments == ["-n", "get", "default"] {
                return CommandResult(status: 0, stdout: "interface: utun6\n")
            }
            if arguments == ["-listnetworkserviceorder"] {
                return CommandResult(status: 0, stdout: self.serviceOrder)
            }
            return CommandResult(status: 1, stderr: "unexpected")
        }
        let service = makeService(runner)
        let name = await service.primaryNetworkService()
        XCTAssertEqual(name, "Surfshark")
    }

    // MARK: Status

    func testStatusParsesWebProxyAndBypass() async {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            switch arguments {
            case ["-listallnetworkservices"]:
                return CommandResult(status: 0, stdout: self.listAll)
            case ["-getwebproxy", "Wi-Fi"]:
                return CommandResult(status: 0, stdout: "Enabled: Yes\nServer: 127.0.0.1\nPort: 7897\nAuthenticated Proxy Enabled: 0\n")
            case ["-getsecurewebproxy", "Wi-Fi"]:
                return CommandResult(status: 0, stdout: "Enabled: No\nServer: 127.0.0.1\nPort: 7897\nAuthenticated Proxy Enabled: 0\n")
            case ["-getproxybypassdomains", "Wi-Fi"]:
                return CommandResult(status: 0, stdout: "localhost\n*.local\n192.168.0.0/16\n")
            default:
                return CommandResult(status: 1, stderr: "unexpected")
            }
        }
        let service = makeService(runner)
        let status = await service.status()
        XCTAssertEqual(
            status,
            SystemProxyStatus(
                enabled: true,
                host: "127.0.0.1",
                port: 7897,
                bypass: ["localhost", "*.local", "192.168.0.0/16"],
                networkService: "Wi-Fi"
            )
        )
    }

    func testStatusUsesSecureProxyWhenOnlySecureEnabled() async {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            switch arguments {
            case ["-listallnetworkservices"]:
                return CommandResult(status: 0, stdout: self.listAll)
            case ["-getwebproxy", "Wi-Fi"]:
                return CommandResult(status: 0, stdout: "Enabled: No\nServer: \nPort: 0\n")
            case ["-getsecurewebproxy", "Wi-Fi"]:
                return CommandResult(status: 0, stdout: "Enabled: Yes\nServer: 10.0.0.2\nPort: 8080\n")
            case ["-getproxybypassdomains", "Wi-Fi"]:
                return CommandResult(status: 0, stdout: "There aren't any bypass domains set on Wi-Fi.\n")
            default:
                return CommandResult(status: 1, stderr: "unexpected")
            }
        }
        let service = makeService(runner)
        let status = await service.status()
        XCTAssertEqual(status, SystemProxyStatus(enabled: true, host: "10.0.0.2", port: 8080, bypass: [], networkService: "Wi-Fi"))
    }

    func testStatusWithoutServiceIsDisabled() async {
        let runner = SystemProxyFakeRunner { _, _, _ in
            CommandResult(status: 1, stderr: "no services")
        }
        let service = makeService(runner)
        let status = await service.status()
        XCTAssertEqual(status, SystemProxyStatus(enabled: false, host: "", port: 0, bypass: [], networkService: nil))
    }

    // MARK: Enable / disable

    func testEnableCommandConstruction() async throws {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            return CommandResult(status: 0)
        }
        let service = makeService(runner)
        try await service.enable(host: "127.0.0.1", port: 7897, bypass: ["localhost", "*.local"])

        let calls = shellCalls(runner)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].administrator, false)
        let expected = SystemProxyService.batchScript([
            ["-setwebproxy", "Wi-Fi", "127.0.0.1", "7897"],
            ["-setsecurewebproxy", "Wi-Fi", "127.0.0.1", "7897"],
            ["-setwebproxystate", "Wi-Fi", "on"],
            ["-setsecurewebproxystate", "Wi-Fi", "on"],
            ["-setsocksfirewallproxystate", "Wi-Fi", "off"],
            ["-setautoproxystate", "Wi-Fi", "off"],
            ["-setproxybypassdomains", "Wi-Fi", "localhost", "*.local"],
        ])
        XCTAssertEqual(script(of: calls[0]), expected)
        XCTAssertEqual(calls[0].arguments.first, "-c")
    }

    func testEnableWithEmptyBypassClearsBypass() async throws {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            return CommandResult(status: 0)
        }
        let service = makeService(runner)
        try await service.enable(host: "127.0.0.1", port: 7897, bypass: [])
        let calls = shellCalls(runner)
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(script(of: calls[0]).contains("'-setproxybypassdomains' 'Wi-Fi' 'Empty'"))
    }

    func testEnableRejectsInvalidInput() async {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            return CommandResult(status: 0)
        }
        let service = makeService(runner)
        do {
            try await service.enable(host: "", port: 7897, bypass: [])
            XCTFail("Expected empty host to throw")
        } catch {
            XCTAssertTrue(error is AppError)
        }
        do {
            try await service.enable(host: "127.0.0.1", port: 0, bypass: [])
            XCTFail("Expected invalid port to throw")
        } catch {
            XCTAssertTrue(error is AppError)
        }
        XCTAssertTrue(shellCalls(runner).isEmpty)
    }

    func testDisableCommandConstruction() async throws {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            return CommandResult(status: 0)
        }
        let service = makeService(runner)
        try await service.disable()

        let calls = shellCalls(runner)
        XCTAssertEqual(calls.count, 1)
        let expected = SystemProxyService.batchScript([
            ["-setwebproxystate", "Wi-Fi", "off"],
            ["-setsecurewebproxystate", "Wi-Fi", "off"],
            ["-setsocksfirewallproxystate", "Wi-Fi", "off"],
            ["-setautoproxystate", "Wi-Fi", "off"],
        ])
        XCTAssertEqual(script(of: calls[0]), expected)
        // Without a saved snapshot, disabling must not wipe the user's bypass list.
        XCTAssertFalse(script(of: calls[0]).contains("-setproxybypassdomains"))
    }

    func testDisableRestoresOriginalConfigurationFromSnapshotBackup() async throws {
        let snapshotURL = makeSnapshotURL()

        let originalOutputs: (String) -> CommandResult = { arguments in
            switch arguments {
            case "-getwebproxy":
                return CommandResult(status: 0, stdout: "Enabled: Yes\nServer: 10.0.0.2\nPort: 8080\n")
            case "-getsecurewebproxy":
                return CommandResult(status: 0, stdout: "Enabled: No\nServer: \nPort: 0\n")
            case "-getsocksfirewallproxy":
                return CommandResult(status: 0, stdout: "Enabled: No\nServer: \nPort: 0\n")
            case "-getproxybypassdomains":
                return CommandResult(status: 0, stdout: "localhost\n*.local\n")
            case "-getautoproxyurl":
                return CommandResult(status: 0, stdout: "URL: http://proxy.local/pac\nEnabled: Yes\n")
            default:
                return CommandResult(status: 0)
            }
        }
        let runner1 = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] { return CommandResult(status: 0, stdout: self.listAll) }
            if let flag = arguments.first, flag.hasPrefix("-get") { return originalOutputs(flag) }
            return CommandResult(status: 0)
        }
        let service1 = SystemProxyService(runner: runner1, snapshotURL: snapshotURL)
        try await service1.enable(host: "127.0.0.1", port: 7897, bypass: ["127.0.0.1"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotURL.path))

        let runner2 = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] { return CommandResult(status: 0, stdout: self.listAll) }
            switch arguments.first {
            case "-getwebproxy", "-getsecurewebproxy":
                return CommandResult(status: 0, stdout: "Enabled: Yes\nServer: 127.0.0.1\nPort: 7897\n")
            case "-getsocksfirewallproxy":
                return CommandResult(status: 0, stdout: "Enabled: No\nServer: \nPort: 0\n")
            case "-getproxybypassdomains":
                return CommandResult(status: 0, stdout: "127.0.0.1\n")
            case "-getautoproxyurl":
                return CommandResult(status: 0, stdout: "URL: http://proxy.local/pac\nEnabled: No\n")
            default:
                return CommandResult(status: 0)
            }
        }
        let service2 = SystemProxyService(runner: runner2, snapshotURL: snapshotURL)
        try await service2.disable()

        let calls = shellCalls(runner2)
        XCTAssertEqual(calls.count, 1)
        let disableScript = script(of: calls[0])
        XCTAssertTrue(disableScript.contains("'-setwebproxy' 'Wi-Fi' '10.0.0.2' '8080'"))
        XCTAssertTrue(disableScript.contains("'-setwebproxystate' 'Wi-Fi' 'on'"))
        XCTAssertTrue(disableScript.contains("'-setsecurewebproxystate' 'Wi-Fi' 'off'"))
        XCTAssertTrue(disableScript.contains("'-setproxybypassdomains' 'Wi-Fi' 'localhost' '*.local'"))
        XCTAssertTrue(disableScript.contains("'-setautoproxyurl' 'Wi-Fi' 'http://proxy.local/pac'"))
        XCTAssertTrue(disableScript.contains("'-setautoproxystate' 'Wi-Fi' 'on'"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
    }

    func testSetEnabledDispatches() async throws {
        let runner = SystemProxyFakeRunner { _, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            return CommandResult(status: 0)
        }
        let service = makeService(runner)
        try await service.setEnabled(true, host: "127.0.0.1", port: 7897, bypass: ["localhost"])
        XCTAssertTrue(shellCalls(runner).contains { script(of: $0).contains("-setwebproxy") })
        try await service.setEnabled(false, host: "127.0.0.1", port: 7897, bypass: ["localhost"])
        XCTAssertTrue(shellCalls(runner).contains {
            script(of: $0).contains("'-setwebproxystate' 'Wi-Fi' 'off'")
        })
    }

    func testEnableWithoutNetworkServiceThrows() async {
        let runner = SystemProxyFakeRunner { _, _, _ in
            CommandResult(status: 1, stderr: "nope")
        }
        let service = makeService(runner)
        do {
            try await service.enable(host: "127.0.0.1", port: 7897, bypass: [])
            XCTFail("Expected missing network service to throw")
        } catch {
            XCTAssertTrue(error is AppError)
        }
        // disable is a no-op when there is nothing to disable
        do {
            try await service.disable()
        } catch {
            XCTFail("disable should not throw without a network service: \(error)")
        }
    }

    func testBatchScriptQuoting() {
        let args = ["-setwebproxy", "Wi-Fi'; rm -rf /", "127.0.0.1", "7897"]
        let single = SystemProxyService.batchScript([args])
        XCTAssertEqual(single, ProcessCommandRunner.shellCommand(
            executable: SystemProxyService.networksetupPath,
            arguments: args
        ))
        XCTAssertEqual(
            single,
            "'/usr/sbin/networksetup' '-setwebproxy' 'Wi-Fi'\\''; rm -rf /' '127.0.0.1' '7897'"
        )
        let two = SystemProxyService.batchScript([args, ["-setwebproxystate", "Wi-Fi", "on"]])
        XCTAssertTrue(two.contains(" && "))
        XCTAssertTrue(two.contains("'-setwebproxystate' 'Wi-Fi' 'on'"))
    }

    func testConcurrentMutationsAreSerialized() async {
        let runner = DelayedShellRunner(listOutput: listAll)
        let service = SystemProxyService(runner: runner, snapshotURL: makeSnapshotURL())
        async let first = service.apply(enabled: true, host: "127.0.0.1", port: 7897, bypass: [])
        async let second = service.apply(enabled: true, host: "127.0.0.1", port: 7897, bypass: [])
        let r1 = await first
        let r2 = await second
        XCTAssertTrue(r1.succeeded, "\(r1.errorMessage ?? "")")
        XCTAssertTrue(r2.succeeded, "\(r2.errorMessage ?? "")")
        XCTAssertEqual(runner.peakConcurrentShellCalls, 1)
    }

    func testConcurrentMutationsAcrossInstancesShareGate() async {
        let runner = DelayedShellRunner(listOutput: listAll)
        let service1 = SystemProxyService(runner: runner, snapshotURL: makeSnapshotURL())
        let service2 = SystemProxyService(runner: runner, snapshotURL: makeSnapshotURL())
        async let first = service1.apply(enabled: true, host: "127.0.0.1", port: 7897, bypass: [])
        async let second = service2.apply(enabled: false, host: "127.0.0.1", port: 7897, bypass: [])
        let r1 = await first
        let r2 = await second
        XCTAssertTrue(r1.succeeded, "\(r1.errorMessage ?? "")")
        XCTAssertTrue(r2.succeeded, "\(r2.errorMessage ?? "")")
        XCTAssertEqual(runner.peakConcurrentShellCalls, 1)
        let scripts = runner.calls.filter { $0.executable == "/bin/sh" }.map { call in
            call.arguments.count > 1 ? call.arguments[1] : ""
        }
        XCTAssertEqual(scripts.count, 2)
        XCTAssertTrue(scripts.contains { $0.contains("'-setwebproxy'") })
        XCTAssertTrue(scripts.contains { $0.contains("'-setwebproxystate' 'Wi-Fi' 'off'") })
    }

    // MARK: Admin retry / rollback

    func testAdminRetryOnPermissionError() async throws {
        let runner = SystemProxyFakeRunner { executable, arguments, administrator in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            if executable == "/bin/sh" {
                if !administrator {
                    return CommandResult(status: 1, stderr: "** Error: Command requires admin privileges.")
                }
                return CommandResult(status: 0)
            }
            return CommandResult(status: 0)
        }
        let service = makeService(runner)
        try await service.enable(host: "127.0.0.1", port: 7897, bypass: ["localhost"])

        let calls = shellCalls(runner).filter { script(of: $0).contains("-setwebproxy") }
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].administrator, false)
        XCTAssertEqual(calls[1].administrator, true)
        XCTAssertEqual(calls[0].arguments, calls[1].arguments)
        XCTAssertTrue(script(of: calls[1]).contains("'-setwebproxy' 'Wi-Fi' '127.0.0.1' '7897'"))
    }

    func testAdminRetryFailureThrows() async {
        let runner = SystemProxyFakeRunner { executable, arguments, administrator in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            if executable == "/bin/sh" {
                if !administrator {
                    return CommandResult(status: 1, stderr: "** Error: Command requires admin privileges.")
                }
                return CommandResult(status: 1, stderr: "** Error: User canceled.")
            }
            return CommandResult(status: 0)
        }
        let service = makeService(runner)
        do {
            try await service.enable(host: "127.0.0.1", port: 7897, bypass: [])
            XCTFail("Expected admin retry failure to throw")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("User canceled"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let calls = shellCalls(runner).filter { script(of: $0).contains("-setwebproxy") }
        XCTAssertEqual(calls.map(\.administrator), [false, true])
    }

    func testNonPermissionFailureDoesNotRetryAsAdmin() async {
        let runner = SystemProxyFakeRunner { executable, arguments, _ in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            if executable == "/bin/sh" {
                return CommandResult(status: 1, stderr: "** Error: Wi-Fi is not a recognized network service.")
            }
            return CommandResult(status: 0)
        }
        let service = makeService(runner)
        do {
            try await service.enable(host: "127.0.0.1", port: 7897, bypass: [])
            XCTFail("Expected failure to throw")
        } catch let error as AppError {
            XCTAssertTrue(error.message.contains("not a recognized network service"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertTrue(shellCalls(runner).allSatisfy { !$0.administrator })
    }

    func testFailedEnableRollsBackPreOperationSnapshot() async {
        let state = TestStateBox(0)
        let runner = SystemProxyFakeRunner { executable, arguments, administrator in
            if arguments == ["-listallnetworkservices"] {
                return CommandResult(status: 0, stdout: self.listAll)
            }
            if executable == "/bin/sh" {
                let shellScript = arguments.count > 1 ? arguments[1] : ""
                if administrator && shellScript.contains("'-setwebproxystate' 'Wi-Fi' 'on'") {
                    state.set(1)
                    return CommandResult(status: 1, stderr: "** Error: partial failure")
                }
                if !administrator
                    && shellScript.contains("'-setwebproxystate' 'Wi-Fi' 'off'")
                    && shellScript.contains("'-setautoproxyurl'") {
                    state.set(0)
                    return CommandResult(status: 0)
                }
                if !administrator {
                    return CommandResult(status: 1, stderr: "** Error: Command requires admin privileges.")
                }
                return CommandResult(status: 0)
            }
            let original = state.get() == 0
            switch arguments.first {
            case "-getwebproxy", "-getsecurewebproxy":
                if original {
                    return CommandResult(status: 0, stdout: "Enabled: No\nServer: \nPort: 0\n")
                }
                return CommandResult(status: 0, stdout: "Enabled: Yes\nServer: 127.0.0.1\nPort: 7897\n")
            case "-getsocksfirewallproxy":
                return CommandResult(status: 0, stdout: "Enabled: No\nServer: \nPort: 0\n")
            case "-getproxybypassdomains":
                return CommandResult(status: 0, stdout: original ? "localhost\n" : "127.0.0.1\n")
            case "-getautoproxyurl":
                return CommandResult(status: 0, stdout: original
                    ? "URL: http://old/pac\nEnabled: Yes\n"
                    : "URL: http://old/pac\nEnabled: No\n")
            default:
                return CommandResult(status: 0)
            }
        }
        let snapshotURL = makeSnapshotURL()
        let service = SystemProxyService(runner: runner, snapshotURL: snapshotURL)
        let result = await service.apply(enabled: true, host: "127.0.0.1", port: 7897, bypass: ["127.0.0.1"])
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.rolledBack)
        XCTAssertEqual(result.service, "Wi-Fi")
        XCTAssertTrue(result.errorMessage?.contains("partial failure") == true)
        XCTAssertEqual(state.get(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))

        let calls = shellCalls(runner)
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.map(\.administrator), [false, true, false])
        let rollbackScript = script(of: calls[2])
        XCTAssertTrue(rollbackScript.contains("'-setwebproxystate' 'Wi-Fi' 'off'"))
        XCTAssertTrue(rollbackScript.contains("'-setproxybypassdomains' 'Wi-Fi' 'localhost'"))
        XCTAssertTrue(rollbackScript.contains("'-setautoproxyurl' 'Wi-Fi' 'http://old/pac'"))
        XCTAssertTrue(rollbackScript.contains("'-setautoproxystate' 'Wi-Fi' 'on'"))
    }

    func testRequiresAdministratorHeuristic() {
        XCTAssertTrue(SystemProxyService.requiresAdministrator(CommandResult(status: 1, stderr: "Command requires admin privileges.")))
        XCTAssertTrue(SystemProxyService.requiresAdministrator(CommandResult(status: 1, stderr: "Operation not permitted")))
        XCTAssertTrue(SystemProxyService.requiresAdministrator(CommandResult(status: 1, stdout: "You must be root to do this")))
        XCTAssertFalse(SystemProxyService.requiresAdministrator(CommandResult(status: 0, stderr: "admin")))
        XCTAssertFalse(SystemProxyService.requiresAdministrator(CommandResult(status: 1, stderr: "Network service not found")))
    }

    func testErrorMessageFallsBackToStdout() {
        let message = SystemProxyService.errorMessage(
            arguments: ["-setwebproxy", "Wi-Fi"],
            result: CommandResult(status: 2, stdout: "boom", stderr: "")
        )
        XCTAssertTrue(message.contains("-setwebproxy"))
        XCTAssertTrue(message.contains("boom"))
        XCTAssertTrue(message.contains("2"))
    }

    // MARK: Process runner

    func testShellQuotingAndAppleScriptEscaping() {
        XCTAssertEqual(ProcessCommandRunner.shellQuote("plain"), "'plain'")
        XCTAssertEqual(ProcessCommandRunner.shellQuote("Wi-Fi"), "'Wi-Fi'")
        XCTAssertEqual(ProcessCommandRunner.shellQuote("it's"), "'it'\\''s'")
        XCTAssertEqual(ProcessCommandRunner.shellQuote(""), "''")

        let command = ProcessCommandRunner.shellCommand(
            executable: "/usr/sbin/networksetup",
            arguments: ["-setwebproxy", "Wi-Fi", "127.0.0.1", "7897"]
        )
        XCTAssertEqual(command, "'/usr/sbin/networksetup' '-setwebproxy' 'Wi-Fi' '127.0.0.1' '7897'")

        let script = ProcessCommandRunner.appleScriptString("echo \"hi\" \\ there")
        XCTAssertEqual(script, "\"echo \\\"hi\\\" \\\\ there\"")
    }

    func testProcessCommandRunnerRunsDirectCommand() async throws {
        let runner = ProcessCommandRunner()
        let result = try await runner.run(executable: "/bin/echo", arguments: ["hello world"], administrator: false)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello world")
        XCTAssertEqual(result.stderr, "")
    }

    func testProcessCommandRunnerFailureStatus() async throws {
        let runner = ProcessCommandRunner()
        let result = try await runner.run(executable: "/usr/bin/false", arguments: [], administrator: false)
        XCTAssertNotEqual(result.status, 0)
    }
}
