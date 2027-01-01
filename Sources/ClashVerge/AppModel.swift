import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI
import ClashVergeCore
import ClashVergeTunnelShared

// MARK: - View-facing value types

struct ProxyViewSnapshot: Equatable {
    var proxies: [String: ProxyNode] = [:]
    var groups: [ProxyNode] = []
    var providers: [ProxyProvider] = []

    static let empty = ProxyViewSnapshot()
}

enum DelayState: Equatable {
    case idle
    case testing
    case success(Int)
    case timeout
    case failed(String)

    var milliseconds: Int? {
        if case .success(let value) = self { return value }
        return nil
    }

    var isTesting: Bool {
        if case .testing = self { return true }
        return false
    }
}

struct TrafficPoint: Identifiable, Equatable {
    let date: Date
    let upload: Int
    let download: Int
    var id: Date { date }
}

enum LogSource: String, CaseIterable, Identifiable {
    case app
    case core
    var id: String { rawValue }
}

struct LogRecord: Identifiable, Equatable {
    let id = UUID()
    let date: Date
    let level: String
    let category: String
    let message: String
    let source: LogSource
}

enum ToastStyle {
    case info, success, warning, error
}

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let style: ToastStyle
    let message: String
}

struct CommandRequest: Equatable {
    enum Kind {
        case importProfile
        case showRuntimeConfig
        case showBackup
    }
    let id = UUID()
    let kind: Kind
}

struct CurrentNodeInfo {
    let group: String
    let node: String
    let delay: Int?
}

enum CoreStatusPresentation: Equatable {
    case stopped, starting, running, stopping, failed
}

/// Snapshot of the last successfully applied runtime so a failed configuration change can
/// restore the previous core/TUN/system-proxy state instead of stranding the app failed.
struct AppliedRuntime {
    let rendered: RenderedRuntimeConfig
    let tunEnabled: Bool
    var systemProxyEnabled: Bool
    let controllerHost: String
    let controllerPort: Int
}

