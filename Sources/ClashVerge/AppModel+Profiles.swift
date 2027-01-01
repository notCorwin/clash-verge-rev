import AppKit
import Foundation
import ClashVergeCore

extension AppModel {
    // MARK: Import arbitration

    /// Waits for any in-progress import instead of dropping a new deep link or file open.
    func beginProfileImport() async -> Bool {
        while importingProfile {
            if isShuttingDown || isReloadingAfterRestore || hasConfigLoadFailure { return false }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.importWaiters.append(continuation)
            }
        }
        if isShuttingDown || isReloadingAfterRestore || hasConfigLoadFailure { return false }
        importingProfile = true
        return true
    }

    func endProfileImport() {
        importingProfile = false
        let waiters = importWaiters
        importWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func wakeImportWaiters() {
        let waiters = importWaiters
        importWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func isRestoreInProgressError(_ error: Error) -> Bool {
        guard let profileError = error as? ProfileServiceError else { return false }
        return profileError == .restoreInProgress
    }

    // MARK: Import & create

    @discardableResult
    func importRemoteProfile(
        url: String,
        name: String? = nil,
        desc: String? = nil,
        option: ProfileOption? = nil,
        useClashProxy: Bool = false,
        autoApplyIfEmpty: Bool = true
    ) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        guard await beginProfileImport() else { return false }
        defer { endProfileImport() }
        let wasEmpty = currentProfile == nil
        let localProxy: (host: String, port: Int)? = (useClashProxy && isCoreRunning) ? ("127.0.0.1", clash.mixedPort) : nil
        do {
            let item = try await profileService.importRemote(urlString: url, name: name, desc: desc, option: option, localProxy: localProxy)
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            profiles = await profileService.snapshot()
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            appendLog(level: "info", category: "Profile", message: "Imported subscription \(item.name)")
            showToast(Localization.shared.t("native.profiles.imported"), style: .success)
            if wasEmpty && autoApplyIfEmpty {
                _ = await applyConfiguration()
            }
            return true
        } catch {
            if !isShuttingDown, !isReloadingAfterRestore, !isRestoreInProgressError(error) {
                showError(error, prefix: Localization.shared.t("profiles.page.feedback.errors.importFailed"))
            }
            return false
        }
    }

    /// Imports a deep-link subscription without automatically applying/starting it
    /// when it is the first profile. The caller confirms before applying.
    @discardableResult
    func importDeepLink(
        _ url: String,
        name: String? = nil,
        desc: String? = nil,
        option: ProfileOption? = nil,
        useClashProxy: Bool = false
    ) async -> Bool {
        await importRemoteProfile(
            url: url,
            name: name,
            desc: desc,
            option: option,
            useClashProxy: useClashProxy,
            autoApplyIfEmpty: false
        )
    }

    @discardableResult
    func importLocalProfile(from fileURL: URL) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        guard await beginProfileImport() else { return false }
        defer { endProfileImport() }
        let wasEmpty = currentProfile == nil
        do {
            let item = try await profileService.importLocal(fileURL: fileURL)
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            profiles = await profileService.snapshot()
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            appendLog(level: "info", category: "Profile", message: "Imported local profile \(item.name)")
            showToast(Localization.shared.t("native.profiles.imported"), style: .success)
            if wasEmpty { _ = await applyConfiguration() }
            return true
        } catch {
            if !isShuttingDown, !isReloadingAfterRestore, !isRestoreInProgressError(error) {
                showError(error, prefix: Localization.shared.t("profiles.page.feedback.errors.importFailed"))
            }
            return false
        }
    }

    @discardableResult
    func createLocalProfile(name: String, contents: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        guard await beginProfileImport() else { return false }
        defer { endProfileImport() }
        let wasEmpty = currentProfile == nil
        do {
            let item = try await profileService.createLocal(name: name, contents: contents)
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            profiles = await profileService.snapshot()
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            appendLog(level: "info", category: "Profile", message: "Created local profile \(item.name)")
            showToast(Localization.shared.t("native.profiles.created"), style: .success)
            if wasEmpty { _ = await applyConfiguration() }
            return true
        } catch {
            if !isShuttingDown, !isReloadingAfterRestore, !isRestoreInProgressError(error) {
                showError(error, prefix: Localization.shared.t("profiles.page.feedback.errors.createFailed"))
            }
            return false
        }
    }

    // MARK: Activation

    @discardableResult
    func activateProfile(uid: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        guard !isSwitchingProfile else { return false }
        guard profiles.current != uid else { return true }
        isSwitchingProfile = true
        activatingProfileUID = uid
        defer {
            isSwitchingProfile = false
            activatingProfileUID = nil
        }
        let previousUID = profiles.current
        let previousProfiles = profiles
        do {
            profiles = try await profileService.setCurrent(uid: uid)
        } catch {
            if !isShuttingDown, !isRestoreInProgressError(error) { showError(error) }
            return false
        }
        guard !isShuttingDown, !isReloadingAfterRestore, profiles.current == uid else { return false }
        appendLog(level: "info", category: "Profile", message: "Activating profile \(currentProfile?.name ?? uid)")
        let ok = await applyConfiguration()
        if isReloadingAfterRestore || isShuttingDown { return false }
        guard profiles.current == uid else { return false }
        if !ok, let previousUID, previousUID != uid {
            if profiles.current == uid {
                if let restored = try? await profileService.setCurrent(uid: previousUID) {
                    profiles = restored
                }
            }
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            _ = await applyConfiguration(showErrors: false)
            return false
        }
        if ok {
            proxyDelays = [:]
            showToast(Localization.shared.t("profiles.page.feedback.notifications.profileSwitched"), style: .success)
            await refreshProxies(silent: true)
        } else if profiles.current == uid {
            // Applying the new profile failed and the previous profile could not be restored.
            profiles = previousProfiles
        }
        return ok
    }

    // MARK: Update

    private func recordProfileUpdateFailure(uid: String, now: Date = Date()) {
        let failures = (profileUpdateFailureCounts[uid] ?? 0) + 1
        profileUpdateFailureCounts[uid] = failures
        let base: TimeInterval = 5 * 60
        let exponent = min(failures - 1, 8)
        let delay = min(base * pow(2.0, Double(exponent)), 24 * 3600)
        profileUpdateRetryAfter[uid] = now.addingTimeInterval(delay)
    }

    private func clearProfileUpdateFailure(uid: String) {
        profileUpdateRetryAfter.removeValue(forKey: uid)
        profileUpdateFailureCounts.removeValue(forKey: uid)
    }

    func updateProfile(uid: String, viaProxy: Bool = false) async {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore { return }
        guard !updatingProfileUIDs.contains(uid) else { return }
        updatingProfileUIDs.insert(uid)
        defer { updatingProfileUIDs.remove(uid) }
        let item = profiles.item(uid: uid)
        let useProxy = viaProxy || item?.option?.selfProxy == true
        let localProxy: (host: String, port: Int)? = (useProxy && isCoreRunning) ? ("127.0.0.1", clash.mixedPort) : nil
        do {
            let updated = try await profileService.updateRemote(uid: uid, localProxy: localProxy)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            clearProfileUpdateFailure(uid: uid)
            profiles = await profileService.snapshot()
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            appendLog(level: "info", category: "Profile", message: "Updated profile \(updated.name)")
            showToast(Localization.shared.t("native.profiles.updated"), style: .success)
            if profiles.current == uid {
                _ = await applyConfiguration()
            }
        } catch {
            if isRestoreInProgressError(error) { return }
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            recordProfileUpdateFailure(uid: uid)
            showError(error, prefix: Localization.shared.t("profiles.page.feedback.errors.updateFailed"))
        }
    }

    func updateAllProfiles(viaProxy: Bool = false) async {
        if rejectIfConfigLoadFailed() { return }
        guard !isUpdatingAllProfiles, !isShuttingDown, !isReloadingAfterRestore else { return }
        isUpdatingAllProfiles = true
        defer { isUpdatingAllProfiles = false }
        let remote = profiles.userProfiles.filter { $0.type == .remote }
        var failures = 0
        var currentUpdated = false
        for item in remote {
            if isShuttingDown || isReloadingAfterRestore { break }
            if updatingProfileUIDs.contains(item.uid) { continue }
            updatingProfileUIDs.insert(item.uid)
            let useProxy = viaProxy || item.option?.selfProxy == true
            let localProxy: (host: String, port: Int)? = (useProxy && isCoreRunning) ? ("127.0.0.1", clash.mixedPort) : nil
            do {
                _ = try await profileService.updateRemote(uid: item.uid, localProxy: localProxy)
                if isShuttingDown || isReloadingAfterRestore {
                    updatingProfileUIDs.remove(item.uid)
                    break
                }
                clearProfileUpdateFailure(uid: item.uid)
                if profiles.current == item.uid { currentUpdated = true }
            } catch {
                if isShuttingDown || isReloadingAfterRestore || isRestoreInProgressError(error) {
                    updatingProfileUIDs.remove(item.uid)
                    break
                }
                failures += 1
                recordProfileUpdateFailure(uid: item.uid)
                appendLog(level: "error", category: "Profile", message: "Update failed for \(item.name): \(error.localizedDescription)")
            }
            updatingProfileUIDs.remove(item.uid)
        }
        guard !isShuttingDown, !isReloadingAfterRestore else { return }
        profiles = await profileService.snapshot()
        guard !isShuttingDown, !isReloadingAfterRestore else { return }
        if currentUpdated { _ = await applyConfiguration() }
        guard !isShuttingDown else { return }
        if failures == 0 {
            showToast(Localization.shared.t("shared.feedback.notifications.saved"), style: .success)
        } else {
            showToast(Localization.shared.t("native.profiles.updateFailed", ["count": "\(failures)"]), style: .warning, duration: 4)
        }
    }

    // MARK: Delete & reorder

    func deleteProfile(uid: String) async {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore || isSwitchingProfile || updatingProfileUIDs.contains(uid) { return }
        let wasCurrent = profiles.current == uid
        do {
            let index = try await profileService.delete(uid: uid)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            profiles = index
            clearProfileUpdateFailure(uid: uid)
            appendLog(level: "info", category: "Profile", message: "Deleted profile \(uid)")
            showToast(Localization.shared.t("native.profiles.deleted"), style: .info)
            if wasCurrent {
                if currentProfile != nil {
                    _ = await applyConfiguration()
                } else {
                    await stopCore(disableSystemProxy: true)
                }
            }
        } catch {
            if !isShuttingDown { showError(error, prefix: Localization.shared.t("profiles.page.feedback.errors.deleteFailed")) }
        }
    }

    func moveProfile(uid: String, direction: Int) async {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore { return }
        let users = profiles.userProfiles
        guard let currentIndex = users.firstIndex(where: { $0.uid == uid }) else { return }
        let target = currentIndex + direction
        guard target >= 0, target < users.count else { return }
        do {
            let index = try await profileService.move(uid: uid, toUserIndex: target)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            profiles = index
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    func moveProfile(uid: String, before targetUID: String) async {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore { return }
        do {
            let index = try await profileService.reorder(uid: uid, before: targetUID)
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            profiles = index
        } catch {
            if !isShuttingDown { showError(error) }
        }
    }

    // MARK: Metadata & files

    func patchProfile(uid: String, name: String? = nil, desc: String? = nil, url: String? = nil, option: ProfileOption? = nil) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        if isShuttingDown || isReloadingAfterRestore { return false }
        do {
            _ = try await profileService.patch(uid: uid, name: name, desc: desc, url: url, option: option)
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            profiles = await profileService.snapshot()
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            clearProfileUpdateFailure(uid: uid)
            showToast(Localization.shared.t("shared.feedback.notifications.common.saveSuccess"), style: .success)
            return true
        } catch {
            if !isShuttingDown { showError(error) }
            return false
        }
    }

    func readProfileFile(uid: String) async -> String? {
        try? await profileService.readFile(uid: uid)
    }

    func saveProfileFile(uid: String, contents: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        if isShuttingDown || isReloadingAfterRestore { return false }
        do {
            try await profileService.saveFile(uid: uid, contents: contents)
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            profiles = await profileService.snapshot()
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            appendLog(level: "info", category: "Profile", message: "Saved profile \(uid)")
            if profiles.current == uid {
                return await applyConfiguration()
            }
            return true
        } catch {
            if !isShuttingDown { showError(error, prefix: Localization.shared.t("native.profiles.saveFailed")) }
            return false
        }
    }

    func readRawFile(uid: String) async -> String? {
        try? await profileService.rawFile(uid: uid)
    }

    func saveRawFile(uid: String, contents: String) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        if isShuttingDown || isReloadingAfterRestore { return false }
        do {
            try await profileService.saveRawFile(uid: uid, contents: contents)
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            profiles = await profileService.snapshot()
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            appendLog(level: "info", category: "Profile", message: "Saved extension \(uid)")
            let activeCompanionUIDs = Set(ProfileCompanionKind.allCases.compactMap { kind in
                currentProfile?.option?.companionUID(kind)
            })
            let affectsActive = currentProfile != nil && (uid == "Merge" || uid == "Script" || activeCompanionUIDs.contains(uid))
            if affectsActive {
                let ok = await applyConfiguration()
                if isReloadingAfterRestore || isShuttingDown { return false }
                if !ok { return false }
            }
            if (uid == "Merge" || uid == "Script"), verge.autoBackupOnChange, !isReloadingAfterRestore, !isShuttingDown {
                await createLocalBackup(showToast: false)
            }
            return true
        } catch {
            if !isShuttingDown { showError(error) }
            return false
        }
    }

    func companionUID(profileUID: String, kind: ProfileCompanionKind) async -> String? {
        if rejectIfConfigLoadFailed() { return nil }
        return (try? await profileService.companion(for: profileUID, kind: kind))?.uid
    }

    func globalCompanionUID(_ kind: ProfileCompanionKind) async -> String {
        if rejectIfConfigLoadFailed() { return "" }
        return ((try? await profileService.globalCompanion(kind))?.uid) ?? (kind == .merge ? "Merge" : "Script")
    }

    func fileURL(uid: String) async -> URL? {
        await profileService.fileURL(uid: uid)
    }

    func readRuntimeConfigText() -> String {
        (try? String(contentsOf: paths.runtimeConfigFile, encoding: .utf8)) ?? ""
    }

    func copySubscriptionURL(_ item: ProfileItem) {
        guard let url = item.url, !url.isEmpty else { return }
        copyToClipboard(url, toast: Localization.shared.t("native.profiles.copyUrlSuccess"))
    }

    func revealProfileFile(uid: String) async {
        if let url = await profileService.fileURL(uid: uid) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    // MARK: Scheduler helpers

    func runScheduledProfileUpdates() async {
        guard !hasConfigLoadFailure, !isReloadingAfterRestore, !backupBusy, !isShuttingDown else { return }
        let now = Date()
        let due = await profileService.profilesDueForUpdate(now: now)
        guard !isShuttingDown, !isReloadingAfterRestore, !backupBusy else { return }
        let eligible = due.filter { item in
            guard !updatingProfileUIDs.contains(item.uid) else { return false }
            if let retry = profileUpdateRetryAfter[item.uid], retry > now { return false }
            return true
        }
        guard !eligible.isEmpty else { return }
        var currentUpdated = false
        for item in eligible {
            if isShuttingDown || isReloadingAfterRestore || backupBusy { break }
            updatingProfileUIDs.insert(item.uid)
            let localProxy: (host: String, port: Int)? = (item.option?.selfProxy == true && isCoreRunning) ? ("127.0.0.1", clash.mixedPort) : nil
            do {
                _ = try await profileService.updateRemote(uid: item.uid, localProxy: localProxy)
                if isShuttingDown || isReloadingAfterRestore {
                    updatingProfileUIDs.remove(item.uid)
                    break
                }
                clearProfileUpdateFailure(uid: item.uid)
                appendLog(level: "info", category: "Profile", message: "Auto-updated \(item.name)")
                if item.uid == profiles.current { currentUpdated = true }
            } catch {
                if isShuttingDown || isReloadingAfterRestore || isRestoreInProgressError(error) {
                    updatingProfileUIDs.remove(item.uid)
                    break
                }
                recordProfileUpdateFailure(uid: item.uid)
                appendLog(level: "warning", category: "Profile", message: "Auto-update failed for \(item.name): \(error.localizedDescription)")
            }
            updatingProfileUIDs.remove(item.uid)
        }
        guard !isShuttingDown, !isReloadingAfterRestore else { return }
        profiles = await profileService.snapshot()
        guard !isShuttingDown, !isReloadingAfterRestore else { return }
        if currentUpdated { _ = await applyConfiguration() }
    }

    func runScheduledBackupIfNeeded() async {
        guard verge.enableAutoBackupSchedule, !backupBusy, !isShuttingDown, !isReloadingAfterRestore, !hasConfigLoadFailure else { return }
        // Reserve the busy flag atomically before the first await so manual operations
        // cannot race the scheduled backup.
        backupBusy = true
        defer { backupBusy = false }
        let hours = min(max(1, verge.autoBackupIntervalHours), 168)
        let interval = TimeInterval(hours) * 3600
        let paths = self.paths
        do {
            let record = try await Task.detached(priority: .utility) {
                try BackupService(paths: paths).createAutomaticBackupIfDue(interval: interval)
            }.value
            guard !isShuttingDown, !isReloadingAfterRestore else { return }
            guard let record else { return }
            localBackups = backupService.listLocalBackups()
            appendLog(level: "info", category: "Backup", message: "Scheduled backup created: \(record.filename)")
        } catch {
            if !isShuttingDown {
                appendLog(level: "warning", category: "Backup", message: "Scheduled backup failed: \(error.localizedDescription)")
            }
        }
    }
}
