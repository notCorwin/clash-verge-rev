import Foundation
import JavaScriptCore
import Darwin
import ClashVergeTunnelShared

public struct SequenceOverride: Equatable, Sendable {
    public var prepend: [YAMLValue]
    public var append: [YAMLValue]
    public var delete: [String]

    public init(prepend: [YAMLValue] = [], append: [YAMLValue] = [], delete: [String] = []) {
        self.prepend = prepend
        self.append = append
        self.delete = delete
    }
}

public struct RuntimeRenderInput: Sendable {
    public var profileConfig: YAMLValue
    public var profileName: String
    public var globalMerge: YAMLValue?
    public var globalScript: String?
    public var profileMerge: YAMLValue?
    public var profileScript: String?
    public var rulesOverride: YAMLValue?
    public var proxiesOverride: YAMLValue?
    public var groupsOverride: YAMLValue?
    public var clashConfig: ClashConfig
    public var verge: VergeConfig
    public var profileUID: String?
    public var dnsConfig: YAMLValue?
    public var dnsOverrideEnabled: Bool
    public var networkExtensionDNSPort: Int

    public init(
        profileConfig: YAMLValue,
        profileName: String,
        globalMerge: YAMLValue? = nil,
        globalScript: String? = nil,
        profileMerge: YAMLValue? = nil,
        profileScript: String? = nil,
        rulesOverride: YAMLValue? = nil,
        proxiesOverride: YAMLValue? = nil,
        groupsOverride: YAMLValue? = nil,
        clashConfig: ClashConfig,
        verge: VergeConfig,
        profileUID: String? = nil,
        dnsConfig: YAMLValue? = nil,
        dnsOverrideEnabled: Bool = false,
        networkExtensionDNSPort: Int = TunnelConstants.networkExtensionDNSPort
    ) {
        self.profileConfig = profileConfig
        self.profileName = profileName
        self.globalMerge = globalMerge
        self.globalScript = globalScript
        self.profileMerge = profileMerge
        self.profileScript = profileScript
        self.rulesOverride = rulesOverride
        self.proxiesOverride = proxiesOverride
        self.groupsOverride = groupsOverride
        self.clashConfig = clashConfig
        self.verge = verge
        self.profileUID = profileUID
        self.dnsConfig = dnsConfig
        self.dnsOverrideEnabled = dnsOverrideEnabled
        self.networkExtensionDNSPort = networkExtensionDNSPort
    }
}

private let cvControlPlaneKeys: [String] = [
    "external-controller",
    "external-controller-unix",
    "external-controller-pipe",
    "external-controller-cors",
    "secret",
    "mixed-port",
    "socks-port",
    "port",
    "mode",
    "allow-lan",
    "log-level",
    "ipv6",
    "unified-delay",
    "tun",
]

private let cvBuiltinPolicies: Set<String> = ["DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE"]

private let cvMaxScriptJSONBytes = 10 * 1024 * 1024
private let cvMaxScriptLogEntries = 1000
private let cvMaxScriptLogBytes = 1_048_576
private let cvMaxScriptProfileNameBytes = 1024
private let cvMaxScriptResponseBytes = cvMaxScriptJSONBytes + 2 * 1024 * 1024
private let cvMaxScriptRequestBytes = 2 * cvMaxScriptJSONBytes + 64 * 1024
private let cvDefaultScriptTimeout: TimeInterval = 5

private struct CVManagedTUNDNS {
    var managedKeys: Set<String>
    var values: [String: YAMLValue]
}

private struct CVAuthoritativeFields {
    var controlPlane: [String: YAMLValue]
    var dns: [String: YAMLValue]
    var managedDNSKeys: Set<String>
    var hosts: YAMLValue?
}

private final class CVScriptLogBox {
    var entries: [ScriptLogEntry] = []
    var totalBytes = 0

    func append(level: String, message: String) {
        guard entries.count < cvMaxScriptLogEntries else { return }
        let bytes = level.utf8.count + message.utf8.count
        guard totalBytes + bytes <= cvMaxScriptLogBytes else { return }
        totalBytes += bytes
        entries.append(ScriptLogEntry(level: level, message: message))
    }
}

private final class BoundedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var overflow = false

    init(limit: Int) {
        self.limit = limit
    }

    func consume(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        if !overflow {
            if data.count + chunk.count <= limit {
                data.append(chunk)
            } else {
                overflow = true
                data.removeAll(keepingCapacity: false)
            }
        }
        lock.unlock()
    }

    func result() -> (data: Data, overflow: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (data, overflow)
    }
}

public enum ConfigRenderer {
    private struct ScriptRunnerOutcome {
        let response: [String: Any]?
        let timedOut: Bool
        let launchError: String?
    }

    /// Test hook; production code resolves the helper from the environment/bundle.
    internal static var scriptRunnerURLOverride: (() -> URL?)?

