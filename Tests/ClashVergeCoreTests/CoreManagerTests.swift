import XCTest
import Foundation
import Darwin
@testable import ClashVergeCore

private final class CoreTestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ value: T) {
        storage = value
    }

    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }

    var value: T {
        withLock { $0 }
    }
}

final class CoreManagerTests: XCTestCase {
    private func makeScript(_ body: String) throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("core-manager-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("fake-core")
        try ("#!/bin/sh\n" + body).write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (dir, script)
    }

    private func makeConfig(_ text: String, in dir: URL) throws -> URL {
        let config = dir.appendingPathComponent("runtime.yaml")
        try text.write(to: config, atomically: true, encoding: .utf8)
        return config
    }

    /// Copies a signed system Mach-O binary (valid for this Mac's architecture).
    private func copyValidMachO(to destination: URL) throws {
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
    }

    private func makeExecutableScript(_ name: String, in dir: URL, body: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func relaxedManager(
        readinessProbe: @escaping CoreManager.ReadinessProbe = { _ in nil }
    ) -> CoreManager {
        CoreManager(
            portChecker: { _, _ in true },
            executableValidator: { _ in },
            readinessProbe: readinessProbe
        )
    }

    private func waitForRunning(_ manager: CoreManager) async throws {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if case .running = manager.currentState, manager.currentPID != nil { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("core did not reach running state, current state: \(manager.currentState)")
    }

    private func occupyLoopbackPort() throws -> (port: Int, fd: Int32) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketPointer in
                bind(fd, socketPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 1), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketPointer in
                getsockname(fd, socketPointer, &length)
            }
        }
        return (Int(UInt16(bigEndian: addr.sin_port)), fd)
    }

    func testStartAndStopFakeCore() async throws {
        let (dir, script) = try makeScript("trap 'exit 0' TERM\nwhile true; do sleep 0.1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)

        let manager = relaxedManager()
        let ready = expectation(description: "running")
        let states = CoreTestBox<[CoreRunState]>([])
        manager.onStateChange = { state in
            let shouldFulfill = states.withLock { list -> Bool in
                list.append(state)
                if case .running = state {
                    return !list.dropLast().contains(where: { if case .running = $0 { return true } else { return false } })
                }
                return false
            }
            _ = manager.currentState
            if shouldFulfill { ready.fulfill() }
        }
        try manager.start(executable: script, configuration: config, home: dir)
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertNotNil(manager.currentPID)
        if case .running = manager.currentState {} else { XCTFail("expected running") }

        await manager.stop(timeout: 2)
        if case .stopped = manager.currentState {} else { XCTFail("expected stopped") }
        XCTAssertNil(manager.currentPID)
    }

    func testUnexpectedExitReportsFailure() async throws {
        let (dir, script) = try makeScript("echo 'bind: address already in use' >&2\nexit 3\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)

        let manager = relaxedManager()
        let failed = expectation(description: "failed")
        let failureMessage = CoreTestBox("")
        manager.onStateChange = { state in
            if case .failed(let message) = state {
                let first = failureMessage.withLock { existing -> Bool in
                    guard existing.isEmpty else { return false }
                    existing = message
                    return true
                }
                if first { failed.fulfill() }
            }
        }
        try manager.start(executable: script, configuration: config, home: dir)
        await fulfillment(of: [failed], timeout: 4)
        let message = failureMessage.value
        XCTAssertTrue(message.contains("status 3"), message)
        XCTAssertTrue(message.contains("bind: address already in use"), message)
    }

    func testMissingExecutableThrows() throws {
        let manager = CoreManager()
        let dir = FileManager.default.temporaryDirectory
        XCTAssertThrowsError(try manager.start(
            executable: dir.appendingPathComponent("does-not-exist-\(UUID().uuidString)"),
            configuration: dir.appendingPathComponent("x.yaml"),
            home: dir
        ))
    }

    func testDefaultValidatorRejectsDirectoryAndShellScript() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("core-validator-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)

        let directoryExecutable = dir.appendingPathComponent("fake-dir")
        try FileManager.default.createDirectory(at: directoryExecutable, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directoryExecutable.path)
        let manager = CoreManager()
        XCTAssertThrowsError(try manager.start(executable: directoryExecutable, configuration: config, home: dir)) { error in
            XCTAssertTrue(error.localizedDescription.contains("regular file"), error.localizedDescription)
        }

        let script = dir.appendingPathComponent("fake-script")
        try "#!/bin/sh\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        XCTAssertThrowsError(try manager.start(executable: script, configuration: config, home: dir)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Mach-O"), error.localizedDescription)
        }
    }

    func testDoubleStartThrowsAndKeepsOriginalProcess() async throws {
        let (dir, script) = try makeScript("trap 'exit 0' TERM\nwhile true; do sleep 0.1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)
        let manager = relaxedManager()
        try manager.start(executable: script, configuration: config, home: dir)
        try await waitForRunning(manager)
        let firstPID = try XCTUnwrap(manager.currentPID)

        XCTAssertThrowsError(try manager.start(executable: script, configuration: config, home: dir)) { error in
            XCTAssertTrue(error.localizedDescription.contains("already running"), error.localizedDescription)
        }
        XCTAssertEqual(manager.currentPID, firstPID)
        await manager.stop(timeout: 2)
        XCTAssertNil(manager.currentPID)
    }

    func testOccupiedControllerAndMixedPortsAreRejected() throws {
        let listener = try occupyLoopbackPort()
        defer { Darwin.close(listener.fd) }
        XCTAssertFalse(CoreManager.isPortAvailable(host: "127.0.0.1", port: listener.port))

        let (dir, script) = try makeScript("while true; do sleep 0.1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = CoreManager(
            portChecker: { host, port in CoreManager.isPortAvailable(host: host, port: port) },
            executableValidator: { _ in }
        )

        let controllerConfig = try makeConfig(
            "mode: rule\nexternal-controller: \"127.0.0.1:\(listener.port)\"\nmixed-port: 0\n",
            in: dir
        )
        XCTAssertThrowsError(try manager.start(executable: script, configuration: controllerConfig, home: dir)) { error in
            XCTAssertTrue(error.localizedDescription.contains("controller port"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("already in use"), error.localizedDescription)
        }
        XCTAssertNil(manager.currentPID)

        let mixedConfig = try makeConfig(
            "mode: rule\nexternal-controller: \"\"\nmixed-port: \(listener.port)\n",
            in: dir
        )
        XCTAssertThrowsError(try manager.start(executable: script, configuration: mixedConfig, home: dir)) { error in
            XCTAssertTrue(error.localizedDescription.contains("mixed port"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("already in use"), error.localizedDescription)
        }
        XCTAssertNil(manager.currentPID)
    }

    func testStopEscalatesToSIGKILLWhenTermIgnored() async throws {
        let (dir, script) = try makeScript("trap '' TERM\nwhile true; do sleep 1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)
        let manager = relaxedManager()
        try manager.start(executable: script, configuration: config, home: dir)
        try await waitForRunning(manager)
        let pid = try XCTUnwrap(manager.currentPID)

        let started = Date()
        await manager.stop(timeout: 0.2)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 3.0)
        XCTAssertNil(manager.currentPID)
        if case .stopped = manager.currentState {} else { XCTFail("expected stopped") }
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testLogsAreClassifiedAndDeliveredInBatchesWithoutDeadlock() async throws {
        let scriptBody = """
        trap 'exit 0' TERM
        echo "plain line"
        echo "level=warn warning line"
        echo "level=error error line"
        echo "level=debug debug line"
        echo "level=trace trace line"
        echo "stderr line" >&2
        while true; do sleep 0.1; done
        """
        let (dir, script) = try makeScript(scriptBody)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)
        let manager = relaxedManager()
        let logs = CoreTestBox<[CoreLogMessage]>([])
        let delivered = expectation(description: "logs delivered")
        let fulfilled = CoreTestBox(false)
        manager.onLog = { message in
            _ = manager.currentState
            _ = manager.currentPID
            let shouldFulfill = logs.withLock { list -> Bool in
                list.append(message)
                return list.count >= 6
            }
            if shouldFulfill {
                let first = fulfilled.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if first { delivered.fulfill() }
            }
        }
        try manager.start(executable: script, configuration: config, home: dir)
        await fulfillment(of: [delivered], timeout: 4)
        await manager.stop(timeout: 2)

        let captured = logs.value
        func level(for needle: String) -> String? {
            captured.first(where: { $0.payload.contains(needle) })?.level
        }
        XCTAssertEqual(level(for: "plain line"), "info")
        XCTAssertEqual(level(for: "warning line"), "warning")
        XCTAssertEqual(level(for: "error line"), "error")
        XCTAssertEqual(level(for: "debug line"), "debug")
        XCTAssertEqual(level(for: "trace line"), "trace")
        XCTAssertEqual(level(for: "stderr line"), "error")
    }

    func testBatchHandlerReceivesMessages() async throws {
        let (dir, script) = try makeScript("trap 'exit 0' TERM\necho 'batch line'\nwhile true; do sleep 0.1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)
        let manager = relaxedManager()
        let delivered = expectation(description: "batch")
        let batches = CoreTestBox<[[CoreLogMessage]]>([])
        let fulfilled = CoreTestBox(false)
        manager.onLog = { _ in
            XCTFail("onLog should not be called when onLogBatch is installed")
        }
        manager.onLogBatch = { batch in
            let count = batches.withLock { list -> Int in
                list.append(batch)
                return list.reduce(0) { $0 + $1.count }
            }
            if count >= 1 {
                let first = fulfilled.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if first { delivered.fulfill() }
            }
        }
        try manager.start(executable: script, configuration: config, home: dir)
        await fulfillment(of: [delivered], timeout: 4)
        await manager.stop(timeout: 2)
        XCTAssertTrue(batches.value.flatMap { $0 }.contains(where: { $0.payload.contains("batch line") }))
    }

    func testWaitUntilReadyRequiresLiveProcessAndMatchingController() async throws {
        let (dir, script) = try makeScript("trap 'exit 0' TERM\nwhile true; do sleep 0.1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig(
            "mode: rule\nexternal-controller: \"127.0.0.1:19097\"\nsecret: \"s3cret\"\nmixed-port: 17897\n",
            in: dir
        )
        let probes = CoreTestBox<[(path: String, auth: String?)]>([])
        let readyProbe: CoreManager.ReadinessProbe = { request in
            probes.withLock { $0.append((request.url?.path ?? "", request.value(forHTTPHeaderField: "Authorization"))) }
            switch request.url?.path ?? "" {
            case "/version":
                return (200, Data(#"{"version":"v1.26.0"}"#.utf8))
            case "/configs":
                return (200, Data(#"{"mixed-port":17897}"#.utf8))
            default:
                return nil
            }
        }
        let manager = CoreManager(
            portChecker: { _, _ in true },
            executableValidator: { _ in },
            readinessProbe: readyProbe
        )
        try manager.start(executable: script, configuration: config, home: dir)
        let ready = await manager.waitUntilReady(timeout: 1.5)
        XCTAssertTrue(ready)
        let recorded = probes.value
        XCTAssertTrue(recorded.contains(where: { $0.path == "/version" && $0.auth == "Bearer s3cret" }))
        XCTAssertTrue(recorded.contains(where: { $0.path == "/configs" }))
        await manager.stop(timeout: 1)

        // Mismatched mixed-port must keep waiting and then fail with a short timeout.
        let mismatchConfig = try makeConfig(
            "mode: rule\nexternal-controller: \"127.0.0.1:19097\"\nsecret: \"s3cret\"\nmixed-port: 17897\n",
            in: dir
        )
        let mismatchManager = CoreManager(
            portChecker: { _, _ in true },
            executableValidator: { _ in },
            readinessProbe: { request in
                switch request.url?.path ?? "" {
                case "/version":
                    return (200, Data(#"{"version":"v1.26.0"}"#.utf8))
                case "/configs":
                    return (200, Data(#"{"mixed-port":12345}"#.utf8))
                default:
                    return nil
                }
            }
        )
        try mismatchManager.start(executable: script, configuration: mismatchConfig, home: dir)
        let mismatchReady = await mismatchManager.waitUntilReady(timeout: 0.35)
        XCTAssertFalse(mismatchReady)
        await mismatchManager.stop(timeout: 1)

        // A child that exits before answering must not be reported ready.
        let (exitDir, exitScript) = try makeScript("exit 7\n")
        defer { try? FileManager.default.removeItem(at: exitDir) }
        let exitConfig = try makeConfig(
            "mode: rule\nexternal-controller: \"127.0.0.1:19098\"\nmixed-port: 17898\n",
            in: exitDir
        )
        let exitManager = CoreManager(
            portChecker: { _, _ in true },
            executableValidator: { _ in },
            readinessProbe: { request in
                switch request.url?.path ?? "" {
                case "/version":
                    return (200, Data(#"{"version":"v1.26.0"}"#.utf8))
                case "/configs":
                    return (200, Data(#"{"mixed-port":17898}"#.utf8))
                default:
                    return nil
                }
            }
        )
        try exitManager.start(executable: exitScript, configuration: exitConfig, home: exitDir)
        let exitDeadline = Date().addingTimeInterval(1)
        while exitManager.currentPID != nil && Date() < exitDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(exitManager.currentPID)
        let exitReady = await exitManager.waitUntilReady(timeout: 0.5)
        XCTAssertFalse(exitReady)
        await exitManager.stop(timeout: 1)
    }

    func testForceStopSynchronouslyCleansUpProcess() async throws {
        let (dir, script) = try makeScript("trap 'exit 0' TERM\nwhile true; do sleep 0.1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)
        let manager = relaxedManager()
        try manager.start(executable: script, configuration: config, home: dir)
        let pid = try XCTUnwrap(manager.currentPID)
        manager.forceStopSynchronously()
        if case .stopped = manager.currentState {} else { XCTFail("expected stopped") }
        XCTAssertNil(manager.currentPID)
        XCTAssertEqual(kill(pid, 0), -1)
    }

    // MARK: - R3 hardening

    func testValidateExecutableRejectsInvalidFilesAndAcceptsSignedMachO() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("core-validator-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let directory = dir.appendingPathComponent("as-directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try CoreManager.validateExecutable(at: directory)) { error in
            XCTAssertTrue(error.localizedDescription.contains("regular file"), error.localizedDescription)
        }

        let script = try makeExecutableScript("as-script", in: dir, body: "#!/bin/sh\nexit 0\n")
        XCTAssertThrowsError(try CoreManager.validateExecutable(at: script)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Mach-O"), error.localizedDescription)
        }

        // A syntactically valid thin Mach-O header for the opposite host architecture.
        var header = Data([0xCF, 0xFA, 0xED, 0xFE])
        #if arch(arm64)
        let wrongCPU: UInt32 = 0x0100_0007 // x86_64
        #else
        let wrongCPU: UInt32 = 0x0100_000C // arm64
        #endif
        var littleEndianCPU = wrongCPU.littleEndian
        let cpuBytes: [UInt8] = withUnsafeBytes(of: &littleEndianCPU) { Array($0) }
        header.append(contentsOf: cpuBytes)
        header.append(Data(count: max(0, 32 - header.count)))
        let wrongArch = dir.appendingPathComponent("wrong-arch")
        try header.write(to: wrongArch, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrongArch.path)
        XCTAssertThrowsError(try CoreManager.validateExecutable(at: wrongArch)) { error in
            XCTAssertTrue(error.localizedDescription.contains("architecture"), error.localizedDescription)
        }

        let valid = dir.appendingPathComponent("valid-core")
        try copyValidMachO(to: valid)
        XCTAssertNoThrow(try CoreManager.validateExecutable(at: valid))
    }

    func testLocateCoreSkipsInvalidCandidatesAndStrictExplicitOverride() throws {
        let originalOverride = getenv("CLASH_VERGE_CORE").map { String(cString: $0) }
        defer {
            if let originalOverride {
                setenv("CLASH_VERGE_CORE", originalOverride, 1)
            } else {
                unsetenv("CLASH_VERGE_CORE")
            }
        }
        unsetenv("CLASH_VERGE_CORE")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-paths-validated-\(UUID().uuidString)", isDirectory: true)
        let paths = AppPaths(home: root.appendingPathComponent("home", isDirectory: true), isDevelopment: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: paths.coreDirectory, withIntermediateDirectories: true)

        // An invalid script in the first (higher-priority) candidate must not hide a valid core.
        let invalid = try makeExecutableScript("mihomo", in: paths.coreDirectory, body: "#!/bin/sh\nexit 0\n")
        let valid = paths.coreDirectory.appendingPathComponent("verge-mihomo")
        try copyValidMachO(to: valid)
        let located = try XCTUnwrap(paths.locateCore(named: "verge-mihomo"))
        XCTAssertEqual(located.resolvingSymlinksInPath().path, valid.resolvingSymlinksInPath().path)

        // Explicit invalid CLASH_VERGE_CORE returns nil instead of silently falling back.
        setenv("CLASH_VERGE_CORE", invalid.path, 1)
        XCTAssertNil(paths.locateCore(named: "verge-mihomo"))
        setenv("CLASH_VERGE_CORE", root.path, 1)
        XCTAssertNil(paths.locateCore(named: "verge-mihomo"))

        setenv("CLASH_VERGE_CORE", valid.path, 1)
        XCTAssertEqual(
            paths.locateCore(named: "verge-mihomo")?.resolvingSymlinksInPath().path,
            valid.resolvingSymlinksInPath().path
        )
    }

    func testStopCancellationEscalatesImmediately() async throws {
        let (dir, script) = try makeScript("trap '' TERM\nwhile true; do sleep 1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)
        let manager = relaxedManager()
        try manager.start(executable: script, configuration: config, home: dir)
        try await waitForRunning(manager)
        let pid = try XCTUnwrap(manager.currentPID)

        let stopTask = Task { await manager.stop(timeout: 5) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let cancelledAt = Date()
        stopTask.cancel()
        await stopTask.value
        let elapsed = Date().timeIntervalSince(cancelledAt)
        XCTAssertLessThan(elapsed, 1.5)
        XCTAssertNil(manager.currentPID)
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testWaitUntilReadyWithoutControllerWaitsBrieflyAndDetectsExit() async throws {
        let (dir, script) = try makeScript("trap 'exit 0' TERM\nwhile true; do sleep 0.1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)
        let manager = relaxedManager()
        try manager.start(executable: script, configuration: config, home: dir)

        let started = Date()
        let ready = await manager.waitUntilReady(timeout: 2)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(ready)
        XCTAssertGreaterThanOrEqual(elapsed, 0.4)
        XCTAssertLessThan(elapsed, 1.5)
        await manager.stop(timeout: 1)

        let (exitDir, exitScript) = try makeScript("exit 0\n")
        defer { try? FileManager.default.removeItem(at: exitDir) }
        let exitConfig = try makeConfig(
            "mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n",
            in: exitDir
        )
        let exitManager = relaxedManager()
        try exitManager.start(executable: exitScript, configuration: exitConfig, home: exitDir)
        let exitStarted = Date()
        let exitReady = await exitManager.waitUntilReady(timeout: 2)
        XCTAssertFalse(exitReady)
        XCTAssertLessThan(Date().timeIntervalSince(exitStarted), 1.5)
        await exitManager.stop(timeout: 1)
    }

    func testWaitUntilReadyBoundsStuckReadinessProbe() async throws {
        let (dir, script) = try makeScript("trap 'exit 0' TERM\nwhile true; do sleep 0.1; done\n")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig(
            "mode: rule\nexternal-controller: \"127.0.0.1:19099\"\nmixed-port: 17899\n",
            in: dir
        )
        let manager = CoreManager(
            portChecker: { _, _ in true },
            executableValidator: { _ in },
            readinessProbe: { _ in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return (200, Data(#"{"version":"v1.26.0"}"#.utf8))
            }
        )
        try manager.start(executable: script, configuration: config, home: dir)
        let started = Date()
        let ready = await manager.waitUntilReady(timeout: 0.4)
        XCTAssertFalse(ready)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        await manager.stop(timeout: 1)
    }

    func testBatchHandlerPreservesOrder() async throws {
        let scriptBody = """
        trap 'exit 0' TERM
        i=1
        while [ "$i" -le 200 ]; do
          echo "ordered line $i"
          i=$((i + 1))
        done
        while true; do sleep 0.1; done
        """
        let (dir, script) = try makeScript(scriptBody)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try makeConfig("mode: rule\nexternal-controller: \"\"\nmixed-port: 0\n", in: dir)
        let manager = relaxedManager()
        let lines = CoreTestBox<[String]>([])
        let delivered = expectation(description: "ordered logs")
        let fulfilled = CoreTestBox(false)
        manager.onLog = { _ in
            XCTFail("onLog should not be called when onLogBatch is installed")
        }
        manager.onLogBatch = { batch in
            let all = lines.withLock { existing -> [String] in
                existing.append(contentsOf: batch.map(\.payload))
                return existing
            }
            if all.contains("ordered line 200") {
                let first = fulfilled.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if first { delivered.fulfill() }
            }
        }
        try manager.start(executable: script, configuration: config, home: dir)
        await fulfillment(of: [delivered], timeout: 4)
        await manager.stop(timeout: 2)
        let ordered = lines.value.filter { $0.hasPrefix("ordered line ") }
        XCTAssertEqual(ordered, (1...200).map { "ordered line \($0)" })
    }
}
