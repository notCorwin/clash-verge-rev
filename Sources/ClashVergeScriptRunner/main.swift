import Foundation
import JavaScriptCore
import Darwin

// A tiny isolated JavaScriptCore host for profile extension scripts.
// The parent app launches it per validation / render and kills it after a timeout,
// so a runaway script (`while (true) {}`) can never freeze the UI or core restart.

struct Request: Decodable {
    let action: String
    let script: String
    let config: AnyJSON?
    let profileName: String?
}

struct AnyJSON: Decodable {
    let value: Any

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = NSNull()
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container.decode([AnyJSON].self) {
            value = array.map(\.value)
        } else if let dictionary = try? container.decode([String: AnyJSON].self) {
            value = dictionary.mapValues(\.value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }
}

struct LogEntry {
    let level: String
    let message: String
    var bytes: Int { level.utf8.count + message.utf8.count }
}

let maxInputBytes = 24 * 1024 * 1024
let maxLogEntries = 1000
let maxLogBytes = 1_048_576
let maxLogMessageBytes = 32_768
let maxResultBytes = 10 * 1024 * 1024
let maxErrorBytes = 65_536
// Must match the parent's response limit (12 MiB). Reserve a small margin so the
// final encoded JSON always fits comfortably under the parent's hard cap.
let maxResponseBytes = 12 * 1024 * 1024
let outputSafetyMargin = 64 * 1024
let maxEncodedOutputBytes = maxResponseBytes - outputSafetyMargin

func truncateUTF8(_ string: String, maxBytes: Int, suffix: String = "…") -> String {
    guard string.utf8.count > maxBytes else { return string }
    let prefix = Array(string.utf8.prefix(maxBytes))
    return String(decoding: prefix, as: UTF8.self) + suffix
}

let outputLock = NSLock()

func encodeJSONObject(_ object: [String: Any]) -> Data? {
    guard JSONSerialization.isValidJSONObject(object) else { return nil }
    return try? JSONSerialization.data(
        withJSONObject: object,
        options: [.withoutEscapingSlashes]
    )
}

func writeOutput(_ data: Data) {
    outputLock.lock()
    defer { outputLock.unlock() }
    _ = try? FileHandle.standardOutput.write(contentsOf: data)
}

func fallbackData(for error: String) -> Data {
    let object: [String: Any] = ["ok": false, "error": error, "logs": []]
    if let encoded = encodeJSONObject(object) {
        return encoded
    }
    return Data(#"{"ok":false,"error":"Unable to encode script runner response","logs":[]}"#.utf8)
}

func emit(_ object: [String: Any]) {
    guard let encoded = encodeJSONObject(object) else {
        writeOutput(fallbackData(for: "Unable to encode script runner response"))
        return
    }
    if encoded.count <= maxEncodedOutputBytes {
        writeOutput(encoded)
        return
    }
    // If only the attached logs pushed a failure response past the limit, keep the
    // original error text and drop the logs rather than losing the explanation.
    if (object["ok"] as? Bool) == false, let error = object["error"] as? String {
        let trimmed: [String: Any] = ["ok": false, "error": error, "logs": []]
        if let trimmedData = encodeJSONObject(trimmed), trimmedData.count <= maxEncodedOutputBytes {
            writeOutput(trimmedData)
            return
        }
    }
    writeOutput(fallbackData(for: "Script runner response exceeds the maximum size"))
}

func logsJSON(_ logs: [LogEntry]) -> [[String: String]] {
    logs.map { ["level": $0.level, "message": $0.message] }
}

func sanitizeEnvironment() {
    for key in ProcessInfo.processInfo.environment.keys {
        key.withCString { _ = unsetenv($0) }
    }
    "PATH".withCString { key in
        "/usr/bin:/bin:/usr/sbin:/sbin".withCString { value in
            _ = setenv(key, value, 1)
        }
    }
    "LC_ALL".withCString { key in
        "C".withCString { value in
            _ = setenv(key, value, 1)
        }
    }
}

func applyResourceLimits() {
    signal(SIGPIPE, SIG_IGN)
    var cpu = rlimit()
    cpu.rlim_cur = 10
    cpu.rlim_max = 10
    _ = setrlimit(RLIMIT_CPU, &cpu)

    // JavaScriptCore reserves very large virtual address ranges (Gigacage), so
    // RLIMIT_AS/RLIMIT_DATA would break normal execution. Resident memory is bounded
    // from the watchdog below instead.
    var nofile = rlimit()
    nofile.rlim_cur = 256
    nofile.rlim_max = 256
    _ = setrlimit(RLIMIT_NOFILE, &nofile)

    var core = rlimit()
    core.rlim_cur = 0
    core.rlim_max = 0
    _ = setrlimit(RLIMIT_CORE, &core)
}

func currentResidentMemoryBytes() -> UInt64 {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
    return usage.ru_maxrss > 0 ? UInt64(usage.ru_maxrss) : 0
}

if geteuid() == 0 {
    emit(["ok": false, "error": "Script runner must not run as root", "logs": []])
    exit(0)
}
sanitizeEnvironment()
applyResourceLimits()

func readRequestData() -> (data: Data, tooLarge: Bool, readError: Bool) {
    let handle = FileHandle.standardInput
    var data = Data()
    var tooLarge = false
    while true {
        let chunk: Data
        do {
            guard let read = try handle.read(upToCount: 64 * 1024), !read.isEmpty else { break }
            chunk = read
        } catch {
            return (data, tooLarge, true)
        }
        if tooLarge { continue }
        if data.count + chunk.count > maxInputBytes {
            tooLarge = true
            data.removeAll(keepingCapacity: false)
        } else {
            data.append(chunk)
        }
    }
    return (data, tooLarge, false)
}

let maxResidentMemoryBytes: UInt64 = 384 * 1024 * 1024
let parentPID = getppid()
let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
watchdog.schedule(deadline: .now() + 0.2, repeating: 0.2)
watchdog.setEventHandler {
    if getppid() != parentPID || (kill(parentPID, 0) != 0 && errno == ESRCH) {
        exit(1)
    }
    if currentResidentMemoryBytes() > maxResidentMemoryBytes {
        emit(["ok": false, "error": "Script runner exceeded the memory limit", "logs": []])
        exit(1)
    }
}
watchdog.resume()

let inputResult = readRequestData()
if inputResult.tooLarge {
    emit(["ok": false, "error": "Script runner request exceeds the maximum size", "logs": []])
    exit(0)
}
if inputResult.readError {
    emit(["ok": false, "error": "Invalid script runner request", "logs": []])
    exit(0)
}
let request: Request
do {
    request = try JSONDecoder().decode(Request.self, from: inputResult.data)
} catch {
    emit(["ok": false, "error": "Invalid script runner request", "logs": []])
    exit(0)
}

let consoleSetup = """
var console = Object.freeze((function() {
  var emitted = 0;
  var MAX_LOGS = 1000;
  var MAX_MESSAGE = 32768;
  function truncate(s) {
    if (typeof s !== 'string') s = String(s);
    if (s.length > MAX_MESSAGE) return s.slice(0, MAX_MESSAGE) + '…';
    return s;
  }
  function format(v) {
    if (typeof v === 'string') return truncate(v);
    if (typeof v === 'undefined') return 'undefined';
    if (typeof v === 'function') return truncate(String(v));
    try {
      var s = JSON.stringify(v, null, 2);
      return truncate(s === undefined ? String(v) : s);
    } catch (e) { return truncate(String(v)); }
  }
  function emit(level, args) {
    if (emitted >= MAX_LOGS) return;
    emitted++;
    var parts = [];
    var limit = Math.min(args.length, 64);
    for (var i = 0; i < limit; i++) parts.push(format(args[i]));
    if (args.length > limit) parts.push('...');
    __verge_log__(level, truncate(parts.join(' ')));
  }
  return {
    log: function() { emit('log', arguments); },
    info: function() { emit('info', arguments); },
    warn: function() { emit('warn', arguments); },
    error: function() { emit('error', arguments); },
    debug: function() { emit('debug', arguments); },
    table: function() { emit('table', arguments); }
  };
})());
"""

var logs: [LogEntry] = []
var totalLogBytes = 0
guard let context = JSContext() else {
    emit(["ok": false, "error": "Unable to create JavaScript context", "logs": []])
    exit(0)
}

let logBlock: @convention(block) (JSValue?, JSValue?) -> Void = { levelValue, messageValue in
    guard logs.count < maxLogEntries else { return }
    let rawLevel = levelValue?.toString() ?? "log"
    let rawMessage = messageValue?.toString() ?? ""
    let level = truncateUTF8(rawLevel, maxBytes: 32)
    let message = truncateUTF8(rawMessage, maxBytes: maxLogMessageBytes)
    let bytes = level.utf8.count + message.utf8.count
    guard totalLogBytes + bytes <= maxLogBytes else { return }
    totalLogBytes += bytes
    logs.append(LogEntry(level: level, message: message))
}
context.setObject(unsafeBitCast(logBlock, to: AnyObject.self), forKeyedSubscript: "__verge_log__" as NSString)

func takeException() -> String? {
    guard let exception = context.exception else { return nil }
    context.exception = nil
    let text = exception.toString() ?? ""
    let message = text.isEmpty ? "Script execution failed" : truncateUTF8(text, maxBytes: maxErrorBytes)
    return message
}

withExtendedLifetime((logBlock, watchdog)) {
    _ = context.evaluateScript(consoleSetup)
    if let error = takeException() {
        emit(["ok": false, "error": error, "logs": logsJSON(logs)])
        exit(0)
    }

    if request.action == "validate" {
        _ = context.evaluateScript(request.script)
        if let error = takeException() {
            emit(["ok": false, "error": error, "logs": logsJSON(logs)])
            exit(0)
        }
        let hasMain = context.evaluateScript("typeof main === 'function'")?.toBool() ?? false
        emit(["ok": true, "hasMain": hasMain, "logs": logsJSON(logs)])
        exit(0)
    }

    let configObject = request.config?.value ?? [String: Any]()
    let configData: Data
    if JSONSerialization.isValidJSONObject(configObject),
       let encoded = try? JSONSerialization.data(withJSONObject: configObject, options: [.withoutEscapingSlashes]) {
        configData = encoded
    } else {
        configData = Data("{}".utf8)
    }
    let configJSON = String(data: configData, encoding: .utf8) ?? "{}"
    context.setObject(configJSON as NSString, forKeyedSubscript: "__verge_config_json__" as NSString)
    context.setObject((request.profileName ?? "") as NSString, forKeyedSubscript: "__verge_profile_name__" as NSString)
    _ = context.evaluateScript("var __verge_config__ = JSON.parse(__verge_config_json__);")
    if let error = takeException() {
        emit(["ok": false, "error": error, "logs": logsJSON(logs)])
        exit(0)
    }
    _ = context.evaluateScript(request.script)
    if let error = takeException() {
        emit(["ok": false, "error": error, "logs": logsJSON(logs)])
        exit(0)
    }
    guard context.evaluateScript("typeof main === 'function'")?.toBool() == true else {
        emit(["ok": false, "error": "main function not found", "logs": logsJSON(logs)])
        exit(0)
    }
    let resultValue = context.evaluateScript("JSON.stringify(main(__verge_config__, __verge_profile_name__))")
    if let error = takeException() {
        emit(["ok": false, "error": error, "logs": logsJSON(logs)])
        exit(0)
    }
    guard let resultValue, resultValue.isString, let resultJSON = resultValue.toString() else {
        emit(["ok": false, "error": "main function should return object", "logs": logsJSON(logs)])
        exit(0)
    }
    guard resultJSON.utf8.count <= maxResultBytes else {
        emit(["ok": false, "error": "Script result exceeds the maximum size", "logs": logsJSON(logs)])
        exit(0)
    }
    guard let resultData = resultJSON.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: resultData) as? [String: Any] else {
        emit(["ok": false, "error": "main function should return object", "logs": logsJSON(logs)])
        exit(0)
    }
    emit(["ok": true, "config": object, "logs": logsJSON(logs)])
}