    private static func isExecutableRegularFile(_ url: URL) -> Bool {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return false }
        guard (info.st_mode & 0o170000) == 0o100000 else { return false }
        return access(url.path, X_OK) == 0
    }

    private static func scriptRunnerURL() -> URL? {
        if let override = scriptRunnerURLOverride { return override() }
        if let raw = getenv("CLASH_VERGE_SCRIPT_RUNNER") {
            let explicit = String(cString: raw)
            if !explicit.isEmpty {
                let url = URL(fileURLWithPath: explicit)
                if isExecutableRegularFile(url) { return url }
            }
        }
        var candidates: [URL] = []
        if let executable = Bundle.main.executableURL {
            candidates.append(executable.deletingLastPathComponent().appendingPathComponent("ClashVergeScriptRunner"))
        }
        if let resource = Bundle.main.resourceURL {
            candidates.append(resource.appendingPathComponent("ClashVergeScriptRunner"))
        }
        return candidates.first { isExecutableRegularFile($0) }
    }

    private static func allowsInProcessScriptFallback() -> Bool {
        guard let raw = getenv("CLASH_VERGE_ALLOW_INPROCESS_SCRIPT") else { return false }
        return String(cString: raw) == "1"
    }

    private static func runScriptRunner(_ request: [String: Any], timeout: TimeInterval = cvDefaultScriptTimeout) -> ScriptRunnerOutcome {
        guard let helper = scriptRunnerURL() else {
            return ScriptRunnerOutcome(response: nil, timedOut: false, launchError: "runner unavailable")
        }
        guard let input = try? JSONSerialization.data(withJSONObject: request) else {
            return ScriptRunnerOutcome(response: nil, timedOut: false, launchError: "invalid request")
        }
        guard input.count <= cvMaxScriptRequestBytes else {
            return ScriptRunnerOutcome(response: nil, timedOut: false, launchError: "Script request exceeds maximum allowed size")
        }
        let process = Process()
        process.executableURL = helper
        process.arguments = []
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return ScriptRunnerOutcome(response: nil, timedOut: false, launchError: error.localizedDescription)
        }
        // Feed stdin, then drain stdout/stderr concurrently so large results never deadlock a pipe.
        inPipe.fileHandleForWriting.write(input)
        try? inPipe.fileHandleForWriting.close()
        let outBox = BoundedDataBox(limit: cvMaxScriptResponseBytes)
        let group = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: group) {
            let handle = outPipe.fileHandleForReading
            do {
                while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                    outBox.consume(chunk)
                }
            } catch {}
        }
        DispatchQueue.global(qos: .utility).async(group: group) {
            let handle = errPipe.fileHandleForReading
            do {
                while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                    _ = chunk
                }
            } catch {}
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(10_000)
        }
        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            let killDeadline = Date().addingTimeInterval(0.25)
            while process.isRunning && Date() < killDeadline { usleep(10_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()
        group.wait()
        if timedOut {
            return ScriptRunnerOutcome(response: nil, timedOut: true, launchError: nil)
        }
        let (output, overflow) = outBox.result()
        if overflow {
            return ScriptRunnerOutcome(response: nil, timedOut: false, launchError: "Script runner output exceeds maximum allowed size")
        }
        guard let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else {
            return ScriptRunnerOutcome(response: nil, timedOut: false, launchError: "invalid runner response")
        }
        return ScriptRunnerOutcome(response: object, timedOut: false, launchError: nil)
    }

    private static func scriptLogs(from response: [String: Any]?) -> [ScriptLogEntry] {
        guard let raw = response?["logs"] as? [[String: Any]] else { return [] }
        var entries: [ScriptLogEntry] = []
        var totalBytes = 0
        for entry in raw {
            guard entries.count < cvMaxScriptLogEntries else { break }
            guard let level = entry["level"] as? String, let message = entry["message"] as? String else { continue }
            let bytes = level.utf8.count + message.utf8.count
            guard totalBytes + bytes <= cvMaxScriptLogBytes else { break }
            totalBytes += bytes
            entries.append(ScriptLogEntry(level: level, message: message))
        }
        return entries
    }

    // MARK: Public API

    public static func validateScript(_ source: String) throws -> Bool {
        guard source.utf8.count <= cvMaxScriptJSONBytes else {
            throw ScriptError("Script exceeds maximum allowed size")
        }
        if scriptRunnerURL() != nil {
            let outcome = runScriptRunner(["action": "validate", "script": source])
            if outcome.timedOut {
                throw ScriptError("Script execution timed out after 5 seconds")
            }
            guard outcome.launchError == nil, let response = outcome.response else {
                throw ScriptError("Script runner failed: \(outcome.launchError ?? "no response")")
            }
            if response["ok"] as? Bool == true {
                return response["hasMain"] as? Bool ?? false
            }
            throw ScriptError(response["error"] as? String ?? "Script evaluation failed")
        }
        guard allowsInProcessScriptFallback() else {
            throw ScriptError("Script runner unavailable")
        }
        guard let context = JSContext() else {
            throw ScriptError("Unable to create JavaScript context")
        }
        _ = context.evaluateScript(
            "var console = Object.freeze({log:function(){},info:function(){},warn:function(){},error:function(){},debug:function(){},table:function(){}});"
        )
        _ = context.evaluateScript(source)
        if let exception = context.exception {
            context.exception = nil
            throw ScriptError(exception.toString() ?? "Script evaluation failed")
        }
        let result = context.evaluateScript("typeof main === 'function'")
        if let exception = context.exception {
            context.exception = nil
            throw ScriptError(exception.toString() ?? "Script evaluation failed")
        }
        return result?.toBool() ?? false
    }

    public static func parseSequenceOverride(_ value: YAMLValue?) -> SequenceOverride? {
        guard let value, let map = value.objectValue else { return nil }
        let prepend = map["prepend"]?.arrayValue ?? []
        let append = map["append"]?.arrayValue ?? []
        let delete = (map["delete"]?.arrayValue ?? []).compactMap { $0.stringValue ?? $0.scalarString }
        return SequenceOverride(prepend: prepend, append: append, delete: delete)
    }

    public static func render(_ input: RuntimeRenderInput) throws -> RenderedRuntimeConfig {
        var config = input.profileConfig
        if config.isNull {
            config = .object([:])
        }
        guard case .object = config else {
            throw AppError("Profile configuration must be a YAML mapping")
        }
        config = lowercaseTopLevelKeys(config)

        applySequenceOverrides(&config, input: input)
        mergeClashConfig(&config, clashConfig: input.clashConfig, verge: input.verge)
        config = lowercaseTopLevelKeys(config)

        if input.verge.enableBuiltinEnhanced {
            applyBuiltinEnhanced(&config)
        }

        var appliedDNS: [String: YAMLValue] = [:]
        if input.dnsOverrideEnabled,
           input.verge.authorizesDNSOverride(profileUID: input.profileUID, profileConfig: input.profileConfig),
           let dnsConfig = input.dnsConfig,
           dnsConfig.objectValue != nil {
            appliedDNS = mergeDNSConfig(&config, dnsConfig: dnsConfig)
        }

        // TUN DNS handling must run after the DNS override, otherwise a profile
        // with DNS disabled could bypass the loopback listener requirement.
        let tunDNS = applyTunMode(
            &config,
            enable: input.verge.enableTunMode,
            networkExtensionDNSPort: input.networkExtensionDNSPort
        )
        config = lowercaseTopLevelKeys(config)

        var authoritative = captureAuthoritative(
            config: config,
            appliedDNS: appliedDNS,
            tunDNS: tunDNS
        )

        var scriptLogs: [String: [ScriptLogEntry]] = [:]
        var discardedSeen = Set<String>()
        var discardedKeys: [String] = []

        func recordDiscarded(_ keys: [String]) {
            for key in keys where discardedSeen.insert(key).inserted {
                discardedKeys.append(key)
            }
        }

        // Every merge/script stage must observe the authoritative values and must
        // not leak tampered values to later stages. Re-apply TUN DNS policy after
        // a stage so a merge/script that enables DNS gets a managed loopback
        // listener and later stages see it as authoritative.
        func finishStage(before: YAMLValue, logs: inout [ScriptLogEntry]) {
            let changed = stageOverridden(before: before, after: config, auth: authoritative)
            let enforced = enforceAuthoritative(&config, auth: authoritative)
            if input.verge.enableTunMode {
                let decision = resolveTUNDNS(&config, networkExtensionDNSPort: input.networkExtensionDNSPort)
                mergeTUNDecision(decision, into: &authoritative)
            }
            var seen = Set<String>()
            let keys = (changed + enforced).filter { seen.insert($0).inserted }
            logs.append(contentsOf: recordStageWarnings(keys))
            recordDiscarded(keys)
        }

        var globalLogs: [ScriptLogEntry] = []
        if let globalMerge = input.globalMerge {
            let before = config
            applyMerge(&config, merge: globalMerge)
            finishStage(before: before, logs: &globalLogs)
        }
        if let globalScript = input.globalScript {
            let before = config
            applyScript(&config, script: globalScript, profileName: input.profileName, logs: &globalLogs)
            finishStage(before: before, logs: &globalLogs)
        }
        if !globalLogs.isEmpty { scriptLogs["global"] = globalLogs }

        var profileLogs: [ScriptLogEntry] = []
        if let profileMerge = input.profileMerge {
            let before = config
            applyMerge(&config, merge: profileMerge)
            finishStage(before: before, logs: &profileLogs)
        }
        if let profileScript = input.profileScript {
            let before = config
            applyScript(&config, script: profileScript, profileName: input.profileName, logs: &profileLogs)
            finishStage(before: before, logs: &profileLogs)
        }
        if !profileLogs.isEmpty { scriptLogs["profile"] = profileLogs }

        let finalKeys = finalOverridden(config: config, auth: authoritative)
        recordDiscarded(finalKeys)
        _ = enforceAuthoritative(&config, auth: authoritative)

        ensureLanBindAddress(&config)
        cleanupProxyGroups(&config)
        sanitizeTunnelsProxy(&config)
        config = lowercaseTopLevelKeys(config)
        // Legacy mihomo TUN/Redir/Tproxy inputs are never written to the runtime
        // configuration; the Network Extension owns interception and DNS forwarding.
        config["tun"] = .object(["enable": .bool(false)])
        config["redir-port"] = nil
        config["tproxy-port"] = nil

        let yaml = serializeWithLegacyKeyOrder(config)
        return RenderedRuntimeConfig(
            config: config,
            yaml: yaml,
            scriptLogs: scriptLogs,
            discardedKeys: discardedKeys
        )
    }

    private static let legacyHandleKeyOrder: [String] = [
        "mode", "mixed-port", "socks-port", "port",
        "allow-lan", "log-level", "ipv6", "external-controller", "secret", "unified-delay",
    ]

    private static let legacyDefaultKeyOrder: [String] = [
        "proxies", "proxy-providers", "proxy-groups", "rule-providers", "rules",
    ]

    /// Mirrors the old `use_sort` top-level ordering: handle keys first, other
    /// keys next, and profile payload fields last.
    static func serializeWithLegacyKeyOrder(_ config: YAMLValue) -> String {
        guard let map = config.objectValue else { return config.serialize() }
        if map.isEmpty { return "{}\n" }
        let handleSet = Set(legacyHandleKeyOrder)
        let defaultSet = Set(legacyDefaultKeyOrder)
        var keys: [String] = []
        var included = Set<String>()
        for key in legacyHandleKeyOrder where map[key] != nil {
            keys.append(key)
            included.insert(key)
        }
        for key in map.keys.sorted() where !handleSet.contains(key) && !defaultSet.contains(key) {
            if included.insert(key).inserted { keys.append(key) }
        }
        for key in legacyDefaultKeyOrder where map[key] != nil {
            if included.insert(key).inserted { keys.append(key) }
        }
        var output = ""
        for key in keys {
            guard let value = map[key] else { continue }
            output += YAMLValue.object([key: value]).serialize()
        }
        return output
    }
}

