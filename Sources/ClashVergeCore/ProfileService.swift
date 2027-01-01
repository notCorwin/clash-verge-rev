import Foundation
import Darwin

public enum ProfileServiceError: Error, LocalizedError, Equatable {
    case notFound(String)
    case invalidURL
    case invalidYAML(String)
    case scriptError(String)
    case missingFile(String)
    case missingCompanion(String)
    case restoreInProgress
    case changedDuringUpdate

    public var errorDescription: String? {
        switch self {
        case .notFound(let uid): return "Profile not found: \(uid)"
        case .invalidURL: return "Invalid profile URL. Please enter a URL starting with http:// or https://"
        case .invalidYAML(let message): return "YAML error: \(message)"
        case .scriptError(let message): return message
        case .missingFile(let uid): return "Profile file is missing for \(uid)"
        case .missingCompanion(let kind): return "Missing profile companion: \(kind)"
        case .restoreInProgress: return "A backup restore is in progress"
        case .changedDuringUpdate: return "Profile changed while it was being updated; the stale response was discarded"
        }
    }
}

/// Snapshot of the automatic-update backoff state recorded after a failed refresh.
public struct ProfileUpdateFailure: Equatable, Sendable {
    public let lastAttempt: Date
    public let nextAttempt: Date?
    public let consecutiveFailures: Int

    public init(lastAttempt: Date, nextAttempt: Date?, consecutiveFailures: Int) {
        self.lastAttempt = lastAttempt
        self.nextAttempt = nextAttempt
        self.consecutiveFailures = consecutiveFailures
    }
}

