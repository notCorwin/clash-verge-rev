import Foundation
import ClashVergeCore

extension AppModel {
    // MARK: Proxies

    func refreshProxies(silent: Bool = false) async {
        guard isCoreRunning, !isShuttingDown else {
            if !silent && !isShuttingDown {
                showToast(Localization.shared.t("native.core.notRunning"), style: .warning)
            }
            return
        }
        let generation = runtimeGeneration
        let profileUID = currentProfile?.uid
        let client = api
        proxyRefreshSequence &+= 1
        let sequence = proxyRefreshSequence
        do {
            let proxies = try await client.proxies()
            guard !isShuttingDown, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            let fetchedProviders = try? await client.proxyProviders()
            guard !isShuttingDown, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            guard sequence >= lastAppliedProxyRefreshSequence else { return }
            lastAppliedProxyRefreshSequence = sequence
            let providers = fetchedProviders ?? proxySnapshot.providers
            let groups = proxies.values
                .filter { $0.all != nil && $0.hidden != true }
                .sorted { lhs, rhs in
                    if lhs.name == "GLOBAL" { return false }
                    if rhs.name == "GLOBAL" { return true }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
            var snapshot = ProxyViewSnapshot()
            snapshot.proxies = proxies
            snapshot.groups = groups
            snapshot.providers = providers
            proxySnapshot = snapshot
            // Refresh all derived delays in one publish so large groups do not trigger hundreds of view updates.
            var delays = proxyDelays
            for (name, node) in proxies {
                if let delay = node.latestDelay, delay > 0 {
                    switch delays[name] {
                    case .none, .idle, .success:
                        delays[name] = .success(delay)
                    default:
                        break
                    }
                }
            }
            if delays != proxyDelays { proxyDelays = delays }
        } catch {
            if !silent, !isShuttingDown { showError(error) }
        }
    }

    func selectProxy(group: String, nodeName: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        guard isCoreRunning, !isShuttingDown, !isReloadingAfterRestore else {
            if !isShuttingDown {
                showToast(Localization.shared.t("native.core.notRunning"), style: .warning)
            }
            return false
        }
        guard let profile = currentProfile,
              let groupNode = proxySnapshot.proxies[group],
              let members = groupNode.all,
              members.contains(nodeName) else {
            return false
        }
        let generation = runtimeGeneration
        let profileUID = profile.uid
        let client = api
        do {
            try await client.selectProxy(group: group, name: nodeName)
            guard !isReloadingAfterRestore, !isShuttingDown, !hasConfigLoadFailure,
                  isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return false }
            let latestGroup = proxySnapshot.proxies[group] ?? groupNode
            var snapshot = proxySnapshot
            snapshot.proxies[group] = ProxyNode(
                name: latestGroup.name,
                type: latestGroup.type,
                now: nodeName,
                all: latestGroup.all,
                history: latestGroup.history,
                alive: latestGroup.alive,
                hidden: latestGroup.hidden,
                icon: latestGroup.icon,
                testUrl: latestGroup.testUrl,
                udp: latestGroup.udp,
                xudp: latestGroup.xudp
            )
            proxySnapshot = snapshot
            if let updated = try? await profileService.recordSelection(uid: profileUID, group: group, node: nodeName) {
                guard !isReloadingAfterRestore, !isShuttingDown, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return true }
                profiles = updated
            }
            if verge.autoCloseConnection {
                await closeAllConnections(showToast: false)
            }
            guard !isReloadingAfterRestore, !isShuttingDown, runtimeGeneration == generation else { return true }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
                await self.refreshProxies(silent: true)
            }
            return true
        } catch {
            if !isShuttingDown { showError(error) }
            return false
        }
    }

    func latencyTestURL() -> String {
        let configured = verge.defaultLatencyTest.trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? ClashDefaults.latencyTestURL : configured
    }

    func latencyTimeout() -> Int {
        max(500, verge.defaultLatencyTimeout)
    }

    func testDelay(name: String, url: String? = nil, timeout: Int? = nil) async {
        guard isCoreRunning, !isShuttingDown else { return }
        if case .testing = proxyDelays[name] { return }
        let profileUID = currentProfile?.uid
        let generation = runtimeGeneration
        proxyDelays[name] = .testing
        let target = url ?? latencyTestURL()
        let limit = timeout ?? latencyTimeout()
        let result: DelayState
        do {
            let delay = try await api.delay(for: name, url: target, timeout: limit)
            result = delay > 0 ? .success(delay) : .timeout
        } catch let error as MihomoAPIError {
            if error.isTimeout {
                result = .timeout
            } else if case .httpStatus(let code, let message) = error, code == 503 || code == 504 || message.lowercased().contains("timeout") {
                result = .timeout
            } else {
                result = .failed(error.localizedDescription)
            }
        } catch {
            result = .failed(error.localizedDescription)
        }
        // Ignore results from a previous core/profile session or generation.
        guard !isShuttingDown, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
        proxyDelays[name] = result
    }

    private func isBuiltInPolicy(_ name: String) -> Bool {
        let upper = name.uppercased()
        return upper == "DIRECT" || upper == "COMPATIBLE" || upper.hasPrefix("REJECT") || upper.hasPrefix("PASS")
    }

    func testGroupDelays(groupName: String) async {
        guard isCoreRunning, !isShuttingDown else {
            if !isShuttingDown {
                showToast(Localization.shared.t("native.core.notRunning"), style: .warning)
            }
            return
        }
        guard !testingGroups.contains(groupName), let group = proxySnapshot.groups.first(where: { $0.name == groupName }) else { return }
        let members = (group.all ?? []).filter { member in
            guard let node = proxySnapshot.proxies[member] else { return false }
            return node.all == nil && !isBuiltInPolicy(member)
        }
        guard !members.isEmpty else { return }
        testingGroups.insert(groupName)
        defer { testingGroups.remove(groupName) }
        await testDelaysConcurrently(names: members, batchSize: 6)
    }

    func testAllProxies() async {
        guard isCoreRunning, !isShuttingDown else {
            if !isShuttingDown {
                showToast(Localization.shared.t("native.core.notRunning"), style: .warning)
            }
            return
        }
        guard !testingAllProxies else { return }
        let names = proxySnapshot.proxies.values.filter { node in
            node.all == nil && !isBuiltInPolicy(node.name)
        }.map(\.name)
        guard !names.isEmpty else { return }
        testingAllProxies = true
        defer { testingAllProxies = false }
        await testDelaysConcurrently(names: names, batchSize: 8)
    }

    private func testDelaysConcurrently(names: [String], batchSize: Int) async {
        var index = 0
        while index < names.count {
            if isShuttingDown || !isCoreRunning { break }
            let batch = Array(names[index..<min(index + batchSize, names.count)])
            await withTaskGroup(of: Void.self) { group in
                for name in batch {
                    group.addTask { @MainActor [weak self] in
                        await self?.testDelay(name: name)
                    }
                }
                await group.waitForAll()
            }
            index += batchSize
        }
    }

    // MARK: Proxy providers

    @discardableResult
    func updateProvider(name: String) async -> Bool {
        guard isCoreRunning, !isShuttingDown, !isReloadingAfterRestore, !updatingProviders.contains(name) else { return false }
        updatingProviders.insert(name)
        defer { updatingProviders.remove(name) }
        let generation = runtimeGeneration
        let profileUID = currentProfile?.uid
        let client = api
        do {
            try await client.updateProxyProvider(name: name)
            guard !isShuttingDown, !isReloadingAfterRestore, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return false }
            await refreshProxies(silent: true)
            guard !isShuttingDown, !isReloadingAfterRestore, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return false }
            showToast(Localization.shared.t("native.proxies.providers.updated"), style: .success, duration: 1.8)
            return true
        } catch {
            if !isShuttingDown { showError(error) }
            return false
        }
    }

    func healthCheckProvider(name: String) async {
        guard isCoreRunning, !isShuttingDown, !isReloadingAfterRestore, !updatingProviders.contains(name) else { return }
        updatingProviders.insert(name)
        defer { updatingProviders.remove(name) }
        let generation = runtimeGeneration
        let profileUID = currentProfile?.uid
        let client = api
        do {
            try await client.healthCheckProxyProvider(name: name, url: latencyTestURL(), timeout: latencyTimeout())
            guard !isShuttingDown, !isReloadingAfterRestore, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            await refreshProxies(silent: true)
        } catch {
            if !isShuttingDown, !isReloadingAfterRestore, runtimeGeneration == generation, currentProfile?.uid == profileUID {
                showError(error)
            }
        }
    }

    func updateAllProviders() async {
        let names = proxySnapshot.providers.map(\.name)
        guard !names.isEmpty else {
            showToast(Localization.shared.t("proxies.feedback.notifications.provider.none"), style: .info)
            return
        }
        var failures = 0
        for name in names where !updatingProviders.contains(name) {
            if isShuttingDown || isReloadingAfterRestore { return }
            if !(await updateProvider(name: name)) { failures += 1 }
        }
        guard !isShuttingDown else { return }
        if failures == 0 {
            showToast(Localization.shared.t("proxies.feedback.notifications.provider.allUpdated"), style: .success)
        } else {
            showToast(
                providerUpdateFailureMessage(failures: failures, domain: "proxies"),
                style: .warning,
                duration: 4
            )
        }
    }

    /// Readable localized count for provider update failures instead of a bare digit
    /// passed into the generic "Update failed: {{message}}" template.
    private func providerUpdateFailureMessage(failures: Int, domain: String) -> String {
        let key = "native.profiles.providerUpdateFailedCount"
        let localized = Localization.shared.t(key, [
            "count": "\(failures)",
            "message": "\(failures)",
        ])
        if localized != key, localized != "providerUpdateFailedCount", !localized.isEmpty {
            return localized
        }
        let chinese = Localization.shared.language.hasPrefix("zh")
        return chinese ? "\(failures) 个提供商更新失败" : "\(failures) provider(s) failed to update"
    }

    // MARK: Rules

    func refreshRules(silent: Bool = false) async {
        guard isCoreRunning, !isShuttingDown else { return }
        let generation = runtimeGeneration
        let profileUID = currentProfile?.uid
        let client = api
        rulesRefreshSequence &+= 1
        let sequence = rulesRefreshSequence
        do {
            let fetchedRules = try await client.rules()
            guard !isShuttingDown, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            let fetchedProviders = try? await client.ruleProviders()
            guard !isShuttingDown, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            guard sequence >= lastAppliedRulesRefreshSequence else { return }
            lastAppliedRulesRefreshSequence = sequence
            rules = fetchedRules
            ruleProviders = fetchedProviders ?? ruleProviders
        } catch {
            if !silent, !isShuttingDown { showError(error) }
        }
    }

    func refreshRuleProviders() async {
        guard isCoreRunning, !isShuttingDown else { return }
        let generation = runtimeGeneration
        let profileUID = currentProfile?.uid
        let client = api
        do {
            let providers = try await client.ruleProviders()
            guard !isShuttingDown, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            ruleProviders = providers
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    @discardableResult
    func updateRuleProvider(name: String) async -> Bool {
        guard isCoreRunning, !isShuttingDown, !isReloadingAfterRestore, !updatingRuleProviders.contains(name) else { return false }
        updatingRuleProviders.insert(name)
        defer { updatingRuleProviders.remove(name) }
        let generation = runtimeGeneration
        let profileUID = currentProfile?.uid
        let client = api
        do {
            try await client.updateRuleProvider(name: name)
            guard !isShuttingDown, !isReloadingAfterRestore, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return false }
            await refreshRuleProviders()
            await refreshRules(silent: true)
            guard !isShuttingDown, !isReloadingAfterRestore, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return false }
            showToast(Localization.shared.t("rules.feedback.notifications.provider.updateSuccess", ["name": name]), style: .success, duration: 2)
            return true
        } catch {
            if !isShuttingDown, !isReloadingAfterRestore {
                showError(Localization.shared.t("rules.feedback.notifications.provider.updateFailed", [
                    "name": name,
                    "message": error.localizedDescription,
                ]))
            }
            return false
        }
    }

    func updateAllRuleProviders() async {
        let names = ruleProviders.map(\.name)
        guard !names.isEmpty else {
            showToast(Localization.shared.t("rules.feedback.notifications.provider.none"), style: .info)
            return
        }
        var failures = 0
        for name in names where !updatingRuleProviders.contains(name) {
            if isShuttingDown || isReloadingAfterRestore { return }
            if !(await updateRuleProvider(name: name)) { failures += 1 }
        }
        guard !isShuttingDown else { return }
        if failures == 0 {
            showToast(Localization.shared.t("rules.feedback.notifications.provider.allUpdated"), style: .success)
        } else {
            showToast(
                providerUpdateFailureMessage(failures: failures, domain: "rules"),
                style: .warning,
                duration: 4
            )
        }
    }

    // MARK: Connections

    func closeConnection(id: String) async {
        guard isCoreRunning, !isShuttingDown else { return }
        let generation = runtimeGeneration
        let profileUID = currentProfile?.uid
        let client = api
        do {
            try await client.closeConnection(id: id)
            guard !isShuttingDown, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            connections = ConnectionsSnapshot(
                downloadTotal: connections.downloadTotal,
                uploadTotal: connections.uploadTotal,
                connections: connections.connections.filter { $0.id != id }
            )
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    func closeAllConnections(showToast: Bool = true) async {
        guard isCoreRunning, !isShuttingDown else { return }
        let generation = runtimeGeneration
        let profileUID = currentProfile?.uid
        let client = api
        do {
            try await client.closeAllConnections()
            guard !isShuttingDown, isCoreRunning, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            connections = ConnectionsSnapshot(downloadTotal: connections.downloadTotal, uploadTotal: connections.uploadTotal, connections: [])
            if showToast { self.showToast(Localization.shared.t("shared.actions.closeAll"), style: .success, duration: 1.5) }
        } catch {
            if showToast, !isShuttingDown { showError(error) }
        }
    }

    func updateGeoData() async {
        guard isCoreRunning, !isShuttingDown else {
            if !isShuttingDown {
                showToast(Localization.shared.t("native.core.notRunning"), style: .warning)
            }
            return
        }
        let generation = runtimeGeneration
        let profileUID = currentProfile?.uid
        let client = api
        do {
            try await client.updateGeo()
            guard !isShuttingDown, runtimeGeneration == generation, currentProfile?.uid == profileUID else { return }
            showToast(Localization.shared.t("settings.feedback.notifications.clash.geoDataUpdated"), style: .success)
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }
}