public extension RenderedRuntimeConfig {
    /// Loopback DNS port that the Network Extension should forward to, derived
    /// solely from the rendered configuration. Returns nil unless DNS is enabled
    /// and `dns.listen` is a loopback `127.0.0.1:<port>` listener.
    func managedTUNDNSPort(expectedPort: Int? = nil) -> Int? {
        guard let dns = config["dns"]?.objectValue,
              dns["enable"]?.boolValue == true,
              let listen = dns["listen"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              let colon = listen.lastIndex(of: ":"),
              String(listen[..<colon]) == "127.0.0.1",
              let port = Int(listen[listen.index(after: colon)...]),
              (1...65535).contains(port)
        else { return nil }
        if let expectedPort, port != expectedPort { return nil }
        return port
    }
}

// MARK: - Sequence overrides

private extension ConfigRenderer {
    static func itemName(_ item: YAMLValue) -> String? {
        if let string = item.stringValue { return string }
        if let map = item.objectValue {
            return map["name"]?.stringValue ?? map["name"]?.scalarString
        }
        return nil
    }

    static func isSelectorGroup(_ group: [String: YAMLValue]) -> Bool {
        let type = group["type"]?.stringValue?.lowercased() ?? ""
        return type == "select" || type == "selector"
    }

    static func applySequenceOverrides(_ config: inout YAMLValue, input: RuntimeRenderInput) {
        if let rules = parseSequenceOverride(input.rulesOverride) {
            applySequence(rules, to: &config, field: "rules")
        }
        if let proxies = parseSequenceOverride(input.proxiesOverride) {
            applySequence(proxies, to: &config, field: "proxies")
        }
        if let groups = parseSequenceOverride(input.groupsOverride) {
            applySequence(groups, to: &config, field: "proxy-groups")
        }
    }

