import Foundation
import ClashVergeCore

extension AppModel {
    static let defaultDNSConfigTemplate = ClashDefaults.defaultDNSConfigTemplate

    // MARK: Clash runtime switches

    func setClashRuntimeBool(_ key: String, _ value: Bool) async {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore { return }
        let previous = clash
        clash.mapping[key] = .bool(value)
        do {
            try store.saveClash(clash)
            _ = bumpConfigRevision()
        } catch {
            showError(error)
            clash = previous
            return
        }
        guard isCoreRunning else { return }
        let generation = runtimeGeneration
        let client = api
        do {
            try await client.updateConfig([key: value])
        } catch {
            guard !isReloadingAfterRestore, !isShuttingDown, runtimeGeneration == generation else { return }
            var rollback = clash
            if rollback.mapping[key] == .bool(value) {
                if let previousValue = previous.mapping[key] {
                    if rollback.mapping[key] != previousValue {
                        rollback.mapping[key] = previousValue
                    }
                } else {
                    rollback.mapping.removeValue(forKey: key)
                }
                do {
                    try store.saveClash(rollback)
                    clash = rollback
                    _ = bumpConfigRevision()
                } catch {
                    appendLog(level: "warning", category: "Config", message: "Could not restore previous clash setting: \(error.localizedDescription)")
                }
            }
            showError(error, prefix: Localization.shared.t("settings.feedback.errors.clash.configUpdateFailed"))
        }
    }

    func setRuntimeLogLevel(_ level: String) async {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore { return }
        let previous = clash
        clash.logLevel = level
        do {
            try store.saveClash(clash)
            _ = bumpConfigRevision()
        } catch {
            showError(error)
            clash = previous
            return
        }
        guard isCoreRunning else { return }
        let generation = runtimeGeneration
        let client = api
        do {
            try await client.updateConfig(["log-level": level])
            guard !isReloadingAfterRestore, !isShuttingDown, runtimeGeneration == generation else { return }
            restartStreams()
        } catch {
            guard !isReloadingAfterRestore, !isShuttingDown, runtimeGeneration == generation else { return }
            if clash.logLevel == level, previous.logLevel != level {
                var rollback = clash
                rollback.logLevel = previous.logLevel
                do {
                    try store.saveClash(rollback)
                    clash = rollback
                    _ = bumpConfigRevision()
                } catch {
                    appendLog(level: "warning", category: "Config", message: "Could not restore previous log level: \(error.localizedDescription)")
                }
            }
            showError(error, prefix: Localization.shared.t("settings.feedback.errors.clash.configUpdateFailed"))
        }
    }

    func setCoreVariant(_ variant: String) async {
        guard verge.clashCore != variant else { return }
        if rejectIfConfigLoadFailed() { return }
        var copy = verge
        copy.clashCore = variant
        let saved = await commitVerge(copy)
        refreshSystemInfo()
        guard saved, isCoreRunning, !isShuttingDown, !isReloadingAfterRestore else { return }
        _ = await applyConfiguration()
    }

    // MARK: DNS override

    func toggleDNSOverride(_ enabled: Bool) async -> Bool {
        guard currentProfile != nil else {
            showToast(Localization.shared.t("native.core.noProfile"), style: .warning)
            return false
        }
        var content = store.loadDNSConfig()
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            content = AppModel.defaultDNSConfigTemplate
        }
        return await saveDNSOverride(enabled: enabled, content: content)
    }

    // MARK: System proxy settings

    func saveSystemProxySettings(host: String, useDefaultBypass: Bool, bypass: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        if isShuttingDown || isReloadingAfterRestore { return false }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            showError(Localization.shared.t("settings.modals.sysproxy.messages.invalidProxyHost"))
            return false
        }
        let previous = verge
        var copy = verge
        copy.proxyHost = trimmedHost
        copy.useDefaultBypass = useDefaultBypass
        copy.systemProxyBypass = bypass
        do {
            try store.saveVerge(copy)
        } catch {
            showError(error)
            return false
        }
        verge = copy
        _ = bumpConfigRevision()

        let bypassChanged = previous.useDefaultBypass != copy.useDefaultBypass
            || previous.systemProxyBypass != copy.systemProxyBypass
            || previous.proxyHost != copy.proxyHost

        if copy.enableSystemProxy && isCoreRunning {
            let ok = await applySystemProxy(enabled: true, silent: false)
            if isReloadingAfterRestore || isShuttingDown { return false }
            if !ok {
                if rollbackProxySettingsFields(previous: previous, written: copy) {
                    _ = bumpConfigRevision()
                    if isCoreRunning, !isShuttingDown {
                        _ = await applySystemProxy(enabled: previous.enableSystemProxy, silent: true)
                    }
                }
                return false
            }
        }
        if bypassChanged, networkExtensionState.isActive || networkExtensionConnectionActive {
            let reconfigured = await reconfigureNetworkExtensionIfActive(showErrors: true)
            if isReloadingAfterRestore || isShuttingDown { return false }
            if !reconfigured {
                if rollbackProxySettingsFields(previous: previous, written: copy) {
                    _ = bumpConfigRevision()
                    if previous.enableSystemProxy, isCoreRunning, !isShuttingDown {
                        _ = await applySystemProxy(enabled: true, silent: true)
                    }
                    if !isShuttingDown {
                        _ = await reconfigureNetworkExtensionIfActive(showErrors: false)
                    }
                }
                return false
            }
        }
        if !isShuttingDown {
            showToast(Localization.shared.t("shared.feedback.notifications.common.saveSuccess"), style: .success, duration: 1.6)
        }
        return true
    }

    /// Rolls back only the system-proxy settings fields written by
    /// `saveSystemProxySettings`, preserving concurrent unrelated settings updates.
    @discardableResult
    private func rollbackProxySettingsFields(previous: VergeConfig, written: VergeConfig) -> Bool {
        var rollback = verge
        var changed = false
        if rollback.proxyHost == written.proxyHost, previous.proxyHost != written.proxyHost {
            rollback.proxyHost = previous.proxyHost
            changed = true
        }
        if rollback.useDefaultBypass == written.useDefaultBypass, previous.useDefaultBypass != written.useDefaultBypass {
            rollback.useDefaultBypass = previous.useDefaultBypass
            changed = true
        }
        if rollback.systemProxyBypass == written.systemProxyBypass, previous.systemProxyBypass != written.systemProxyBypass {
            rollback.systemProxyBypass = previous.systemProxyBypass
            changed = true
        }
        guard changed else { return false }
        do {
            try store.saveVerge(rollback)
            verge = rollback
            return true
        } catch {
            appendLog(level: "warning", category: "SystemProxy", message: "Could not restore previous system proxy settings: \(error.localizedDescription)")
            return false
        }
    }
}
