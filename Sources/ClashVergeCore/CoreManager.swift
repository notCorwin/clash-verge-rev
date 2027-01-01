import Foundation
import Darwin
import Security

/// Owns the mihomo child process and its lifecycle.
public final class CoreManager: @unchecked Sendable {
    public typealias LogHandler = @Sendable (CoreLogMessage) -> Void
    public typealias LogBatchHandler = @Sendable ([CoreLogMessage]) -> Void
    public typealias StateHandler = @Sendable (CoreRunState) -> Void
    typealias PortChecker = @Sendable (_ host: String, _ port: Int) -> Bool
    typealias ExecutableValidator = @Sendable (_ url: URL) throws -> Void
    typealias ReadinessProbe = @Sendable (_ request: URLRequest) async -> (Int, Data)?

    private struct StartupConfig: Sendable {
        let controllerHost: String?
        let controllerPort: Int?
        let secret: String
        let mixedPort: Int?
    }

    private let queue = DispatchQueue(label: "io.github.clash-verge-rev.core-manager")
    private let callbackQueue = DispatchQueue(label: "io.github.clash-verge-rev.core-manager.callbacks")
    private let handlerLock = NSLock()
    private let bufferLock = NSLock()
    private let pipeLock = NSLock()
    private let portChecker: PortChecker
    private let executableValidator: ExecutableValidator
    private let readinessProbe: ReadinessProbe
    private let enforcesCLASHCoreOverride: Bool

    private var process: Process?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var state: CoreRunState = .stopped
    private var intentionalStop = false
    private var executableURL: URL?
    private var startupConfig: StartupConfig?

    private var _onLog: LogHandler?
    private var _onLogBatch: LogBatchHandler?
    private var _onStateChange: StateHandler?

    // Line/log buffers are shared with FileHandle readability handlers.
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var outputTail: [String] = []
    private var pendingLogs: [CoreLogMessage] = []
    private var pendingLogBytes = 0
    private var flushScheduled = false

    private static let maxPendingLogs = 2048
    private static let maxPendingLogBytes = 1024 * 1024
    private static let maxRecentOutput = 80
    private static let maxLineBytes = 16 * 1024
    private static let logFlushInterval: TimeInterval = 0.05
    private static let immediateFlushThreshold = 64

    public init() {
        self.portChecker = { host, port in CoreManager.isPortAvailable(host: host, port: port) }
        self.executableValidator = { url in try CoreManager.validateExecutable(at: url) }
        self.readinessProbe = { request in await CoreManager.probe(request) }
        self.enforcesCLASHCoreOverride = true
    }

    init(
        portChecker: @escaping PortChecker,
        executableValidator: @escaping ExecutableValidator,
        readinessProbe: @escaping ReadinessProbe = { _ in nil }
    ) {
        self.portChecker = portChecker
        self.executableValidator = executableValidator
        self.readinessProbe = readinessProbe
        self.enforcesCLASHCoreOverride = false
    }