    static func applySequence(_ override: SequenceOverride, to config: inout YAMLValue, field: String) {
        let deleteSet = Set(override.delete)
        var existing = config[field]?.arrayValue ?? []
        if !deleteSet.isEmpty {
            existing = existing.filter { item in
                guard let name = itemName(item) else { return true }
                return !deleteSet.contains(name)
            }
        }
        var updated = override.prepend
        updated.append(contentsOf: existing)
        updated.append(contentsOf: override.append)
        config[field] = .array(updated)

        guard field == "proxies" else { return }
        let addedNames: [String] = (override.prepend + override.append).compactMap { itemName($0) }
        guard var groups = config["proxy-groups"]?.arrayValue else { return }
        var appendedToSelector = false
        for index in groups.indices {
            guard var group = groups[index].objectValue else { continue }
            let originalValue = group["proxies"]
            var groupProxies: [YAMLValue]?
            if let array = originalValue?.arrayValue {
                if !deleteSet.isEmpty {
                    groupProxies = array.filter { member in
                        if let name = member.stringValue { return !deleteSet.contains(name) }
                        return true
                    }
                } else {
                    groupProxies = array
                }
            } else {
                groupProxies = nil
            }

            if !appendedToSelector && !addedNames.isEmpty && isSelectorGroup(group) {
                var seen = Set<String>()
                var merged: [YAMLValue] = []
                for name in addedNames where seen.insert(name).inserted {
                    merged.append(.string(name))
                }
                for member in groupProxies ?? [] {
                    if let name = member.stringValue {
                        if !seen.insert(name).inserted { continue }
                    }
                    merged.append(member)
                }
                group["proxies"] = .array(merged)
                appendedToSelector = true
            } else if let groupProxies {
                group["proxies"] = .array(groupProxies)
            }
            groups[index] = .object(group)
        }
        config["proxy-groups"] = .array(groups)
    }
}

// MARK: - Default config merge and builtin enhancements

private extension ConfigRenderer {
    static func mergeClashConfig(_ config: inout YAMLValue, clashConfig: ClashConfig, verge: VergeConfig) {
        for (key, value) in clashConfig.mapping {
            // Legacy TUN settings on disk are preserved by ClashConfig, but never
            // copied into the runtime configuration.
            if key == "tun" {
                continue
            }
            if key == "redir-port" || key == "tproxy-port" {
                config[key] = nil
                continue
            }
            if key == "socks-port" && !verge.vergeSocksEnabled {
                config[key] = nil
                continue
            }
            if key == "port" && !verge.vergeHttpEnabled {
                config[key] = nil
                continue
            }
            if key == "external-controller" {
                let raw = value.stringValue ?? ""
                config[key] = verge.enableExternalController
                    ? .string(ClashConfig.normalizedControllerValue(raw))
                    : .string("")
                continue
            }
            if key == "mixed-port" {
                config[key] = .int(ClashConfig.normalizedPortValue(value, fallback: ClashDefaults.mixedPort))
                continue
            }
            if key == "socks-port" {
                if !verge.vergeSocksEnabled { config[key] = nil; continue }
                config[key] = .int(ClashConfig.normalizedPortValue(value, fallback: ClashDefaults.socksPort))
                continue
            }
            if key == "port" {
                if !verge.vergeHttpEnabled { config[key] = nil; continue }
                config[key] = .int(ClashConfig.normalizedPortValue(value, fallback: ClashDefaults.httpPort))
                continue
            }
            config[key] = value
        }
        if !verge.vergeSocksEnabled { config["socks-port"] = nil }
        if !verge.vergeHttpEnabled { config["port"] = nil }
        config["redir-port"] = nil
        config["tproxy-port"] = nil
        config["mixed-port"] = .int(ClashConfig.normalizedPortValue(config["mixed-port"], fallback: ClashDefaults.mixedPort))
        if config["socks-port"] != nil {
            config["socks-port"] = .int(ClashConfig.normalizedPortValue(config["socks-port"], fallback: ClashDefaults.socksPort))
        }
        if config["port"] != nil {
            config["port"] = .int(ClashConfig.normalizedPortValue(config["port"], fallback: ClashDefaults.httpPort))
        }
        if !verge.enableExternalController {
            config["external-controller"] = .string("")
        } else if config["external-controller"] != nil {
            let raw = config["external-controller"]?.stringValue ?? ""
            config["external-controller"] = .string(ClashConfig.normalizedControllerValue(raw))
        }
    }

    static func applyBuiltinEnhanced(_ config: inout YAMLValue) {
        config = lowercaseTopLevelKeys(config)
        guard case .object(var map) = config, var proxies = map["proxies"]?.arrayValue else { return }
        var changed = false
        for index in proxies.indices {
            guard var proxy = proxies[index].objectValue else { continue }
            let type = proxy["type"]?.stringValue?.lowercased() ?? ""
            guard type == "hysteria" else { continue }
            if case .string(let alpn)? = proxy["alpn"] {
                proxy["alpn"] = .array([.string(alpn)])
                proxies[index] = .object(proxy)
                changed = true
            }
        }
        if changed {
            map["proxies"] = .array(proxies)
            config = .object(map)
        }
    }