// MARK: - App model

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    // Persisted state
    @Published var verge: VergeConfig
    @Published var clash: ClashConfig
    @Published var profiles: ProfileIndex

    // Navigation & core
    @Published var currentPage: AppPage = .home
    @Published var coreState: CoreRunState = .stopped
    @Published var coreVersion: String = ""
    @Published var corePath: String = ""
    @Published var coreStartedAt: Date?
    @Published var isApplyingConfig = false
    @Published var isSwitchingProfile = false
    @Published var isBootstrapped = false

    // Proxies
    @Published var proxySnapshot: ProxyViewSnapshot = .empty
    @Published var proxyDelays: [String: DelayState] = [:]
    @Published var proxyMode: ClashMode = .rule
    @Published var testingGroups: Set<String> = []
    @Published var testingAllProxies = false
    @Published var updatingProviders: Set<String> = []

    // Rules
    @Published var rules: [RuleItem] = []
    @Published var ruleProviders: [RuleProvider] = []
    @Published var updatingRuleProviders: Set<String> = []

    // Connections & traffic
    @Published var connections: ConnectionsSnapshot = .empty
    @Published var connectionsPaused = false
    @Published var traffic: TrafficSample = .zero
    @Published var trafficHistory: [TrafficPoint] = []
    @Published var memory: MemorySample = .zero

    // Logs
    @Published var appLogs: [LogRecord] = []
    @Published var coreLogs: [LogRecord] = []

    // Test page
    @Published var unlockResults: [String: UnlockResult] = [:]
    @Published var unlockRunning: Set<String> = []

    // Home/system info
    @Published var ipInfo: PublicIPInfo?
    @Published var ipLoading = false
    @Published var systemInfo: SystemInformation = NetworkInfoService.systemInformation()
    @Published var networkInterfaces: [NetworkInterfaceInfo] = []
    @Published var systemProxyStatus: SystemProxyStatus?
    @Published var networkExtensionState: NetworkExtensionState = .inactive
    /// Loopback port of mihomo's DNS listener currently handed to the Network
    /// Extension (nil unless TUN is active and DNS is enabled).
    @Published private(set) var activeTUNDNSPort: Int?
    @Published var launchAtLoginEnabled = false
    @Published var launchAtLoginRequiresApproval = false
    @Published var primaryNetworkService: String?

    // Updates
    @Published var updateInfo: UpdateInfo?
    @Published var isCheckingUpdate = false
    @Published var lastUpdateCheck: Date?

    // Profiles async state
    @Published var importingProfile = false
    @Published var updatingProfileUIDs: Set<String> = []
    @Published var isUpdatingAllProfiles = false
    @Published var activatingProfileUID: String?

    // Backups
    @Published var localBackups: [BackupRecord] = []
    @Published var webDAVBackups: [BackupRecord] = []
    @Published var backupBusy = false
    @Published var webDAVPassword: String = ""

    // UI feedback
    @Published var toast: ToastMessage?
    @Published var commandRequest: CommandRequest?
    @Published var lastErrorMessage: String?

    // Services
    let paths: AppPaths
    let store: ConfigStore
    let profileService: ProfileService
    let coreManager: CoreManager
    let logger: FileLogger
    let coreLogger: FileLogger
    let systemProxyService: SystemProxyService
    let networkExtensionController: NetworkExtensionController
    let backupService: BackupService
    let updateService: UpdateService
    let networkInfoService: NetworkInfoService
    let launchAtLoginService: LaunchAtLoginService
    let diagnosticsService: DiagnosticsService
    var vergeLoadFailed: Bool
    var clashLoadFailed: Bool
    var profilesLoadFailed: Bool

    var streamTasks: [Task<Void, Never>] = []
    var activeStream: MihomoStream?
    var pollingTask: Task<Void, Never>?
    var schedulerTask: Task<Void, Never>?
    var bootstrapTask: Task<Void, Never>?
    var updateCheckTask: Task<Void, Never>?
    var applyTask: Task<Bool, Never>?
    var applyTaskToken: UUID?
    var shutdownTask: Task<Void, Never>?
    var cachedAPI: MihomoAPI?
    var cachedAPISignature = ""
    var cachedUnlockService: MediaUnlockService?
    var cachedUnlockProxySignature = ""
    var lastTrafficDate = Date.distantPast
    var lastMemoryDate = Date.distantPast
    var lastMemoryPoll = Date.distantPast
    var lastTrafficTotals: (up: Int, down: Int, date: Date)?
    var lastCoreWebSocketLog = Date.distantPast
    var coreFailureHandled = false
    var isShuttingDown = false
    var isReloadingAfterRestore = false
    var isApplyingRestoredConfiguration = false
    var isApplyingSystemProxy = false
    var tunActivationInProgress = false
    var tunRequestSequence: UInt64 = 0
    var networkExtensionConnectionActive = false
    var networkExtensionStateGeneration: UInt64 = 0
    var networkExtensionStopRetryNeeded = false
    var lastStartFailedDueToNetworkExtension = false

    // Generation / revision tracking for async responses and rollback safety.
    var runtimeGeneration: UInt64 = 0
    var configRevision: UInt64 = 0
    var proxyRefreshSequence: UInt64 = 0
    var lastAppliedProxyRefreshSequence: UInt64 = 0
    var rulesRefreshSequence: UInt64 = 0
    var lastAppliedRulesRefreshSequence: UInt64 = 0
    var lastRunningRuntime: AppliedRuntime?
    var runtimeControllerHost: String?
    var runtimeControllerPort: Int?

    // Coalescing system proxy queue.
    var systemProxyTask: Task<Bool, Never>?
    var pendingSystemProxyRequest: (enabled: Bool, silent: Bool)?
    var systemProxyWaiters: [CheckedContinuation<Bool, Never>] = []

    // Queued `setVerge` updates so rapid bindings never lose an earlier change.
    var pendingVerge: VergeConfig?
    var pendingVergeRestart = false
    var pendingVergeToast: String?
    var vergePersistTask: Task<Void, Never>?

    // Serialized profile imports and scheduled update backoff.
    var importWaiters: [CheckedContinuation<Void, Never>] = []
    var profileUpdateRetryAfter: [String: Date] = [:]
    var profileUpdateFailureCounts: [String: Int] = [:]

    var startupScriptRan = false
    var startupScriptProcess: Process?

    var hasConfigLoadFailure: Bool { vergeLoadFailed || clashLoadFailed || profilesLoadFailed }

    // MARK: Init

    init(paths: AppPaths = .standard) {
        self.paths = paths
        let store = ConfigStore(paths: paths)
        self.store = store
        let isFreshInstall = !FileManager.default.fileExists(atPath: paths.configFile.path)
        try? store.bootstrap()

        var verge: VergeConfig
        var vergeFailed = false
        do {
            verge = try store.tryLoadVerge()
        } catch {
            verge = VergeConfig()
            verge.language = Localization.systemLanguage
            vergeFailed = true
        }
        if isFreshInstall {
            verge.language = Localization.systemLanguage
            try? store.saveVerge(verge)
        }
        var clash: ClashConfig
        var clashFailed = false
        do {
            clash = try store.tryLoadClash()
        } catch {
            clash = ClashConfig.template()
            clashFailed = true
        }
        var profiles: ProfileIndex
        var profilesFailed = false
        do {
            profiles = try store.tryLoadProfiles()
        } catch {
            profiles = ProfileIndex()
            profilesFailed = true
        }
        self.vergeLoadFailed = vergeFailed
        self.clashLoadFailed = clashFailed
        self.profilesLoadFailed = profilesFailed
        self._verge = Published(initialValue: verge)
        self._clash = Published(initialValue: clash)
        self._profiles = Published(initialValue: profiles)
        self.proxyMode = clash.mode
        self.currentPage = AppPage.page(forPath: verge.startPage)

        let logLevel = {
            let trimmed = verge.appLogLevel.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "info" : trimmed
        }()
        // `app_log_max_size` is stored in KiB (legacy default 128) and `app_log_max_count`
        // counts all files including the active log.
        let logMaxBytes = max(1, min(verge.appLogMaxSize, 1_048_576)) * 1024
        let logMaxFiles = max(1, min(verge.appLogMaxCount, 100))
        self.logger = FileLogger(
            fileURL: paths.latestLogFile,
            maxBytes: logMaxBytes,
            maxFiles: logMaxFiles,
            level: logLevel
        )
        self.coreLogger = FileLogger(
            fileURL: paths.coreLogFile,
            maxBytes: logMaxBytes,
            maxFiles: logMaxFiles,
            level: logLevel
        )
        self.profileService = ProfileService(store: store)
        self.coreManager = CoreManager()
        self.systemProxyService = SystemProxyService()
        self.networkExtensionController = NetworkExtensionController(
            extensionBundleIdentifier: TunnelConstants.extensionBundleIdentifier
        )
        self.backupService = BackupService(paths: paths)
        self.updateService = UpdateService()
        self.networkInfoService = NetworkInfoService()
        let launchService = LaunchAtLoginService()
        self.launchAtLoginService = launchService
        let launchStatus = launchService.status
        self.launchAtLoginEnabled = launchStatus.isEnabled
        self.launchAtLoginRequiresApproval = launchStatus.requiresApproval
        self.diagnosticsService = DiagnosticsService(paths: paths)
        let keychainPassword = KeychainStore.readPasswordResult()
        self.webDAVPassword = keychainPassword.password ?? ""
        self.localBackups = self.backupService.listLocalBackups()
        self.systemInfo = NetworkInfoService.systemInformation()
        self.networkInterfaces = NetworkInfoService.interfaces()
        self.corePath = paths.locateCore(named: verge.clashCore)?.path ?? ""
        Localization.shared.setLanguage(verge.language)
        AccentColorResolver.apply(hex: verge.themeSetting.primaryColor)

        self.coreManager.onLogBatch = { [weak self] messages in
            Task { @MainActor [weak self] in self?.handleCoreLogBatch(messages) }
        }
        self.coreManager.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in self?.handleCoreManagerState(state) }
        }
        self.networkExtensionController.stateWithGenerationHandler = { [weak self] state, generation in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyNetworkExtensionState(state, generation: generation)
            }
        }

        if !keychainPassword.isSuccess {
            let detail = KeychainError.unexpectedStatus(keychainPassword.status, operation: "read").errorDescription
                ?? "OSStatus \(keychainPassword.status)"
            appendLog(level: "warning", category: "App", message: "Could not read the WebDAV password from the macOS Keychain: \(detail)")
        }
        migrateLegacyWebDAVFieldsIfNeeded()
    }

    // MARK: Computed helpers

    var currentProfile: ProfileItem? { profiles.currentProfile }

    var isCoreRunning: Bool {
        if case .running = coreState { return true }
        return false
    }

    var isCoreBusy: Bool {
        switch coreState {
        case .starting, .stopping: return true
        default: return false
        }
    }

    var coreStatus: CoreStatusPresentation {
        switch coreState {
        case .stopped: return .stopped
        case .starting: return .starting
        case .running: return .running
        case .stopping: return .stopping
        case .failed: return .failed
        }
    }

    var coreFailureMessage: String? {
        if case .failed(let message) = coreState { return message }
        return nil
    }

    var canStartCore: Bool {
        currentProfile != nil && !isCoreRunning && !isCoreBusy
    }

    var mixedPort: Int { clash.mixedPort }

    var systemProxyBypassList: [String] {
        SystemProxyService.bypassList(useDefault: verge.useDefaultBypass, custom: verge.systemProxyBypass)
    }

    var activeDNSOverride: Bool {
        verge.dnsOverrideEnabled(for: currentProfile?.uid)
    }

    var uptime: TimeInterval? {
        guard let coreStartedAt, isCoreRunning else { return nil }
        return max(0, Date().timeIntervalSince(coreStartedAt))
    }

    var currentNode: CurrentNodeInfo? {
        guard !proxySnapshot.groups.isEmpty else { return nil }
        let candidates: [ProxyNode]
        if proxyMode == .global, let global = proxySnapshot.groups.first(where: { $0.name == "GLOBAL" }) {
            candidates = [global]
        } else {
            candidates = proxySnapshot.groups.filter { $0.name != "GLOBAL" } + proxySnapshot.groups.filter { $0.name == "GLOBAL" }
        }
        for group in candidates {
            guard let now = group.now, !now.isEmpty else { continue }
            let builtin = ["DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE"].contains(now)
            let delay = builtin ? nil : (proxySnapshot.proxies[now]?.latestDelay ?? proxyDelays[now]?.milliseconds)
            return CurrentNodeInfo(group: group.name, node: now, delay: delay)
        }
        return nil
    }

    var locale: Localization { Localization.shared }

    func selectPage(_ page: AppPage) {
        currentPage = page
    }

    // MARK: Bootstrap

    func bootstrapInBackground() {
        guard !isBootstrapped, bootstrapTask == nil, !isShuttingDown else { return }
        bootstrapTask = Task { @MainActor [weak self] in
            defer { self?.bootstrapTask = nil }
            await self?.bootstrap()
        }
    }

    func bootstrap() async {
        guard !isBootstrapped, !isShuttingDown else { return }
        isBootstrapped = true
        Localization.shared.setLanguage(verge.language)
        appendLog(level: "info", category: "App", message: "Clash Verge \(ClashDefaults.appVersion) started")
        cleanupOldLogsIfNeeded()
        refreshSystemInfo()
        Task { @MainActor [weak self] in await self?.refreshSystemProxyStatus() }

        // Refresh the real Network Extension state and clear any leftover tunnel from a
        // previous launch when TUN mode is not enabled.
        await refreshNetworkExtensionStatus()
        guard !isShuttingDown else { return }

        if hasConfigLoadFailure {
            let names = [vergeLoadFailed ? "verge.yaml" : nil, clashLoadFailed ? "config.yaml" : nil, profilesLoadFailed ? "profiles.yaml" : nil].compactMap { $0 }.joined(separator: ", ")
            let message = "Configuration could not be parsed (\(names)). The original files were left untouched; fix or restore them and restart Clash Verge."
            appendLog(level: "error", category: "Config", message: message)
            coreState = .failed(message)
            if networkExtensionConnectionActive || networkExtensionState.isActive || networkExtensionState == .activating {
                _ = await stopNetworkExtensionIfNeeded(force: true)
            }
            guard !isShuttingDown else { return }
            // Still restore direct networking if macOS points at our dead proxy port.
            await disableStaleSystemProxyIfNeeded()
            runStartupScriptIfNeeded()
            return
        }

        if !verge.enableTunMode,
           networkExtensionConnectionActive || networkExtensionState.isActive || networkExtensionState == .activating {
            _ = await stopNetworkExtensionIfNeeded(force: true)
            guard !isShuttingDown else { return }
        }

        lastStartFailedDueToNetworkExtension = false
        if currentProfile != nil, paths.locateCore(named: verge.clashCore) != nil {
            let started = await startCore(showErrors: false)
            guard !isShuttingDown else { return }
            if !started, verge.enableTunMode, lastStartFailedDueToNetworkExtension {
                // A persisted TUN preference must not strand the next launch when the
                // Network Extension failed. Core/config failures keep the TUN preference.
                let failureMessage = networkExtensionFailureMessage
                var updatedVerge = verge
                updatedVerge.enableTunMode = false
                do {
                    try store.saveVerge(updatedVerge)
                    verge = updatedVerge
                    _ = bumpConfigRevision()
                } catch {
                    appendLog(level: "error", category: "Config", message: "Could not persist TUN fallback: \(error.localizedDescription)")
                }
                guard !isShuttingDown else { return }
                if await startCore(showErrors: false) {
                    guard !isShuttingDown else { return }
                    let message = failureMessage ?? Localization.shared.t("settings.sections.system.notifications.tunMode.autoDisabled")
                    showToast(message, style: .warning, duration: 5)
                } else {
                    appendLog(level: "error", category: "Core", message: "Failed to start core after disabling TUN mode")
                }
            }
        } else if currentProfile == nil {
            coreState = .stopped
        } else {
            coreState = .failed("Mihomo core not found. Install it with Homebrew or choose a core binary in Settings.")
            corePath = ""
        }
        guard !isShuttingDown else { return }
        if !isCoreRunning {
            if networkExtensionState.isActive || networkExtensionConnectionActive {
                _ = await stopNetworkExtensionIfNeeded()
                guard !isShuttingDown else { return }
            }
            await disableStaleSystemProxyIfNeeded()
        }
        guard !isShuttingDown else { return }
        startBackgroundScheduler()
        runStartupScriptIfNeeded()
        if verge.autoCheckUpdate {
            updateCheckTask?.cancel()
            updateCheckTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
                await self.checkForUpdates(silent: true)
            }
        }
    }

    func refreshSystemInfo() {
        systemInfo = NetworkInfoService.systemInformation()
        networkInterfaces = NetworkInfoService.interfaces()
        if let located = paths.locateCore(named: verge.clashCore) {
            corePath = located.path
        } else if !isCoreRunning {
            corePath = ""
        }
        refreshLaunchAtLoginState()
    }

    // MARK: Logging & toast

    private static let maxLogRecords = 2500

    func appendLog(level: String, category: String, message: String) {
        let record = LogRecord(date: Date(), level: level, category: category, message: message, source: .app)
        appLogs.append(record)
        if appLogs.count > Self.maxLogRecords { appLogs.removeFirst(appLogs.count - Self.maxLogRecords) }
        logger.log(level: level, category: category, message: message)
    }

    func appendCoreLogRecords(_ records: [LogRecord]) {
        guard !records.isEmpty else { return }
        if records.count >= Self.maxLogRecords {
            coreLogs = Array(records.suffix(Self.maxLogRecords))
            return
        }
        coreLogs.append(contentsOf: records)
        let overflow = coreLogs.count - Self.maxLogRecords
        if overflow > 0 {
            // Trim once per batch instead of shifting the array for every log line.
            coreLogs.removeFirst(overflow)
        }
    }

    func appendCoreLog(level: String, message: String, fromWebSocket: Bool) {
        let date = Date()
        if fromWebSocket {
            lastCoreWebSocketLog = date
        } else if date.timeIntervalSince(lastCoreWebSocketLog) < 4 {
            // Structured WebSocket logs are already shown; keep the raw stdout copy in the file only.
            return
        }
        appendCoreLogRecords([LogRecord(date: date, level: level, category: "Core", message: message, source: .core)])
    }

    func updateActiveTUNDNSPort(_ port: Int?) {
        if activeTUNDNSPort != port {
            activeTUNDNSPort = port
        }
    }

    func clearLogs(source: LogSource) {
        switch source {
        case .app:
            appLogs.removeAll()
            logger.clear()
        case .core:
            coreLogs.removeAll()
            coreLogger.clear()
        }
        // Remove rotated archives; the active log file has been truncated by the logger.
        let target = source == .app ? paths.latestLogFile : paths.coreLogFile
        let fm = FileManager.default
        let dir = target.deletingLastPathComponent()
        let base = target.deletingPathExtension().lastPathComponent
        let ext = target.pathExtension
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in items {
                let name = item.lastPathComponent
                guard name != target.lastPathComponent else { continue }
                if name.hasPrefix("\(base)."), name.hasSuffix(".\(ext)") {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    /// Blocks every persistence entry point while configuration failed to load or a
    /// backup restore is replacing files, so the on-disk originals are never clobbered.
    @discardableResult
    func rejectIfConfigLoadFailed() -> Bool {
        if isShuttingDown || isReloadingAfterRestore { return true }
        guard hasConfigLoadFailure else { return false }
        showToast(Localization.shared.t("native.core.configLoadFailed"), style: .warning, duration: 4.5)
        return true
    }

    @discardableResult
    func bumpConfigRevision() -> UInt64 {
        configRevision &+= 1
        return configRevision
    }

    func showToast(_ message: String, style: ToastStyle = .info, duration: TimeInterval = 2.8) {
        let item = ToastMessage(style: style, message: message)
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { toast = item }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard let self else { return }
            if self.toast?.id == item.id {
                withAnimation(.easeOut(duration: 0.2)) { self.toast = nil }
            }
        }
    }

    func showError(_ error: Error, prefix: String? = nil) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if let prefix { appendLog(level: "error", category: "App", message: "\(prefix): \(message)") }
        let full = prefix.map { "\($0): \(message)" } ?? message
        lastErrorMessage = full
        showToast(full, style: .error, duration: 4.5)
    }

    func showError(_ message: String) {
        appendLog(level: "error", category: "App", message: message)
        lastErrorMessage = message
        showToast(message, style: .error, duration: 4.5)
    }

    // MARK: Generic config mutations

    func setVerge<Value>(_ keyPath: WritableKeyPath<VergeConfig, Value>, _ value: Value, restart: Bool = false, toast: String? = nil) {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore { return }
        var base = pendingVerge ?? verge
        base[keyPath: keyPath] = value
        pendingVerge = base
        if restart { pendingVergeRestart = true }
        if let toast { pendingVergeToast = toast }
        scheduleVergePersist()
    }

    private func scheduleVergePersist() {
        guard vergePersistTask == nil else { return }
        let task = Task { @MainActor [weak self] in
            defer { self?.vergePersistTask = nil }
            await self?.drainPendingVerge()
        }
        vergePersistTask = task
    }

    private func drainPendingVerge() async {
        while let next = pendingVerge {
            pendingVerge = nil
            let restart = pendingVergeRestart
            pendingVergeRestart = false
            let toast = pendingVergeToast
            pendingVergeToast = nil
            if isShuttingDown || isReloadingAfterRestore || hasConfigLoadFailure { break }
            let ok = await commitVerge(next, restart: restart, toast: toast)
            if !ok {
                pendingVerge = nil
                pendingVergeRestart = false
                pendingVergeToast = nil
                break
            }
        }
    }

    @discardableResult
    func commitVerge(_ newValue: VergeConfig, restart: Bool = false, toast: String? = nil) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        if isShuttingDown || isReloadingAfterRestore { return false }
        let previous = verge
        verge = newValue
        do {
            try store.saveVerge(newValue)
        } catch {
            showError(error)
            verge = previous
            return false
        }
        _ = bumpConfigRevision()
        applyVergeSideEffects(from: previous, to: newValue)
        if restart {
            _ = await applyConfiguration()
        }
        if let toast, !isShuttingDown { showToast(toast, style: .success) }
        return true
    }

    /// Atomically persists both settings files and rolls both back if the second write fails.
    func persistVergeAndClash(_ newVerge: VergeConfig, _ newClash: ClashConfig) throws {
        if isShuttingDown || isReloadingAfterRestore {
            throw AppError("Configuration changes are not accepted right now.")
        }
        let oldVerge = verge
        let oldClash = clash
        do {
            try store.saveVerge(newVerge)
            try store.saveClash(newClash)
        } catch {
            try? store.saveVerge(oldVerge)
            try? store.saveClash(oldClash)
            throw error
        }
        verge = newVerge
        clash = newClash
        _ = bumpConfigRevision()
    }

    private func applyVergeSideEffects(from previous: VergeConfig, to newValue: VergeConfig) {
        if previous.language != newValue.language {
            Localization.shared.setLanguage(newValue.language)
        }
        if previous.clashCore != newValue.clashCore {
            refreshSystemInfo()
        }
        if previous.themeSetting.primaryColor != newValue.themeSetting.primaryColor {
            AccentColorResolver.apply(hex: newValue.themeSetting.primaryColor)
        }
        if previous.appLogLevel != newValue.appLogLevel
            || previous.appLogMaxSize != newValue.appLogMaxSize
            || previous.appLogMaxCount != newValue.appLogMaxCount {
            applyLogConfiguration(newValue)
        }
    }

    func saveClash() async {
        if rejectIfConfigLoadFailed() { return }
        if isShuttingDown || isReloadingAfterRestore { return }
        do {
            try store.saveClash(clash)
            _ = bumpConfigRevision()
        } catch {
            showError(error)
        }
    }

    // MARK: Background scheduler

    private func startBackgroundScheduler() {
        guard !isShuttingDown else { return }
        schedulerTask?.cancel()
        schedulerTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self, !self.isShuttingDown else { break }
                tick += 1
                await self.runScheduledProfileUpdates()
                await self.runScheduledBackupIfNeeded()
                if tick % 20 == 0, !self.isShuttingDown {
                    await self.refreshSystemProxyStatus()
                }
            }
        }
    }
}