/// Serialises access to `profiles.yaml`, profile files, and subscription refreshes.
public actor ProfileService {
    public nonisolated let paths: AppPaths
    private let store: ConfigStore
    private let fetcher: SubscriptionFetcher
    private var currentIndex: ProfileIndex
    /// Set while a backup restore is replacing files. Actor methods that are already
    /// suspended at a network/validation await re-check this before writing anything.
    private var restoreMode = false

    private struct UpdateFailureState {
        let lastAttempt: Date
        let nextAttempt: Date?
        let consecutiveFailures: Int
    }

    private var updateFailures: [String: UpdateFailureState] = [:]

    public init(store: ConfigStore, fetcher: SubscriptionFetcher = SubscriptionFetcher()) {
        self.store = store
        self.paths = store.paths
        self.fetcher = fetcher
        self.currentIndex = store.loadProfiles()
    }

    /// Barrier: returns after every earlier synchronous actor operation has finished.
    /// Suspended operations observe `restoreMode` when they resume and abort writes.
    public func enterRestoreMode() {
        restoreMode = true
    }

    public func exitRestoreMode() {
        restoreMode = false
    }

    private func ensureWritable() throws {
        if restoreMode { throw ProfileServiceError.restoreInProgress }
    }

    public func snapshot() -> ProfileIndex {
        currentIndex
    }

    public func reload() -> ProfileIndex {
        currentIndex = store.loadProfiles()
        updateFailures.removeAll()
        return currentIndex
    }

    // MARK: Transaction helpers

    /// Saves `profiles.yaml` first and only then publishes the new snapshot in memory.
    private func commitIndex(_ next: ProfileIndex) throws {
        try store.saveProfiles(next)
        currentIndex = next
    }

    /// Writes a profile file and `profiles.yaml` as one transaction. If saving the
    /// index fails, the previous file contents (or absence) are restored.
    private func commitProfileWrite(next: ProfileIndex, file: String, contents: String) throws {
        let fileURL = store.safeProfileURL(named: file)
        let existed = fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let previousData = fileURL.flatMap { try? Data(contentsOf: $0) }
        try store.writeProfileFile(file, contents: contents)
        do {
            try store.saveProfiles(next)
        } catch {
            if let fileURL {
                if existed, let previousData {
                    try? profileSecureAtomicWrite(previousData, to: fileURL)
                } else if !existed {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
            throw error
        }
        currentIndex = next
    }

    private func cleanupFiles(_ files: [String]) {
        for file in files {
            store.deleteProfileFile(file)
        }
    }

    private func resolveLocalProxy(
        _ explicit: (host: String, port: Int)?,
        option: ProfileOption?
    ) -> (host: String, port: Int)? {
        if let explicit { return explicit }
        guard option?.selfProxy == true else { return nil }
        return ("127.0.0.1", store.loadClash().mixedPort)
    }

    private func companionUIDs(referencedBy item: ProfileItem) -> Set<String> {
        guard let option = item.option else { return [] }
        var result = Set<String>()
        for kind in ProfileCompanionKind.allCases {
            if let uid = option.companionUID(kind), !uid.isEmpty {
                result.insert(uid)
            }
        }
        return result
    }

    private func referencedCompanionUIDs(in index: ProfileIndex, excluding excludedUID: String? = nil) -> Set<String> {
        var result = Set<String>()
        for item in index.items where item.uid != excludedUID {
            guard let option = item.option else { continue }
            for kind in ProfileCompanionKind.allCases {
                if let uid = option.companionUID(kind), !uid.isEmpty {
                    result.insert(uid)
                }
            }
        }
        return result
    }

    // MARK: Import and create

    public func importRemote(
        urlString: String,
        name: String? = nil,
        desc: String? = nil,
        option: ProfileOption? = nil,
        localProxy: (host: String, port: Int)? = nil
    ) async throws -> ProfileItem {
        try ensureWritable()
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw ProfileServiceError.invalidURL
        }
        let resolvedLocalProxy = resolveLocalProxy(localProxy, option: option)
        let result = try await fetcher.fetch(urlString: trimmed, option: option, localProxy: resolvedLocalProxy)
        try ensureWritable()
        try validateConfigYAML(result.body)

        var createdCompanions: [ProfileItem] = []
        var createdFiles: [String] = []
        do {
            for kind in ProfileCompanionKind.allCases {
                let companion = try store.makeCompanion(kind)
                createdCompanions.append(companion)
                if let file = companion.file { createdFiles.append(file) }
            }
            let uid = ConfigStore.shortUID(prefix: "R")
            let file = "\(uid).yaml"
            try store.writeProfileFile(file, contents: result.body)
            createdFiles.append(file)

            var resolvedOption = option ?? ProfileOption()
            resolvedOption.merge = createdCompanions.first { $0.type == .merge }?.uid
            resolvedOption.script = createdCompanions.first { $0.type == .script }?.uid
            resolvedOption.rules = createdCompanions.first { $0.type == .rules }?.uid
            resolvedOption.proxies = createdCompanions.first { $0.type == .proxies }?.uid
            resolvedOption.groups = createdCompanions.first { $0.type == .groups }?.uid
            if resolvedOption.timeoutSeconds == nil { resolvedOption.timeoutSeconds = 20 }
            if resolvedOption.allowAutoUpdate == nil { resolvedOption.allowAutoUpdate = true }
            if resolvedOption.updateInterval == nil {
                resolvedOption.updateInterval = result.updateIntervalMinutes.map { min($0, ProfileUpdateLimits.maxIntervalMinutes) }
            }
            if let value = resolvedOption.updateInterval {
                resolvedOption.updateInterval = min(max(0, value), ProfileUpdateLimits.maxIntervalMinutes)
            }

            var item = ProfileItem(uid: uid, type: .remote, name: name?.isEmpty == false ? name! : (result.suggestedName ?? "Remote File"))
            item.file = file
            item.desc = desc
            item.url = trimmed
            item.extra = result.extra
            item.home = result.home
            item.updated = Int(Date().timeIntervalSince1970)
            item.option = resolvedOption

            var next = currentIndex
            next.items.append(contentsOf: createdCompanions)
            next.items.append(item)
            if next.current == nil { next.current = uid }
            try commitIndex(next)
            return item
        } catch {
            cleanupFiles(createdFiles)
            throw error
        }
    }

    public func createLocal(name: String, contents: String? = nil, option: ProfileOption? = nil) throws -> ProfileItem {
        try ensureWritable()
        let body = contents ?? ClashDefaults.itemLocalTemplate
        try validateConfigYAML(body)

        var createdFiles: [String] = []
        do {
            var companions: [ProfileItem] = []
            for kind in ProfileCompanionKind.allCases {
                let companion = try store.makeCompanion(kind)
                companions.append(companion)
                if let file = companion.file { createdFiles.append(file) }
            }
            let uid = ConfigStore.shortUID(prefix: "L")
            let file = "\(uid).yaml"
            try store.writeProfileFile(file, contents: body)
            createdFiles.append(file)

            var resolvedOption = option ?? ProfileOption()
            resolvedOption.merge = companions.first { $0.type == .merge }?.uid
            resolvedOption.script = companions.first { $0.type == .script }?.uid
            resolvedOption.rules = companions.first { $0.type == .rules }?.uid
            resolvedOption.proxies = companions.first { $0.type == .proxies }?.uid
            resolvedOption.groups = companions.first { $0.type == .groups }?.uid

            var item = ProfileItem(uid: uid, type: .local, name: name.isEmpty ? "Local File" : name)
            item.file = file
            item.desc = option == nil ? nil : ""
            item.updated = Int(Date().timeIntervalSince1970)
            item.option = resolvedOption

            var next = currentIndex
            next.items.append(contentsOf: companions)
            next.items.append(item)
            if next.current == nil { next.current = uid }
            try commitIndex(next)
            return item
        } catch {
            cleanupFiles(createdFiles)
            throw error
        }
    }

    public func importLocal(fileURL: URL, name: String? = nil, option: ProfileOption? = nil) throws -> ProfileItem {
        try ensureWritable()
        let source = fileURL.standardizedFileURL
        guard source.pathExtension.lowercased() == "yaml" || source.pathExtension.lowercased() == "yml" else {
            throw ProfileServiceError.invalidYAML("Only YAML Files Supported")
        }
        let body = try String(contentsOf: source, encoding: .utf8)
        let displayName = name?.isEmpty == false ? name! : source.deletingPathExtension().lastPathComponent
        return try createLocal(name: displayName, contents: body, option: option)
    }

    // MARK: Update

    private func recordUpdateFailure(uid: String, at date: Date = Date()) {
        let interval = currentIndex.item(uid: uid)?.option?.updateInterval
        let nextAttempt: Date?
        if let interval, interval > 0 {
            let clamped = min(interval, ProfileUpdateLimits.maxIntervalMinutes)
            nextAttempt = date.addingTimeInterval(TimeInterval(clamped) * 60)
        } else {
            nextAttempt = nil
        }
        let previous = updateFailures[uid]?.consecutiveFailures ?? 0
        updateFailures[uid] = UpdateFailureState(
            lastAttempt: date,
            nextAttempt: nextAttempt,
            consecutiveFailures: previous + 1
        )
    }

    private func isRestoreError(_ error: Error) -> Bool {
        if let serviceError = error as? ProfileServiceError, serviceError == .restoreInProgress {
            return true
        }
        return false
    }

    public func updateRemote(uid: String, localProxy: (host: String, port: Int)? = nil) async throws -> ProfileItem {
        try ensureWritable()
        var attempts = 0
        while true {
            attempts += 1
            guard let index = currentIndex.items.firstIndex(where: { $0.uid == uid }) else {
                throw ProfileServiceError.notFound(uid)
            }
            let item = currentIndex.items[index]
            guard item.type == .remote, let url = item.url, !url.isEmpty else {
                throw ProfileServiceError.invalidURL
            }
            let resolvedLocalProxy = resolveLocalProxy(localProxy, option: item.option)
            let result: SubscriptionResult
            do {
                result = try await fetcher.fetch(urlString: url, option: item.option, localProxy: resolvedLocalProxy)
            } catch {
                if restoreMode || isRestoreError(error) { throw ProfileServiceError.restoreInProgress }
                recordUpdateFailure(uid: uid)
                throw error
            }
            try ensureWritable()
            guard let updatedIndex = currentIndex.items.firstIndex(where: { $0.uid == uid }) else {
                throw ProfileServiceError.notFound(uid)
            }
            let current = currentIndex.items[updatedIndex]
            guard current.type == .remote, let currentURL = current.url, !currentURL.isEmpty else {
                throw ProfileServiceError.invalidURL
            }
            if currentURL != url {
                if attempts >= 3 {
                    throw ProfileServiceError.changedDuringUpdate
                }
                continue
            }
            do {
                try validateConfigYAML(result.body)
                var updated = current
                let file = updated.file ?? "\(uid).yaml"
                updated.file = file
                updated.extra = result.extra ?? updated.extra
                updated.home = result.home ?? updated.home
                updated.updated = Int(Date().timeIntervalSince1970)
                if updated.option == nil { updated.option = ProfileOption() }
                if updated.option?.updateInterval == nil {
                    updated.option?.updateInterval = result.updateIntervalMinutes.map { min($0, ProfileUpdateLimits.maxIntervalMinutes) }
                }
                if updated.option?.timeoutSeconds == nil { updated.option?.timeoutSeconds = 20 }
                if updated.option?.allowAutoUpdate == nil { updated.option?.allowAutoUpdate = true }
                var next = currentIndex
                next.items[updatedIndex] = updated
                try commitProfileWrite(next: next, file: file, contents: result.body)
                updateFailures.removeValue(forKey: uid)
                return updated
            } catch {
                if restoreMode || isRestoreError(error) { throw ProfileServiceError.restoreInProgress }
                recordUpdateFailure(uid: uid)
                throw error
            }
        }
    }

    public func updateAll(localProxy: (host: String, port: Int)? = nil) async -> [String: Result<ProfileItem, Error>] {
        if restoreMode { return [:] }
        var results: [String: Result<ProfileItem, Error>] = [:]
        for item in currentIndex.items where item.type == .remote {
            do {
                let updated = try await updateRemote(uid: item.uid, localProxy: localProxy)
                results[item.uid] = .success(updated)
            } catch {
                results[item.uid] = .failure(error)
            }
        }
        return results
    }

    // MARK: Selection and metadata

    @discardableResult
    public func setCurrent(uid: String) throws -> ProfileIndex {
        try ensureWritable()
        guard let item = currentIndex.item(uid: uid), item.isUserProfile else {
            throw ProfileServiceError.notFound(uid)
        }
        var next = currentIndex
        next.current = uid
        try commitIndex(next)
        return next
    }

    @discardableResult
    public func patch(uid: String, name: String? = nil, desc: String? = nil, url: String? = nil, option: ProfileOption? = nil) throws -> ProfileItem {
        try ensureWritable()
        guard let index = currentIndex.items.firstIndex(where: { $0.uid == uid }) else {
            throw ProfileServiceError.notFound(uid)
        }
        var next = currentIndex
        if let name { next.items[index].name = name }
        if let desc { next.items[index].desc = desc }
        if let url {
            if next.items[index].type == .remote {
                let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let parsed = URL(string: trimmed), let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
                    throw ProfileServiceError.invalidURL
                }
                next.items[index].url = trimmed
            }
        }
        if let option {
            var merged = next.items[index].option ?? ProfileOption()
            if option.userAgent != nil { merged.userAgent = option.userAgent }
            if option.withProxy != nil { merged.withProxy = option.withProxy }
            if option.selfProxy != nil { merged.selfProxy = option.selfProxy }
            if let value = option.updateInterval { merged.updateInterval = min(max(0, value), ProfileUpdateLimits.maxIntervalMinutes) }
            if option.timeoutSeconds != nil { merged.timeoutSeconds = option.timeoutSeconds }
            if option.acceptInvalidCerts != nil { merged.acceptInvalidCerts = option.acceptInvalidCerts }
            if option.allowAutoUpdate != nil { merged.allowAutoUpdate = option.allowAutoUpdate }
            merged.merge = merged.merge ?? option.merge
            merged.script = merged.script ?? option.script
            merged.rules = merged.rules ?? option.rules
            merged.proxies = merged.proxies ?? option.proxies
            merged.groups = merged.groups ?? option.groups
            next.items[index].option = merged
        }
        try commitIndex(next)
        if url != nil || option != nil {
            updateFailures.removeValue(forKey: uid)
        }
        return next.items[index]
    }

    @discardableResult
    public func delete(uid: String) throws -> ProfileIndex {
        try ensureWritable()
        guard let index = currentIndex.items.firstIndex(where: { $0.uid == uid }) else {
            throw ProfileServiceError.notFound(uid)
        }
        let item = currentIndex.items[index]
        guard item.isUserProfile else { throw ProfileServiceError.notFound(uid) }

        let candidateCompanions = companionUIDs(referencedBy: item)
        var next = currentIndex
        next.items.removeAll { $0.uid == uid }
        var filesToDelete: [String] = []
        if let file = item.file { filesToDelete.append(file) }

        let stillReferenced = referencedCompanionUIDs(in: next)
        let globalUIDs: Set<String> = ["Merge", "Script"]
        for companionUID in candidateCompanions {
            guard !globalUIDs.contains(companionUID) else { continue }
            guard !stillReferenced.contains(companionUID) else { continue }
            guard let companionIndex = next.items.firstIndex(where: { $0.uid == companionUID }) else { continue }
            let companion = next.items[companionIndex]
            guard !companion.isUserProfile else { continue }
            if let file = companion.file { filesToDelete.append(file) }
            next.items.remove(at: companionIndex)
        }

        if next.current == uid {
            next.current = next.items.first(where: \.isUserProfile)?.uid
        }
        try commitIndex(next)
        updateFailures.removeValue(forKey: uid)
        for file in filesToDelete { store.deleteProfileFile(file) }
        return next
    }

    @discardableResult
    public func reorder(uid: String, before targetUID: String) throws -> ProfileIndex {
        try ensureWritable()
        var next = currentIndex
        guard let from = next.items.firstIndex(where: { $0.uid == uid }),
              let target = next.items.firstIndex(where: { $0.uid == targetUID }) else {
            return currentIndex
        }
        let item = next.items.remove(at: from)
        let insertion = from < target ? target - 1 : target
        next.items.insert(item, at: min(max(0, insertion), next.items.count))
        try commitIndex(next)
        return next
    }

    @discardableResult
    public func move(uid: String, toUserIndex target: Int) throws -> ProfileIndex {
        try ensureWritable()
        var next = currentIndex
        var users = next.items.filter(\.isUserProfile)
        guard let currentPosition = users.firstIndex(where: { $0.uid == uid }) else {
            throw ProfileServiceError.notFound(uid)
        }
        let clamped = min(max(0, target), users.count - 1)
        guard clamped != currentPosition else { return currentIndex }
        let item = users.remove(at: currentPosition)
        users.insert(item, at: clamped)
        let companions = next.items.filter { !$0.isUserProfile }
        next.items = companions + users
        try commitIndex(next)
        return next
    }

    // MARK: Companions and files

    public func ensureCompanions(for profileUID: String) throws -> ProfileItem {
        try ensureWritable()
        guard let index = currentIndex.items.firstIndex(where: { $0.uid == profileUID }) else {
            throw ProfileServiceError.notFound(profileUID)
        }
        var next = currentIndex
        var item = next.items[index]
        var option = item.option ?? ProfileOption()
        var newItems: [ProfileItem] = []
        var createdFiles: [String] = []
        var changed = false
        do {
            for kind in ProfileCompanionKind.allCases {
                let existingUID = option.companionUID(kind)
                if existingUID == nil || next.item(uid: existingUID ?? "") == nil {
                    let companion = try store.makeCompanion(kind)
                    if let file = companion.file { createdFiles.append(file) }
                    newItems.append(companion)
                    switch kind {
                    case .merge: option.merge = companion.uid
                    case .script: option.script = companion.uid
                    case .rules: option.rules = companion.uid
                    case .proxies: option.proxies = companion.uid
                    case .groups: option.groups = companion.uid
                    }
                    changed = true
                }
            }
            if changed {
                item.option = option
                next.items[index] = item
                next.items.append(contentsOf: newItems)
                try commitIndex(next)
            }
            return next.item(uid: profileUID) ?? item
        } catch {
            cleanupFiles(createdFiles)
            throw error
        }
    }

    public func companion(for profileUID: String, kind: ProfileCompanionKind) throws -> ProfileItem {
        try ensureWritable()
        guard let profile = currentIndex.item(uid: profileUID) else { throw ProfileServiceError.notFound(profileUID) }
        if let uid = profile.option?.companionUID(kind), let existing = currentIndex.item(uid: uid) {
            return existing
        }
        let ensured = try ensureCompanions(for: profileUID)
        guard let uid = ensured.option?.companionUID(kind), let companion = currentIndex.item(uid: uid) else {
            throw ProfileServiceError.missingCompanion(kind.rawValue)
        }
        return companion
    }

    public func globalCompanion(_ kind: ProfileCompanionKind) throws -> ProfileItem {
        try ensureWritable()
        let uid = kind == .merge ? "Merge" : "Script"
        if let existing = currentIndex.item(uid: uid) { return existing }
        let expectedFile = "\(uid).\(kind == .script ? "js" : "yaml")"
        let existedOnDisk = FileManager.default.fileExists(atPath: paths.profileFile(named: expectedFile).path)
        let companion = try store.makeGlobalCompanion(kind)
        var next = currentIndex
        next.items.insert(companion, at: 0)
        do {
            try commitIndex(next)
        } catch {
            if !existedOnDisk, let file = companion.file {
                store.deleteProfileFile(file)
            }
            throw error
        }
        return companion
    }

    public func readFile(uid: String) throws -> String {
        guard let item = currentIndex.item(uid: uid), let file = item.file else {
            throw ProfileServiceError.missingFile(uid)
        }
        do {
            return try store.readProfileFile(file)
        } catch {
            throw ProfileServiceError.missingFile(uid)
        }
    }

    public func saveFile(uid: String, contents: String) throws {
        try ensureWritable()
        guard let index = currentIndex.items.firstIndex(where: { $0.uid == uid }),
              currentIndex.items[index].isUserProfile,
              let file = currentIndex.items[index].file else {
            throw ProfileServiceError.missingFile(uid)
        }
        guard let parsed = try? YAMLValue.parse(contents), parsed.objectValue != nil else {
            throw ProfileServiceError.invalidYAML("Profile must be a YAML mapping")
        }
        var next = currentIndex
        next.items[index].updated = Int(Date().timeIntervalSince1970)
        try commitProfileWrite(next: next, file: file, contents: contents)
    }

    public func rawFile(uid: String) throws -> String {
        guard let item = currentIndex.item(uid: uid), let file = item.file else {
            throw ProfileServiceError.missingFile(uid)
        }
        return (try? store.readProfileFile(file)) ?? ""
    }

    public func fileURL(uid: String) -> URL? {
        guard let file = currentIndex.item(uid: uid)?.file else { return nil }
        return store.safeProfileURL(named: file)
    }

    public func saveRawFile(uid: String, contents: String) throws {
        try ensureWritable()
        guard let index = currentIndex.items.firstIndex(where: { $0.uid == uid }), let file = currentIndex.items[index].file else {
            throw ProfileServiceError.missingFile(uid)
        }
        let type = currentIndex.items[index].type
        switch type {
        case .script:
            do {
                let hasMain = try ConfigRenderer.validateScript(contents)
                guard hasMain else {
                    throw ProfileServiceError.scriptError("Script error: main function not found")
                }
            } catch let error as ProfileServiceError {
                throw error
            } catch {
                throw ProfileServiceError.scriptError(error.localizedDescription)
            }
        case .merge, .rules, .proxies, .groups:
            if !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let parsed = try? YAMLValue.parse(contents), parsed.objectValue != nil {
                // valid mapping
            } else if !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if type == .merge {
                    throw ProfileServiceError.invalidYAML("Merge file must be a YAML mapping")
                }
                // Sequence override files may be empty or contain only comments.
                let meaningful = contents.split(separator: "\n").contains { line in
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    return !trimmed.isEmpty && !trimmed.hasPrefix("#")
                }
                if meaningful { throw ProfileServiceError.invalidYAML("Override file must be a YAML mapping") }
            }
        case .remote, .local:
            guard let parsed = try? YAMLValue.parse(contents), parsed.objectValue != nil else {
                throw ProfileServiceError.invalidYAML("Profile must be a YAML mapping")
            }
        }
        var next = currentIndex
        next.items[index].updated = Int(Date().timeIntervalSince1970)
        try commitProfileWrite(next: next, file: file, contents: contents)
    }

    @discardableResult
    public func recordSelection(uid: String, group: String, node: String) throws -> ProfileIndex {
        try ensureWritable()
        guard let index = currentIndex.items.firstIndex(where: { $0.uid == uid }) else {
            return currentIndex
        }
        var next = currentIndex
        next.items[index].selected[group] = node
        try commitIndex(next)
        return next
    }

    // MARK: Update scheduling

    public func updateFailure(for uid: String) -> ProfileUpdateFailure? {
        guard let state = updateFailures[uid] else { return nil }
        return ProfileUpdateFailure(
            lastAttempt: state.lastAttempt,
            nextAttempt: state.nextAttempt,
            consecutiveFailures: state.consecutiveFailures
        )
    }

    public func clearUpdateFailure(for uid: String) {
        updateFailures.removeValue(forKey: uid)
    }

    public func nextUpdateDate(for item: ProfileItem) -> Date? {
        guard item.type == .remote,
              item.option?.allowAutoUpdate ?? true,
              let interval = item.option?.updateInterval, interval > 0,
              let updated = item.updated else { return nil }
        let clamped = min(interval, ProfileUpdateLimits.maxIntervalMinutes)
        let scheduled = Date(timeIntervalSince1970: TimeInterval(updated) + TimeInterval(clamped) * 60)
        if let failure = updateFailures[item.uid], let nextAttempt = failure.nextAttempt {
            return max(scheduled, nextAttempt)
        }
        return scheduled
    }

    /// Next time the scheduler may attempt an update, including failure backoff.
    public func nextAttemptDate(for item: ProfileItem) -> Date? {
        if let failure = updateFailures[item.uid], let nextAttempt = failure.nextAttempt {
            return nextAttempt
        }
        return nextUpdateDate(for: item)
    }

    public func profilesDueForUpdate(now: Date = Date()) -> [ProfileItem] {
        if restoreMode { return [] }
        return currentIndex.items.filter { item in
            guard let next = nextUpdateDate(for: item) else { return false }
            return next <= now
        }
    }

    private func validateConfigYAML(_ body: String) throws {
        guard let parsed = try? YAMLValue.parse(body), let object = parsed.objectValue else {
            throw ProfileServiceError.invalidYAML("Subscription did not return a YAML mapping")
        }
        let hasProxyMaterial = object["proxies"] != nil || object["proxy-providers"] != nil
        let hasRules = object["rules"] != nil || object["rule-providers"] != nil
        if !hasProxyMaterial && !hasRules {
            throw ProfileServiceError.invalidYAML("Subscription contains neither proxies nor rules")
        }
    }
}