    /// Called in bounded batches from a serial callback queue (never under the lifecycle lock).
    public var onLog: LogHandler? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return _onLog
        }
        set {
            handlerLock.lock()
            _onLog = newValue
            handlerLock.unlock()
        }
    }

    /// When set, receives each throttled batch in one call; otherwise `onLog` is invoked per message.
    public var onLogBatch: LogBatchHandler? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return _onLogBatch
        }
        set {
            handlerLock.lock()
            _onLogBatch = newValue
            handlerLock.unlock()
        }
    }

    public var onStateChange: StateHandler? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return _onStateChange
        }
        set {
            handlerLock.lock()
            _onStateChange = newValue
            handlerLock.unlock()
        }
    }

    public var currentState: CoreRunState {
        queue.sync { state }
    }

    public var currentPID: Int32? {
        queue.sync { process?.isRunning == true ? process?.processIdentifier : nil }
    }

    public var currentExecutable: URL? {
        queue.sync { executableURL }
    }

    public var recentOutput: [String] {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return outputTail
    }

    // MARK: - Lifecycle

    public func start(executable: URL, configuration: URL, home: URL, extraArguments: [String] = []) throws {
        try queue.sync {
            if let process, process.isRunning {
                throw AppError("Mihomo core is already running.")
            }
            if process != nil {
                clearPipesLocked()
                process = nil
                startupConfig = nil
            }
            if enforcesCLASHCoreOverride,
               let explicit = ProcessInfo.processInfo.environment["CLASH_VERGE_CORE"],
               !explicit.isEmpty {
                let expected = URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath)
                    .standardizedFileURL.resolvingSymlinksInPath()
                let actual = executable.standardizedFileURL.resolvingSymlinksInPath()
                guard expected.path == actual.path else {
                    throw AppError("CLASH_VERGE_CORE points to an invalid mihomo core at \(explicit). Fix or unset CLASH_VERGE_CORE.")
                }
            }
            try executableValidator(executable)
            let startup = try Self.loadStartupConfig(configuration)
            try checkPorts(startup)

            intentionalStop = false
            resetBuffers()
            executableURL = executable
            startupConfig = startup

            let task = Process()
            task.executableURL = executable
            task.arguments = ["-d", home.path, "-f", configuration.path] + extraArguments
            task.currentDirectoryURL = home
            var environment = ProcessInfo.processInfo.environment
            let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            environment["PATH"] = (environment["PATH"].map { "\($0):\(extraPaths)" }) ?? extraPaths
            task.environment = environment

            let outPipe = Pipe()
            let errPipe = Pipe()
            task.standardOutput = outPipe
            task.standardError = errPipe
            task.standardInput = FileHandle.nullDevice

            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                guard let self else { return }
                self.pipeLock.lock()
                defer { self.pipeLock.unlock() }
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    self.finishStream(isError: false)
                } else {
                    self.ingest(data: data, isError: false)
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                guard let self else { return }
                self.pipeLock.lock()
                defer { self.pipeLock.unlock() }
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    self.finishStream(isError: true)
                } else {
                    self.ingest(data: data, isError: true)
                }
            }
            task.terminationHandler = { [weak self] finished in
                guard let self else { return }
                self.queue.async {
                    guard self.process === finished else { return }
                    self.drainAndClearPipesLocked()
                    self.finishStream(isError: false)
                    self.finishStream(isError: true)
                    self.flushPendingLogsLocked()
                    self.process = nil
                    self.startupConfig = nil
                    if self.intentionalStop {
                        self.emitStateLocked(.stopped)
                    } else {
                        let tail = self.recentOutputSnapshot()
                        let reason = finished.terminationReason == .uncaughtSignal
                            ? "Core exited after signal \(finished.terminationStatus)"
                            : "Core exited with status \(finished.terminationStatus)"
                        let message = tail.isEmpty ? reason : "\(reason)\n\(tail)"
                        self.emitStateLocked(.failed(message))
                    }
                }
            }

            self.process = task
            self.stdoutPipe = outPipe
            self.stderrPipe = errPipe
            emitStateLocked(.starting)
            do {
                try task.run()
            } catch {
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                self.process = nil
                clearPipesLocked()
                startupConfig = nil
                let description = error.localizedDescription
                emitStateLocked(.failed("Failed to launch mihomo: \(description)"))
                throw AppError("Failed to launch mihomo: \(description)")
            }
            emitStateLocked(.running)
        }
    }

    private func checkPorts(_ startup: StartupConfig) throws {
        if let host = startup.controllerHost, let port = startup.controllerPort {
            let loopbackFree = portChecker(host, port)
            let wildcardFree = host == "0.0.0.0" ? true : portChecker("0.0.0.0", port)
            guard loopbackFree && wildcardFree else {
                throw AppError("Mihomo controller port \(host):\(port) is already in use. Stop the other process or change the controller port in Settings.")
            }
        }
        if let mixedPort = startup.mixedPort {
            let loopbackFree = portChecker("127.0.0.1", mixedPort)
            let wildcardFree = portChecker("0.0.0.0", mixedPort)
            guard loopbackFree && wildcardFree else {
                throw AppError("Mihomo mixed port \(mixedPort) is already in use. Stop the other process or change the mixed port in Settings.")
            }
        }
    }

    private func sleepUnlessCancelled(_ nanoseconds: UInt64) async -> Bool {
        if Task.isCancelled { return false }
        do {
            try await Task.sleep(nanoseconds: nanoseconds)
        } catch {
            return false
        }
        return !Task.isCancelled
    }

    /// Waits until the launched mihomo responds on its controller with the expected configuration
    /// while the child process is still alive. Without a configured controller it waits a short
    /// stabilization interval (bounded by `timeout`) and reports whether the process stayed alive.
    public func waitUntilReady(timeout: TimeInterval = 8) async -> Bool {
        let snapshot: (Process, StartupConfig)? = queue.sync {
            guard let process, process.isRunning else { return nil }
            return (process, startupConfig ?? StartupConfig(controllerHost: nil, controllerPort: nil, secret: "", mixedPort: nil))
        }
        guard let (child, config) = snapshot else { return false }
        guard timeout > 0 else { return false }
        if Task.isCancelled { return false }

        guard let host = config.controllerHost, let port = config.controllerPort else {
            let settleDeadline = Date().addingTimeInterval(min(timeout, 0.5))
            while true {
                if Task.isCancelled { return false }
                guard child.isRunning, queue.sync(execute: { self.process === child }) else { return false }
                let remaining = settleDeadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                let step = UInt64(max(0.005, min(0.05, remaining)) * 1_000_000_000)
                guard await sleepUnlessCancelled(step) else { return false }
            }
            return !Task.isCancelled && child.isRunning && queue.sync(execute: { self.process === child })
        }

        let hostPart = host.contains(":") ? "[\(host)]" : host
        let base = "http://\(hostPart):\(port)"
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if Task.isCancelled { return false }
            let alive = child.isRunning && queue.sync { self.process === child }
            guard alive else { return false }

            let versionTimeout = max(0.05, min(0.8, deadline.timeIntervalSinceNow))
            let versionRequest = makeProbeRequest(
                base: base,
                path: "/version",
                secret: config.secret,
                timeout: versionTimeout
            )
            if let (status, data) = await probeWithTimeout(versionRequest, timeout: versionTimeout),
               status == 200,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let version = object["version"] as? String,
               !version.isEmpty {
                var configMatches = true
                if let mixedPort = config.mixedPort {
                    configMatches = false
                    let configRemaining = deadline.timeIntervalSinceNow
                    if configRemaining > 0 {
                        let configTimeout = max(0.05, min(0.8, configRemaining))
                        let configRequest = makeProbeRequest(
                            base: base,
                            path: "/configs",
                            secret: config.secret,
                            timeout: configTimeout
                        )
                        if let (configStatus, configData) = await probeWithTimeout(configRequest, timeout: configTimeout),
                           configStatus == 200,
                           let configObject = try? JSONSerialization.jsonObject(with: configData) as? [String: Any],
                           let reported = (configObject["mixed-port"] as? NSNumber)?.intValue
                                ?? (configObject["mixedPort"] as? NSNumber)?.intValue,
                           reported == mixedPort {
                            configMatches = true
                        }
                    }
                }
                let stillAlive = child.isRunning && queue.sync { self.process === child }
                if configMatches && stillAlive && !Task.isCancelled { return true }
            }

            let sleepSeconds = min(0.12, deadline.timeIntervalSinceNow)
            if sleepSeconds <= 0 { break }
            let sleepNanoseconds = UInt64(max(0.001, sleepSeconds) * 1_000_000_000)
            guard await sleepUnlessCancelled(sleepNanoseconds) else { return false }
        }
        return false
    }

    private final class ProbeRace: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var result: (Int, Data)?
        private var continuation: CheckedContinuation<(Int, Data)?, Never>?

        func wait() async -> (Int, Data)? {
            await withCheckedContinuation { (continuation: CheckedContinuation<(Int, Data)?, Never>) in
                lock.lock()
                if finished {
                    let value = result
                    lock.unlock()
                    continuation.resume(returning: value)
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }

        func finish(_ value: (Int, Data)?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            result = value
            let waiter = continuation
            continuation = nil
            lock.unlock()
            waiter?.resume(returning: value)
        }
    }

    /// Runs one readiness probe with an independent timeout so a stuck probe can never hang
    /// the caller past the requested round deadline.
    private func probeWithTimeout(_ request: URLRequest, timeout: TimeInterval) async -> (Int, Data)? {
        let probe = readinessProbe
        let race = ProbeRace()
        let timeoutNanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
        let probeTask = Task {
            let result = await probe(request)
            race.finish(result)
        }
        let timeoutTask = Task {
            if timeoutNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            }
            race.finish(nil)
        }
        let result = await withTaskCancellationHandler(operation: {
            await race.wait()
        }, onCancel: {
            probeTask.cancel()
            timeoutTask.cancel()
            race.finish(nil)
        })
        probeTask.cancel()
        timeoutTask.cancel()
        return result
    }

    private func makeProbeRequest(base: String, path: String, secret: String, timeout: TimeInterval) -> URLRequest {
        let url = URL(string: base + path) ?? URL(string: "http://127.0.0.1/\(path)")!
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !secret.isEmpty {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private static func probe(_ request: URLRequest) async -> (Int, Data)? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = min(1, max(0.2, request.timeoutInterval))
        configuration.timeoutIntervalForResource = min(1, max(0.2, request.timeoutInterval))
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            return (http.statusCode, data)
        } catch {
            return nil
        }
    }

    public func stop(timeout: TimeInterval = 4) async {
        let running: Process? = queue.sync {
            intentionalStop = true
            return process
        }
        guard let running else {
            queue.sync {
                guard process == nil else { return }
                drainAndClearPipesLocked()
                finishStream(isError: false)
                finishStream(isError: true)
                flushPendingLogsLocked()
                startupConfig = nil
                emitStateLocked(.stopped)
            }
            return
        }

        queue.sync {
            if self.process === running {
                emitStateLocked(.stopping)
            }
        }

        if running.isRunning {
            running.terminate()
        }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        var cancelled = false
        while running.isRunning && Date() < deadline {
            if Task.isCancelled {
                cancelled = true
                break
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let step = UInt64(max(0.001, min(0.04, remaining)) * 1_000_000_000)
            if !(await sleepUnlessCancelled(step)) {
                cancelled = true
                break
            }
        }
        if running.isRunning {
            let pid = running.processIdentifier
            if pid > 0 { _ = kill(pid, SIGKILL) }
            if !cancelled {
                let killDeadline = Date().addingTimeInterval(2)
                while running.isRunning && Date() < killDeadline {
                    if !(await sleepUnlessCancelled(20_000_000)) { break }
                }
            }
        }
        running.waitUntilExit()

        queue.sync {
            if self.process === running {
                drainAndClearPipesLocked()
                finishStream(isError: false)
                finishStream(isError: true)
                flushPendingLogsLocked()
                self.process = nil
                startupConfig = nil
                emitStateLocked(.stopped)
            } else if self.process == nil {
                drainAndClearPipesLocked()
                finishStream(isError: false)
                finishStream(isError: true)
                flushPendingLogsLocked()
                startupConfig = nil
                emitStateLocked(.stopped)
            }
        }
    }

    public func restart(executable: URL, configuration: URL, home: URL) async throws {
        await stop()
        try start(executable: executable, configuration: configuration, home: home)
    }

    public func forceStopSynchronously() {
        let running: Process? = queue.sync {
            intentionalStop = true
            return process
        }
        if let running, running.isRunning {
            running.terminate()
            let deadline = Date().addingTimeInterval(2)
            while running.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if running.isRunning {
                let pid = running.processIdentifier
                if pid > 0 { _ = kill(pid, SIGKILL) }
                let killDeadline = Date().addingTimeInterval(1.5)
                while running.isRunning && Date() < killDeadline {
                    usleep(10_000)
                }
            }
            running.waitUntilExit()
        }
        queue.sync {
            guard process == nil || process === running else { return }
            drainAndClearPipesLocked()
            finishStream(isError: false)
            finishStream(isError: true)
            flushPendingLogsLocked()
            process = nil
            startupConfig = nil
            emitStateLocked(.stopped)
        }
    }

    // MARK: - State and callbacks (must be called on `queue`)

    private func emitStateLocked(_ newState: CoreRunState) {
        guard state != newState else { return }
        state = newState
        handlerLock.lock()
        let handler = _onStateChange
        handlerLock.unlock()
        guard let handler else { return }
        callbackQueue.async {
            handler(newState)
        }
    }

    private func clearPipesLocked() {
        if let pipe = stdoutPipe {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
        if let pipe = stderrPipe {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
        stdoutPipe = nil
        stderrPipe = nil
    }

    private func drainAndClearPipesLocked() {
        pipeLock.lock()
        defer { pipeLock.unlock() }
        if let pipe = stdoutPipe {
            pipe.fileHandleForReading.readabilityHandler = nil
            drainPipe(pipe, isError: false)
        }
        if let pipe = stderrPipe {
            pipe.fileHandleForReading.readabilityHandler = nil
            drainPipe(pipe, isError: true)
        }
        stdoutPipe = nil
        stderrPipe = nil
    }

    private func drainPipe(_ pipe: Pipe, isError: Bool) {
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fd >= 0 else { return }
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if count > 0 {
                ingest(data: Data(buffer[0..<count]), isError: isError)
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags)
        }
    }

    private func recentOutputSnapshot() -> [String] {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return outputTail
    }

    // MARK: - Log ingestion

    private func resetBuffers() {
        bufferLock.lock()
        stdoutBuffer.removeAll()
        stderrBuffer.removeAll()
        outputTail.removeAll()
        pendingLogs.removeAll()
        pendingLogBytes = 0
        flushScheduled = false
        bufferLock.unlock()
    }

    private func ingest(data: Data, isError: Bool) {
        var scheduleDelay: TimeInterval?
        bufferLock.lock()
        var buffer = isError ? stderrBuffer : stdoutBuffer
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            if var line = String(data: lineData, encoding: .utf8) {
                line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                if !line.isEmpty { lines.append(line) }
            }
        }
        if buffer.count > 64 * 1024 {
            buffer.removeFirst(buffer.count - 32 * 1024)
        }
        if isError {
            stderrBuffer = buffer
        } else {
            stdoutBuffer = buffer
        }
        for line in lines {
            appendLogLocked(line, isError: isError)
        }
        if !pendingLogs.isEmpty, !flushScheduled {
            flushScheduled = true
            scheduleDelay = pendingLogs.count >= Self.immediateFlushThreshold ? 0 : Self.logFlushInterval
        }
        bufferLock.unlock()
        if let delay = scheduleDelay {
            scheduleFlush(after: delay)
        }
    }

    private func finishStream(isError: Bool) {
        var scheduleDelay: TimeInterval?
        bufferLock.lock()
        var buffer = isError ? stderrBuffer : stdoutBuffer
        if !buffer.isEmpty {
            if var line = String(data: buffer, encoding: .utf8) {
                line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                if !line.isEmpty { appendLogLocked(line, isError: isError) }
            }
            buffer.removeAll()
        }
        if isError {
            stderrBuffer = buffer
        } else {
            stdoutBuffer = buffer
        }
        if !pendingLogs.isEmpty, !flushScheduled {
            flushScheduled = true
            scheduleDelay = 0
        }
        bufferLock.unlock()
        if let delay = scheduleDelay {
            scheduleFlush(after: delay)
        }
    }

    private func scheduleFlush(after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.flushPendingLogsLocked()
        }
    }

    private func appendLogLocked(_ rawLine: String, isError: Bool) {
        let line = Self.truncatedLine(rawLine)
        outputTail.append(line)
        if outputTail.count > Self.maxRecentOutput {
            outputTail.removeFirst(outputTail.count - Self.maxRecentOutput)
        }
        let level = Self.logLevel(for: line, isError: isError)
        let message = CoreLogMessage(level: level, payload: line)
        pendingLogs.append(message)
        pendingLogBytes += level.utf8.count + line.utf8.count
        while pendingLogs.count > Self.maxPendingLogs || pendingLogBytes > Self.maxPendingLogBytes {
            let removed = pendingLogs.removeFirst()
            pendingLogBytes -= removed.level.utf8.count + removed.payload.utf8.count
        }
    }

    private func flushPendingLogsLocked() {
        bufferLock.lock()
        let batch = pendingLogs
        pendingLogs.removeAll(keepingCapacity: true)
        pendingLogBytes = 0
        flushScheduled = false
        bufferLock.unlock()
        guard !batch.isEmpty else { return }
        handlerLock.lock()
        let logHandler = _onLog
        let batchHandler = _onLogBatch
        handlerLock.unlock()
        callbackQueue.async {
            if let batchHandler {
                batchHandler(batch)
            } else if let logHandler {
                for message in batch {
                    logHandler(message)
                }
            }
        }
    }

    private static func truncatedLine(_ line: String) -> String {
        guard line.utf8.count > maxLineBytes else { return line }
        return String(decoding: Array(line.utf8.prefix(maxLineBytes)), as: UTF8.self) + "…"
    }

    private static func logLevel(for line: String, isError: Bool) -> String {
        let lower = line.lowercased()
        if lower.contains("level=error") || lower.contains("level=fatal")
            || lower.contains(" panic") || (isError && lower.contains("error")) {
            return "error"
        } else if lower.contains("level=warn") {
            return "warning"
        } else if lower.contains("level=debug") {
            return "debug"
        } else if lower.contains("level=trace") {
            return "trace"
        }
        return isError ? "error" : "info"
    }

    // MARK: - Configuration and executable validation

    private static func loadStartupConfig(_ configuration: URL) throws -> StartupConfig {
        let text: String
        do {
            text = try String(contentsOf: configuration, encoding: .utf8)
        } catch {
            throw AppError("Unable to read mihomo configuration at \(configuration.path): \(error.localizedDescription)")
        }
        guard let root = try? YAMLValue.parse(text), let map = root.objectValue else {
            return StartupConfig(controllerHost: nil, controllerPort: nil, secret: "", mixedPort: nil)
        }
        var lowered: [String: YAMLValue] = [:]
        for (key, value) in map {
            lowered[key.lowercased()] = value
        }
        var controllerHost: String?
        var controllerPort: Int?
        if let raw = lowered["external-controller"]?.scalarString?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            guard let parsed = ClashConfig.parseControllerAddress(raw) else {
                throw AppError("Invalid external-controller address in mihomo configuration: \(raw)")
            }
            controllerHost = parsed.host
            controllerPort = parsed.port
        }
        let secret = lowered["secret"]?.stringValue
            ?? lowered["secret"]?.intValue.map(String.init)
            ?? ""
        var mixedPort: Int?
        if let value = lowered["mixed-port"]?.intValue, value > 0, value <= 65535 {
            mixedPort = value
        }
        return StartupConfig(
            controllerHost: controllerHost,
            controllerPort: controllerPort,
            secret: secret,
            mixedPort: mixedPort
        )
    }

    #if arch(arm64)
    private static let hostCPUType: UInt32 = 0x0100_000C
    private static let hostArchName = "arm64"
    #elseif arch(x86_64)
    private static let hostCPUType: UInt32 = 0x0100_0007
    private static let hostArchName = "x86_64"
    #else
    private static let hostCPUType: UInt32 = 0
    private static let hostArchName = "unknown"
    #endif

    /// Validates that `url` is an executable Mach-O built for this Mac and, when signed,
    /// has a valid code signature. Used by both `CoreManager.start` and `AppPaths.locateCore`.
    public static func validateExecutable(at url: URL) throws {
        let path = url.path
        var info = stat()
        guard stat(path, &info) == 0 else {
            throw AppError("Mihomo core was not found at \(path). Install Homebrew mihomo or place verge-mihomo in the app bundle.")
        }
        guard (info.st_mode & 0o170000) == 0o100000 else {
            throw AppError("Mihomo core at \(path) is not a regular file.")
        }
        guard access(path, X_OK) == 0 else {
            throw AppError("Mihomo core at \(path) is not executable.")
        }
        if getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) >= 0 {
            throw AppError("Mihomo core at \(path) is quarantined by macOS. Remove the quarantine attribute or choose another binary.")
        }
        guard hostCPUType != 0 else {
            throw AppError("Unsupported host architecture for mihomo core.")
        }
        guard let handle = FileHandle(forReadingAtPath: path) else {
            throw AppError("Unable to read mihomo core at \(path).")
        }
        defer { try? handle.close() }
        let prefix = (try? handle.read(upToCount: 65_536)) ?? Data()
        guard let kind = cvMachOKind(prefix) else {
            throw AppError("Mihomo core at \(path) is not a valid Mach-O executable.")
        }

        var thinBigEndian = false
        var thinIs64 = false
        var sliceData = Data()
        switch kind {
        case .thin(let bigEndian, let is64):
            guard let cpu = cvReadU32(prefix, 4, bigEndian: bigEndian), cpu == hostCPUType else {
                throw AppError("Mihomo core at \(path) does not match this Mac's \(hostArchName) architecture.")
            }
            thinBigEndian = bigEndian
            thinIs64 = is64
            try? handle.seek(toOffset: 0)
            sliceData = (try? handle.read(upToCount: 1_048_576)) ?? Data()
        case .fat(let bigEndian, let is64):
            guard let sliceOffset = cvFatSliceOffset(prefix, bigEndian: bigEndian, is64: is64, hostCPU: hostCPUType) else {
                throw AppError("Mihomo core at \(path) does not contain a \(hostArchName) slice.")
            }
            do {
                try handle.seek(toOffset: sliceOffset)
            } catch {
                throw AppError("Unable to read mihomo core at \(path).")
            }
            sliceData = (try? handle.read(upToCount: 1_048_576)) ?? Data()
            guard let sliceKind = cvMachOKind(sliceData), case .thin(let sbe, let sis64) = sliceKind else {
                throw AppError("Mihomo core at \(path) has an invalid universal binary slice.")
            }
            thinBigEndian = sbe
            thinIs64 = sis64
        }

        let inspected = cvInspectThinMachO(sliceData, expectedCPU: hostCPUType, bigEndian: thinBigEndian, is64: thinIs64)
        guard inspected.cpuType == hostCPUType else {
            throw AppError("Mihomo core at \(path) does not match this Mac's \(hostArchName) architecture.")
        }
        guard inspected.commandsValid else {
            throw AppError("Mihomo core at \(path) has malformed Mach-O load commands.")
        }
        #if arch(arm64)
        if !inspected.hasCodeSignature {
            throw AppError("Mihomo core at \(path) is not code signed.")
        }
        #endif
        if inspected.hasCodeSignature {
            var code: SecStaticCode?
            let createStatus = SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(rawValue: 0), &code)
            guard createStatus == errSecSuccess, let code else {
                throw AppError("Unable to verify the code signature of mihomo core at \(path) (OSStatus \(createStatus)).")
            }
            let validity = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: 0), nil)
            guard validity == errSecSuccess else {
                throw AppError("Mihomo core at \(path) has an invalid code signature (OSStatus \(validity)).")
            }
        }
    }

    // MARK: - Port probing

    static func isPortAvailable(host: String, port: Int) -> Bool {
        guard port > 0, port <= 65535 else { return false }
        var resolved = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolved.isEmpty || resolved == "localhost" { resolved = "127.0.0.1" }
        let isIPv6 = resolved.contains(":")
        if isIPv6 {
            let trimmed = (resolved.hasPrefix("[") && resolved.hasSuffix("]"))
                ? String(resolved.dropFirst().dropLast())
                : resolved
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            if trimmed == "::" {
                addr.sin6_addr = in6addr_any
            } else if inet_pton(AF_INET6, trimmed, &addr.sin6_addr) != 1 {
                return true
            }
            let fd = socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { return true }
            defer { close(fd) }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            let result = withUnsafePointer(to: &addr) { pointer -> Int32 in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketPointer in
                    bind(fd, socketPointer, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            return result == 0
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        if resolved == "0.0.0.0" || resolved == "*" {
            addr.sin_addr = in_addr(s_addr: 0)
        } else if inet_pton(AF_INET, resolved, &addr.sin_addr) != 1 {
            return true
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &addr) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketPointer in
                bind(fd, socketPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}

// MARK: - Mach-O inspection helpers

private enum CVMachOKind {
    case thin(bigEndian: Bool, is64: Bool)
    case fat(bigEndian: Bool, is64: Bool)
}

private func cvMachOKind(_ data: Data) -> CVMachOKind? {
    guard data.count >= 4 else { return nil }
    let bytes = [data[data.startIndex], data[data.startIndex + 1], data[data.startIndex + 2], data[data.startIndex + 3]]
    switch (bytes[0], bytes[1], bytes[2], bytes[3]) {
    case (0xCF, 0xFA, 0xED, 0xFE): return .thin(bigEndian: false, is64: true)
    case (0xCE, 0xFA, 0xED, 0xFE): return .thin(bigEndian: false, is64: false)
    case (0xFE, 0xED, 0xFA, 0xCF): return .thin(bigEndian: true, is64: true)
    case (0xFE, 0xED, 0xFA, 0xCE): return .thin(bigEndian: true, is64: false)
    case (0xCA, 0xFE, 0xBA, 0xBE): return .fat(bigEndian: true, is64: false)
    case (0xCA, 0xFE, 0xBA, 0xBF): return .fat(bigEndian: true, is64: true)
    case (0xBE, 0xBA, 0xFE, 0xCA): return .fat(bigEndian: false, is64: false)
    case (0xBF, 0xBA, 0xFE, 0xCA): return .fat(bigEndian: false, is64: true)
    default: return nil
    }
}

private func cvReadU32(_ data: Data, _ offset: Int, bigEndian: Bool) -> UInt32? {
    guard offset >= 0, offset + 4 <= data.count else { return nil }
    return data.withUnsafeBytes { raw -> UInt32 in
        let bytes = raw.bindMemory(to: UInt8.self)
        let b0 = UInt32(bytes[offset])
        let b1 = UInt32(bytes[offset + 1])
        let b2 = UInt32(bytes[offset + 2])
        let b3 = UInt32(bytes[offset + 3])
        if bigEndian {
            return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        }
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }
}

private func cvReadU64(_ data: Data, _ offset: Int, bigEndian: Bool) -> UInt64? {
    guard let high = cvReadU32(data, offset, bigEndian: bigEndian),
          let low = cvReadU32(data, offset + 4, bigEndian: bigEndian) else { return nil }
    return bigEndian ? (UInt64(high) << 32) | UInt64(low) : (UInt64(low) << 32) | UInt64(high)
}

private func cvFatSliceOffset(_ data: Data, bigEndian: Bool, is64: Bool, hostCPU: UInt32) -> UInt64? {
    guard let nfat = cvReadU32(data, 4, bigEndian: bigEndian), nfat > 0, nfat <= 64 else { return nil }
    let entrySize = is64 ? 32 : 20
    for index in 0..<Int(nfat) {
        let base = 8 + index * entrySize
        guard let cpu = cvReadU32(data, base, bigEndian: bigEndian) else { return nil }
        if cpu == hostCPU {
            if is64 {
                return cvReadU64(data, base + 8, bigEndian: bigEndian)
            }
            guard let offset = cvReadU32(data, base + 8, bigEndian: bigEndian) else { return nil }
            return UInt64(offset)
        }
    }
    return nil
}

private func cvInspectThinMachO(
    _ data: Data,
    expectedCPU: UInt32,
    bigEndian: Bool,
    is64: Bool
) -> (cpuType: UInt32, hasCodeSignature: Bool, commandsValid: Bool) {
    let headerSize = is64 ? 32 : 28
    guard data.count >= headerSize,
          let cpu = cvReadU32(data, 4, bigEndian: bigEndian),
          let ncmds = cvReadU32(data, 16, bigEndian: bigEndian) else {
        return (0, false, false)
    }
    guard cpu == expectedCPU else { return (cpu, false, true) }
    guard ncmds <= 100_000 else { return (cpu, false, false) }
    var offset = headerSize
    var hasSignature = false
    var index: UInt32 = 0
    while index < ncmds {
        guard offset + 8 <= data.count,
              let cmd = cvReadU32(data, offset, bigEndian: bigEndian),
              let cmdSize = cvReadU32(data, offset + 4, bigEndian: bigEndian) else {
            return (cpu, hasSignature, false)
        }
        let size = Int(cmdSize)
        guard size >= 8, offset + size <= data.count else {
            return (cpu, hasSignature, false)
        }
        if cmd == 0x1D { hasSignature = true }
        offset += size
        index += 1
    }
    return (cpu, hasSignature, true)
}