// MARK: - Launch at login, log maintenance, legacy WebDAV migration

extension AppModel {
    func refreshLaunchAtLoginState() {
        let status = launchAtLoginService.status
        launchAtLoginEnabled = status.isEnabled
        launchAtLoginRequiresApproval = status.requiresApproval
    }

    func applyLogConfiguration(_ config: VergeConfig) {
        let trimmed = config.appLogLevel.trimmingCharacters(in: .whitespacesAndNewlines)
        let level = trimmed.isEmpty ? "info" : trimmed
        let maxBytes = max(1, min(config.appLogMaxSize, 1_048_576)) * 1024
        let maxFiles = max(1, min(config.appLogMaxCount, 100))
        logger.reconfigure(level: level, maxBytes: maxBytes, maxFiles: maxFiles)
        coreLogger.reconfigure(level: level, maxBytes: maxBytes, maxFiles: maxFiles)
    }

    private func cleanupOldLogsIfNeeded() {
        let retainDays: Int
        switch verge.autoLogClean {
        case 1: retainDays = 1
        case 2: retainDays = 7
        case 3: retainDays = 30
        case 4: retainDays = 90
        default: return
        }
        let removed = logger.cleanupOldLogs(keepDays: retainDays)
            + coreLogger.cleanupOldLogs(keepDays: retainDays)
        if removed > 0 {
            appendLog(level: "info", category: "App", message: "Removed \(removed) expired log file(s)")
        }
    }

