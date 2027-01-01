import AppKit
import Darwin
import Foundation
import ClashVergeCore
import ClashVergeTunnelShared

extension AppModel {
    // MARK: API helpers

    var effectiveControllerHost: String {
        if let runtimeControllerHost { return runtimeControllerHost }
        return verge.enableExternalController ? clash.controllerHost : ClashDefaults.controllerHost
    }

    /// When the external controller is disabled the app still needs a private loopback
    /// controller for its own API calls; use an ephemeral port instead of the fixed 9097.
    var effectiveControllerPort: Int {
        if let runtimeControllerPort { return runtimeControllerPort }
        return clash.controllerPort
    }

    var effectiveProxyHost: String {
        let trimmed = verge.proxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "127.0.0.1" : trimmed
    }

    var api: MihomoAPI {
        let host = effectiveControllerHost
        let port = effectiveControllerPort
        let signature = "\(host):\(port):\(clash.secret)"
        if signature == cachedAPISignature, let cachedAPI { return cachedAPI }
        cachedAPI?.invalidate()
        let client = MihomoAPI(host: host, port: port, secret: clash.secret)
        cachedAPI = client
        cachedAPISignature = signature
        return client
    }

    private func allocateLoopbackPort() -> Int? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.getsockname(fd, sockaddrPointer, &length)
            }
        }
        guard nameResult == 0 else { return nil }
        let port = Int(UInt16(bigEndian: bound.sin_port))
        return (1...65535).contains(port) ? port : nil
    }

    // MARK: Runtime configuration rendering

    private func parseProfileConfig(_ text: String) async -> YAMLValue? {
        let parsed = try? await Task.detached(priority: .userInitiated) {
            try YAMLValue.parse(text)
        }.value
        guard let parsed, parsed.objectValue != nil else { return nil }
        return parsed
    }

    /// Loads the current parsed profile config for DNS override confirmation checks.
    func loadProfileConfigForDNSOverride(uid: String) async -> YAMLValue? {
        guard let text = try? await profileService.readFile(uid: uid) else { return nil }
        return await parseProfileConfig(text)
    }

    /// Reconciles the saved DNS override confirmation with the active profile. When the
    /// profile's provider DNS fields changed, the override is disabled and persisted once.
    private func reconcileDNSOverrideIfNeeded(profileUID: String, profileConfig: YAMLValue) {
        guard !isShuttingDown, !hasConfigLoadFailure else { return }
        guard !isReloadingAfterRestore || isApplyingRestoredConfiguration else { return }
        var updated = pendingVerge ?? verge
        guard updated.dnsOverrideEnabled(for: profileUID) else { return }
        let previousConfirmation = updated.dnsConfirmation(for: profileUID)
        let stillEnabled = updated.reconcileDNSOverride(profileUID: profileUID, profileConfig: profileConfig)
        let confirmationChanged = updated.dnsConfirmation(for: profileUID) != previousConfirmation
        let nowEnabled = updated.dnsOverrideEnabled(for: profileUID)
        if stillEnabled && nowEnabled && !confirmationChanged { return }
        do {
            try store.saveVerge(updated)
        } catch {
            appendLog(level: "warning", category: "Config", message: "DNS override settings for profile \(profileUID) could not be saved: \(error.localizedDescription)")
        }
        verge = updated
        if pendingVerge != nil { pendingVerge = updated }
        _ = bumpConfigRevision()
        if !nowEnabled {
            appendLog(level: "warning", category: "Config", message: "DNS override was automatically disabled because the profile's custom DNS provider fields changed")
            if !isShuttingDown {
                showToast(Localization.shared.t("settings.modals.dns.protection.autoDisabled"), style: .warning, duration: 5)
            }
        } else if confirmationChanged {
            appendLog(level: "info", category: "Config", message: "Cleared stale DNS override confirmation for profile \(profileUID) because the profile no longer defines provider DNS fields")
        }
    }

    func renderRuntimeConfig() async throws -> RenderedRuntimeConfig {
        if isShuttingDown || Task.isCancelled {
            throw AppError("Operation cancelled")
        }
        let controllerPort: Int
        if verge.enableExternalController {
            controllerPort = clash.controllerPort
        } else {
            controllerPort = allocateLoopbackPort() ?? Int.random(in: 20000...60000)
        }
        var snapshot = await profileService.snapshot()
        if isShuttingDown || Task.isCancelled { throw AppError("Operation cancelled") }
        guard let current = snapshot.currentProfile else {
            throw AppError(Localization.shared.t("native.core.noProfile"))
        }
        var profile: ProfileItem
        if isReloadingAfterRestore && isApplyingRestoredConfiguration {
            // The restore barrier keeps profile writes (including companion creation)
            // blocked until the restored configuration has been applied.
            profile = current
        } else {
            profile = try await profileService.ensureCompanions(for: current.uid)
            if isShuttingDown || Task.isCancelled { throw AppError("Operation cancelled") }
            snapshot = await profileService.snapshot()
            if let refreshed = snapshot.item(uid: current.uid) { profile = refreshed }
        }

        let baseText = try await profileService.readFile(uid: profile.uid)
        if isShuttingDown || Task.isCancelled { throw AppError("Operation cancelled") }
        var profileConfigForDNS: YAMLValue?
        if verge.dnsOverrideEnabled(for: profile.uid) {
            profileConfigForDNS = await parseProfileConfig(baseText)
        }
        if isShuttingDown || Task.isCancelled { throw AppError("Operation cancelled") }
        if let profileConfigForDNS, verge.dnsOverrideEnabled(for: profile.uid) {
            reconcileDNSOverrideIfNeeded(profileUID: profile.uid, profileConfig: profileConfigForDNS)
        }

        func rawForCompanion(_ item: ProfileItem?) async -> String {
            guard let item else { return "" }
            return (try? await profileService.rawFile(uid: item.uid)) ?? ""
        }

        var globalMergeItem = snapshot.item(uid: "Merge")
        if globalMergeItem == nil { globalMergeItem = try? await profileService.globalCompanion(.merge) }
        var globalScriptItem = snapshot.item(uid: "Script")
        if globalScriptItem == nil { globalScriptItem = try? await profileService.globalCompanion(.script) }
        if isShuttingDown || Task.isCancelled { throw AppError("Operation cancelled") }
        let mergeItem = snapshot.companion(for: profile, kind: .merge)
        let scriptItem = snapshot.companion(for: profile, kind: .script)
        let rulesItem = snapshot.companion(for: profile, kind: .rules)
        let proxiesItem = snapshot.companion(for: profile, kind: .proxies)
        let groupsItem = snapshot.companion(for: profile, kind: .groups)

        let globalMergeText = await rawForCompanion(globalMergeItem)
        let globalScript = await rawForCompanion(globalScriptItem)
        let profileMergeText = await rawForCompanion(mergeItem)
        let profileScript = await rawForCompanion(scriptItem)
        let rulesText = await rawForCompanion(rulesItem)
        let proxiesText = await rawForCompanion(proxiesItem)
        let groupsText = await rawForCompanion(groupsItem)
        if isShuttingDown || Task.isCancelled { throw AppError("Operation cancelled") }

        let dnsEnabled = verge.dnsOverrideEnabled(for: profile.uid)
        let dnsText = dnsEnabled ? store.loadDNSConfig() : nil

        let job = RuntimeRenderJob(
            baseText: baseText,
            profileName: profile.name,
            profileUID: profile.uid,
            globalMergeText: globalMergeText,
            globalScript: globalScript,
            profileMergeText: profileMergeText,
            profileScript: profileScript,
            rulesText: rulesText,
            proxiesText: proxiesText,
            groupsText: groupsText,
            clash: clash,
            verge: verge,
            dnsText: dnsText,
            dnsOverrideEnabled: dnsEnabled,
            networkExtensionDNSPort: TunnelConstants.dnsPort(isDevelopment: paths.isDevelopment),
            internalControllerPort: controllerPort
        )
        // YAML parsing, merge/script execution (JavaScriptCore) and serialization can be
        // expensive for large subscriptions; keep them off the main actor.
        let rendered = try await Task.detached(priority: .userInitiated) {
            try RuntimeRenderJob.render(job)
        }.value
        if isShuttingDown || Task.isCancelled { throw AppError("Operation cancelled") }
        let latestProfiles = await profileService.snapshot()
        if isShuttingDown || Task.isCancelled { throw AppError("Operation cancelled") }
        profiles = latestProfiles

        for (uid, entries) in rendered.scriptLogs {
            for entry in entries {
                appendLog(level: entry.level, category: "Script", message: "[\(uid)] \(entry.message)")
            }
        }
        if !rendered.discardedKeys.isEmpty {
            appendLog(level: "warning", category: "Config", message: "Settings-managed keys were kept: \(rendered.discardedKeys.joined(separator: ", "))")
        }
        return rendered
    }

    // MARK: Core lifecycle

    @discardableResult
    func startCore(showErrors: Bool = true) async -> Bool {
        if isShuttingDown || isReloadingAfterRestore { return false }
        if isCoreRunning { return true }
        if let existing = applyTask {
            _ = await existing.value
            if isCoreRunning { return true }
            if isShuttingDown || isReloadingAfterRestore { return false }
        }
        return await applyConfiguration(showErrors: showErrors)
    }

    private func resolveCoreBinary() -> URL? {
        if let found = paths.locateCore(named: verge.clashCore) { return found }
        if let fallback = paths.locateCore(named: "verge-mihomo") { return fallback }
        return paths.locateCore(named: "mihomo")
    }

    func startCore(
        rendered: RenderedRuntimeConfig,
        showErrors: Bool,
        tunEnabled: Bool? = nil,
        systemProxyEnabled: Bool? = nil
    ) async -> Bool {
        lastStartFailedDueToNetworkExtension = false
        guard !isShuttingDown, !Task.isCancelled else { return false }
        guard currentProfile != nil else {
            coreState = .failed(Localization.shared.t("native.core.noProfile"))
            return false
        }
        guard let executable = resolveCoreBinary() else {
            corePath = ""
            coreState = .failed(Localization.shared.t("native.core.missing.description"))
            appendLog(level: "error", category: "Core", message: "Mihomo core was not found")
            if showErrors { showToast(Localization.shared.t("native.core.missing.title"), style: .warning) }
            return false
        }
        corePath = executable.path
        coreFailureHandled = false
        coreState = .starting
        appendLog(level: "info", category: "Core", message: "Starting core: \(executable.path)")
        do {
            try coreManager.start(executable: executable, configuration: paths.runtimeConfigFile, home: paths.home)
        } catch {
            coreState = .failed(error.localizedDescription)
            if showErrors { showError(error, prefix: Localization.shared.t("native.core.failed")) }
            return false
        }

        // Wait until the controller API answers for the expected configuration (controller
        // secret, mixed port) and the child process is still alive.
        let ready = await coreManager.waitUntilReady()
        guard !isShuttingDown, !Task.isCancelled else {
            coreFailureHandled = true
            await coreManager.stop()
            coreState = .stopped
            coreStartedAt = nil
            stopStreams()
            return false
        }
        guard ready, case .running = coreManager.currentState else {
            let failure: String
            if case .failed(let message) = coreManager.currentState {
                failure = message
            } else {
                failure = "Core did not become ready. Check the runtime config and core logs."
            }
            coreFailureHandled = true
            await coreManager.stop()
            coreState = .failed(failure)
            coreStartedAt = nil
            stopStreams()
            if showErrors { showError(AppError(failure), prefix: Localization.shared.t("native.core.failed")) }
            return false
        }

        let readyVersion = (try? await api.version())?.version ?? ""
        coreVersion = readyVersion
        appendLog(level: "info", category: "Core", message: "Core ready: mihomo \(readyVersion.isEmpty ? "unknown" : readyVersion)")
        let tunWanted = tunEnabled ?? verge.enableTunMode
        if tunWanted {
            do {
                try await startNetworkExtension(rendered: rendered)
                if isShuttingDown || Task.isCancelled {
                    _ = await stopNetworkExtensionIfNeeded(force: true)
                    coreFailureHandled = true
                    await coreManager.stop()
                    coreState = .stopped
                    coreStartedAt = nil
                    stopStreams()
                    return false
                }
            } catch {
                if isShuttingDown || Task.isCancelled {
                    coreFailureHandled = true
                    await coreManager.stop()
                    coreState = .stopped
                    coreStartedAt = nil
                    stopStreams()
                    return false
                }
                lastStartFailedDueToNetworkExtension = true
                coreFailureHandled = true
                await coreManager.stop()
                coreState = .failed(error.localizedDescription)
                coreStartedAt = nil
                stopStreams()
                resetRuntimeState()
                if showErrors { showError(error) }
                return false
            }
        }
        guard !isShuttingDown, !Task.isCancelled else {
            coreFailureHandled = true
            await coreManager.stop()
            coreState = .stopped
            coreStartedAt = nil
            stopStreams()
            return false
        }
        coreState = .running
        coreStartedAt = Date()
        await didCoreBecomeReady(
            rendered: rendered,
            tunEnabled: tunWanted,
            systemProxyEnabled: systemProxyEnabled ?? verge.enableSystemProxy
        )
        return !isShuttingDown && !Task.isCancelled
    }

    private func didCoreBecomeReady(
        rendered: RenderedRuntimeConfig,
        tunEnabled: Bool,
        systemProxyEnabled: Bool
    ) async {
        startStreams()
        startPolling()
        guard !isShuttingDown, !Task.isCancelled else { return }
        await refreshProxies(silent: true)
        guard !isShuttingDown, !Task.isCancelled else { return }
        await restoreSelectedNodes()
        guard !isShuttingDown, !Task.isCancelled else { return }
        await refreshRules(silent: true)
        await refreshConnectionSnapshot()
        guard !isShuttingDown, !Task.isCancelled else { return }
        if tunEnabled {
            // TUN and the HTTP system proxy are mutually exclusive. If a hand-edited
            // configuration enabled both, force the OS proxy back off.
            let status = await systemProxyService.status()
            guard !isShuttingDown, !Task.isCancelled else { return }
            if verge.enableSystemProxy || (status.enabled && status.port == clash.mixedPort) {
                _ = await applySystemProxy(enabled: false, silent: true)
            }
        } else if systemProxyEnabled,
                  !verge.enableTunMode,
                  !networkExtensionState.isActive,
                  !networkExtensionConnectionActive {
            _ = await applySystemProxy(enabled: true, silent: true)
        }
    }

    private func restoreSelectedNodes() async {
        guard let profile = currentProfile, !profile.selected.isEmpty else { return }
        let client = api
        let profileUID = profile.uid
        let generation = runtimeGeneration
        var restored = false
        for (group, node) in profile.selected {
            if isShuttingDown || Task.isCancelled || runtimeGeneration != generation || currentProfile?.uid != profileUID { break }
            guard let groupNode = proxySnapshot.proxies[group], let members = groupNode.all, members.contains(node) else { continue }
            if groupNode.now == node { continue }
            do {
                try await client.selectProxy(group: group, name: node)
                if isShuttingDown || runtimeGeneration != generation || currentProfile?.uid != profileUID { break }
                restored = true
            } catch {
                appendLog(level: "warning", category: "Proxy", message: "Could not restore \(group) → \(node): \(error.localizedDescription)")
            }
        }
        if restored {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !isShuttingDown, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            await refreshProxies(silent: true)
        }
    }

    func runStartupScriptIfNeeded() {
        guard !startupScriptRan, !isShuttingDown else { return }
        startupScriptRan = true
        let script = verge.startupScript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !script.isEmpty else { return }
        let url = URL(fileURLWithPath: (script as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            appendLog(level: "warning", category: "App", message: "Startup script not found: \(url.path)")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [url.path]
        process.currentDirectoryURL = url.deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        env["CLASH_VERGE_PROXY"] = "http://\(effectiveProxyHost):\(clash.mixedPort)"
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            let signalled = finished.terminationReason == .uncaughtSignal
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.startupScriptProcess = nil
                if status != 0 || signalled {
                    self.appendLog(level: "warning", category: "App", message: "Startup script exited with status \(status): \(url.path)")
                } else {
                    self.appendLog(level: "info", category: "App", message: "Startup script finished: \(url.path)")
                }
            }
        }
        do {
            try process.run()
            startupScriptProcess = process
            appendLog(level: "info", category: "App", message: "Started startup script: \(url.path)")
        } catch {
            appendLog(level: "warning", category: "App", message: "Startup script failed: \(error.localizedDescription)")
        }
    }

    func resetRuntimeState() {
        runtimeGeneration &+= 1
        stopStreams()
        pollingTask?.cancel()
        pollingTask = nil
        updateActiveTUNDNSPort(nil)
        proxySnapshot = .empty
        proxyDelays = [:]
        testingGroups = []
        testingAllProxies = false
        updatingProviders = []
        rules = []
        ruleProviders = []
        updatingRuleProviders = []
        connections = .empty
        traffic = .zero
        memory = .zero
        trafficHistory = []
        lastTrafficTotals = nil
        lastTrafficDate = .distantPast
        lastMemoryDate = .distantPast
        lastMemoryPoll = .distantPast
    }

    func stopCore(disableSystemProxy: Bool = true) async {
        _ = await serializeLifecycle(allowDuringLoadFailure: true) { [weak self] in
            guard let self else { return false }
            await self.performStopCore(disableSystemProxy: disableSystemProxy)
            return true
        }
    }

    private func performStopCore(disableSystemProxy: Bool) async {
        let previousState = coreState
        let previousStartedAt = coreStartedAt
        let previousProxyPreference = verge.enableSystemProxy
        let previousAppliedProxy = lastRunningRuntime?.systemProxyEnabled
        var previousProxyStatus: SystemProxyStatus?
        var systemProxyTouched = false
        let wasActive: Bool
        switch coreState {
        case .running, .starting, .stopping: wasActive = true
        default: wasActive = false
        }
        if wasActive {
            coreState = .stopping
            coreStartedAt = nil
            appendLog(level: "info", category: "Core", message: "Stopping core")
        }
        if disableSystemProxy {
            let proxyStatus = await systemProxyService.status()
            previousProxyStatus = proxyStatus
            if verge.enableSystemProxy || (proxyStatus.enabled && proxyStatus.port == clash.mixedPort) {
                systemProxyTouched = true
                if hasConfigLoadFailure {
                    do {
                        try await systemProxyService.setEnabled(
                            false,
                            host: effectiveProxyHost,
                            port: clash.mixedPort,
                            bypass: systemProxyBypassList
                        )
                        await refreshSystemProxyStatus()
                    } catch {
                        coreState = previousState
                        coreStartedAt = previousStartedAt
                        if !isShuttingDown { showError(error, prefix: Localization.shared.t("settings.feedback.errors.clash.stopFailed")) }
                        return
                    }
                } else {
                    let ok = await applySystemProxy(enabled: false, silent: true)
                    if !ok {
                        let actual = await systemProxyService.status()
                        if actual.enabled && actual.port == clash.mixedPort {
                            coreState = previousState
                            coreStartedAt = previousStartedAt
                            let message = lastErrorMessage ?? Localization.shared.t("settings.feedback.errors.clash.stopFailed")
                            showToast(message, style: .error, duration: 4.5)
                            return
                        }
                    }
                }
            }
        }
        if !(await stopNetworkExtensionIfNeeded()) {
            if systemProxyTouched {
                await restoreSystemProxyAfterStopFailure(
                    previousStatus: previousProxyStatus,
                    previousPreference: previousProxyPreference
                )
                syncAppliedRuntimeSystemProxy(previousAppliedProxy ?? previousProxyPreference)
            }
            coreState = previousState
            coreStartedAt = previousStartedAt
            let message = networkExtensionFailureMessage ?? Localization.shared.t("settings.feedback.errors.clash.stopFailed")
            showError(AppError(message))
            return
        }
        stopStreams()
        pollingTask?.cancel()
        pollingTask = nil
        await coreManager.stop()
        coreState = .stopped
        coreStartedAt = nil
        lastRunningRuntime = nil
        resetRuntimeState()
    }

    /// Restores the OS proxy and persisted preference disabled by `performStopCore`
    /// when stopping the Network Extension fails afterwards.
    private func restoreSystemProxyAfterStopFailure(
        previousStatus: SystemProxyStatus?,
        previousPreference: Bool
    ) async {
        if let previousStatus, previousStatus.enabled {
            await restoreSystemProxy(
                previousStatus,
                fallbackHost: effectiveProxyHost,
                fallbackPort: clash.mixedPort,
                fallbackBypass: systemProxyBypassList
            )
        }
        if verge.enableSystemProxy != previousPreference {
            var restored = verge
            restored.enableSystemProxy = previousPreference
            if !vergeLoadFailed, !isShuttingDown, !isReloadingAfterRestore {
                do {
                    try store.saveVerge(restored)
                    verge = restored
                    _ = bumpConfigRevision()
                } catch {
                    appendLog(level: "warning", category: "SystemProxy", message: "Could not restore the system proxy preference: \(error.localizedDescription)")
                }
            } else {
                verge = restored
            }
        }
        if !isShuttingDown {
            await refreshSystemProxyStatus()
        }
    }

    @discardableResult
    func restartCore() async -> Bool {
        guard currentProfile != nil else {
            showToast(Localization.shared.t("native.core.noProfile"), style: .warning)
            return false
        }
        return await applyConfiguration()
    }

    /// Single gate for every core lifecycle mutation (including backup restore).
    /// Clearing `applyTask` happens inside the task before it completes so waiters never
    /// spin on a completed task whose owner has not yet resumed to clear it.
    func serializeLifecycle(
        allowDuringLoadFailure: Bool = false,
        allowDuringRestore: Bool = false,
        _ operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        if isShuttingDown { return false }
        if !allowDuringRestore && isReloadingAfterRestore { return false }
        if !allowDuringLoadFailure && hasConfigLoadFailure { return false }
        while let existing = applyTask {
            _ = await existing.value
            if isShuttingDown { return false }
            if !allowDuringRestore && isReloadingAfterRestore { return false }
            if !allowDuringLoadFailure && hasConfigLoadFailure { return false }
        }
        if isShuttingDown { return false }
        if !allowDuringRestore && isReloadingAfterRestore { return false }
        if !allowDuringLoadFailure && hasConfigLoadFailure { return false }
        let token = UUID()
        let task = Task<Bool, Never> { @MainActor [weak self] in
            let result = await operation()
            if let self, self.applyTaskToken == token {
                self.applyTask = nil
                self.applyTaskToken = nil
            }
            return result
        }
        applyTaskToken = token
        applyTask = task
        return await task.value
    }

    @discardableResult
    func applyConfiguration(showErrors: Bool = true) async -> Bool {
        guard !isShuttingDown, !isReloadingAfterRestore else { return false }
        guard !hasConfigLoadFailure else { return false }
        return await serializeLifecycle {
            await self.performApplyConfiguration(showErrors: showErrors)
        }
    }

    func performApplyConfiguration(showErrors: Bool) async -> Bool {
        isApplyingConfig = true
        defer { isApplyingConfig = false }
        guard !isShuttingDown, !Task.isCancelled else { return false }
        guard currentProfile != nil else {
            await performStopCore(disableSystemProxy: true)
            return false
        }
        let rendered: RenderedRuntimeConfig
        do {
            rendered = try await renderRuntimeConfig()
        } catch {
            guard !isShuttingDown, !Task.isCancelled else { return false }
            appendLog(level: "error", category: "Config", message: "Configuration error: \(error.localizedDescription)")
            if showErrors { showError(error) }
            return false
        }
        guard !isShuttingDown, !Task.isCancelled else { return false }

        let previousRuntime = lastRunningRuntime
        let tunWanted = verge.enableTunMode
        let proxyWanted = verge.enableSystemProxy
        lastStartFailedDueToNetworkExtension = false

        // Stop the previous TUN/system proxy/runtime before replacing the runtime config.
        let tunStopped = await stopNetworkExtensionIfNeeded()
        guard !isShuttingDown, !Task.isCancelled else { return false }
        if !tunStopped {
            if showErrors, let message = networkExtensionFailureMessage {
                showError(AppError(message))
            }
            return false
        }
        let proxyStatus = await systemProxyService.status()
        if verge.enableSystemProxy || (proxyStatus.enabled && proxyStatus.port == clash.mixedPort) {
            do {
                try await systemProxyService.setEnabled(
                    false,
                    host: effectiveProxyHost,
                    port: clash.mixedPort,
                    bypass: systemProxyBypassList
                )
            } catch {
                if isShuttingDown || Task.isCancelled { return false }
                appendLog(level: "error", category: "SystemProxy", message: "Could not disable system proxy before restarting core: \(error.localizedDescription)")
                if showErrors { showError(error, prefix: Localization.shared.t("settings.feedback.errors.clash.configUpdateFailed")) }
                return false
            }
        }
        guard !isShuttingDown, !Task.isCancelled else { return false }
        stopStreams()
        pollingTask?.cancel()
        pollingTask = nil
        coreState = .stopping
        coreStartedAt = nil
        await coreManager.stop()
        resetRuntimeState()
        coreState = .stopped
        guard !isShuttingDown, !Task.isCancelled else { return false }

        do {
            try store.writeRuntimeConfig(rendered.yaml)
        } catch {
            appendLog(level: "error", category: "Config", message: "Could not write runtime configuration: \(error.localizedDescription)")
            if showErrors { showError(error) }
            if let previousRuntime {
                _ = await restoreRuntimeAfterFailedApply(previousRuntime)
            } else {
                await cleanupFailedApply()
            }
            return false
        }
        guard !isShuttingDown, !Task.isCancelled else { return false }
        applyRuntimeEndpoint(from: rendered)

        let ok = await startCore(
            rendered: rendered,
            showErrors: showErrors,
            tunEnabled: tunWanted,
            systemProxyEnabled: proxyWanted
        )
        if isShuttingDown || Task.isCancelled {
            await stopCoreDuringShutdown()
            return false
        }
        if ok {
            lastRunningRuntime = AppliedRuntime(
                rendered: rendered,
                tunEnabled: tunWanted,
                systemProxyEnabled: verge.enableSystemProxy,
                controllerHost: effectiveControllerHost,
                controllerPort: effectiveControllerPort
            )
            return true
        }
        if let previousRuntime {
            _ = await restoreRuntimeAfterFailedApply(previousRuntime)
        } else {
            await cleanupFailedApply()
        }
        return false
    }

    private func applyRuntimeEndpoint(from rendered: RenderedRuntimeConfig) {
        let address = rendered.config["external-controller"]?.stringValue ?? ""
        if let parsed = ClashConfig.parseControllerAddress(address) {
            let host = (parsed.host.isEmpty || parsed.host == "0.0.0.0" || parsed.host == "::" || parsed.host == "[::]")
                ? ClashDefaults.controllerHost
                : parsed.host
            runtimeControllerHost = host
            runtimeControllerPort = parsed.port
        } else {
            runtimeControllerHost = verge.enableExternalController ? clash.controllerHost : ClashDefaults.controllerHost
            runtimeControllerPort = clash.controllerPort
        }
    }

    private func stopCoreDuringShutdown() async {
        stopStreams()
        pollingTask?.cancel()
        pollingTask = nil
        coreFailureHandled = true
        await coreManager.stop(timeout: 1.5)
        coreState = .stopped
        coreStartedAt = nil
        resetRuntimeState()
    }

    /// Restores the previously running runtime after a configuration update failed, so a
    /// bad edit does not leave the app stuck in `.failed` with traffic broken.
    private func restoreRuntimeAfterFailedApply(_ previous: AppliedRuntime) async -> Bool {
        guard !isShuttingDown, !Task.isCancelled else { return false }
        _ = await stopNetworkExtensionIfNeeded()
        let status = await systemProxyService.status()
        if status.enabled && status.port == clash.mixedPort {
            _ = try? await systemProxyService.setEnabled(
                false,
                host: effectiveProxyHost,
                port: clash.mixedPort,
                bypass: systemProxyBypassList
            )
        }
        stopStreams()
        pollingTask?.cancel()
        pollingTask = nil
        coreFailureHandled = true
        await coreManager.stop(timeout: 2)
        resetRuntimeState()
        coreState = .stopped
        coreStartedAt = nil
        guard !isShuttingDown, !Task.isCancelled else { return false }
        runtimeControllerHost = previous.controllerHost
        runtimeControllerPort = previous.controllerPort
        do {
            try store.writeRuntimeConfig(previous.rendered.yaml)
        } catch {
            appendLog(level: "error", category: "Config", message: "Could not restore previous runtime configuration: \(error.localizedDescription)")
            await cleanupFailedApply()
            return false
        }
        let restored = await startCore(
            rendered: previous.rendered,
            showErrors: false,
            tunEnabled: previous.tunEnabled,
            systemProxyEnabled: previous.systemProxyEnabled
        )
        if restored {
            lastRunningRuntime = previous
            appendLog(level: "warning", category: "Config", message: "Configuration update failed; restored previous runtime configuration")
        } else {
            await cleanupFailedApply()
        }
        return restored
    }

    /// Tears down any partial TUN/system proxy state after a failed cold start.
    func cleanupFailedApply() async {
        lastRunningRuntime = nil
        _ = await stopNetworkExtensionIfNeeded()
        let status = await systemProxyService.status()
        let pointsAtOurPort = status.enabled && status.port == clash.mixedPort
        if pointsAtOurPort || verge.enableSystemProxy {
            _ = try? await systemProxyService.setEnabled(
                false,
                host: effectiveProxyHost,
                port: clash.mixedPort,
                bypass: systemProxyBypassList
            )
            if !isShuttingDown, !isReloadingAfterRestore, !vergeLoadFailed, verge.enableSystemProxy {
                var updated = verge
                updated.enableSystemProxy = false
                do {
                    try store.saveVerge(updated)
                    verge = updated
                } catch {
                    appendLog(level: "warning", category: "Config", message: "Could not persist disabled system proxy: \(error.localizedDescription)")
                }
            }
        }
        if !isShuttingDown {
            await refreshSystemProxyStatus()
        }
    }

    func handleCoreManagerState(_ state: CoreRunState) {
        switch state {
        case .failed(let message):
            guard !coreFailureHandled, !isShuttingDown else { return }
            coreFailureHandled = true
            lastRunningRuntime = nil
            coreState = .failed(message)
            coreStartedAt = nil
            resetRuntimeState()
            let cleanupGeneration = runtimeGeneration
            appendLog(level: "error", category: "Core", message: "Core stopped unexpectedly: \(message)")
            Task { @MainActor [weak self] in
                guard let self, !self.isShuttingDown, self.runtimeGeneration == cleanupGeneration else { return }
                _ = await self.stopNetworkExtensionIfNeeded()
                guard !self.isShuttingDown, self.runtimeGeneration == cleanupGeneration else { return }
                let proxyStatus = await self.systemProxyService.status()
                guard !self.isShuttingDown, self.runtimeGeneration == cleanupGeneration else { return }
                if self.verge.enableSystemProxy || (proxyStatus.enabled && proxyStatus.port == self.clash.mixedPort) {
                    _ = await self.applySystemProxy(enabled: false, silent: true)
                }
            }
            showToast(Localization.shared.t("native.core.failed"), style: .error, duration: 4.5)
        case .stopped:
            if case .running = coreState {
                coreState = .stopped
                coreStartedAt = nil
                lastRunningRuntime = nil
                resetRuntimeState()
            }
        default:
            break
        }
    }

    func handleCoreLogBatch(_ messages: [CoreLogMessage]) {
        guard !messages.isEmpty else { return }
        let date = Date()
        let suppressed = date.timeIntervalSince(lastCoreWebSocketLog) < 4
        var records: [LogRecord] = []
        if !suppressed {
            records.reserveCapacity(messages.count)
        }
        for message in messages {
            coreLogger.log(level: message.level, category: "Core", message: message.payload)
            if suppressed { continue }
            records.append(LogRecord(
                date: date,
                level: message.level,
                category: "Core",
                message: message.payload,
                source: .core
            ))
        }
        appendCoreLogRecords(records)
    }

    func handleCoreStreamLog(_ message: CoreLogMessage) {
        coreLogger.log(level: message.level, category: "Core", message: message.payload)
        appendCoreLog(level: message.level, message: message.payload, fromWebSocket: true)
    }

    // MARK: Streams & polling

    private func startStreams() {
        stopStreams()
        guard isCoreRunning, !isShuttingDown else { return }
        let generation = runtimeGeneration
        let stream = MihomoStream(host: effectiveControllerHost, port: effectiveControllerPort, secret: clash.secret)
        activeStream = stream

        let trafficTask = Task.detached(priority: .utility) { [weak self] in
            for await text in stream.messages(for: .traffic) {
                if Task.isCancelled { break }
                guard let self, await self.runtimeIsCurrent(generation) else { break }
                guard let sample = MihomoStream.parseTraffic(text) else { continue }
                await self.handleTrafficFromStream(sample, generation: generation)
            }
        }
        let memoryTask = Task.detached(priority: .utility) { [weak self] in
            for await text in stream.messages(for: .memory) {
                if Task.isCancelled { break }
                guard let self, await self.runtimeIsCurrent(generation) else { break }
                guard let sample = MihomoStream.parseMemory(text) else { continue }
                await self.updateMemoryFromStream(sample, generation: generation)
            }
        }
        let level = clash.logLevel == "warning" ? "warning" : clash.logLevel
        let logsTask = Task.detached(priority: .utility) { [weak self] in
            for await text in stream.messages(for: .logs(level: level)) {
                if Task.isCancelled { break }
                guard let self, await self.runtimeIsCurrent(generation) else { break }
                guard let message = MihomoStream.parseLog(text) else { continue }
                await self.handleCoreStreamLogFromStream(message, generation: generation)
            }
        }
        streamTasks = [trafficTask, memoryTask, logsTask]
    }

    private nonisolated func runtimeIsCurrent(_ generation: UInt64) async -> Bool {
        await MainActor.run {
            runtimeGeneration == generation && isCoreRunning && !isShuttingDown
        }
    }

    private nonisolated func updateMemoryFromStream(_ sample: MemorySample, generation: UInt64) async {
        await MainActor.run {
            guard generation == runtimeGeneration, isCoreRunning, !isShuttingDown else { return }
            memory = sample
            lastMemoryDate = Date()
        }
    }

    private nonisolated func handleCoreStreamLogFromStream(_ message: CoreLogMessage, generation: UInt64) async {
        await MainActor.run {
            guard generation == runtimeGeneration, isCoreRunning, !isShuttingDown else { return }
            handleCoreStreamLog(message)
        }
    }

    private nonisolated func handleTrafficFromStream(_ sample: TrafficSample, generation: UInt64) async {
        await MainActor.run {
            guard generation == runtimeGeneration, isCoreRunning, !isShuttingDown else { return }
            handleTrafficSample(sample, source: "ws")
        }
    }

    @discardableResult
    func restartStreams() -> Bool {
        startStreams()
        return true
    }

    func stopStreams() {
        // Finish the streams before cancelling consumers: AsyncStream.next() does not
        // observe task cancellation on its own and would otherwise wait for a frame.
        activeStream?.invalidate()
        activeStream = nil
        streamTasks.forEach { $0.cancel() }
        streamTasks.removeAll()
    }

    func handleTrafficSample(_ sample: TrafficSample, source: String) {
        traffic = sample
        lastTrafficDate = Date()
        guard let last = trafficHistory.last else {
            trafficHistory.append(TrafficPoint(date: Date(), upload: sample.upload, download: sample.download))
            return
        }
        if Date().timeIntervalSince(last.date) >= 0.9 {
            trafficHistory.append(TrafficPoint(date: Date(), upload: sample.upload, download: sample.download))
            if trafficHistory.count > 150 { trafficHistory.removeFirst(trafficHistory.count - 150) }
        }
    }

    private func startPolling() {
        pollingTask?.cancel()
        guard !isShuttingDown else {
            pollingTask = nil
            return
        }
        let generation = runtimeGeneration
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.isShuttingDown, self.runtimeGeneration == generation else { break }
                guard self.isCoreRunning else {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                if self.shouldPollConnections() {
                    await self.refreshConnectionSnapshot()
                    guard !self.isShuttingDown, self.runtimeGeneration == generation else { break }
                    await self.pollFallbackMetrics()
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// Polls only while the window is visible, the app is active, and a page that
    /// actually shows connections or traffic totals is on screen.
    private func shouldPollConnections() -> Bool {
        guard !connectionsPaused else { return false }
        guard currentPage == .home || currentPage == .connections else { return false }
        let windowVisible = NSApp.windows.contains { window in
            window.isVisible && !window.isMiniaturized && !(window is NSPanel)
        }
        return windowVisible && NSApp.isActive
    }

    private func pollFallbackMetrics() async {
        let generation = runtimeGeneration
        let snapshot = connections
        let now = Date()
        if now.timeIntervalSince(lastTrafficDate) > 2.6 {
            if let previous = lastTrafficTotals {
                let elapsed = now.timeIntervalSince(previous.date)
                if elapsed > 0.2 {
                    let upDelta = max(0, snapshot.uploadTotal - previous.up)
                    let downDelta = max(0, snapshot.downloadTotal - previous.down)
                    let sample = TrafficSample(upload: Int(Double(upDelta) / elapsed), download: Int(Double(downDelta) / elapsed))
                    handleTrafficSample(sample, source: "poll")
                }
            }
            lastTrafficTotals = (snapshot.uploadTotal, snapshot.downloadTotal, now)
        } else {
            lastTrafficTotals = (snapshot.uploadTotal, snapshot.downloadTotal, now)
        }
        // Only fall back to `ps` when the memory WebSocket has been silent for a while,
        // and at most once every five seconds.
        if now.timeIntervalSince(lastMemoryDate) > 5,
           now.timeIntervalSince(lastMemoryPoll) > 5,
           let pid = coreManager.currentPID {
            lastMemoryPoll = now
            if let rss = await Self.processMemoryBytes(pid: pid),
               generation == runtimeGeneration, isCoreRunning, !isShuttingDown {
                memory = MemorySample(inUse: rss, osLimit: memory.osLimit)
            }
        }
    }

    private static func processMemoryBytes(pid: Int32) async -> UInt64? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/ps")
                process.arguments = ["-o", "rss=", "-p", String(pid)]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if let kb = UInt64(text) {
                        continuation.resume(returning: kb * 1024)
                    } else {
                        continuation.resume(returning: nil)
                    }
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    func refreshConnectionSnapshot() async {
        guard isCoreRunning else { return }
        let generation = runtimeGeneration
        let client = api
        do {
            let snapshot = try await client.connectionsSnapshot()
            guard !isShuttingDown, isCoreRunning, runtimeGeneration == generation else { return }
            if !connectionsPaused {
                connections = snapshot
            }
        } catch {
            // Keep the last snapshot while the core is busy or restarting.
        }
    }

    // MARK: Network Extension (TUN mode)

    func applyNetworkExtensionState(_ state: NetworkExtensionState, generation: UInt64? = nil) {
        if let generation {
            guard generation >= networkExtensionStateGeneration else { return }
            networkExtensionStateGeneration = generation
        }
        networkExtensionState = state
        switch state {
        case .active:
            networkExtensionConnectionActive = true
        case .inactive:
            networkExtensionConnectionActive = false
            updateActiveTUNDNSPort(nil)
        case .failed:
            if !networkExtensionConnectionActive {
                updateActiveTUNDNSPort(nil)
            }
        default:
            break
        }
    }

    private func makeTransparentProxyConfiguration(rendered: RenderedRuntimeConfig) -> TransparentProxyConfiguration? {
        let expectedDNSPort = TunnelConstants.dnsPort(isDevelopment: paths.isDevelopment)
        // Derived solely from the final rendered config (ConfigRenderer is the single
        // authority for TUN DNS enable/listen).
        let dnsPort = rendered.managedTUNDNSPort(expectedPort: expectedDNSPort)
        let authEntries = rendered.config["authentication"]?.arrayValue?.compactMap(\.stringValue)
        let credentials = TransparentProxyConfiguration.credentials(fromAuthentication: authEntries)
        let renderedPort = rendered.config["mixed-port"]?.intValue ?? clash.mixedPort
        let renderedLogLevel = rendered.config["log-level"]?.stringValue ?? clash.logLevel
        return TransparentProxyConfiguration(
            proxyHost: "127.0.0.1",
            proxyPort: renderedPort,
            proxyUsername: credentials?.username,
            proxyPassword: credentials?.password,
            dnsPort: dnsPort,
            mihomoPID: coreManager.currentPID,
            bypassRules: systemProxyBypassList,
            logLevel: renderedLogLevel
        )
    }

    private func startNetworkExtension(rendered: RenderedRuntimeConfig) async throws {
        guard let configuration = makeTransparentProxyConfiguration(rendered: rendered) else {
            let error = NetworkExtensionError.invalidConfiguration
            applyNetworkExtensionState(.failed(error.localizedDescription), generation: networkExtensionController.currentGeneration)
            throw error
        }
        applyNetworkExtensionState(.activating)
        appendLog(
            level: "info",
            category: "Network Extension",
            message: "Starting transparent proxy on 127.0.0.1:\(configuration.proxyPort)"
                + (configuration.dnsPort.map { ", DNS port \($0)" } ?? "")
        )
        do {
            try await networkExtensionController.start(configuration: configuration)
            guard !isShuttingDown, !Task.isCancelled else {
                let finalState = await networkExtensionController.stop()
                applyNetworkExtensionState(finalState, generation: networkExtensionController.currentGeneration)
                throw NetworkExtensionError.activationFailed("Operation cancelled")
            }
            applyNetworkExtensionState(.active, generation: networkExtensionController.currentGeneration)
            updateActiveTUNDNSPort(configuration.dnsPort)
            appendLog(level: "info", category: "Network Extension", message: "Transparent proxy active")
        } catch {
            if !networkExtensionConnectionActive {
                updateActiveTUNDNSPort(nil)
            }
            if isShuttingDown || Task.isCancelled { throw error }
            if let networkError = error as? NetworkExtensionError {
                let state = NetworkExtensionController.state(for: networkError)
                if networkExtensionState != state {
                    applyNetworkExtensionState(state, generation: networkExtensionController.currentGeneration)
                }
            } else {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                if networkExtensionState != .failed(message) {
                    applyNetworkExtensionState(.failed(message), generation: networkExtensionController.currentGeneration)
                }
            }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            appendLog(level: "error", category: "Network Extension", message: message)
            throw error
        }
    }

    /// Stops the transparent proxy and returns whether it is confirmed inactive (or had
    /// nothing to stop / is intentionally waiting for approval). Does not overwrite a
    /// `.needsApproval` state when no connection was ever active.
    @discardableResult
    func stopNetworkExtensionIfNeeded(force: Bool = false) async -> Bool {
        if !force {
            if networkExtensionState == .needsApproval && !networkExtensionConnectionActive {
                updateActiveTUNDNSPort(nil)
                return true
            }
            let shouldStop = networkExtensionConnectionActive
                || networkExtensionState.isActive
                || networkExtensionState == .activating
                || networkExtensionStopRetryNeeded
            if !shouldStop {
                if !networkExtensionConnectionActive && !networkExtensionState.isActive {
                    updateActiveTUNDNSPort(nil)
                }
                return true
            }
        }
        let finalState = await networkExtensionController.stop()
        applyNetworkExtensionState(finalState, generation: networkExtensionController.currentGeneration)
        if finalState == .inactive {
            networkExtensionStopRetryNeeded = false
            updateActiveTUNDNSPort(nil)
            appendLog(level: "info", category: "Network Extension", message: "Transparent proxy stopped")
            return true
        }
        networkExtensionStopRetryNeeded = true
        var message = "Failed to stop transparent proxy"
        if case .failed(let detail) = finalState {
            message = detail
        } else if finalState == .needsApproval, let detail = NetworkExtensionError.needsApproval.errorDescription {
            message = detail
        }
        appendLog(level: "error", category: "Network Extension", message: message)
        lastErrorMessage = message
        return false
    }

    var networkExtensionFailureMessage: String? {
        switch networkExtensionState {
        case .failed(let message):
            return message
        case .needsApproval:
            return NetworkExtensionError.needsApproval.errorDescription
        default:
            return nil
        }
    }

    func refreshNetworkExtensionStatus() async {
        guard !isApplyingConfig, !isShuttingDown, !isReloadingAfterRestore else { return }
        let snapshot = await networkExtensionController.refreshStateWithGeneration()
        guard !isApplyingConfig, !isShuttingDown, !isReloadingAfterRestore else { return }
        guard networkExtensionController.currentGeneration == snapshot.generation else { return }
        applyNetworkExtensionState(snapshot.state, generation: snapshot.generation)
        if snapshot.state.isActive, let runtime = lastRunningRuntime, runtime.tunEnabled {
            let expectedPort = TunnelConstants.dnsPort(isDevelopment: paths.isDevelopment)
            updateActiveTUNDNSPort(runtime.rendered.managedTUNDNSPort(expectedPort: expectedPort))
        }
    }

    /// Re-applies the current runtime configuration to the Network Extension, for
    /// example after bypass rules are edited while TUN is active.
    @discardableResult
    func reconfigureNetworkExtensionIfActive(showErrors: Bool = true) async -> Bool {
        guard networkExtensionState.isActive || networkExtensionConnectionActive else { return true }
        guard !isShuttingDown, !isReloadingAfterRestore else { return false }
        guard let runtime = lastRunningRuntime else { return true }
        guard let configuration = makeTransparentProxyConfiguration(rendered: runtime.rendered) else {
            if showErrors { showError(NetworkExtensionError.invalidConfiguration) }
            return false
        }
        do {
            try await networkExtensionController.start(configuration: configuration)
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            applyNetworkExtensionState(.active, generation: networkExtensionController.currentGeneration)
            updateActiveTUNDNSPort(configuration.dnsPort)
            appendLog(level: "info", category: "Network Extension", message: "Transparent proxy reconfigured")
            return true
        } catch {
            if !networkExtensionConnectionActive {
                updateActiveTUNDNSPort(nil)
            }
            if showErrors, !isShuttingDown, !isReloadingAfterRestore {
                showError(error, prefix: Localization.shared.t("native.settings.system.tunSettings"))
            }
            return false
        }
    }

    // MARK: System proxy

    /// If macOS still points at our mixed port while no core is running, restore direct mode.
    func disableStaleSystemProxyIfNeeded() async {
        if isShuttingDown || isReloadingAfterRestore { return }
        let status = await systemProxyService.status()
        guard !isShuttingDown, !isReloadingAfterRestore else { return }
        guard status.enabled, status.port == clash.mixedPort else { return }
        _ = try? await systemProxyService.setEnabled(false, host: effectiveProxyHost, port: clash.mixedPort, bypass: systemProxyBypassList)
        guard !isShuttingDown, !isReloadingAfterRestore else { return }
        if verge.enableSystemProxy, !vergeLoadFailed {
            var updated = verge
            updated.enableSystemProxy = false
            do {
                try store.saveVerge(updated)
                verge = updated
            } catch {
                appendLog(level: "warning", category: "SystemProxy", message: "Could not persist disabled system proxy: \(error.localizedDescription)")
            }
        }
        syncAppliedRuntimeSystemProxy(false)
        await refreshSystemProxyStatus()
    }

    /// Keeps the last-applied runtime snapshot aligned with the OS system proxy state.
    private func syncAppliedRuntimeSystemProxy(_ enabled: Bool) {
        guard var runtime = lastRunningRuntime else { return }
        if runtime.systemProxyEnabled != enabled {
            runtime.systemProxyEnabled = enabled
            lastRunningRuntime = runtime
        }
    }

    func refreshSystemProxyStatus() async {
        let status = await systemProxyService.status()
        guard !isShuttingDown else { return }
        systemProxyStatus = status
        if let service = status.networkService {
            guard !isShuttingDown else { return }
            primaryNetworkService = service
        } else {
            let service = await systemProxyService.primaryNetworkService()
            guard !isShuttingDown else { return }
            primaryNetworkService = service
        }
    }

    func setSystemProxy(_ enabled: Bool) async {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore || isApplyingConfig || isCoreBusy { return }
        if enabled && !isCoreRunning {
            showToast(Localization.shared.t("settings.feedback.errors.sysproxy.coreNotReady"), style: .warning, duration: 4)
            return
        }
        if enabled && (tunActivationInProgress || verge.enableTunMode || networkExtensionState.isActive || networkExtensionConnectionActive) {
            showToast(Localization.shared.t("settings.sections.proxyControl.tooltips.tunUnavailable"), style: .warning, duration: 4.5)
            return
        }
        let previous = verge.enableSystemProxy
        let ok = await applySystemProxy(enabled: enabled, silent: false)
        if ok, verge.enableSystemProxy != previous {
            _ = bumpConfigRevision()
        }
    }

    /// Applies the requested system proxy state through a single coalescing queue. Concurrent
    /// requests merge to the latest target value while every waiter is resumed with the result.
    @discardableResult
    func applySystemProxy(enabled: Bool, silent: Bool) async -> Bool {
        if isShuttingDown || hasConfigLoadFailure { return false }
        if isReloadingAfterRestore && !isApplyingRestoredConfiguration { return false }
        if enabled && (tunActivationInProgress || verge.enableTunMode || networkExtensionState.isActive || networkExtensionConnectionActive) {
            let message = Localization.shared.t("settings.sections.proxyControl.tooltips.tunUnavailable")
            appendLog(level: "warning", category: "SystemProxy", message: message)
            lastErrorMessage = message
            if !silent { showToast(message, style: .warning, duration: 4.5) }
            return false
        }
        pendingSystemProxyRequest = (enabled, silent)
        if systemProxyTask == nil {
            isApplyingSystemProxy = true
            let task = Task { @MainActor [weak self] in
                guard let self else { return false }
                return await self.drainSystemProxyRequests()
            }
            systemProxyTask = task
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            self.systemProxyWaiters.append(continuation)
        }
    }

    private func drainSystemProxyRequests() async -> Bool {
        var lastResult = false
        while let request = pendingSystemProxyRequest {
            pendingSystemProxyRequest = nil
            if isShuttingDown || (isReloadingAfterRestore && !isApplyingRestoredConfiguration) {
                lastResult = false
                continue
            }
            lastResult = await performApplySystemProxy(enabled: request.enabled, silent: request.silent)
        }
        let waiters = systemProxyWaiters
        systemProxyWaiters.removeAll()
        systemProxyTask = nil
        isApplyingSystemProxy = false
        for waiter in waiters {
            waiter.resume(returning: lastResult)
        }
        return lastResult
    }

    private func restoreSystemProxy(_ status: SystemProxyStatus, fallbackHost: String, fallbackPort: Int, fallbackBypass: [String]) async {
        let host = status.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallbackHost : status.host
        let port = (1...65535).contains(status.port) ? status.port : fallbackPort
        let bypass = status.bypass.isEmpty ? fallbackBypass : status.bypass
        _ = try? await systemProxyService.setEnabled(status.enabled, host: host, port: port, bypass: bypass)
    }

    private func performApplySystemProxy(enabled: Bool, silent: Bool) async -> Bool {
        if isShuttingDown || hasConfigLoadFailure { return false }
        if isReloadingAfterRestore && !isApplyingRestoredConfiguration { return false }
        let host = effectiveProxyHost
        let port = clash.mixedPort
        let bypass = systemProxyBypassList
        if enabled && (tunActivationInProgress || verge.enableTunMode || networkExtensionState.isActive || networkExtensionConnectionActive) {
            let message = Localization.shared.t("settings.sections.proxyControl.tooltips.tunUnavailable")
            appendLog(level: "warning", category: "SystemProxy", message: message)
            lastErrorMessage = message
            if !silent { showToast(message, style: .warning, duration: 4.5) }
            return false
        }
        let previousStatus = await systemProxyService.status()
        if isShuttingDown || (isReloadingAfterRestore && !isApplyingRestoredConfiguration) { return false }
        if enabled || previousStatus.enabled {
            do {
                try await systemProxyService.setEnabled(enabled, host: host, port: port, bypass: bypass)
            } catch {
                await restoreSystemProxy(previousStatus, fallbackHost: host, fallbackPort: port, fallbackBypass: bypass)
                let recovered = await handleSystemProxyFailure(
                    error,
                    previousStatus: previousStatus,
                    requestedEnabled: enabled,
                    silent: silent
                )
                if recovered, !enabled {
                    syncAppliedRuntimeSystemProxy(false)
                }
                return recovered
            }
        }
        guard !isShuttingDown, !(isReloadingAfterRestore && !isApplyingRestoredConfiguration) else { return false }
        if verge.enableSystemProxy != enabled {
            let previousVerge = verge
            var updated = verge
            updated.enableSystemProxy = enabled
            do {
                try store.saveVerge(updated)
                verge = updated
            } catch {
                verge = previousVerge
                await restoreSystemProxy(previousStatus, fallbackHost: host, fallbackPort: port, fallbackBypass: bypass)
                await refreshSystemProxyStatus()
                appendLog(level: "error", category: "SystemProxy", message: error.localizedDescription)
                if !silent { showError(error) }
                return false
            }
        }
        syncAppliedRuntimeSystemProxy(enabled)
        await refreshSystemProxyStatus()
        if !silent, !isShuttingDown {
            let key = enabled
                ? "home.components.proxyTun.status.systemProxyEnabled"
                : "home.components.proxyTun.status.systemProxyDisabled"
            showToast(Localization.shared.t(key), style: enabled ? .success : .info)
        }
        return true
    }

    private func handleSystemProxyFailure(
        _ error: Error,
        previousStatus: SystemProxyStatus,
        requestedEnabled: Bool,
        silent: Bool
    ) async -> Bool {
        let actual = await systemProxyService.status()
        guard !isShuttingDown, !(isReloadingAfterRestore && !isApplyingRestoredConfiguration) else { return false }
        let previousVerge = verge
        var updated = verge
        updated.enableSystemProxy = actual.enabled
        if !vergeLoadFailed, updated != previousVerge {
            if (try? store.saveVerge(updated)) != nil {
                verge = updated
            } else {
                verge = previousVerge
            }
        }
        systemProxyStatus = actual
        if let service = actual.networkService {
            primaryNetworkService = service
        } else {
            let service = await systemProxyService.primaryNetworkService()
            if !isShuttingDown { primaryNetworkService = service }
        }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        appendLog(level: "error", category: "SystemProxy", message: message)
        lastErrorMessage = message
        if !silent, !isShuttingDown {
            showError(error)
        }
        if requestedEnabled {
            return false
        }
        return !actual.enabled
    }

    // MARK: TUN

    func setTunMode(_ enabled: Bool) async {
        if rejectIfConfigLoadFailed() { return }
        guard !isCoreBusy, !isApplyingConfig, !isShuttingDown, !isReloadingAfterRestore else { return }
        let previousVerge = verge
        tunRequestSequence &+= 1
        let sequence = tunRequestSequence
        tunActivationInProgress = enabled
        defer {
            if sequence == tunRequestSequence { tunActivationInProgress = false }
        }
        if enabled {
            // TUN and the HTTP system proxy are mutually exclusive. Always serialize
            // through the unified system-proxy gate (even if the cached preference/status
            // looks off) so a pending enable request cannot win the race after TUN starts.
            let disabled = await applySystemProxy(enabled: false, silent: true)
            guard sequence == tunRequestSequence, !isReloadingAfterRestore, !isShuttingDown else { return }
            let after = await systemProxyService.status()
            guard sequence == tunRequestSequence, !isReloadingAfterRestore, !isShuttingDown else { return }
            if !disabled || after.enabled {
                let message = lastErrorMessage ?? Localization.shared.t("settings.sections.proxyControl.tooltips.tunUnavailable")
                showToast(message, style: .error, duration: 4.5)
                return
            }
        }
        guard sequence == tunRequestSequence, !isReloadingAfterRestore, !isShuttingDown else { return }
        var updatedVerge = verge
        updatedVerge.enableTunMode = enabled
        if enabled {
            updatedVerge.enableSystemProxy = false
        }
        // TUN is implemented by the Network Extension; persist only verge.yaml so
        // config.yaml stays untouched when the TUN preference changes.
        do {
            try store.saveVerge(updatedVerge)
        } catch {
            if sequence == tunRequestSequence { tunActivationInProgress = false }
            showError(error)
            if enabled, sequence == tunRequestSequence, previousVerge.enableSystemProxy, isCoreRunning, !isShuttingDown {
                _ = await applySystemProxy(enabled: true, silent: true)
            }
            return
        }
        guard sequence == tunRequestSequence else { return }
        verge = updatedVerge
        if sequence == tunRequestSequence { tunActivationInProgress = false }
        _ = bumpConfigRevision()
        appendLog(level: "info", category: "Core", message: "TUN mode \(enabled ? "enabled" : "disabled")")
        if !enabled, !isCoreRunning {
            // Disabling TUN while the core is stopped must not start the core just to
            // apply the preference; stop any residual tunnel and keep the core stopped.
            let stopped = await stopNetworkExtensionIfNeeded(force: true)
            guard sequence == tunRequestSequence else { return }
            if !stopped {
                _ = await rollbackTunPreferences(previous: previousVerge, attemptedEnable: enabled)
                if !isShuttingDown {
                    let message = networkExtensionFailureMessage ?? Localization.shared.t("settings.feedback.errors.clash.stopFailed")
                    showError(AppError(message))
                }
            }
            return
        }
        let ok = await applyConfiguration()
        guard sequence == tunRequestSequence else { return }
        if isReloadingAfterRestore || isShuttingDown { return }
        if !ok {
            var failureMessage = Localization.shared.t("settings.feedback.errors.clash.configUpdateFailed")
            switch networkExtensionState {
            case .failed(let message):
                failureMessage = message
            case .needsApproval:
                failureMessage = NetworkExtensionError.needsApproval.errorDescription ?? failureMessage
            default:
                break
            }
            let rolledBack = await rollbackTunPreferences(previous: previousVerge, attemptedEnable: enabled)
            if rolledBack {
                if !previousVerge.enableTunMode, !isCoreRunning {
                    _ = await stopNetworkExtensionIfNeeded(force: true)
                } else {
                    let restored = await applyConfiguration(showErrors: false)
                    if !restored, !isShuttingDown {
                        _ = await stopNetworkExtensionIfNeeded()
                        await cleanupFailedApply()
                    }
                }
            }
            if !isShuttingDown {
                showToast(failureMessage, style: .error, duration: 6)
            }
        }
    }

    /// Field-level rollback for TUN preference changes: only restores fields this
    /// operation actually changed (TUN switch and, when enabling, the mutually
    /// exclusive system-proxy preference), preserving unrelated settings updated
    /// while a slow Network Extension apply was in flight.
    @discardableResult
    private func rollbackTunPreferences(previous: VergeConfig, attemptedEnable: Bool) async -> Bool {
        var rollback = verge
        var changed = false
        if rollback.enableTunMode == attemptedEnable, previous.enableTunMode != attemptedEnable {
            rollback.enableTunMode = previous.enableTunMode
            changed = true
        }
        if attemptedEnable, rollback.enableSystemProxy == false, previous.enableSystemProxy != false {
            rollback.enableSystemProxy = previous.enableSystemProxy
            changed = true
        }
        guard changed else { return false }
        do {
            try store.saveVerge(rollback)
            verge = rollback
            _ = bumpConfigRevision()
            return true
        } catch {
            appendLog(level: "error", category: "Config", message: "Could not restore previous TUN settings: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: Mode

    func switchMode(_ mode: ClashMode) async {
        if rejectIfConfigLoadFailed() { return }
        guard mode != proxyMode || clash.mode != mode else { return }
        let previousMode = proxyMode
        let generation = runtimeGeneration
        let client = api
        do {
            try await client.updateConfig(["mode": mode.rawValue])
            guard !isReloadingAfterRestore, !isShuttingDown, runtimeGeneration == generation, isCoreRunning else { return }
            clash.mode = mode
            proxyMode = mode
            do {
                try store.saveClash(clash)
                _ = bumpConfigRevision()
            } catch {
                appendLog(level: "warning", category: "Config", message: "Could not persist proxy mode: \(error.localizedDescription)")
            }
            if verge.autoCloseConnection { await closeAllConnections(showToast: false) }
            guard !isReloadingAfterRestore, !isShuttingDown, runtimeGeneration == generation else { return }
            await refreshProxies(silent: true)
            if !isShuttingDown {
                showToast(Localization.shared.t(mode.titleKey), style: .success, duration: 1.6)
            }
        } catch {
            guard !isReloadingAfterRestore, !isShuttingDown, runtimeGeneration == generation else { return }
            proxyMode = previousMode
            showError(error, prefix: Localization.shared.t("settings.feedback.errors.clash.modeUpdateFailed"))
        }
    }

    // MARK: Core binary selection

    func chooseCoreBinary() async {
        if rejectIfConfigLoadFailed() { return }
        let panel = NSOpenPanel()
        panel.title = Localization.shared.t("native.core.chooseBinary")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let source = panel.url else { return }
        let coreDirectory = paths.coreDirectory
        let destination = coreDirectory.appendingPathComponent("mihomo")
        do {
            // Stage first, set permissions, then atomically replace so a failed copy never
            // destroys a working core binary (including selecting the current file).
            try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                try fm.createDirectory(at: coreDirectory, withIntermediateDirectories: true)
                let staged = coreDirectory.appendingPathComponent(".mihomo-staged-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: staged) }
                try fm.copyItem(at: source, to: staged)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
                // Validate the staged copy before replacing a working core binary.
                try CoreManager.validateExecutable(at: staged)
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(destination, withItemAt: staged)
                } else {
                    try fm.moveItem(at: staged, to: destination)
                }
            }.value
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            corePath = destination.path
            appendLog(level: "info", category: "Core", message: "Selected core binary: \(destination.path)")
            if currentProfile != nil {
                let ok = await applyConfiguration()
                guard !isShuttingDown else { return }
                if ok {
                    showToast(Localization.shared.t("shared.feedback.notifications.common.saveSuccess"), style: .success)
                }
            } else {
                showToast(Localization.shared.t("shared.feedback.notifications.common.saveSuccess"), style: .success)
            }
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    func copyEnvironmentExport() {
        let host = effectiveProxyHost
        let port = clash.mixedPort
        let http = "http://\(host):\(port)"
        let socks = "socks5h://\(host):\(port)"
        let text: String
        switch verge.envType {
        case "fish":
            text = "set -gx http_proxy \(http)\nset -gx https_proxy \(http)\nset -gx all_proxy \(socks)\nset -gx HTTP_PROXY \(http)\nset -gx HTTPS_PROXY \(http)\nset -gx ALL_PROXY \(socks)"
        case "nushell":
            text = "$env.http_proxy = \"\(http)\"\n$env.https_proxy = \"\(http)\"\n$env.all_proxy = \"\(socks)\"\n$env.HTTP_PROXY = \"\(http)\"\n$env.HTTPS_PROXY = \"\(http)\"\n$env.ALL_PROXY = \"\(socks)\""
        default:
            text = "export http_proxy=\(http)\nexport https_proxy=\(http)\nexport all_proxy=\(socks)\nexport HTTP_PROXY=\(http)\nexport HTTPS_PROXY=\(http)\nexport ALL_PROXY=\(socks)"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showToast(Localization.shared.t("shared.feedback.notifications.common.copySuccess"), style: .success, duration: 1.6)
    }

    func copyToClipboard(_ text: String, toast: String? = nil) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        if let toast { showToast(toast, style: .success, duration: 1.6) }
    }

    func openDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    // MARK: Shutdown

    private func withBoundedWait<T: Sendable>(
        _ seconds: TimeInterval,
        fallback: T,
        operation: @escaping @MainActor () async -> T
    ) async -> T {
        let box = BoundedWaitBox<T>()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            box.attach(continuation)
            let work = Task { @MainActor in
                let value = await operation()
                box.finish(value)
            }
            let timeout = Task {
                let nanoseconds = UInt64(max(0.01, seconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                box.finish(fallback)
            }
            box.setTasks(work: work, timeout: timeout)
        }
    }

    func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        isShuttingDown = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performShutdown()
        }
        shutdownTask = task
        await task.value
    }

    private func awaitTaskValue<T: Sendable>(
        _ task: Task<T, Never>,
        timeout: TimeInterval,
        fallback: T
    ) async -> T {
        guard timeout > 0.01 else { return fallback }
        return await withBoundedWait(timeout, fallback: fallback) {
            await task.value
        }
    }

    private func performShutdown() async {
        // ClashVergeApp enforces a 4s hard termination cap; keep the whole shutdown
        // under a shared 3.2s deadline so NE/core stops are never skipped.
        let deadline = Date().addingTimeInterval(3.2)
        func remainingBudget(_ reserve: TimeInterval = 0.15) -> TimeInterval {
            max(0, deadline.timeIntervalSinceNow - reserve)
        }

        schedulerTask?.cancel()
        schedulerTask = nil
        updateCheckTask?.cancel()
        updateCheckTask = nil
        stopStreams()
        pollingTask?.cancel()
        pollingTask = nil
        pendingVerge = nil
        pendingVergeRestart = false
        pendingVergeToast = nil
        wakeImportWaiters()
        // Barrier + write lock: stop suspended profile updates/imports from writing after
        // shutdown, and let already-running actor operations finish first. Bound the wait
        // so a slow script/update cannot consume the whole shutdown budget.
        func enterRestoreModeBounded(_ cap: TimeInterval) async {
            let limit = max(0.05, min(cap, remainingBudget(0.5)))
            let barrierTask = Task { await profileService.enterRestoreMode() }
            _ = await withBoundedWait(limit, fallback: ()) {
                await barrierTask.value
            }
        }
        await enterRestoreModeBounded(0.8)

        let inFlightApply = applyTask
        let inFlightBootstrap = bootstrapTask
        inFlightApply?.cancel()
        inFlightBootstrap?.cancel()
        bootstrapTask = nil
        pendingSystemProxyRequest = nil

        // Start the quiet system-proxy cleanup immediately so it runs concurrently
        // with the Network Extension stop. SystemProxyService shares its serial gate
        // across instances, so this queues behind any in-flight elevated operation
        // instead of racing it.
        let proxyCleanupTask = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return true }
            let status = await self.systemProxyService.status()
            let pointsAtOurPort = status.enabled && status.port == self.clash.mixedPort
            guard self.verge.enableSystemProxy || pointsAtOurPort else { return true }
            let host = self.effectiveProxyHost
            let port = self.clash.mixedPort
            let bypass = self.systemProxyBypassList
            let quietService = SystemProxyService(runner: NonElevatingSystemProxyRunner())
            do {
                try await quietService.setEnabled(false, host: host, port: port, bypass: bypass)
                return true
            } catch {
                return false
            }
        }

        // Stop the Network Extension early, bounded so shutdown cannot hang on IPC.
        let neNeedsStop = networkExtensionConnectionActive || networkExtensionState != .inactive
        if neNeedsStop {
            let controller = networkExtensionController
            let stopTask = Task.detached(priority: .userInitiated) {
                await controller.stop()
            }
            let budget = min(1.7, remainingBudget())
            var finalState: NetworkExtensionState?
            if budget > 0.01 {
                finalState = await withBoundedWait(budget, fallback: Optional<NetworkExtensionState>.none) {
                    await stopTask.value
                }
            }
            if let finalState {
                applyNetworkExtensionState(finalState, generation: networkExtensionController.currentGeneration)
            } else {
                appendLog(level: "warning", category: "Network Extension", message: "Timed out stopping transparent proxy during shutdown")
            }
        }

        // Stop the core after the extension so its loopback endpoints remain valid
        // while the extension disconnects.
        let coreTimeout = min(0.85, max(0.2, remainingBudget() - 0.1))
        let manager = coreManager
        let coreStopTask = Task.detached(priority: .userInitiated) {
            await manager.stop(timeout: coreTimeout)
            return true
        }
        let coreWait = min(coreTimeout + 0.3, max(0.05, remainingBudget()))
        _ = await awaitTaskValue(coreStopTask, timeout: coreWait, fallback: false)
        if manager.currentPID != nil {
            // Never block the main actor on a stubborn child; finish killing in the
            // background while the termination reply proceeds.
            Task.detached(priority: .utility) {
                manager.forceStopSynchronously()
            }
        }

        if let inFlightApply {
            let budget = min(0.45, remainingBudget(0.05))
            _ = await awaitTaskValue(inFlightApply, timeout: budget, fallback: false)
        }
        // A restore that just unwound may have exited restore mode; re-arm the write lock.
        await enterRestoreModeBounded(0.5)
        if let inFlightBootstrap {
            let budget = min(0.2, remainingBudget(0.05))
            _ = await awaitTaskValue(inFlightBootstrap, timeout: budget, fallback: ())
        }

        let proxyBudget = min(remainingBudget(0.05), 1.5)
        let proxyCleanupFinished = await awaitTaskValue(proxyCleanupTask, timeout: proxyBudget, fallback: false)
        if !proxyCleanupFinished {
            appendLog(level: "warning", category: "SystemProxy", message: "Could not finish disabling system proxy during shutdown")
        }

        coreState = .stopped
        coreStartedAt = nil
        lastRunningRuntime = nil
        resetRuntimeState()

        if isReloadingAfterRestore {
            appendLog(level: "warning", category: "Config", message: "Backup restore did not finish before shutdown; configuration was not saved")
        } else {
            if !vergeLoadFailed {
                do { try store.saveVerge(verge) } catch { appendLog(level: "warning", category: "Config", message: "Could not save verge.yaml on shutdown: \(error.localizedDescription)") }
            } else {
                appendLog(level: "warning", category: "App", message: "verge.yaml failed to load; original file preserved")
            }
            if !clashLoadFailed {
                do { try store.saveClash(clash) } catch { appendLog(level: "warning", category: "Config", message: "Could not save config.yaml on shutdown: \(error.localizedDescription)") }
            } else {
                appendLog(level: "warning", category: "App", message: "config.yaml failed to load; original file preserved")
            }
        }
        appendLog(level: "info", category: "App", message: "Clash Verge stopped")
    }
}

// MARK: - Bounded wait helper

/// One-shot race between a MainActor task and a timeout. Unlike a task group, this
/// returns on timeout without waiting for a stuck operation to finish.
private final class BoundedWaitBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var workTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var finished = false

    func attach(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func setTasks(work: Task<Void, Never>, timeout: Task<Void, Never>) {
        lock.lock()
        if finished {
            lock.unlock()
            work.cancel()
            timeout.cancel()
            return
        }
        workTask = work
        timeoutTask = timeout
        lock.unlock()
    }

    func finish(_ value: T) {
        lock.lock()
        guard !finished, let continuation else {
            lock.unlock()
            return
        }
        finished = true
        self.continuation = nil
        let work = workTask
        let timeout = timeoutTask
        workTask = nil
        timeoutTask = nil
        lock.unlock()
        work?.cancel()
        timeout?.cancel()
        continuation.resume(returning: value)
    }
}

// MARK: - Shutdown helper

/// Runs `networksetup` without ever escalating through an administrator prompt, used while
/// shutting down so quitting the app cannot block on a password dialog.
private struct NonElevatingSystemProxyRunner: CommandRunning {
    private let base = ProcessCommandRunner()

    func run(executable: String, arguments: [String], administrator: Bool) async throws -> CommandResult {
        try await base.run(executable: executable, arguments: arguments, administrator: false)
    }
}

// MARK: - Off-main rendering job

private struct RuntimeRenderJob: Sendable {
    let baseText: String
    let profileName: String
    let profileUID: String
    let globalMergeText: String
    let globalScript: String
    let profileMergeText: String
    let profileScript: String
    let rulesText: String
    let proxiesText: String
    let groupsText: String
    let clash: ClashConfig
    let verge: VergeConfig
    let dnsText: String?
    let dnsOverrideEnabled: Bool
    let networkExtensionDNSPort: Int
    let internalControllerPort: Int

    static func parseMapping(_ text: String) throws -> YAMLValue? {
        let meaningful = text.split(separator: "\n").contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("#")
        }
        guard meaningful else { return nil }
        let parsed = try YAMLValue.parse(text)
        guard parsed.objectValue != nil else { throw AppError("Expected a YAML mapping") }
        return parsed
    }

    static func render(_ job: RuntimeRenderJob) throws -> RenderedRuntimeConfig {
        guard let baseConfig = try? YAMLValue.parse(job.baseText), baseConfig.objectValue != nil else {
            throw AppError("Active profile is not a valid YAML mapping")
        }
        var dnsConfig: YAMLValue?
        if job.dnsOverrideEnabled, let dnsText = job.dnsText {
            dnsConfig = try? YAMLValue.parse(dnsText)
        }

        // The native app always talks to mihomo over a loopback HTTP controller. When the
        // external controller is disabled, bind an ephemeral loopback port instead of the
        // fixed 9097 address; the app's API client follows that port.
        var runtimeClash = job.clash
        if !job.verge.enableExternalController {
            runtimeClash.mapping["external-controller"] = .string("127.0.0.1:\(job.internalControllerPort)")
        } else {
            let configured = job.clash.externalController.trimmingCharacters(in: .whitespacesAndNewlines)
            runtimeClash.mapping["external-controller"] = .string(configured.isEmpty ? "127.0.0.1:\(job.clash.controllerPort)" : configured)
        }
        var runtimeVerge = job.verge
        runtimeVerge.enableExternalController = true

        let input = RuntimeRenderInput(
            profileConfig: baseConfig,
            profileName: job.profileName,
            globalMerge: try parseMapping(job.globalMergeText),
            globalScript: job.globalScript,
            profileMerge: try parseMapping(job.profileMergeText),
            profileScript: job.profileScript,
            rulesOverride: try parseMapping(job.rulesText),
            proxiesOverride: try parseMapping(job.proxiesText),
            groupsOverride: try parseMapping(job.groupsText),
            clashConfig: runtimeClash,
            verge: runtimeVerge,
            profileUID: job.profileUID,
            dnsConfig: dnsConfig,
            dnsOverrideEnabled: job.dnsOverrideEnabled,
            networkExtensionDNSPort: job.networkExtensionDNSPort
        )
        let rendered = try ConfigRenderer.render(input)
        return finalizeRenderedConfiguration(rendered, job: job)
    }

    /// Reconciles the final rendered config with what the app expects outside of DNS
    /// (ConfigRenderer is the single authority for TUN DNS enable/listen). Also
    /// resolves proxy-provider path conflicts.
    private static func finalizeRenderedConfiguration(
        _ rendered: RenderedRuntimeConfig,
        job: RuntimeRenderJob
    ) -> RenderedRuntimeConfig {
        var config = rendered.config
        var changed = false
        let desiredControllerAddress: String
        if job.verge.enableExternalController {
            let configured = job.clash.externalController.trimmingCharacters(in: .whitespacesAndNewlines)
            desiredControllerAddress = configured.isEmpty
                ? "127.0.0.1:\(job.clash.controllerPort)"
                : configured
        } else {
            desiredControllerAddress = "127.0.0.1:\(job.internalControllerPort)"
        }
        if config["external-controller"]?.stringValue != desiredControllerAddress {
            config["external-controller"] = .string(desiredControllerAddress)
            changed = true
        }
        if let resolved = resolveProviderPathConflicts(in: config) {
            config = resolved
            changed = true
        }
        guard changed else { return rendered }
        return RenderedRuntimeConfig(
            config: config,
            yaml: config.serialize(),
            scriptLogs: rendered.scriptLogs,
            discardedKeys: rendered.discardedKeys
        )
    }

    /// Two proxy providers sharing the same cache path but pointing at different URLs
    /// would overwrite each other's cache. Give each conflicting provider a stable hash
    /// suffix derived from its URL.
    private static func resolveProviderPathConflicts(in config: YAMLValue) -> YAMLValue? {
        guard let providers = config["proxy-providers"]?.objectValue else { return nil }
        var urlsByPath: [String: Set<String>] = [:]
        for (_, value) in providers {
            guard let map = value.objectValue,
                  let path = map["path"]?.stringValue,
                  let url = map["url"]?.stringValue else { continue }
            urlsByPath[path, default: []].insert(url)
        }
        let conflicts = Set(urlsByPath.filter { $0.value.count > 1 }.keys)
        guard !conflicts.isEmpty else { return nil }
        var updatedProviders = providers
        var changed = false
        for (name, value) in providers {
            guard var map = value.objectValue,
                  let path = map["path"]?.stringValue,
                  conflicts.contains(path),
                  let url = map["url"]?.stringValue else { continue }
            let suffix = shortHash(url)
            let nsPath = path as NSString
            let ext = nsPath.pathExtension
            let base = nsPath.deletingPathExtension
            map["path"] = .string(ext.isEmpty ? "\(path)-\(suffix)" : "\(base)-\(suffix).\(ext)")
            updatedProviders[name] = .object(map)
            changed = true
        }
        guard changed else { return nil }
        var updated = config
        updated["proxy-providers"] = .object(updatedProviders)
        return updated
    }

    private static func shortHash(_ value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let value = String(hash & 0xffffffff, radix: 16)
        return String(repeating: "0", count: max(0, 8 - value.count)) + value
    }
}