    static func ensureFakeIPRange6(_ dns: inout [String: YAMLValue]) {
        let ipv6 = dns["ipv6"]?.boolValue ?? false
        let enhanced = dns["enhanced-mode"]?.stringValue
        let isFakeIP = enhanced == nil || enhanced == "fake-ip"
        let range6 = dns["fake-ip-range6"]?.stringValue
        let missing = range6 == nil || range6!.trimmingCharacters(in: .whitespaces).isEmpty
        if ipv6 && isFakeIP && missing {
            dns["fake-ip-range6"] = .string("2001:2::0/64")
        }
    }

    /// TUN mode is implemented by the macOS Network Extension, not by mihomo's own TUN
    /// stack. Mihomo only needs its mixed proxy port, fake-IP DNS and a loopback DNS
    /// listener that the extension forwards intercepted DNS queries to.
    @discardableResult
    static func applyTunMode(
        _ config: inout YAMLValue,
        enable: Bool,
        networkExtensionDNSPort: Int
    ) -> CVManagedTUNDNS? {
        // Never let mihomo create its own utun device or inherit legacy TUN fields.
        // The Network Extension owns interception and loopback DNS forwarding.
        config["tun"] = .object(["enable": .bool(false)])
        guard enable else { return nil }
        return resolveTUNDNS(&config, networkExtensionDNSPort: networkExtensionDNSPort)
    }

    /// Applies the authoritative TUN DNS policy to the current configuration.
    ///
    /// Rules:
    /// - TUN on and DNS enabled (or effective mode fake-ip/default) -> enable DNS,
    ///   fill fake-IP defaults and force `dns.listen` to `127.0.0.1:<port>`.
    /// - TUN on and profile explicitly disables DNS with a non-fake-ip mode
    ///   (for example `redir-host`) -> DNS stays disabled and `dns.listen` is removed.
    ///
    /// The returned managed keys are enforced against merge/script stages. A profile
    /// that starts with DNS disabled (non-fake-ip) may still be enabled by a merge or
    /// script; re-running this function after each stage then locks the enabled policy.
    @discardableResult
    static func resolveTUNDNS(
        _ config: inout YAMLValue,
        networkExtensionDNSPort: Int
    ) -> CVManagedTUNDNS {
        var dns = config["dns"]?.objectValue ?? [:]
        let ipv6 = config["ipv6"]?.boolValue ?? false
        let rawMode = dns["enhanced-mode"]?.stringValue?.lowercased()
        let isFakeIP = rawMode == nil || rawMode == "fake-ip"
        let explicitlyEnabled = dns["enable"]?.boolValue == true
        let enabled = isFakeIP || explicitlyEnabled

        if enabled {
            if isFakeIP {
                dns["enable"] = .bool(true)
                dns["ipv6"] = .bool(ipv6)
                if dns["enhanced-mode"] == nil {
                    dns["enhanced-mode"] = .string("fake-ip")
                }
                if dns["fake-ip-range"] == nil {
                    dns["fake-ip-range"] = .string("198.18.0.1/16")
                }
                ensureFakeIPRange6(&dns)
            } else {
                dns["enable"] = .bool(true)
            }
            let address = "127.0.0.1:\(networkExtensionDNSPort)"
            dns["listen"] = .string(address)
            config["dns"] = .object(dns)

            var managedKeys: Set<String> = ["enable", "listen", "enhanced-mode"]
            if isFakeIP {
                managedKeys.formUnion(["ipv6", "fake-ip-range"])
                if dns["fake-ip-range6"] != nil {
                    managedKeys.insert("fake-ip-range6")
                }
            }
            var values: [String: YAMLValue] = [:]
            for key in managedKeys {
                if let value = dns[key] { values[key] = value }
            }
            return CVManagedTUNDNS(managedKeys: managedKeys, values: values)
        }

        dns.removeValue(forKey: "listen")
        config["dns"] = .object(dns)
        return CVManagedTUNDNS(managedKeys: ["listen"], values: [:])
    }

    static func isDNSSettingSet(_ value: YAMLValue) -> Bool {
        switch value {
        case .null:
            return false
        case .bool(let on):
            return on
        case .string(let text):
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .array(let items):
            return !items.isEmpty
        case .object(let map):
            return !map.isEmpty
        case .int, .double:
            return true
        }
    }

    static func mergeDNSConfig(_ config: inout YAMLValue, dnsConfig: YAMLValue) -> [String: YAMLValue] {
        guard var dnsConfigMap = dnsConfig.objectValue else { return [:] }
        var applied: [String: YAMLValue] = [:]
        if let hostsValue = dnsConfigMap.removeValue(forKey: "hosts") {
            if let hosts = hostsValue.objectValue, !hosts.isEmpty {
                applied["hosts"] = .object(hosts)
                config["hosts"] = .object(hosts)
            }
        }
        var dnsOverride: [String: YAMLValue]?
        if let dnsRoot = dnsConfigMap["dns"] {
            dnsOverride = dnsRoot.objectValue
        } else {
            dnsOverride = dnsConfigMap
        }
        if let override = dnsOverride {
            var filtered: [String: YAMLValue] = [:]
            for (key, value) in override where isDNSSettingSet(value) {
                filtered[key] = value
            }
            if !filtered.isEmpty {
                applied["dns"] = .object(filtered)
            }
            var dns = config["dns"]?.objectValue ?? [:]
            for (key, value) in filtered {
                dns[key] = value
            }
            ensureFakeIPRange6(&dns)
            config["dns"] = .object(dns)
        }
        return applied
    }
}

// MARK: - Authoritative fields

private extension ConfigRenderer {
    static func lowercaseTopLevelKeys(_ value: YAMLValue) -> YAMLValue {
        guard case .object(let map) = value else { return value }
        var result: [String: YAMLValue] = [:]
        // Clash Verge's old implementation lowercased keys in document insertion order,
        // so a later case-variant overwrote the earlier one. Swift dictionaries are
        // unordered, so we make that rule deterministic: a case-variant (typically the
        // newly injected script/merge key) wins over the canonical lowercase key, and
        // among multiple variants the lexicographically last key wins.
        for key in map.keys.sorted() {
            guard let entry = map[key] else { continue }
            let lower = key.lowercased()
            if result[lower] == nil || key != lower {
                result[lower] = entry
            }
        }
        return .object(result)
    }

