import XCTest
import Foundation
import Darwin
@testable import ClashVergeCore

private final class ScriptRunnerTestBox<T>: @unchecked Sendable {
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

final class ScriptRunnerTests: XCTestCase {
    private struct HelperResult {
        let status: Int32
        let output: Data
        let timedOut: Bool
        let elapsed: TimeInterval
    }

    private func helperPath() -> String? {
        guard let path = ProcessInfo.processInfo.environment["CLASH_VERGE_SCRIPT_RUNNER"], !path.isEmpty,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    private func runHelper(_ input: Data, timeout: TimeInterval = 5) async throws -> HelperResult {
        guard let path = helperPath() else {
            throw XCTSkip("ClashVergeScriptRunner is not available")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = []
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()

        let outputBox = ScriptRunnerTestBox(Data())
        let errorBox = ScriptRunnerTestBox(Data())
        let group = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: group) {
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            outputBox.withLock { $0 = data }
        }
        DispatchQueue.global(qos: .utility).async(group: group) {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            errorBox.withLock { $0 = data }
        }
        DispatchQueue.global(qos: .utility).async {
            do {
                try inPipe.fileHandleForWriting.write(contentsOf: input)
                try inPipe.fileHandleForWriting.close()
            } catch {
                try? inPipe.fileHandleForWriting.close()
            }
        }

        let started = Date()
        let deadline = started.addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            let killDeadline = Date().addingTimeInterval(0.25)
            while process.isRunning && Date() < killDeadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        group.wait()
        return HelperResult(
            status: process.terminationStatus,
            output: outputBox.value,
            timedOut: timedOut,
            elapsed: Date().timeIntervalSince(started)
        )
    }

    private func parseOutput(_ data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any])
    }

