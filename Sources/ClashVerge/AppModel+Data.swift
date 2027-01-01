import AppKit
import Darwin
import Foundation
import ClashVergeCore

extension AppModel {
    // MARK: IP information

    func refreshPublicIP() async {
        guard !ipLoading, !isShuttingDown else { return }
        ipLoading = true
        defer { ipLoading = false }
        let info = await networkInfoService.fetchPublicIP()
        guard !isShuttingDown else { return }
        ipInfo = info
    }

    // MARK: Unlock tests

    private func unlockService() -> MediaUnlockService {
        let proxy: (host: String, port: Int)? = isCoreRunning ? ("127.0.0.1", clash.mixedPort) : nil
        let signature = proxy.map { "\($0.host):\($0.port)" } ?? "direct"
        if signature == cachedUnlockProxySignature, let cachedUnlockService { return cachedUnlockService }
        let service = MediaUnlockService(localProxy: proxy)
        cachedUnlockService = service
        cachedUnlockProxySignature = signature
        return service
    }

    func testUnlock(providerID: String) async {
        guard !unlockRunning.contains(providerID), !isShuttingDown, !isReloadingAfterRestore else { return }
        unlockRunning.insert(providerID)
        defer { unlockRunning.remove(providerID) }
        let service = unlockService()
        let generation = runtimeGeneration
        if MediaUnlockService.builtInProviders.contains(where: { $0.id == providerID }) {
            let result = await service.test(providerID: providerID)
            guard !isShuttingDown, !isReloadingAfterRestore, runtimeGeneration == generation else { return }
            unlockResults[providerID] = result
        } else if let custom = verge.testList.first(where: { $0.uid == providerID }) {
            let raw = await service.testCustom(urlString: custom.url)
            guard !isShuttingDown, !isReloadingAfterRestore, runtimeGeneration == generation else { return }
            unlockResults[providerID] = UnlockResult(providerID: providerID, status: raw.status, detail: raw.detail, testedAt: raw.testedAt)
        }
    }

    func testAllUnlock() async {
        let ids = MediaUnlockService.builtInProviders.map(\.id) + verge.testList.map(\.uid)
        var index = 0
        while index < ids.count {
            guard !isShuttingDown, !isReloadingAfterRestore else { break }
            let batch = Array(ids[index..<min(index + 4, ids.count)])
            await withTaskGroup(of: Void.self) { group in
                for id in batch {
                    group.addTask { @MainActor [weak self] in
                        await self?.testUnlock(providerID: id)
                    }
                }
                await group.waitForAll()
            }
            index += 4
        }
    }

    func saveCustomTest(_ item: UnlockTestItem) async {
        var copy = verge
        if let index = copy.testList.firstIndex(where: { $0.uid == item.uid }) {
            copy.testList[index] = item
        } else {
            copy.testList.append(item)
        }
        unlockResults.removeValue(forKey: item.uid)
        await commitVerge(copy, toast: Localization.shared.t("shared.feedback.notifications.common.saveSuccess"))
    }

    func deleteCustomTest(uid: String) async {
        var copy = verge
        copy.testList.removeAll { $0.uid == uid }
        unlockResults.removeValue(forKey: uid)
        await commitVerge(copy)
    }

    // MARK: Updates

    func checkForUpdates(silent: Bool = false) async {
        guard !isCheckingUpdate, !isShuttingDown else { return }
        isCheckingUpdate = true
        defer { isCheckingUpdate = false }
        lastUpdateCheck = Date()
        do {
            let info = try await updateService.checkForUpdate(currentVersion: ClashDefaults.appVersion)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            updateInfo = info
            if let info {
                showToast(Localization.shared.t("native.settings.verge.updateAvailable", ["version": info.version]), style: .info, duration: 4.5)
            } else if !silent {
                showToast(Localization.shared.t("native.settings.verge.latestVersion"), style: .success)
            }
        } catch {
            guard !isShuttingDown else { return }
            if !silent { showError(error) }
        }
    }

    func openReleasePage() {
        if let url = updateInfo?.htmlURL {
            NSWorkspace.shared.open(url)
        } else if let fallback = URL(string: "https://github.com/clash-verge-rev/clash-verge-rev/releases") {
            NSWorkspace.shared.open(fallback)
        }
    }

    // MARK: Auto launch

    func setAutoLaunch(_ enabled: Bool) async {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore { return }
        let previousVerge = verge
        let previousEnabled = launchAtLoginService.status.isEnabled
        var systemChanged = false
        do {
            try launchAtLoginService.setEnabled(enabled)
            systemChanged = true
            refreshLaunchAtLoginState()
            var copy = previousVerge
            copy.enableAutoLaunch = enabled
            do {
                try store.saveVerge(copy)
            } catch {
                verge = previousVerge
                if systemChanged { try? launchAtLoginService.setEnabled(previousEnabled) }
                refreshLaunchAtLoginState()
                throw error
            }
            verge = copy
            _ = bumpConfigRevision()
            if !isShuttingDown {
                showToast(Localization.shared.t("shared.feedback.notifications.common.saveSuccess"), style: .success, duration: 1.6)
            }
        } catch {
            verge = previousVerge
            if systemChanged {
                try? launchAtLoginService.setEnabled(previousEnabled)
            }
            refreshLaunchAtLoginState()
            if launchAtLoginRequiresApproval {
                launchAtLoginService.openLoginItemsSettings()
            }
            if !isShuttingDown { showError(error) }
        }
    }

    // MARK: Settings mutations that need a core restart