    static func normalizedForComparison(_ value: YAMLValue) -> YAMLValue {
        switch value {
        case .double(let number):
            let maxSafe = 9_007_199_254_740_991.0
            if number.isFinite, number.rounded() == number, abs(number) <= maxSafe {
                return .int(Int(number))
            }
            return value
        case .array(let items):
            return .array(items.map { normalizedForComparison($0) })
        case .object(let map):
            return .object(map.mapValues { normalizedForComparison($0) })
        default:
            return value
        }
    }

    static func valuesEquivalent(_ lhs: YAMLValue?, _ rhs: YAMLValue?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (let left?, let right?):
            return normalizedForComparison(left) == normalizedForComparison(right)
        default:
            return false
        }
    }

    static func authoritativeKeyLabel(_ key: String) -> String {
        // The runtime `tun` mapping is normalized to `{enable: false}` only.
        key == "tun" ? "tun.enable" : key
    }

    static func captureAuthoritative(
        config: YAMLValue,
        appliedDNS: [String: YAMLValue],
        tunDNS: CVManagedTUNDNS?
    ) -> CVAuthoritativeFields {
        var controlPlane: [String: YAMLValue] = [:]
        for key in cvControlPlaneKeys {
            if let value = config[key] {
                controlPlane[key] = value
            }
        }
        var dns = appliedDNS["dns"]?.objectValue ?? [:]
        var managedDNSKeys = Set(dns.keys)
        if let tunDNS {
            for key in tunDNS.managedKeys {
                managedDNSKeys.insert(key)
                if let value = tunDNS.values[key] {
                    dns[key] = value
                } else {
                    dns.removeValue(forKey: key)
                }
            }
        }
        let hosts = appliedDNS["hosts"]
        return CVAuthoritativeFields(
            controlPlane: controlPlane,
            dns: dns,
            managedDNSKeys: managedDNSKeys,
            hosts: hosts
        )
    }

    static func mergeTUNDecision(_ decision: CVManagedTUNDNS, into auth: inout CVAuthoritativeFields) {
        for key in decision.managedKeys {
            auth.managedDNSKeys.insert(key)
            if let value = decision.values[key] {
                auth.dns[key] = value
            } else {
                auth.dns.removeValue(forKey: key)
            }
        }
    }

    static func stageOverridden(before: YAMLValue, after: YAMLValue, auth: CVAuthoritativeFields) -> [String] {
        var keys: [String] = []
        func changed(_ old: YAMLValue?, _ new: YAMLValue?, expected: YAMLValue?) -> Bool {
            !valuesEquivalent(old, new) && !valuesEquivalent(new, expected)
        }
        for key in cvControlPlaneKeys {
            if changed(before[key], after[key], expected: auth.controlPlane[key]) {
                keys.append(authoritativeKeyLabel(key))
            }
        }
        if !auth.managedDNSKeys.isEmpty {
            let beforeDNS = before["dns"]?.objectValue
            let afterDNS = after["dns"]?.objectValue
            for key in auth.managedDNSKeys.sorted() {
                if changed(beforeDNS?[key], afterDNS?[key], expected: auth.dns[key]) {
                    keys.append("dns.\(key)")
                }
            }
        }
        if let hosts = auth.hosts, changed(before["hosts"], after["hosts"], expected: hosts) {
            keys.append("hosts")
        }
        return keys
    }

    static func finalOverridden(config: YAMLValue, auth: CVAuthoritativeFields) -> [String] {
        var keys: [String] = []
        for key in cvControlPlaneKeys where !valuesEquivalent(config[key], auth.controlPlane[key]) {
            keys.append(authoritativeKeyLabel(key))
        }
        let dns = config["dns"]?.objectValue
        for key in auth.managedDNSKeys.sorted() where !valuesEquivalent(dns?[key], auth.dns[key]) {
            keys.append("dns.\(key)")
        }
        if let hosts = auth.hosts, !valuesEquivalent(config["hosts"], hosts) {
            keys.append("hosts")
        }
        return keys
    }

    static func enforceAuthoritative(_ config: inout YAMLValue, auth: CVAuthoritativeFields) -> [String] {
        var discarded: [String] = []

        for key in cvControlPlaneKeys {
            let expected = auth.controlPlane[key]
            let current = config[key]
            if !valuesEquivalent(current, expected) {
                discarded.append(authoritativeKeyLabel(key))
            }
            if let expected {
                config[key] = expected
            } else {
                config[key] = nil
            }
        }

        if !auth.managedDNSKeys.isEmpty {
            let currentDNS = config["dns"]?.objectValue
            var dns = currentDNS ?? [:]
            for key in auth.managedDNSKeys.sorted() {
                let expected = auth.dns[key]
                let current = currentDNS?[key]
                if !valuesEquivalent(current, expected) {
                    discarded.append("dns.\(key)")
                }
                if let expected {
                    dns[key] = expected
                } else {
                    dns.removeValue(forKey: key)
                }
            }
            if currentDNS != nil || !dns.isEmpty {
                config["dns"] = .object(dns)
            }
        }

        if let hosts = auth.hosts {
            let current = config["hosts"]
            if !valuesEquivalent(current, hosts) {
                discarded.append("hosts")
            }
            config["hosts"] = hosts
        }

        return discarded
    }

    static func recordStageWarnings(_ keys: [String]) -> [ScriptLogEntry] {
        var local = Set<String>()
        var entries: [ScriptLogEntry] = []
        for key in keys where local.insert(key).inserted {
            entries.append(ScriptLogEntry(
                level: "warn",
                message: "`\(key)` is managed by Settings; the value written here was discarded"
            ))
        }
        return entries
    }
}

// MARK: - Merge and script application