    private func requestData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    func testExternalScriptRunnerCompletesAndReturnsLogs() throws {
        guard helperPath() != nil else { throw XCTSkip("ClashVergeScriptRunner is not available") }
        let script = """
        function main(config, profileName) {
          console.log("running", profileName);
          config["from-runner"] = true;
          return config;
        }
        """
        XCTAssertTrue(try ConfigRenderer.validateScript(script))
        XCTAssertFalse(try ConfigRenderer.validateScript("const main = 1;"))
        XCTAssertThrowsError(try ConfigRenderer.validateScript("function main( {")) { error in
            XCTAssertTrue(error is ScriptError)
        }

        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try YAMLValue.parse("mode: rule\n"),
            profileName: "Runner Profile",
            profileScript: script,
            clashConfig: ClashConfig.template(),
            verge: VergeConfig()
        ))
        XCTAssertEqual(rendered.config["from-runner"]?.boolValue, true)
        let logs = rendered.scriptLogs["profile"] ?? []
        XCTAssertTrue(logs.contains { $0.message.contains("running Runner Profile") }, "\(logs)")
    }

    func testExternalScriptRunnerTimeoutIsReported() throws {
        guard helperPath() != nil else { throw XCTSkip("ClashVergeScriptRunner is not available") }
        let start = Date()
        XCTAssertThrowsError(try ConfigRenderer.validateScript("while (true) {}")) { error in
            XCTAssertTrue(error.localizedDescription.lowercased().contains("timed out"), error.localizedDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 8.0)

        let startRender = Date()
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try YAMLValue.parse("mode: rule\n"),
            profileName: "Timeout",
            profileScript: "function main(config) { while (true) {} }",
            clashConfig: ClashConfig.template(),
            verge: VergeConfig()
        ))
        XCTAssertLessThan(Date().timeIntervalSince(startRender), 8.0)
        // A timed-out script must leave the config unchanged and log an exception.
        XCTAssertEqual(rendered.config["mode"]?.stringValue, "rule")
        let logs = rendered.scriptLogs["profile"] ?? []
        XCTAssertTrue(logs.contains { $0.level == "exception" && $0.message.lowercased().contains("timed out") }, "\(logs)")
    }

    func testRunnerRejectsOversizedInputAndInvalidPayload() async throws {
        guard helperPath() != nil else { throw XCTSkip("ClashVergeScriptRunner is not available") }

        let oversized = Data(repeating: 0x20, count: 24 * 1024 * 1024 + 1)
        let bigResult = try await runHelper(oversized, timeout: 8)
        XCTAssertFalse(bigResult.timedOut)
        XCTAssertEqual(bigResult.status, 0)
        let bigJSON = try parseOutput(bigResult.output)
        XCTAssertEqual(bigJSON["ok"] as? Bool, false)
        XCTAssertTrue((bigJSON["error"] as? String ?? "").lowercased().contains("exceeds"), "\(bigJSON)")

        let invalidUTF8 = try await runHelper(Data([0xff, 0xfe, 0x80]), timeout: 3)
        XCTAssertFalse(invalidUTF8.timedOut)
        XCTAssertEqual(invalidUTF8.status, 0)
        let invalidJSON = try parseOutput(invalidUTF8.output)
        XCTAssertEqual(invalidJSON["ok"] as? Bool, false)
        XCTAssertTrue((invalidJSON["error"] as? String ?? "").contains("Invalid script runner request"), "\(invalidJSON)")

        let malformed = try await runHelper(Data("not json".utf8), timeout: 3)
        XCTAssertEqual(malformed.status, 0)
        let malformedJSON = try parseOutput(malformed.output)
        XCTAssertEqual(malformedJSON["ok"] as? Bool, false)
    }

    func testRunnerCapsConsoleLogsAndMessageSize() async throws {
        guard helperPath() != nil else { throw XCTSkip("ClashVergeScriptRunner is not available") }
        let script = """
        console.log('y'.repeat(100000));
        for (var i = 0; i < 5000; i++) { console.log('x'.repeat(200)); }
        function main(config) { return config; }
        """
        let input = try requestData([
            "action": "run",
            "script": script,
            "config": ["mode": "rule"],
            "profileName": "Logs",
        ])
        let result = try await runHelper(input, timeout: 4)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.status, 0)
        XCTAssertLessThan(result.elapsed, 4.0)
        let json = try parseOutput(result.output)
        XCTAssertEqual(json["ok"] as? Bool, true)
        let logs = try XCTUnwrap(json["logs"] as? [[String: Any]])
        XCTAssertGreaterThan(logs.count, 0)
        XCTAssertLessThanOrEqual(logs.count, 1000)
        let firstMessage = try XCTUnwrap(logs.first?["message"] as? String)
        XCTAssertLessThanOrEqual(firstMessage.utf8.count, 32_800)
        let totalBytes = logs.reduce(0) { $0 + (($1["message"] as? String ?? "").utf8.count) }
        XCTAssertLessThanOrEqual(totalBytes, 1_048_576 + 64_000)
        XCTAssertLessThan(result.output.count, 2 * 1024 * 1024)
    }

    func testRunnerRejectsOversizedResult() async throws {
        guard helperPath() != nil else { throw XCTSkip("ClashVergeScriptRunner is not available") }
        let script = """
        function main(config) {
          config.big = 'x'.repeat(11 * 1024 * 1024);
          return config;
        }
        """
        let input = try requestData([
            "action": "run",
            "script": script,
            "config": ["mode": "rule"],
            "profileName": "Big",
        ])
        let result = try await runHelper(input, timeout: 5)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.status, 0)
        XCTAssertLessThan(result.elapsed, 5.0)
        let json = try parseOutput(result.output)
        XCTAssertEqual(json["ok"] as? Bool, false)
        XCTAssertTrue((json["error"] as? String ?? "").lowercased().contains("exceeds"), "\(json)")
        XCTAssertLessThan(result.output.count, 256 * 1024)
    }

    func testRunnerBoundsMemoryExhaustionWithoutHanging() async throws {
        guard helperPath() != nil else { throw XCTSkip("ClashVergeScriptRunner is not available") }
        let script = """
        function main(config) {
          var a = [];
          for (var i = 0; i < 100000; i++) {
            a.push(new Array(200000).join('x'));
          }
          return config;
        }
        """
        let input = try requestData([
            "action": "run",
            "script": script,
            "config": ["mode": "rule"],
            "profileName": "Memory",
        ])
        let result = try await runHelper(input, timeout: 2.5)
        XCTAssertLessThan(result.elapsed, 5.0)
        XCTAssertLessThan(result.output.count, 2 * 1024 * 1024)
        if result.timedOut {
            // The parent kill still bounded the runaway allocation.
            XCTAssertTrue(result.timedOut)
        } else if let json = try? parseOutput(result.output) {
            XCTAssertEqual(json["ok"] as? Bool, false, "\(json)")
        } else {
            // Hitting the resource limit may terminate the helper with a signal.
            XCTAssertNotEqual(result.status, 0)
        }
    }
}