    func saveDNSOverride(enabled: Bool, content: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        guard !isShuttingDown, !isReloadingAfterRestore else { return false }
        guard let uid = currentProfile?.uid else {
            showToast(Localization.shared.t("native.core.noProfile"), style: .warning)
            return false
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if enabled && trimmed.isEmpty {
            showError(Localization.shared.t("settings.modals.dns.errors.invalid"))
            return false
        }
        if !trimmed.isEmpty {
            guard let parsed = try? YAMLValue.parse(content), parsed.objectValue != nil else {
                showError(Localization.shared.t("settings.modals.dns.errors.invalidYaml"))
                return false
            }
        }
        let profileConfig: YAMLValue?
        if enabled {
            profileConfig = await loadProfileConfigForDNSOverride(uid: uid)
            if isShuttingDown || isReloadingAfterRestore || currentProfile?.uid != uid { return false }
        } else {
            profileConfig = nil
        }
        let previousVerge = verge
        let previousDNS = store.loadDNSConfig()
        var newVerge = previousVerge
        do {
            try store.saveDNSConfig(content)
            var copy = verge
            if enabled {
                if let profileConfig, copy.confirmDNSOverride(profileUID: uid, profileConfig: profileConfig) != nil {
                    // Explicit user enable confirms the current provider DNS fields.
                } else {
                    copy.setDNSOverride(enabled: true, profileUID: uid)
                    // No provider DNS source to bind: make sure no stale confirmation remains.
                    copy.setDNSOverride(enabled: true, profileUID: uid, confirmation: nil)
                }
            } else {
                copy.setDNSOverride(enabled: false, profileUID: uid)
            }
            try store.saveVerge(copy)
            newVerge = copy
        } catch {
            showError(error)
            verge = previousVerge
            try? store.saveDNSConfig(previousDNS)
            try? store.saveVerge(previousVerge)
            return false
        }
        verge = newVerge
        _ = bumpConfigRevision()
        let ok = await applyConfiguration()
        if isReloadingAfterRestore || isShuttingDown { return false }
        if !ok {
            rollbackDNSOverrideSettings(
                profileUID: uid,
                previousDNS: previousDNS,
                writtenContent: content,
                previousVerge: previousVerge,
                writtenVerge: newVerge
            )
            _ = bumpConfigRevision()
            _ = await applyConfiguration(showErrors: false)
            return false
        }
        return true
    }

    /// Rolls back only the DNS override fields and DNS file content written by
    /// `saveDNSOverride`, preserving unrelated settings changed during a slow apply.
    private func rollbackDNSOverrideSettings(
        profileUID: String,
        previousDNS: String,
        writtenContent: String,
        previousVerge: VergeConfig,
        writtenVerge: VergeConfig
    ) {
        if store.loadDNSConfig() == writtenContent {
            try? store.saveDNSConfig(previousDNS)
        }
        var rollback = verge
        var changed = false
        if rollback.enableDnsSettings == writtenVerge.enableDnsSettings,
           previousVerge.enableDnsSettings != writtenVerge.enableDnsSettings {
            rollback.enableDnsSettings = previousVerge.enableDnsSettings
            changed = true
        }
        if rollback.profileDnsSettings[profileUID] == writtenVerge.profileDnsSettings[profileUID] {
            if let previous = previousVerge.profileDnsSettings[profileUID] {
                if rollback.profileDnsSettings[profileUID] != previous {
                    rollback.profileDnsSettings[profileUID] = previous
                    changed = true
                }
            } else if rollback.profileDnsSettings.removeValue(forKey: profileUID) != nil {
                changed = true
            }
        }
        if rollback.profileDnsConfirmations[profileUID] == writtenVerge.profileDnsConfirmations[profileUID] {
            if let previous = previousVerge.profileDnsConfirmations[profileUID] {
                if rollback.profileDnsConfirmations[profileUID] != previous {
                    rollback.profileDnsConfirmations[profileUID] = previous
                    changed = true
                }
            } else if rollback.profileDnsConfirmations.removeValue(forKey: profileUID) != nil {
                changed = true
            }
        }
        guard changed else { return }
        do {
            try store.saveVerge(rollback)
            verge = rollback
        } catch {
            appendLog(level: "warning", category: "Config", message: "Could not restore previous DNS override settings: \(error.localizedDescription)")
        }
    }

    func applyPortSettings(mixed: Int, socks: Int, http: Int, socksEnabled: Bool, httpEnabled: Bool) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        if isShuttingDown || isReloadingAfterRestore { return false }
        let ports = [("mixed", mixed, true), ("socks", socks, socksEnabled), ("http", http, httpEnabled)]
        for (_, port, _) in ports {
            guard (1...65535).contains(port) else {
                showError(Localization.shared.t("settings.modals.clashPort.messages.invalidPort"))
                return false
            }
        }
        let enabledPorts = ports.filter { $0.2 }.map(\.1)
        if Set(enabledPorts).count != enabledPorts.count {
            showError(Localization.shared.t("settings.modals.clashPort.messages.duplicatePort"))
            return false
        }
        let previousVerge = verge
        let previousClash = clash
        var nextVerge = verge
        var nextClash = clash
        nextVerge.vergeMixedPort = mixed
        nextVerge.vergeSocksPort = socks
        nextVerge.vergeSocksEnabled = socksEnabled
        nextVerge.vergePort = http
        nextVerge.vergeHttpEnabled = httpEnabled
        nextClash.mixedPort = mixed
        nextClash.socksPort = socks
        nextClash.httpPort = http
        // Keep the saved values synchronised with the validated inputs. Legacy
        // redir-port values in config.yaml are preserved untouched.
        nextClash.mapping["mixed-port"] = .int(mixed)
        nextClash.mapping["socks-port"] = .int(socks)
        nextClash.mapping["port"] = .int(http)
        do {
            try persistVergeAndClash(nextVerge, nextClash)
        } catch {
            showError(error)
            verge = previousVerge
            clash = previousClash
            return false
        }
        if currentProfile != nil && isCoreRunning {
            let ok = await applyConfiguration()
            if isReloadingAfterRestore || isShuttingDown { return false }
            if !ok {
                let rolledBack = rollbackPortSettings(
                    previousVerge: previousVerge,
                    previousClash: previousClash,
                    writtenVerge: nextVerge,
                    writtenClash: nextClash
                )
                if rolledBack {
                    _ = bumpConfigRevision()
                    _ = await applyConfiguration(showErrors: false)
                }
                return false
            }
        }
        if !isShuttingDown {
            showToast(Localization.shared.t("settings.modals.clashPort.messages.saved"), style: .success)
        }
        return true
    }

    /// Field-level rollback for port settings: restores only the port fields still
    /// matching what this operation wrote, preserving concurrent unrelated changes.
    private func rollbackPortSettings(
        previousVerge: VergeConfig,
        previousClash: ClashConfig,
        writtenVerge: VergeConfig,
        writtenClash: ClashConfig
    ) -> Bool {
        var rollbackVerge = verge
        var vergeChanged = false
        if rollbackVerge.vergeMixedPort == writtenVerge.vergeMixedPort, previousVerge.vergeMixedPort != writtenVerge.vergeMixedPort {
            rollbackVerge.vergeMixedPort = previousVerge.vergeMixedPort
            vergeChanged = true
        }
        if rollbackVerge.vergeSocksPort == writtenVerge.vergeSocksPort, previousVerge.vergeSocksPort != writtenVerge.vergeSocksPort {
            rollbackVerge.vergeSocksPort = previousVerge.vergeSocksPort
            vergeChanged = true
        }
        if rollbackVerge.vergeSocksEnabled == writtenVerge.vergeSocksEnabled, previousVerge.vergeSocksEnabled != writtenVerge.vergeSocksEnabled {
            rollbackVerge.vergeSocksEnabled = previousVerge.vergeSocksEnabled
            vergeChanged = true
        }
        if rollbackVerge.vergePort == writtenVerge.vergePort, previousVerge.vergePort != writtenVerge.vergePort {
            rollbackVerge.vergePort = previousVerge.vergePort
            vergeChanged = true
        }
        if rollbackVerge.vergeHttpEnabled == writtenVerge.vergeHttpEnabled, previousVerge.vergeHttpEnabled != writtenVerge.vergeHttpEnabled {
            rollbackVerge.vergeHttpEnabled = previousVerge.vergeHttpEnabled
            vergeChanged = true
        }
        var rollbackClash = clash
        var clashChanged = false
        for key in ["mixed-port", "socks-port", "port"] {
            guard rollbackClash.mapping[key] == writtenClash.mapping[key] else { continue }
            if let previous = previousClash.mapping[key] {
                if rollbackClash.mapping[key] != previous {
                    rollbackClash.mapping[key] = previous
                    clashChanged = true
                }
            } else if rollbackClash.mapping.removeValue(forKey: key) != nil {
                clashChanged = true
            }
        }
        var rolledBack = false
        if vergeChanged {
            do {
                try store.saveVerge(rollbackVerge)
                verge = rollbackVerge
                rolledBack = true
            } catch {
                appendLog(level: "warning", category: "Config", message: "Could not restore previous port settings: \(error.localizedDescription)")
            }
        }
        if clashChanged {
            do {
                try store.saveClash(rollbackClash)
                clash = rollbackClash
                rolledBack = true
            } catch {
                appendLog(level: "warning", category: "Config", message: "Could not restore previous port settings: \(error.localizedDescription)")
            }
        }
        return rolledBack
    }