private extension ConfigRenderer {
    static func deepMerge(base: YAMLValue, overlay: YAMLValue) -> YAMLValue {
        if case .object(var baseMap) = base, case .object(let overlayMap) = overlay {
            for (key, value) in overlayMap {
                if let existing = baseMap[key] {
                    baseMap[key] = deepMerge(base: existing, overlay: value)
                } else {
                    baseMap[key] = value
                }
            }
            return .object(baseMap)
        }
        return overlay
    }

    static func applyMerge(_ config: inout YAMLValue, merge: YAMLValue) {
        guard let mergeMap = merge.objectValue else { return }
        guard case .object(var base) = config else { return }
        for rawKey in mergeMap.keys.sorted() {
            guard let value = mergeMap[rawKey] else { continue }
            let key = rawKey.lowercased()
            if key == "hosts" {
                base[key] = value
            } else if key == "dns",
                      let existing = base[key]?.objectValue,
                      let overlay = value.objectValue {
                var dns = existing
                for (dnsKey, dnsValue) in overlay {
                    dns[dnsKey] = dnsValue
                }
                base[key] = .object(dns)
            } else if let existing = base[key] {
                base[key] = deepMerge(base: existing, overlay: value)
            } else {
                base[key] = value
            }
        }
        config = .object(base)
    }

    static func isIdentityScript(_ source: String) -> Bool {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty { return true }
        let template = ClashDefaults.itemScriptTemplate
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized == template
    }

    static func applyScript(
        _ config: inout YAMLValue,
        script: String,
        profileName: String,
        logs: inout [ScriptLogEntry]
    ) {
        if isIdentityScript(script) {
            config = lowercaseTopLevelKeys(config)
            return
        }
        let input = lowercaseTopLevelKeys(config)
        let outcome = evaluateScript(script, profileName: profileName, config: input)
        logs.append(contentsOf: outcome.logs)
        if let error = outcome.error {
            logs.append(ScriptLogEntry(level: "exception", message: error))
            return
        }
        guard let result = outcome.result else {
            logs.append(ScriptLogEntry(level: "exception", message: "main function should return object"))
            return
        }
        config = lowercaseTopLevelKeys(result)
    }

    static func isValidProfileName(_ name: String) -> Bool {
        guard name.utf8.count <= cvMaxScriptProfileNameBytes else { return false }
        let escaped = name
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return escaped.utf8.count <= cvMaxScriptProfileNameBytes
    }