/// Atomic, owner-only rollback write mirroring ConfigStore's secure writer.
private func profileSecureAtomicWrite(_ data: Data, to url: URL) throws {
    let parent = url.deletingLastPathComponent()
    try SecureFileSystem.ensureDirectory(parent, permissions: 0o700)
    let targetPath = url.path

    func posixMessage(_ code: Int32) -> String {
        if let message = strerror(code) {
            return String(cString: message)
        }
        return "errno \(code)"
    }

    func validateTarget() throws {
        var info = stat()
        if lstat(targetPath, &info) == 0 {
            let type = info.st_mode & 0o170000
            if type == 0o120000 {
                throw AppError("Refusing to write through symbolic link: \(targetPath)")
            }
            if type != 0o100000 {
                throw AppError("Refusing to replace non-regular file: \(targetPath)")
            }
        } else if errno != ENOENT {
            throw AppError("Unable to inspect \(targetPath): \(posixMessage(errno))")
        }
    }

    try validateTarget()
    let baseName = url.lastPathComponent
    var tempURL: URL?
    var descriptor: Int32 = -1
    for _ in 0..<16 {
        let candidate = parent.appendingPathComponent(
            ".\(baseName).tmp-\(getpid())-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        )
        let opened = open(candidate.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        if opened >= 0 {
            descriptor = opened
            tempURL = candidate
            break
        }
        if errno == EEXIST { continue }
        throw AppError("Unable to create temporary file for \(baseName): \(posixMessage(errno))")
    }
    guard descriptor >= 0, let temp = tempURL else {
        throw AppError("Unable to create temporary file for \(baseName)")
    }

    var committed = false
    defer {
        if descriptor >= 0 { _ = close(descriptor) }
        if !committed { _ = unlink(temp.path) }
    }

    if fchmod(descriptor, mode_t(0o600)) != 0 {
        throw AppError("Unable to set temporary file permissions: \(posixMessage(errno))")
    }
    try data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
        guard let baseAddress = rawBuffer.baseAddress else { return }
        var offset = 0
        while offset < data.count {
            let written = write(descriptor, baseAddress.advanced(by: offset), data.count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                throw AppError("Unable to write temporary file: \(posixMessage(errno))")
            }
            if written == 0 {
                throw AppError("Unable to write temporary file: short write")
            }
            offset += written
        }
    }
    if fsync(descriptor) != 0 {
        throw AppError("Unable to flush temporary file: \(posixMessage(errno))")
    }
    let closeResult = close(descriptor)
    descriptor = -1
    if closeResult != 0 {
        throw AppError("Unable to close temporary file: \(posixMessage(errno))")
    }
    try validateTarget()
    if rename(temp.path, targetPath) != 0 {
        throw AppError("Unable to replace \(baseName): \(posixMessage(errno))")
    }
    committed = true
}