    func applyExternalController(enabled: Bool, address: String, secret: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        if isShuttingDown || isReloadingAfterRestore { return false }
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = ClashConfig.parseControllerAddress(trimmedAddress) else {
            showError(Localization.shared.t("settings.sections.externalController.messages.addressRequired"))
            return false
        }
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if enabled && trimmedSecret.isEmpty {
            showError(Localization.shared.t("settings.sections.externalController.messages.secretRequired"))
            return false
        }
        let previousVerge = verge
        let previousClash = clash
        var nextVerge = verge
        var nextClash = clash
        nextVerge.enableExternalController = enabled
        nextClash[string: "external-controller"] = ClashConfig.normalizedControllerAddress(host: parsed.host, port: parsed.port)
        nextClash.secret = trimmedSecret.isEmpty ? ClashConfig.template().secret : trimmedSecret
        do {
            try persistVergeAndClash(nextVerge, nextClash)
        } catch {
            showError(error)
            verge = previousVerge
            clash = previousClash
            return false
        }
        if currentProfile != nil && isCoreRunning {
            let ok = await applyConfiguration()
            if isReloadingAfterRestore || isShuttingDown { return false }
            if !ok {
                let rolledBack = rollbackExternalControllerSettings(
                    previousVerge: previousVerge,
                    previousClash: previousClash,
                    writtenVerge: nextVerge,
                    writtenClash: nextClash
                )
                if rolledBack {
                    _ = bumpConfigRevision()
                    _ = await applyConfiguration(showErrors: false)
                }
                return false
            }
        }
        return true
    }

    /// Field-level rollback for external controller settings.
    private func rollbackExternalControllerSettings(
        previousVerge: VergeConfig,
        previousClash: ClashConfig,
        writtenVerge: VergeConfig,
        writtenClash: ClashConfig
    ) -> Bool {
        var rollbackVerge = verge
        var vergeChanged = false
        if rollbackVerge.enableExternalController == writtenVerge.enableExternalController,
           previousVerge.enableExternalController != writtenVerge.enableExternalController {
            rollbackVerge.enableExternalController = previousVerge.enableExternalController
            vergeChanged = true
        }
        var rollbackClash = clash
        var clashChanged = false
        for key in ["external-controller", "secret"] {
            guard rollbackClash.mapping[key] == writtenClash.mapping[key] else { continue }
            if let previous = previousClash.mapping[key] {
                if rollbackClash.mapping[key] != previous {
                    rollbackClash.mapping[key] = previous
                    clashChanged = true
                }
            } else if rollbackClash.mapping.removeValue(forKey: key) != nil {
                clashChanged = true
            }
        }
        var rolledBack = false
        if vergeChanged {
            do {
                try store.saveVerge(rollbackVerge)
                verge = rollbackVerge
                rolledBack = true
            } catch {
                appendLog(level: "warning", category: "Config", message: "Could not restore previous external controller settings: \(error.localizedDescription)")
            }
        }
        if clashChanged {
            do {
                try store.saveClash(rollbackClash)
                clash = rollbackClash
                rolledBack = true
            } catch {
                appendLog(level: "warning", category: "Config", message: "Could not restore previous external controller settings: \(error.localizedDescription)")
            }
        }
        return rolledBack
    }

    func applyTunnels(yamlText: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        if isShuttingDown || isReloadingAfterRestore { return false }
        let trimmed = yamlText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed: YAMLValue?
        if trimmed.isEmpty {
            parsed = nil
        } else {
            do {
                parsed = try YAMLValue.parse(yamlText)
            } catch {
                showError(error)
                return false
            }
            if parsed?.arrayValue == nil {
                showError(Localization.shared.t("shared.feedback.validation.yaml.mappingError"))
                return false
            }
        }
        let previousClash = clash
        var next = clash
        if let parsed {
            next.mapping["tunnels"] = parsed
        } else {
            next.mapping.removeValue(forKey: "tunnels")
        }
        clash = next
        do {
            try store.saveClash(next)
            _ = bumpConfigRevision()
        } catch {
            showError(error)
            clash = previousClash
            return false
        }
        if isCoreRunning {
            let ok = await applyConfiguration()
            if isReloadingAfterRestore || isShuttingDown { return false }
            if !ok {
                var rollback = clash
                var changed = false
                if rollback.mapping["tunnels"] == next.mapping["tunnels"] {
                    if let previous = previousClash.mapping["tunnels"] {
                        if rollback.mapping["tunnels"] != previous {
                            rollback.mapping["tunnels"] = previous
                            changed = true
                        }
                    } else if rollback.mapping.removeValue(forKey: "tunnels") != nil {
                        changed = true
                    }
                }
                if changed {
                    do {
                        try store.saveClash(rollback)
                        clash = rollback
                        _ = bumpConfigRevision()
                        _ = await applyConfiguration(showErrors: false)
                    } catch {
                        appendLog(level: "warning", category: "Config", message: "Could not restore previous tunnel settings: \(error.localizedDescription)")
                    }
                }
                return false
            }
        }
        if !isShuttingDown {
            showToast(Localization.shared.t("shared.feedback.notifications.common.saveSuccess"), style: .success)
        }
        return true
    }

    @discardableResult
    func saveWebUIList(_ urls: [String]) async -> Bool {
        var copy = verge
        copy.webUIList = urls.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return await commitVerge(copy, toast: Localization.shared.t("shared.feedback.notifications.common.saveSuccess"))
    }