    static func evaluateScript(
        _ source: String,
        profileName: String,
        config: YAMLValue
    ) -> (result: YAMLValue?, logs: [ScriptLogEntry], error: String?) {
        guard isValidProfileName(profileName) else {
            return (nil, [], "Name parameter too long")
        }
        guard let configData = try? config.jsonData(pretty: false) else {
            return (nil, [], "Failed to serialize configuration for script")
        }
        guard configData.count <= cvMaxScriptJSONBytes else {
            return (nil, [], "Configuration size exceeds maximum allowed size")
        }
        guard source.utf8.count <= cvMaxScriptJSONBytes else {
            return (nil, [], "Script exceeds maximum allowed size")
        }
        if scriptRunnerURL() != nil {
            let outcome = runScriptRunner([
                "action": "run",
                "script": source,
                "config": config.anyValue,
                "profileName": profileName,
            ])
            let logs = scriptLogs(from: outcome.response)
            if outcome.timedOut {
                return (nil, logs, "Script execution timed out after 5 seconds")
            }
            guard outcome.launchError == nil, let response = outcome.response else {
                return (nil, logs, "Script runner failed: \(outcome.launchError ?? "no response")")
            }
            if response["ok"] as? Bool == true, let rawConfig = response["config"] {
                let value = YAMLValue(any: rawConfig)
                guard case .object = value else {
                    return (nil, logs, "main function should return object")
                }
                guard let resultData = try? value.jsonData(pretty: false), resultData.count <= cvMaxScriptJSONBytes else {
                    return (nil, logs, "Script result exceeds maximum allowed size")
                }
                return (value, logs, nil)
            }
            return (nil, logs, response["error"] as? String ?? "Script execution failed")
        }
        guard allowsInProcessScriptFallback() else {
            return (nil, [], "Script runner unavailable")
        }
        let box = CVScriptLogBox()
        guard let context = JSContext() else {
            return (nil, [], "Unable to create JavaScript context")
        }

        let logBlock: @convention(block) (JSValue?, JSValue?) -> Void = { levelValue, messageValue in
            let level = levelValue?.toString() ?? "log"
            let message = messageValue?.toString() ?? ""
            box.append(level: level, message: message)
        }
        context.setObject(
            unsafeBitCast(logBlock, to: AnyObject.self),
            forKeyedSubscript: "__verge_log__" as NSString
        )

        let consoleSetup = """
        var console = Object.freeze((function() {
          function format(v) {
            if (typeof v === 'string') return v;
            if (typeof v === 'undefined') return 'undefined';
            if (typeof v === 'function') return String(v);
            try {
              var s = JSON.stringify(v, null, 2);
              return s === undefined ? String(v) : s;
            } catch (e) { return String(v); }
          }
          function emit(level, args) {
            var parts = [];
            for (var i = 0; i < args.length; i++) parts.push(format(args[i]));
            __verge_log__(level, parts.join(' '));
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

        func captureException() -> String? {
            guard let exception = context.exception else { return nil }
            context.exception = nil
            let text = exception.toString() ?? ""
            return text.isEmpty ? "Script execution failed" : text
        }

        func failure(_ message: String) -> (YAMLValue?, [ScriptLogEntry], String?) {
            (nil, box.entries, message)
        }

        return withExtendedLifetime(logBlock) {
            guard let jsonString = String(data: configData, encoding: .utf8) else {
                return failure("Failed to serialize configuration for script")
            }
            context.setObject(jsonString as NSString, forKeyedSubscript: "__verge_config_json__" as NSString)
            context.setObject(profileName as NSString, forKeyedSubscript: "__verge_profile_name__" as NSString)

            _ = context.evaluateScript(consoleSetup)
            if let error = captureException() { return failure(error) }

            _ = context.evaluateScript("var __verge_config__ = JSON.parse(__verge_config_json__);")
            if let error = captureException() { return failure(error) }

            _ = context.evaluateScript(source)
            if let error = captureException() { return failure(error) }

            let typeResult = context.evaluateScript("typeof main === 'function'")
            if let error = captureException() { return failure(error) }
            guard typeResult?.toBool() == true else {
                return failure("main function not found")
            }

            let resultValue = context.evaluateScript(
                "JSON.stringify(main(__verge_config__, __verge_profile_name__))"
            )
            if let error = captureException() { return failure(error) }
            guard let resultValue,
                  !resultValue.isUndefined,
                  !resultValue.isNull,
                  resultValue.isString,
                  let resultJSON = resultValue.toString() else {
                return failure("main function should return object")
            }
            guard let data = resultJSON.data(using: .utf8) else {
                return failure("main function should return object")
            }
            guard data.count <= cvMaxScriptJSONBytes else {
                return failure("Script result exceeds maximum allowed size")
            }
            let parsed: YAMLValue
            do {
                parsed = try YAMLValue.parseJSON(data)
            } catch {
                return failure("main function should return object")
            }
            guard case .object = parsed else {
                return failure("main function should return object")
            }
            return (parsed, box.entries, nil)
        }
    }
}

// MARK: - Post processing

private extension ConfigRenderer {
    static func isLoopbackBindAddress(_ raw: String) -> Bool {
        var address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.hasPrefix("["), address.hasSuffix("]"), address.count >= 2 {
            address = String(address.dropFirst().dropLast())
        }
        if address.lowercased() == "localhost" { return true }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            var loopback = in6_addr()
            guard inet_pton(AF_INET6, "::1", &loopback) == 1 else { return false }
            return withUnsafeBytes(of: v6) { lhs in
                withUnsafeBytes(of: loopback) { rhs in
                    lhs.elementsEqual(rhs)
                }
            }
        }
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return false }
        let numbers = parts.compactMap { UInt($0) }
        guard numbers.count == parts.count, let first = numbers.first, first == 127 else { return false }
        switch numbers.count {
        case 2:
            return numbers[1] <= 0x00FF_FFFF
        case 3:
            return numbers[1] <= 0xFF && numbers[2] <= 0xFFFF
        case 4:
            return numbers[1] <= 0xFF && numbers[2] <= 0xFF && numbers[3] <= 0xFF
        default:
            return false
        }
    }

    static func ensureLanBindAddress(_ config: inout YAMLValue) {
        guard var map = config.objectValue else { return }
        guard map["allow-lan"]?.boolValue == true else { return }
        guard let bindAddress = map["bind-address"]?.stringValue,
              isLoopbackBindAddress(bindAddress) else { return }
        map["bind-address"] = .string("*")
        config = .object(map)
    }

    static func cleanupProxyGroups(_ config: inout YAMLValue) {
        var proxyNames = Set<String>()
        if let items = config["proxies"]?.arrayValue {
            for item in items {
                if let map = item.objectValue, let name = map["name"]?.stringValue {
                    proxyNames.insert(name)
                } else if let name = item.stringValue {
                    proxyNames.insert(name)
                }
            }
        }
        var groupNames = Set<String>()
        if let groups = config["proxy-groups"]?.arrayValue {
            for item in groups {
                if let map = item.objectValue, let name = map["name"]?.stringValue {
                    groupNames.insert(name)
                }
            }
        }
        let providerNames = Set(config["proxy-providers"]?.objectValue?.keys.map { String($0) } ?? [])
        var allowed = proxyNames
        allowed.formUnion(groupNames)
        allowed.formUnion(providerNames)
        allowed.formUnion(cvBuiltinPolicies)

        guard var groups = config["proxy-groups"]?.arrayValue else { return }
        for index in groups.indices {
            guard var group = groups[index].objectValue else { continue }
            var hasValidProvider = false
            if let uses = group["use"]?.arrayValue {
                var filtered: [YAMLValue] = []
                for provider in uses {
                    guard let name = provider.stringValue else { continue }
                    let exists = providerNames.contains(name)
                    hasValidProvider = hasValidProvider || exists
                    if exists { filtered.append(.string(name)) }
                }
                group["use"] = .array(filtered)
            }
            if let members = group["proxies"]?.arrayValue {
                let filtered = members.filter { member in
                    if let name = member.stringValue {
                        return allowed.contains(name) || hasValidProvider
                    }
                    return true
                }
                group["proxies"] = .array(filtered)
            }
            groups[index] = .object(group)
        }
        config["proxy-groups"] = .array(groups)
    }

    static func sanitizeTunnelsProxy(_ config: inout YAMLValue) {
        guard var tunnels = config["tunnels"]?.arrayValue else { return }
        func tunnelProxy(_ tunnel: [String: YAMLValue]) -> String? {
            guard let proxy = tunnel["proxy"]?.stringValue, proxy != "DIRECT", proxy != "REJECT" else {
                return nil
            }
            return proxy
        }
        guard tunnels.contains(where: { tunnel in
            guard let map = tunnel.objectValue else { return false }
            return tunnelProxy(map) != nil
        }) else { return }

        var valid = Set<String>()
        for key in ["proxies", "proxy-groups"] {
            if let items = config[key]?.arrayValue {
                for item in items {
                    if let map = item.objectValue, let name = map["name"]?.stringValue, !name.isEmpty {
                        valid.insert(name)
                    }
                }
            }
        }

        var changed = false
        for index in tunnels.indices {
            guard var tunnel = tunnels[index].objectValue else { continue }
            if let proxy = tunnelProxy(tunnel), !valid.contains(proxy) {
                tunnel.removeValue(forKey: "proxy")
                tunnels[index] = .object(tunnel)
                changed = true
            }
        }
        if changed {
            config["tunnels"] = .array(tunnels)
        }
    }
}