    private func rawLegacyWebDAVFields() -> [String: String]? {
        guard let text = try? String(contentsOf: paths.configFile, encoding: .utf8),
              let map = (try? YAMLValue.parse(text))?.objectValue else { return nil }
        var fields: [String: String] = [:]
        for key in ["webdav_url", "webdav_username", "webdav_password"] {
            if let value = map[key]?.stringValue, !value.isEmpty {
                fields[key] = value
            }
        }
        return fields
    }

    /// Keeps raw legacy ciphertext in the serialized config when migration cannot
    /// complete, so a later normal save or shutdown never drops the encrypted password.
    private func preserveRawLegacyWebDAVFields() {
        guard let raw = rawLegacyWebDAVFields(),
              let password = raw["webdav_password"],
              !password.isEmpty else { return }
        var updated = verge
        updated.extra["webdav_password"] = .string(password)
        if updated != verge { verge = updated }
    }

    private func writeLegacyVergeBackup() throws {
        let data = try Data(contentsOf: paths.configFile)
        let backupURL = paths.home.appendingPathComponent("verge.yaml.pre-migration.bak")
        let fd = open(backupURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw AppError("Unable to create \(backupURL.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        defer { _ = close(fd) }
        guard fchmod(fd, mode_t(0o600)) == 0 else {
            throw AppError("Unable to set permissions on \(backupURL.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw AppError("Unable to write \(backupURL.lastPathComponent): \(String(cString: strerror(errno)))")
                }
                if written == 0 {
                    throw AppError("Unable to write \(backupURL.lastPathComponent): short write")
                }
                offset += written
            }
        }
        guard fsync(fd) == 0 else {
            throw AppError("Unable to flush \(backupURL.lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }

    /// Migrates legacy AES-GCM WebDAV fields from `verge.yaml` into the Keychain.
    /// The migration is idempotent and never removes legacy fields on any failure path.
    func migrateLegacyWebDAVFieldsIfNeeded() {
        guard !vergeLoadFailed, !isReloadingAfterRestore else { return }
        let legacy: LegacyWebDAVFields
        do {
            legacy = try store.migrateLegacyWebDAVFields()
        } catch {
            appendLog(level: "warning", category: "Config", message: "Legacy WebDAV fields could not be inspected: \(error.localizedDescription)")
            preserveRawLegacyWebDAVFields()
            return
        }
        if !legacy.failedFields.isEmpty {
            appendLog(
                level: "warning",
                category: "Config",
                message: "Legacy WebDAV fields could not be decrypted (missing or invalid .encryption_key); the original encrypted values were preserved."
            )
            preserveRawLegacyWebDAVFields()
            return
        }
        let hasLegacyPassword = legacy.password != nil
        guard !legacy.decryptedFields.isEmpty || hasLegacyPassword else { return }

        do {
            try writeLegacyVergeBackup()
        } catch {
            appendLog(level: "warning", category: "Config", message: "Could not back up verge.yaml before legacy WebDAV migration: \(error.localizedDescription)")
            preserveRawLegacyWebDAVFields()
            return
        }

        var previousKeychain: KeychainReadResult?
        var wroteKeychain = false
        if let password = legacy.password, !password.isEmpty {
            let previous = KeychainStore.readPasswordResult()
            previousKeychain = previous
            if !previous.isSuccess {
                let detail = KeychainError.unexpectedStatus(previous.status, operation: "read").errorDescription
                    ?? "OSStatus \(previous.status)"
                appendLog(level: "warning", category: "Config", message: "Could not read the previous WebDAV password from the Keychain: \(detail)")
            }
            switch KeychainStore.savePasswordResult(password) {
            case .success:
                wroteKeychain = true
            case .failure(let error):
                appendLog(level: "warning", category: "Config", message: "Legacy WebDAV password could not be stored in the Keychain: \(error.localizedDescription)")
                preserveRawLegacyWebDAVFields()
                return
            }
        }

        var updated = verge
        if let url = legacy.url { updated.webdavURL = url }
        if let username = legacy.username { updated.webdavUsername = username }
        updated.extra.removeValue(forKey: "webdav_password")
        do {
            try store.saveVerge(updated)
        } catch {
            if wroteKeychain, let previousKeychain {
                if previousKeychain.isSuccess {
                    _ = KeychainStore.savePassword(previousKeychain.password ?? "")
                } else {
                    appendLog(level: "warning", category: "Config", message: "Could not restore the previous Keychain entry after a failed legacy WebDAV migration.")
                }
            }
            appendLog(level: "error", category: "Config", message: "Legacy WebDAV fields could not be saved: \(error.localizedDescription)")
            preserveRawLegacyWebDAVFields()
            return
        }

        verge = updated
        if let password = legacy.password, !password.isEmpty {
            webDAVPassword = password
        }
        _ = bumpConfigRevision()
        appendLog(level: "info", category: "Config", message: "Migrated legacy WebDAV settings and stored the password in the macOS Keychain")
    }
}