    func webUIURL(template: String) -> URL? {
        var unreserved = CharacterSet.alphanumerics
        unreserved.insert(charactersIn: "-._~")
        let encodedSecret = clash.secret.addingPercentEncoding(withAllowedCharacters: unreserved) ?? clash.secret
        let replaced = template
            .replacingOccurrences(of: "%host", with: effectiveControllerHost)
            .replacingOccurrences(of: "%port", with: String(effectiveControllerPort))
            .replacingOccurrences(of: "%secret", with: encodedSecret)
        guard let url = URL(string: replaced), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        return url
    }

    // MARK: Backups

    func refreshLocalBackups() {
        guard !isShuttingDown else { return }
        localBackups = backupService.listLocalBackups()
    }

    func pruneAutoBackups(keeping limit: Int = BackupService.maxAutomaticBackupCount) async {
        let paths = self.paths
        let records = await Task.detached(priority: .utility) { () -> [BackupRecord] in
            let service = BackupService(paths: paths)
            try? service.pruneAutomaticBackups(keeping: limit)
            return service.listLocalBackups()
        }.value
        guard !isShuttingDown else { return }
        localBackups = records
    }

    func createLocalBackup(showToast: Bool = true) async {
        guard !backupBusy, !isShuttingDown, !isReloadingAfterRestore else { return }
        backupBusy = true
        defer { backupBusy = false }
        do {
            let paths = self.paths
            let automatic = !showToast
            let record = try await Task.detached(priority: .utility) {
                let service = BackupService(paths: paths)
                return automatic ? try service.createAutomaticBackup() : try service.createLocalBackup()
            }.value
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            localBackups = backupService.listLocalBackups()
            appendLog(level: "info", category: "Backup", message: "Backup created: \(record.filename)")
            if showToast { self.showToast(Localization.shared.t("native.settings.verge.backupCreated"), style: .success) }
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    func deleteLocalBackup(named: String) async {
        guard !backupBusy, !isShuttingDown, !isReloadingAfterRestore else { return }
        backupBusy = true
        defer { backupBusy = false }
        do {
            let paths = self.paths
            try await Task.detached(priority: .utility) {
                try BackupService(paths: paths).deleteLocalBackup(named: named)
            }.value
            guard !isShuttingDown else { return }
            localBackups = backupService.listLocalBackups()
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    func restoreLocalBackup(named: String) async {
        guard !backupBusy, !isShuttingDown, !isReloadingAfterRestore else { return }
        backupBusy = true
        defer { backupBusy = false }
        let paths = self.paths
        let ok = await reloadAfterRestore {
            try await Task.detached(priority: .utility) {
                try BackupService(paths: paths).restoreLocalBackup(named: named)
            }.value
        }
        if ok, !isShuttingDown {
            showToast(Localization.shared.t("native.settings.verge.backupRestored"), style: .success, duration: 3.5)
        }
    }

    func importLocalBackup(from url: URL) async {
        guard !backupBusy, !isShuttingDown, !isReloadingAfterRestore else { return }
        backupBusy = true
        defer { backupBusy = false }
        do {
            let paths = self.paths
            let record = try await Task.detached(priority: .utility) {
                try BackupService(paths: paths).importLocalBackup(from: url)
            }.value
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            localBackups = backupService.listLocalBackups()
            showToast(record.filename, style: .success, duration: 2)
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    func exportLocalBackup(named: String, to url: URL) {
        Task { @MainActor [weak self] in
            guard let self, !self.backupBusy, !self.isShuttingDown, !self.isReloadingAfterRestore else { return }
            self.backupBusy = true
            defer { self.backupBusy = false }
            do {
                let paths = self.paths
                try await Task.detached(priority: .utility) {
                    try BackupService(paths: paths).exportLocalBackup(named: named, to: url)
                }.value
                guard !self.isShuttingDown else { return }
                self.showToast(Localization.shared.t("shared.feedback.notifications.common.saveSuccess"), style: .success)
            } catch {
                if !self.isShuttingDown { self.showError(error) }
            }
        }
    }

    private func webDAVConfig() -> WebDAVConfig? {
        let url = verge.webdavURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else {
            showToast(Localization.shared.t("settings.modals.backup.messages.webdavUrlRequired"), style: .warning)
            return nil
        }
        guard BackupService.normalizedWebDAVBase(url) != nil else {
            showToast(Localization.shared.t("settings.modals.backup.messages.invalidWebdavUrl"), style: .warning)
            return nil
        }
        return WebDAVConfig(url: url, username: verge.webdavUsername, password: webDAVPassword)
    }

    @discardableResult
    func saveWebDAVConfig(url: String, username: String, password: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        if isShuttingDown || isReloadingAfterRestore { return false }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BackupService.normalizedWebDAVBase(trimmedURL) != nil else {
            let message = Localization.shared.t("settings.modals.backup.messages.invalidWebdavUrl")
            lastErrorMessage = message
            showToast(message, style: .error)
            return false
        }
        let previousPassword = webDAVPassword
        let previousKeychain = KeychainStore.readPasswordResult()
        if !previousKeychain.isSuccess {
            let detail = KeychainError.unexpectedStatus(previousKeychain.status, operation: "read").errorDescription
                ?? "OSStatus \(previousKeychain.status)"
            appendLog(level: "warning", category: "Backup", message: "Could not read the previous WebDAV password from the Keychain: \(detail)")
        }
        if case .failure(let error) = KeychainStore.savePasswordResult(password) {
            appendLog(level: "warning", category: "Backup", message: "Could not store the WebDAV password in the Keychain: \(error.localizedDescription)")
            let message = Localization.shared.t("native.settings.verge.keychainFailed")
            lastErrorMessage = message
            showToast(message, style: .error, duration: 4)
            return false
        }
        webDAVPassword = password
        var copy = verge
        copy.webdavURL = trimmedURL
        copy.webdavUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        // Explicit user-entered WebDAV settings replace any preserved legacy ciphertext.
        copy.extra.removeValue(forKey: "webdav_password")
        let saved = await commitVerge(copy, toast: Localization.shared.t("settings.modals.backup.messages.webdavConfigSaved"))
        if saved {
            webDAVBackups = []
            await refreshWebDAVBackups()
            return true
        }
        // Settings write failed: restore the Keychain entry and the in-memory password.
        webDAVPassword = previousPassword
        if previousKeychain.isSuccess {
            _ = KeychainStore.savePassword(previousKeychain.password ?? "")
        } else {
            appendLog(level: "warning", category: "Backup", message: "Could not restore the previous WebDAV password in the Keychain.")
        }
        return false
    }

    func refreshWebDAVBackups() async {
        guard !backupBusy, !isShuttingDown, !isReloadingAfterRestore else { return }
        guard let config = webDAVConfig() else { return }
        backupBusy = true
        defer { backupBusy = false }
        do {
            let result = try await backupService.listWebDAV(config: config)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            webDAVBackups = result
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    func uploadWebDAVBackup() async {
        guard !backupBusy, !isShuttingDown, !isReloadingAfterRestore, let config = webDAVConfig() else { return }
        backupBusy = true
        defer { backupBusy = false }
        do {
            _ = try await backupService.uploadWebDAV(config: config)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            let remote = try await backupService.listWebDAV(config: config)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            webDAVBackups = remote
            await pruneAutoBackups(keeping: 20)
            guard !isShuttingDown else { return }
            localBackups = backupService.listLocalBackups()
            showToast(Localization.shared.t("native.settings.verge.webdavUploaded"), style: .success)
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    func deleteWebDAVBackup(named: String) async {
        guard !backupBusy, !isShuttingDown, !isReloadingAfterRestore, let config = webDAVConfig() else { return }
        backupBusy = true
        defer { backupBusy = false }
        do {
            try await backupService.deleteWebDAV(config: config, named: named)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            let remote = try await backupService.listWebDAV(config: config)
            guard !isShuttingDown else { return }
            webDAVBackups = remote
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    private func prepareUniqueDownloadedBackup(_ url: URL, paths: AppPaths) throws -> URL {
        let fm = FileManager.default
        let original = url.lastPathComponent
        guard BackupService.isSafeBackupFilename(original) else {
            throw AppError("Invalid backup filename: \(original)")
        }
        let destination = paths.backupsDirectory.appendingPathComponent(original)
        guard fm.fileExists(atPath: destination.path) else { return url }
        let nsName = original as NSString
        let base = nsName.deletingPathExtension
        let ext = nsName.pathExtension
        var suffix = 2
        while true {
            let candidate = "\(base)-webdav-\(suffix).\(ext)"
            if !fm.fileExists(atPath: paths.backupsDirectory.appendingPathComponent(candidate).path) {
                let renamed = url.deletingLastPathComponent().appendingPathComponent(candidate)
                try fm.moveItem(at: url, to: renamed)
                return renamed
            }
            suffix += 1
        }
    }

    func restoreWebDAVBackup(named: String) async {
        guard !backupBusy, !isShuttingDown, !isReloadingAfterRestore, let config = webDAVConfig() else { return }
        backupBusy = true
        defer { backupBusy = false }
        do {
            let url = try await backupService.downloadWebDAV(config: config, named: named)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            let paths = self.paths
            let importURL = try prepareUniqueDownloadedBackup(url, paths: paths)
            let ok = await reloadAfterRestore {
                try await Task.detached(priority: .utility) {
                    let service = BackupService(paths: paths)
                    let imported = try service.importLocalBackup(from: importURL)
                    try service.restoreLocalBackup(named: imported.filename)
                }.value
            }
            if ok, !isShuttingDown {
                showToast(Localization.shared.t("native.settings.verge.backupRestored"), style: .success, duration: 3.5)
            }
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    /// Replaces files and reloads all configuration under the lifecycle gate.
    ///
    /// The optional `fileReplacement` closure runs after the old TUN/core/system proxy are
    /// stopped and before anything is loaded, so no in-flight apply or profile update can
    /// overwrite the restored files. Any failure restores the pre-restore files/memory and
    /// restarts the previous runtime.
    @discardableResult
    func reloadAfterRestore(_ fileReplacement: (@Sendable () async throws -> Void)? = nil) async -> Bool {
        if isShuttingDown || isReloadingAfterRestore { return false }
        // Set the restore flag before waiting on the lifecycle gate so in-flight profile
        // operations that finish during the wait abort instead of queueing an apply that
        // would wait for this restore (which waits for their busy counters).
        isReloadingAfterRestore = true
        var operationStarted = false
        let result = await serializeLifecycle(allowDuringLoadFailure: true, allowDuringRestore: true) { [weak self] in
            guard let self else { return false }
            operationStarted = true
            return await self.performReloadAfterRestore(fileReplacement)
        }
        if !operationStarted {
            isReloadingAfterRestore = false
        }
        return result
    }

    private func performReloadAfterRestore(_ fileReplacement: (@Sendable () async throws -> Void)?) async -> Bool {
        let oldVerge = verge
        let oldClash = clash
        var oldProfiles = profiles
        let oldProxyMode = proxyMode
        let oldVergeLoadFailed = vergeLoadFailed
        let oldClashLoadFailed = clashLoadFailed
        let oldProfilesLoadFailed = profilesLoadFailed
        var oldRuntime = lastRunningRuntime
        var oldCoreState = coreState
        var oldCoreStartedAt = coreStartedAt
        var oldCoreVersion = coreVersion
        let oldWebDAVBackups = webDAVBackups
        let oldLocalBackups = localBackups
        let oldSystemProxyStatus = systemProxyStatus
        let oldPrimaryNetworkService = primaryNetworkService
        let oldNEState = networkExtensionState
        let oldNEConnectionActive = networkExtensionConnectionActive
        let oldNERetry = networkExtensionStopRetryNeeded

        isReloadingAfterRestore = true
        pendingVerge = nil
        pendingVergeRestart = false
        pendingVergeToast = nil
        await profileService.enterRestoreMode()
        var exitedRestoreMode = false
        var snapshot: RestoreFileSnapshot?

        func leaveRestoreMode() async {
            guard !exitedRestoreMode else { return }
            exitedRestoreMode = true
            await profileService.exitRestoreMode()
        }

        func restorePreviousState(message: String, error: Error?, showErrorToast: Bool = true) async -> Bool {
            var filesRestored = true
            if let snapshot {
                do {
                    try snapshot.restore(paths: paths)
                } catch {
                    filesRestored = false
                    appendLog(level: "error", category: "Backup", message: "Could not restore pre-restore files: \(error.localizedDescription)")
                }
            }
            cachedAPI?.invalidate()
            cachedAPI = nil
            cachedAPISignature = ""
            cachedUnlockService = nil
            cachedUnlockProxySignature = ""
            verge = oldVerge
            clash = oldClash
            proxyMode = oldProxyMode
            coreVersion = oldCoreVersion
            webDAVBackups = oldWebDAVBackups
            localBackups = oldLocalBackups
            systemProxyStatus = oldSystemProxyStatus
            primaryNetworkService = oldPrimaryNetworkService
            if filesRestored {
                vergeLoadFailed = oldVergeLoadFailed
                clashLoadFailed = oldClashLoadFailed
                profilesLoadFailed = oldProfilesLoadFailed
                if !oldProfilesLoadFailed {
                    profiles = await profileService.reload()
                } else {
                    profiles = oldProfiles
                }
                Localization.shared.setLanguage(verge.language)
                AccentColorResolver.apply(hex: verge.themeSetting.primaryColor)
                applyLogConfiguration(verge)
                refreshLaunchAtLoginState()
                refreshSystemInfo()
            } else {
                vergeLoadFailed = true
                clashLoadFailed = true
                profilesLoadFailed = true
                profiles = oldProfiles
            }
            if filesRestored, !isShuttingDown {
                await refreshSystemProxyStatus()
            }
            if coreManager.currentPID != nil {
                stopStreams()
                pollingTask?.cancel()
                pollingTask = nil
                coreFailureHandled = true
                await coreManager.stop(timeout: 2)
                resetRuntimeState()
            }
            lastRunningRuntime = nil
            coreState = .stopped
            coreStartedAt = nil
            if !filesRestored {
                coreState = .failed(message)
            } else if let oldRuntime, !isShuttingDown {
                runtimeControllerHost = oldRuntime.controllerHost
                runtimeControllerPort = oldRuntime.controllerPort
                isApplyingRestoredConfiguration = true
                do {
                    try store.writeRuntimeConfig(oldRuntime.rendered.yaml)
                    let restarted = await startCore(
                        rendered: oldRuntime.rendered,
                        showErrors: false,
                        tunEnabled: oldRuntime.tunEnabled,
                        systemProxyEnabled: oldRuntime.systemProxyEnabled
                    )
                    if restarted {
                        lastRunningRuntime = oldRuntime
                    } else {
                        await cleanupFailedApply()
                    }
                } catch {
                    appendLog(level: "error", category: "Config", message: "Could not restore previous runtime configuration: \(error.localizedDescription)")
                    await cleanupFailedApply()
                }
                isApplyingRestoredConfiguration = false
            } else if !isShuttingDown {
                if oldRuntime == nil {
                    switch oldNEState {
                    case .needsApproval, .failed(_):
                        networkExtensionState = oldNEState
                        networkExtensionConnectionActive = oldNEConnectionActive
                        networkExtensionStopRetryNeeded = oldNERetry
                    case .inactive:
                        networkExtensionState = .inactive
                        networkExtensionConnectionActive = false
                        networkExtensionStopRetryNeeded = false
                    default:
                        break
                    }
                }
                switch oldCoreState {
                case .failed(let oldMessage):
                    coreState = .failed(oldMessage)
                default:
                    coreState = .stopped
                }
                coreStartedAt = oldCoreStartedAt
            }
            if !isShuttingDown {
                if let error {
                    appendLog(level: "error", category: "Backup", message: "\(message): \(error.localizedDescription)")
                    if showErrorToast { showError(error, prefix: message) }
                } else if showErrorToast {
                    showError(message)
                }
            }
            // Keep the write barrier through rollback runtime restart as well.
            await leaveRestoreMode()
            isReloadingAfterRestore = false
            return false
        }

        // Wait for in-flight profile/proxy work to finish before replacing files. New
        // operations are rejected while isReloadingAfterRestore is set, and operations
        // finishing during this wait abort their applyConfiguration (so they cannot block
        // on this restore's lifecycle task).
        while importingProfile || !updatingProfileUIDs.isEmpty || isUpdatingAllProfiles || isApplyingSystemProxy || isSwitchingProfile {
            if isShuttingDown {
                await leaveRestoreMode()
                isReloadingAfterRestore = false
                return false
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if isShuttingDown {
            await leaveRestoreMode()
            isReloadingAfterRestore = false
            return false
        }
        // Sync the in-memory index with any profile operation that completed while we
        // waited, then snapshot the exact state we are about to replace.
        let syncedProfiles = await profileService.snapshot()
        if isShuttingDown {
            await leaveRestoreMode()
            isReloadingAfterRestore = false
            return false
        }
        profiles = syncedProfiles
        oldProfiles = syncedProfiles
        oldRuntime = lastRunningRuntime
        oldCoreState = coreState
        oldCoreStartedAt = coreStartedAt
        oldCoreVersion = coreVersion
        do {
            snapshot = try RestoreFileSnapshot.capture(paths: paths)
        } catch {
            await leaveRestoreMode()
            isReloadingAfterRestore = false
            if !isShuttingDown { showError(error) }
            return false
        }

        // Tear down TUN first, then the OS proxy and core. Call the proxy service directly
        // so the old in-memory verge.yaml is never written over files being restored.
        if !(await stopNetworkExtensionIfNeeded()) {
            return await restorePreviousState(
                message: "Backup restore failed: could not stop TUN mode",
                error: networkExtensionFailureMessage.map { AppError($0) }
            )
        }
        if isShuttingDown {
            return await restorePreviousState(message: "Restore cancelled", error: nil, showErrorToast: false)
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
                return await restorePreviousState(message: "Backup restore failed", error: error)
            }
        }
        if isShuttingDown {
            return await restorePreviousState(message: "Restore cancelled", error: nil, showErrorToast: false)
        }
        stopStreams()
        pollingTask?.cancel()
        pollingTask = nil
        cachedAPI?.invalidate()
        cachedAPI = nil
        cachedAPISignature = ""
        cachedUnlockService = nil
        cachedUnlockProxySignature = ""
        coreFailureHandled = true
        coreState = .stopping
        await coreManager.stop()
        coreState = .stopped
        coreStartedAt = nil
        lastRunningRuntime = nil
        resetRuntimeState()
        if isShuttingDown {
            return await restorePreviousState(message: "Restore cancelled", error: nil, showErrorToast: false)
        }

        if let fileReplacement {
            do {
                try await fileReplacement()
            } catch {
                return await restorePreviousState(message: "Backup restore failed", error: error)
            }
        }
        if isShuttingDown {
            return await restorePreviousState(message: "Restore cancelled", error: nil, showErrorToast: false)
        }

        var loadedVerge: VergeConfig?
        var loadedClash: ClashConfig?
        var loadedProfiles: ProfileIndex?
        var failedNames: [String] = []
        do {
            loadedVerge = try store.tryLoadVerge()
        } catch {
            vergeLoadFailed = true
            failedNames.append("verge.yaml")
        }
        do {
            loadedClash = try store.tryLoadClash()
        } catch {
            clashLoadFailed = true
            failedNames.append("config.yaml")
        }
        do {
            loadedProfiles = try store.tryLoadProfiles()
        } catch {
            profilesLoadFailed = true
            failedNames.append("profiles.yaml")
        }
        if !failedNames.isEmpty {
            let message = "Restored configuration could not be loaded: \(failedNames.joined(separator: ", "))"
            appendLog(level: "error", category: "Backup", message: message)
            return await restorePreviousState(message: message, error: nil)
        }
        guard var newVerge = loadedVerge, let newClash = loadedClash, loadedProfiles != nil else {
            let message = "Restored configuration could not be loaded"
            return await restorePreviousState(message: message, error: nil)
        }
        // Backups contain connection settings, not credentials: keep the live WebDAV
        // endpoint so the Keychain password is never sent to a host from a backup.
        if newVerge.webdavURL != oldVerge.webdavURL || newVerge.webdavUsername != oldVerge.webdavUsername {
            newVerge.webdavURL = oldVerge.webdavURL
            newVerge.webdavUsername = oldVerge.webdavUsername
            do {
                try store.saveVerge(newVerge)
            } catch {
                return await restorePreviousState(message: "Backup restore failed", error: error)
            }
        }
        if isShuttingDown {
            return await restorePreviousState(message: "Restore cancelled", error: nil, showErrorToast: false)
        }
        let reloadedProfiles = await profileService.reload()
        if isShuttingDown {
            return await restorePreviousState(message: "Restore cancelled", error: nil, showErrorToast: false)
        }

        cachedAPI?.invalidate()
        cachedAPI = nil
        cachedAPISignature = ""
        cachedUnlockService = nil
        cachedUnlockProxySignature = ""
        runtimeControllerHost = nil
        runtimeControllerPort = nil
        verge = newVerge
        clash = newClash
        profiles = reloadedProfiles
        proxyMode = clash.mode
        vergeLoadFailed = false
        clashLoadFailed = false
        profilesLoadFailed = false
        profileUpdateRetryAfter.removeAll()
        profileUpdateFailureCounts.removeAll()
        webDAVBackups = []
        localBackups = backupService.listLocalBackups()
        Localization.shared.setLanguage(verge.language)
        AccentColorResolver.apply(hex: verge.themeSetting.primaryColor)
        applyLogConfiguration(verge)
        refreshLaunchAtLoginState()
        refreshSystemInfo()
        await refreshSystemProxyStatus()
        if isShuttingDown {
            return await restorePreviousState(message: "Restore cancelled", error: nil, showErrorToast: false)
        }
        _ = bumpConfigRevision()
        if currentProfile != nil {
            // Keep the profile write barrier active until the restored configuration
            // has been applied (rendering reads profiles; no suspended update/import may
            // commit files while apply is in flight).
            isApplyingRestoredConfiguration = true
            let applied = await performApplyConfiguration(showErrors: true)
            isApplyingRestoredConfiguration = false
            if applied || isShuttingDown {
                await leaveRestoreMode()
                isReloadingAfterRestore = false
                return applied
            }
            // The restored configuration could not be applied: the restore barrier is
            // still active, so roll back to the pre-restore files and runtime as well.
            return await restorePreviousState(message: "Restored configuration could not be applied", error: nil)
        }
        await leaveRestoreMode()
        isReloadingAfterRestore = false
        coreState = .stopped
        coreStartedAt = nil
        return true
    }

    // MARK: Diagnostics

    private func diagnosticsParameters() -> DiagnosticsParameters {
        let state: String
        switch coreState {
        case .stopped: state = "stopped"
        case .starting: state = "starting"
        case .running: state = "running"
        case .stopping: state = "stopping"
        case .failed(let message): state = "failed: \(message)"
        }
        return DiagnosticsParameters(
            coreVersion: coreVersion.isEmpty ? nil : coreVersion,
            corePath: corePath.isEmpty ? nil : corePath,
            coreState: state,
            profileCount: profiles.userProfiles.count,
            runningMode: networkExtensionState.isActive ? "Sidecar + Network Extension" : "Sidecar"
        )
    }

    func diagnosticsReport() async -> String {
        let params = diagnosticsParameters()
        return await diagnosticsService.makeReportAsync(
            coreVersion: params.coreVersion,
            corePath: params.corePath,
            coreState: params.coreState,
            profileCount: params.profileCount,
            runningMode: params.runningMode
        )
    }

    func copyDiagnostics() {
        let service = diagnosticsService
        let params = diagnosticsParameters()
        Task { @MainActor [weak self] in
            let report = await service.makeReportAsync(
                coreVersion: params.coreVersion,
                corePath: params.corePath,
                coreState: params.coreState,
                profileCount: params.profileCount,
                runningMode: params.runningMode
            )
            guard let self, !self.isShuttingDown else { return }
            self.copyToClipboard(report, toast: Localization.shared.t("native.settings.verge.diagnosticsCopied"))
        }
    }

    func exportDiagnostics() {
        let service = diagnosticsService
        let params = diagnosticsParameters()
        Task { @MainActor [weak self] in
            do {
                let report = await service.makeReportAsync(
                    coreVersion: params.coreVersion,
                    corePath: params.corePath,
                    coreState: params.coreState,
                    profileCount: params.profileCount,
                    runningMode: params.runningMode
                )
                let url = try await service.exportReportAsync(report)
                guard let self, !self.isShuttingDown else { return }
                self.appendLog(level: "info", category: "App", message: "Diagnostics exported to \(url.path)")
                self.showToast(Localization.shared.t("native.settings.verge.diagnosticsExported"), style: .success)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                guard let self, !self.isShuttingDown else { return }
                self.showError(error)
            }
        }
    }
}

private struct DiagnosticsParameters: Sendable {
    let coreVersion: String?
    let corePath: String?
    let coreState: String
    let profileCount: Int
    let runningMode: String
}

/// In-memory snapshot of the configuration files restored by a backup, used to roll back
/// to the pre-restore state if loading or applying the backup fails.
private struct RestoreFileSnapshot {
    static let topLevelNames = ["verge.yaml", "config.yaml", "profiles.yaml", "dns_config.yaml"]
    let topLevel: [String: Data]
    let profileFiles: [String: Data]
    let hadProfilesDirectory: Bool

    static func capture(paths: AppPaths) throws -> RestoreFileSnapshot {
        let fm = FileManager.default
        var topLevel: [String: Data] = [:]
        for name in topLevelNames {
            let url = paths.home.appendingPathComponent(name)
            if let data = try RestoreFileWriter.readRegularFileIfExists(url) {
                topLevel[name] = data
            }
        }
        var profileFiles: [String: Data] = [:]
        let profilesDirectory = paths.profilesDirectory
        var directoryInfo = stat()
        var hadProfiles = false
        if lstat(profilesDirectory.path, &directoryInfo) == 0 {
            let type = directoryInfo.st_mode & 0o170000
            if type == 0o120000 {
                throw AppError("Refusing to snapshot symbolic link: \(profilesDirectory.path)")
            }
            hadProfiles = type == 0o040000
        } else if errno != ENOENT {
            throw AppError("Unable to inspect \(profilesDirectory.path): \(RestoreFileWriter.posixErrorMessage())")
        }
        if hadProfiles {
            let items = try fm.contentsOfDirectory(
                at: profilesDirectory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: []
            )
            for item in items {
                guard ConfigStore.isSafeProfileFileName(item.lastPathComponent) else { continue }
                if let data = try RestoreFileWriter.readRegularFileIfExists(item) {
                    profileFiles[item.lastPathComponent] = data
                }
            }
        }
        return RestoreFileSnapshot(topLevel: topLevel, profileFiles: profileFiles, hadProfilesDirectory: hadProfiles)
    }

    private static func validateRestoreTargets(paths: AppPaths) throws {
        var info = stat()
        if lstat(paths.home.path, &info) == 0 {
            let type = info.st_mode & 0o170000
            if type == 0o120000 {
                throw AppError("Refusing to restore through symbolic link: \(paths.home.path)")
            }
            if type != 0o040000 {
                throw AppError("Expected a directory at \(paths.home.path)")
            }
        } else if errno != ENOENT {
            throw AppError("Unable to inspect \(paths.home.path): \(RestoreFileWriter.posixErrorMessage())")
        }
        for name in topLevelNames {
            let destination = paths.home.appendingPathComponent(name)
            if lstat(destination.path, &info) == 0 {
                let type = info.st_mode & 0o170000
                if type == 0o120000 {
                    throw AppError("Refusing to restore through symbolic link: \(destination.path)")
                }
                guard type == 0o100000 else {
                    throw AppError("Refusing to replace non-regular file: \(destination.path)")
                }
            } else if errno != ENOENT {
                throw AppError("Unable to inspect \(destination.path): \(RestoreFileWriter.posixErrorMessage())")
            }
        }
        if lstat(paths.profilesDirectory.path, &info) == 0 {
            let type = info.st_mode & 0o170000
            if type == 0o120000 {
                throw AppError("Refusing to restore through symbolic link: \(paths.profilesDirectory.path)")
            }
            guard type == 0o040000 else {
                throw AppError("Refusing to replace non-directory: \(paths.profilesDirectory.path)")
            }
        } else if errno != ENOENT {
            throw AppError("Unable to inspect \(paths.profilesDirectory.path): \(RestoreFileWriter.posixErrorMessage())")
        }
    }

    func restore(paths: AppPaths) throws {
        try Self.validateRestoreTargets(paths: paths)
        try RestoreFileWriter.ensureDirectory(paths.home, permissions: 0o700)
        for name in Self.topLevelNames {
            let destination = paths.home.appendingPathComponent(name)
            if let data = topLevel[name] {
                try RestoreFileWriter.atomicWrite(data, to: destination)
            } else {
                try RestoreFileWriter.removeIfExists(destination)
            }
        }
        if hadProfilesDirectory {
            try RestoreFileWriter.removeIfExists(paths.profilesDirectory)
            try RestoreFileWriter.ensureDirectory(paths.profilesDirectory, permissions: 0o700)
            for (name, data) in profileFiles where ConfigStore.isSafeProfileFileName(name) {
                let destination = paths.profilesDirectory.appendingPathComponent(name)
                try RestoreFileWriter.atomicWrite(data, to: destination)
            }
        } else {
            try RestoreFileWriter.removeIfExists(paths.profilesDirectory)
        }
    }
}

/// Permission-safe atomic writes for backup rollback: rejects symlinks, writes with
/// 0600 permissions, and keeps restored directories at 0700.
private enum RestoreFileWriter {
    static func posixErrorMessage(_ code: Int32 = errno) -> String {
        if let message = strerror(code) { return String(cString: message) }
        return "errno \(code)"
    }

    static func ensureDirectory(_ url: URL, permissions: mode_t) throws {
        let path = url.path
        var info = stat()
        if lstat(path, &info) == 0 {
            let type = info.st_mode & 0o170000
            if type == 0o120000 {
                throw AppError("Refusing to use symbolic link as directory: \(path)")
            }
            guard type == 0o040000 else {
                throw AppError("Expected a directory at \(path)")
            }
        } else if errno != ENOENT {
            throw AppError("Unable to inspect \(path): \(posixErrorMessage())")
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var after = stat()
        guard lstat(path, &after) == 0, (after.st_mode & 0o170000) == 0o040000 else {
            throw AppError("Refusing to use non-directory at \(path)")
        }
        guard chmod(path, permissions) == 0 else {
            throw AppError("Unable to set permissions on \(path): \(posixErrorMessage())")
        }
    }

    static func validateRegularOrMissing(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            let type = info.st_mode & 0o170000
            if type == 0o120000 {
                throw AppError("Refusing to write through symbolic link: \(url.path)")
            }
            guard type == 0o100000 else {
                throw AppError("Refusing to replace non-regular file: \(url.path)")
            }
        } else if errno != ENOENT {
            throw AppError("Unable to inspect \(url.path): \(posixErrorMessage())")
        }
    }

    static func readRegularFileIfExists(_ url: URL) throws -> Data? {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            let type = info.st_mode & 0o170000
            if type == 0o120000 {
                throw AppError("Refusing to read symbolic link: \(url.path)")
            }
            if type != 0o100000 { return nil }
            return try Data(contentsOf: url)
        }
        if errno == ENOENT { return nil }
        throw AppError("Unable to inspect \(url.path): \(posixErrorMessage())")
    }

    static func removeIfExists(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            let type = info.st_mode & 0o170000
            if type == 0o120000 {
                throw AppError("Refusing to remove symbolic link: \(url.path)")
            }
            try FileManager.default.removeItem(at: url)
        } else if errno != ENOENT {
            throw AppError("Unable to inspect \(url.path): \(posixErrorMessage())")
        }
    }

    static func atomicWrite(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try ensureDirectory(parent, permissions: 0o700)
        try validateRegularOrMissing(url)
        var descriptor: Int32 = -1
        var tempURL: URL?
        for _ in 0..<16 {
            let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let candidate = parent.appendingPathComponent(".\(url.lastPathComponent).restore-\(getpid())-\(suffix)")
            let opened = open(candidate.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            if opened >= 0 {
                descriptor = opened
                tempURL = candidate
                break
            }
            if errno == EEXIST { continue }
            throw AppError("Unable to create temporary restore file for \(url.lastPathComponent): \(posixErrorMessage())")
        }
        guard descriptor >= 0, let temp = tempURL else {
            throw AppError("Unable to create temporary restore file for \(url.lastPathComponent)")
        }
        var committed = false
        defer {
            if descriptor >= 0 { _ = close(descriptor) }
            if !committed { _ = unlink(temp.path) }
        }
        guard fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw AppError("Unable to set temporary restore file permissions: \(posixErrorMessage())")
        }
        try data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = write(descriptor, baseAddress.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw AppError("Unable to write temporary restore file: \(posixErrorMessage())")
                }
                if written == 0 {
                    throw AppError("Unable to write temporary restore file: short write")
                }
                offset += written
            }
        }
        guard fsync(descriptor) == 0 else {
            throw AppError("Unable to flush temporary restore file: \(posixErrorMessage())")
        }
        let closeResult = close(descriptor)
        descriptor = -1
        guard closeResult == 0 else {
            throw AppError("Unable to close temporary restore file: \(posixErrorMessage())")
        }
        // Re-check the destination in case it became a symlink while writing.
        try validateRegularOrMissing(url)
        guard rename(temp.path, url.path) == 0 else {
            throw AppError("Unable to replace \(url.lastPathComponent): \(posixErrorMessage())")
        }
        committed = true
        let directoryFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if directoryFD >= 0 {
            _ = fsync(directoryFD)
            _ = close(directoryFD)
        }
    }
}
