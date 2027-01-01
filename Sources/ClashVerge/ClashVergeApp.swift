import AppKit
import Combine
import Darwin
import Network
import SwiftUI
import UserNotifications
import ClashVergeCore

enum AppWindowMetrics {
    static let defaultWidth: CGFloat = 940
    static let defaultHeight: CGFloat = 700
    static let minWidth: CGFloat = 760
    static let minHeight: CGFloat = 560
    static let minSize = NSSize(width: minWidth, height: minHeight)
}

@main
@MainActor
enum ClashVergeMain {
    static func main() {
        let paths = AppPaths.standard
        if SingleInstanceCoordinator.shared.acquire(paths: paths) {
            ClashVergeApp.main()
        } else {
            SingleInstanceCoordinator.shared.runSecondaryInstance(paths: paths)
        }
    }
}

struct ClashVergeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared
    @StateObject private var l10n = Localization.shared

    var body: some Scene {
        Window("Clash Verge", id: "main") {
            RootView()
                .environmentObject(model)
                .environmentObject(l10n)
        }
        .defaultSize(width: AppWindowMetrics.defaultWidth, height: AppWindowMetrics.defaultHeight)
        .windowResizability(.contentMinSize)
        .commands {
            AppCommands(model: model, l10n: l10n)
        }

        // SwiftUI MenuBarExtra(.menu) always opens the menu on left click; legacy
        // `tray_event` left-click actions (main_window/system_proxy/tun_mode) would
        // require replacing this scene with a custom NSStatusItem.
        MenuBarExtra {
            MenuBarMenuView()
                .environmentObject(model)
                .environmentObject(l10n)
                .environment(\.locale, l10n.locale)
                .environment(\.layoutDirection, l10n.layoutDirection)
        } label: {
            MenuBarLabel(model: model, l10n: l10n)
                .environment(\.locale, l10n.locale)
                .environment(\.layoutDirection, l10n.layoutDirection)
        }
        .menuBarExtraStyle(.menu)
    }
}

// MARK: - Lifecycle & window presentation

/// Observable termination state used to lock the UI while shutdown is in progress.
@MainActor
final class AppLifecycleState: ObservableObject {
    static let shared = AppLifecycleState()

    @Published private(set) var isTerminating = false

    private init() {}

    func beginTermination() {
        if !isTerminating { isTerminating = true }
    }
}

/// Owns main-window presentation, silent-start suppression and lightweight-mode hiding.
@MainActor
enum MainWindowPresenter {
    static var openWindowAction: (() -> Void)?
    private static var suppressAutomaticWindowDisplay = false
    private static var observerTokens: [NSObjectProtocol] = []
    private static var revealTask: Task<Void, Never>?

    static var isSuppressingAutomaticWindowDisplay: Bool {
        suppressAutomaticWindowDisplay
    }

    static func register(_ action: OpenWindowAction) {
        openWindowAction = { action(id: "main") }
    }

    /// Called during `applicationWillFinishLaunching`, before SwiftUI orders its window front.
    static func configureLaunch(silent: Bool) {
        if silent {
            suppressAutomaticWindowDisplay = true
            NSApp.setActivationPolicy(.accessory)
            installObserversIfNeeded()
            hideMainWindowsIfSuppressed()
        } else {
            suppressAutomaticWindowDisplay = false
            NSApp.setActivationPolicy(.regular)
        }
    }

    /// Cancels silent-start suppression and restores the Dock/menu-bar app policy.
    static func cancelSilentLaunch() {
        suppressAutomaticWindowDisplay = false
        AutoLightweightController.shared.cancel()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    /// Re-applies silent-start state after the window server has started the app run loop.
    static func reassertSilentLaunch() {
        guard suppressAutomaticWindowDisplay else { return }
        NSApp.setActivationPolicy(.accessory)
        hideMainWindowsIfSuppressed()
    }

    private static func installObserversIfNeeded() {
        guard observerTokens.isEmpty else { return }
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didExposeNotification,
            NSApplication.didBecomeActiveNotification,
            NSApplication.didUpdateNotification,
            NSApplication.didUnhideNotification,
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    MainWindowPresenter.hideMainWindowsIfSuppressed()
                }
            }
            observerTokens.append(token)
        }
    }

    static func hideMainWindowsIfSuppressed() {
        guard suppressAutomaticWindowDisplay else { return }
        if NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
        for window in NSApp.windows where isMainWindow(window) && window.isVisible {
            window.orderOut(nil)
        }
    }

    static func isMainWindow(_ window: NSWindow) -> Bool {
        guard !(window is NSPanel), window.canBecomeMain else { return false }
        if window.identifier?.rawValue == "clashVergeMainWindow" { return true }
        return window.styleMask.contains(.titled) && window.title == "Clash Verge"
    }

    static func hasVisibleMainWindow() -> Bool {
        guard let window = appMainWindow() else { return false }
        return window.isVisible && !window.isMiniaturized
    }

    static func appMainWindow() -> NSWindow? {
        let exact = NSApp.windows.filter { $0.identifier?.rawValue == "clashVergeMainWindow" }
        if let visible = exact.first(where: { $0.isVisible && !$0.isMiniaturized }) {
            return visible
        }
        if let visible = exact.first(where: { $0.isVisible }) {
            return visible
        }
        if let key = exact.first(where: { $0.isKeyWindow || $0.isMainWindow }) {
            return key
        }
        if let last = exact.last {
            return last
        }
        return fallbackWindow()
    }

    private static func fallbackWindow() -> NSWindow? {
        let candidates = NSApp.windows.filter { isMainWindow($0) }
        return candidates.first(where: { $0.isVisible }) ?? candidates.last
    }

    private static func reveal(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Single entry point for Dock reopen, deep links, secondary launches and menu commands.
    static func showMainWindow() {
        cancelSilentLaunch()
        NSApp.setActivationPolicy(.regular)
        revealTask?.cancel()

        let existing = appMainWindow()
        if let window = existing, window.isVisible || window.isMiniaturized {
            reveal(window)
            return
        }

        if let open = openWindowAction {
            open()
            NSApp.activate(ignoringOtherApps: true)
            scheduleRevealAttempts()
            return
        }

        if let window = existing {
            reveal(window)
        } else if let fallback = fallbackWindow() {
            reveal(fallback)
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private static func scheduleRevealAttempts() {
        revealTask = Task { @MainActor in
            let steps: [UInt64] = [0, 50_000_000, 150_000_000, 300_000_000]
            for (index, delay) in steps.enumerated() {
                if index > 0 {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard !Task.isCancelled else { return }
                let candidates = NSApp.windows.filter { isMainWindow($0) }
                if let window = candidates.first(where: { $0.isVisible }) {
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    window.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    if window.isKeyWindow && NSApp.isActive { return }
                } else if index >= 2, let hidden = candidates.last {
                    // SwiftUI did not reopen the window itself; reveal the retained window directly.
                    reveal(hidden)
                    if hidden.isVisible && hidden.isKeyWindow && NSApp.isActive { return }
                }
            }
        }
    }

    static func enterLightweightMode() {
        suppressAutomaticWindowDisplay = true
        for window in NSApp.windows where isMainWindow(window) && window.isVisible {
            window.orderOut(nil)
        }
        NSApp.setActivationPolicy(.accessory)
    }
}

/// Basic auto-lightweight behaviour: after the main window is closed (red button), hide the
/// Dock icon after the configured delay unless the window is reopened first.
@MainActor
final class AutoLightweightController {
    static let shared = AutoLightweightController()

    private var timerTask: Task<Void, Never>?

    private init() {}

    func cancel() {
        timerTask?.cancel()
        timerTask = nil
    }

    func scheduleIfNeeded() {
        cancel()
        let model = AppModel.shared
        guard model.verge.enableAutoLightWeightMode else { return }
        let minutes = min(max(1, model.verge.autoLightWeightMinutes), 24 * 60)
        let delay = UInt64(minutes) * 60 * 1_000_000_000
        timerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            guard AppModel.shared.verge.enableAutoLightWeightMode,
                  !AppLifecycleState.shared.isTerminating,
                  !MainWindowPresenter.hasVisibleMainWindow() else { return }
            MainWindowPresenter.enterLightweightMode()
            self.timerTask = nil
        }
    }
}

// MARK: - Single instance

final class SingleInstanceCoordinator: NSObject {
    static let shared = SingleInstanceCoordinator()

    private let lockFileName = "clash-verge-instance.lock"
    private var lockFD: Int32 = -1
    private var started = false
    private(set) var isPrimary = false
    private(set) var token = ""
    private var lockURL: URL?
    private var observing = false
    private var pendingRequests: [[URL]] = []
    private var forwardHandler: (([URL]) -> Void)?

    private override init() {
        super.init()
    }

    private func notificationName(for paths: AppPaths) -> Notification.Name {
        Notification.Name("\(paths.bundleID).single-instance.forward")
    }

    /// Acquires the per-user (per data directory) exclusive lock. Returns `false` when another
    /// instance already owns it; the caller should then forward its request and exit.
    @discardableResult
    func acquire(paths: AppPaths) -> Bool {
        if started { return isPrimary }
        started = true

        let fm = FileManager.default
        try? fm.createDirectory(at: paths.home, withIntermediateDirectories: true)
        var candidates: [URL] = [paths.home.appendingPathComponent(lockFileName)]
        let tempLock = fm.temporaryDirectory.appendingPathComponent("\(paths.bundleID)-\(lockFileName)")
        if tempLock != candidates[0] { candidates.append(tempLock) }

        for url in candidates {
            guard let fd = openLock(at: url) else { continue }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                lockFD = fd
                lockURL = url
                isPrimary = true
                token = UUID().uuidString
                // Register the observer before publishing the token so a secondary that
                // reads the lock file immediately can never post into the void.
                installForwardObserver(paths: paths)
                writePeerInfo(fd: fd)
                return true
            }
            let lockError = errno
            close(fd)
            if lockError == EWOULDBLOCK || lockError == EAGAIN {
                lockURL = url
                isPrimary = false
                token = ""
                return false
            }
        }

        // Fail open: never prevent the app from starting just because the lock file failed.
        isPrimary = true
        token = ""
        return true
    }

    private func openLock(at url: URL) -> Int32? {
        let fd = url.path.withCString { open($0, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600)) }
        return fd >= 0 ? fd : nil
    }

    private func writePeerInfo(fd: Int32) {
        let payload = Data("\(token)\n\(getpid())\n".utf8)
        _ = ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        _ = payload.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    private func readPeerInfo(at url: URL) -> (token: String, pid: pid_t)? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2, !lines[0].isEmpty, let pidValue = Int32(lines[1]) else { return nil }
        return (lines[0], pid_t(pidValue))
    }

    private func waitForPeerInfo() -> (token: String, pid: pid_t)? {
        guard let url = lockURL else { return nil }
        for attempt in 0..<20 {
            if let info = readPeerInfo(at: url) { return info }
            if attempt < 19 { usleep(10_000) }
        }
        return nil
    }

    private func installForwardObserver(paths: AppPaths) {
        guard !observing else { return }
        observing = true
        let name = notificationName(for: paths)
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleForwardNotification(_:)),
            name: name,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    @objc private func handleForwardNotification(_ notification: Notification) {
        let incomingToken = notification.userInfo?["token"] as? String ?? ""
        let rawURLs = notification.userInfo?["urls"] as? [String] ?? []
        let urls = rawURLs.compactMap { URL(string: $0) }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPrimary, !self.token.isEmpty, incomingToken == self.token else { return }
            if let handler = self.forwardHandler {
                handler(urls)
            } else {
                self.pendingRequests.append(urls)
            }
        }
    }

    /// Installed by the primary instance during launch; drains requests that arrived earlier.
    func setForwardHandler(_ handler: @escaping ([URL]) -> Void) {
        forwardHandler = handler
        let pending = pendingRequests
        pendingRequests.removeAll()
        for urls in pending {
            handler(urls)
        }
    }

    /// Called by the secondary instance to hand URLs to the primary process and exit.
    func forward(urls: [URL], paths: AppPaths) {
        if let info = waitForPeerInfo() {
            let payload: [String: Any] = [
                "token": info.token,
                "urls": urls.map { $0.absoluteString },
                "sender": getpid(),
            ]
            DistributedNotificationCenter.default().postNotificationName(
                notificationName(for: paths),
                object: paths.bundleID,
                userInfo: payload,
                deliverImmediately: true
            )
            activatePeer(pid: info.pid)
        } else {
            activatePeer(pid: nil)
        }
    }

    private func activatePeer(pid: pid_t?) {
        if let pid, pid != getpid(), let app = NSRunningApplication(processIdentifier: pid) {
            _ = app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            return
        }
        let current = getpid()
        let running = NSWorkspace.shared.runningApplications.filter { app in
            guard app.processIdentifier != current else { return false }
            if let bundleID = Bundle.main.bundleIdentifier, app.bundleIdentifier == bundleID { return true }
            if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath(),
               let other = app.executableURL?.resolvingSymlinksInPath(),
               executable == other {
                return true
            }
            return false
        }
        if let app = running.first(where: { $0.activationPolicy != .prohibited }) {
            _ = app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        }
    }

    @MainActor
    func runSecondaryInstance(paths: AppPaths) {
        let app = NSApplication.shared
        let delegate = SecondaryInstanceDelegate(paths: paths)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        delegate.armFallback()
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    func release() {
        if observing {
            DistributedNotificationCenter.default().removeObserver(self)
            observing = false
        }
        forwardHandler = nil
        pendingRequests.removeAll()
        if lockFD >= 0 {
            flock(lockFD, LOCK_UN)
            close(lockFD)
            lockFD = -1
        }
    }

    deinit {
        if lockFD >= 0 {
            close(lockFD)
        }
    }
}

/// Minimal AppKit delegate for a secondary instance: no SwiftUI, no AppModel, no kernel.
@MainActor
private final class SecondaryInstanceDelegate: NSObject, NSApplicationDelegate {
    private let paths: AppPaths
    private var pendingURLs: [URL] = []
    private var launched = false
    private var finished = false
    private var forwardedInitialActivation = false
    private var fallbackTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?

    init(paths: AppPaths) {
        self.paths = paths
        super.init()
    }

    func armFallback() {
        fallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launched = true
        if pendingURLs.isEmpty && Self.commandLineURLs().isEmpty {
            // Primary shows its window right away; keep a short grace period for late open events.
            forwardNow([])
            forwardedInitialActivation = true
            scheduleFlush(after: 0.35)
        } else {
            scheduleFlush(after: 0.15)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        pendingURLs.append(contentsOf: urls)
        if launched {
            scheduleFlush(after: 0.08)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        .terminateNow
    }

    private func scheduleFlush(after delay: TimeInterval) {
        flushTask?.cancel()
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        flushTask?.cancel()
        flushTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil

        var urls = pendingURLs
        pendingURLs.removeAll()
        urls.append(contentsOf: Self.commandLineURLs())
        var seen = Set<String>()
        let unique = urls.filter { seen.insert($0.absoluteString).inserted }
        if !unique.isEmpty {
            forwardNow(unique)
        } else if !forwardedInitialActivation {
            forwardNow([])
        }
        Task { @MainActor in
            NSApp.terminate(nil)
        }
    }

    private func forwardNow(_ urls: [URL]) {
        SingleInstanceCoordinator.shared.forward(urls: urls, paths: paths)
    }

    private static func commandLineURLs() -> [URL] {
        var result: [URL] = []
        for argument in CommandLine.arguments.dropFirst() {
            if argument.hasPrefix("-") { continue }
            if let url = URL(string: argument), let scheme = url.scheme?.lowercased(),
               ["clash", "clash-verge", "http", "https", "file"].contains(scheme) {
                result.append(url)
            } else if FileManager.default.fileExists(atPath: argument) {
                result.append(URL(fileURLWithPath: argument))
            }
        }
        return result
    }
}

// MARK: - Menu bar label & menu

struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var l10n: Localization

    private var symbol: String {
        switch model.coreState {
        case .failed: return "exclamationmark.shield"
        case .starting, .stopping: return "shield.lefthalf.filled"
        case .running:
            if model.verge.enableTunMode { return "shield.checkered" }
            if model.verge.enableSystemProxy { return "network.badge.shield.half.filled" }
            return "shield.lefthalf.filled"
        case .stopped: return "shield.slash"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            if model.verge.enableTraySpeed, model.isCoreRunning {
                Text("↑\(Format.menuBarSpeed(model.traffic.upload, locale: l10n.locale)) ↓\(Format.menuBarSpeed(model.traffic.download, locale: l10n.locale))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .environment(\.layoutDirection, l10n.layoutDirection)
                    .environment(\.locale, l10n.locale)
            }
        }
        .accessibilityLabel(Text("Clash Verge"))
        .environment(\.locale, l10n.locale)
        .environment(\.layoutDirection, l10n.layoutDirection)
    }
}

// MARK: - Destructive action confirmation

@MainActor
enum ExternalActionConfirmation {
    static func confirmCloseAllConnections(model: AppModel, l10n: Localization) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n.t("native.connections.closeAllTitle")
        alert.informativeText = l10n.t("native.connections.closeAllConfirm", [
            "count": "\(model.connections.connections.count)",
        ])
        alert.addButton(withTitle: l10n.t("shared.actions.closeAll"))
        alert.addButton(withTitle: l10n.t("native.common.cancel"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

struct MenuBarMenuView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var lifecycle = AppLifecycleState.shared

    private func showWindow(page: AppPage? = nil) {
        if let page { model.currentPage = page }
        MainWindowPresenter.register(openWindow)
        model.activateMainWindow()
    }

    private var isLocked: Bool { lifecycle.isTerminating }

    var body: some View {
        Text(model.currentProfile?.name ?? l10n.t("native.menu.noProfile"))
            .onAppear { MainWindowPresenter.register(openWindow) }
        Text(coreStatusLine)
        Divider()

        Menu(l10n.t("native.menu.mode")) {
            ForEach(ClashMode.allCases) { mode in
                Button {
                    Task { await model.switchMode(mode) }
                } label: {
                    if model.proxyMode == mode {
                        Label(l10n.t(mode.titleKey), systemImage: "checkmark")
                    } else {
                        Text(l10n.t(mode.titleKey))
                    }
                }
                .disabled(!model.isCoreRunning || model.isApplyingConfig || isLocked)
            }
        }
        Toggle(l10n.t("native.menu.systemProxy"), isOn: Binding(
            get: { model.verge.enableSystemProxy },
            set: { value in Task { await model.setSystemProxy(value) } }
        ))
        .disabled((!model.isCoreRunning && !model.verge.enableSystemProxy) || model.isApplyingConfig || model.isCoreBusy || isLocked)
        Toggle(l10n.t("native.menu.tunMode"), isOn: Binding(
            get: { model.verge.enableTunMode },
            set: { value in Task { await model.setTunMode(value) } }
        ))
        .disabled(model.isCoreBusy || model.isApplyingConfig || (!model.isCoreRunning && !model.verge.enableTunMode) || isLocked)

        Divider()
        Menu(l10n.t("native.menu.profiles")) {
            let users = model.profiles.userProfiles
            if users.isEmpty {
                Text(l10n.t("native.menu.noProfile"))
            } else {
                ForEach(users) { profile in
                    Button {
                        Task { await model.activateProfile(uid: profile.uid) }
                    } label: {
                        if model.profiles.current == profile.uid {
                            Label(profile.name, systemImage: "checkmark")
                        } else {
                            Text(profile.name)
                        }
                    }
                    .disabled(model.isSwitchingProfile || isLocked)
                }
            }
        }
        Button(l10n.t("native.menu.testDelays")) {
            Task { await model.testAllProxies() }
        }
        .disabled(!model.isCoreRunning || isLocked)
        Button(l10n.t("native.core.restart")) {
            Task { _ = await model.restartCore() }
        }
        .disabled(model.currentProfile == nil || model.isCoreBusy || model.isApplyingConfig || isLocked)
        Button(l10n.t("native.core.stop")) {
            Task { await model.stopCore() }
        }
        .disabled(!model.isCoreRunning || model.isCoreBusy || model.isApplyingConfig || isLocked)

        Divider()
        Button(l10n.t("shared.actions.closeAll")) {
            guard ExternalActionConfirmation.confirmCloseAllConnections(model: model, l10n: l10n) else { return }
            Task { await model.closeAllConnections(showToast: true) }
        }
        .disabled(!model.isCoreRunning || model.isApplyingConfig || isLocked)
        Button(l10n.t("native.settings.verge.copyEnv")) {
            model.copyEnvironmentExport()
        }
        .disabled(isLocked)

        Divider()
        Toggle(l10n.t("native.menu.trafficSpeed"), isOn: Binding(
            get: { model.verge.enableTraySpeed },
            set: { value in model.setVerge(\.enableTraySpeed, value) }
        ))
        .disabled(isLocked)

        Divider()
        Button(l10n.t("native.menu.show")) {
            showWindow()
        }
        .keyboardShortcut("o", modifiers: [.command, .shift])
        .disabled(isLocked)
        Button(l10n.t("native.menu.settings")) {
            showWindow(page: .settings)
        }
        .disabled(isLocked)
        Divider()
        Button(l10n.t("native.menu.quit")) {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private var coreStatusLine: String {
        switch model.coreState {
        case .running:
            return "\(l10n.t("native.core.running")) · mihomo \(model.coreVersion)"
        case .starting: return l10n.t("native.core.starting")
        case .stopping: return l10n.t("native.core.stopping")
        case .failed: return l10n.t("native.core.failed")
        case .stopped: return l10n.t("native.core.notRunning")
        }
    }
}

// MARK: - Commands

struct AppCommands: Commands {
    @ObservedObject var model: AppModel
    @ObservedObject var l10n: Localization
    @ObservedObject private var lifecycle = AppLifecycleState.shared
    @Environment(\.openWindow) private var openWindow

    private var isLocked: Bool { lifecycle.isTerminating }

    private func showWindow(page: AppPage? = nil) {
        if let page { model.currentPage = page }
        MainWindowPresenter.register(openWindow)
        model.activateMainWindow()
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(l10n.t("native.menu.show")) {
                showWindow()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(isLocked)
            Divider()
            Button(l10n.t("native.profiles.importUrl")) {
                showWindow(page: .profiles)
                model.commandRequest = CommandRequest(kind: .importProfile)
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(isLocked)
            Button(l10n.t("profiles.page.actions.updateAll")) {
                Task { await model.updateAllProfiles() }
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(model.isUpdatingAllProfiles || model.profiles.userProfiles.isEmpty || isLocked)
        }

        CommandGroup(replacing: .appSettings) {
            Button(l10n.t("native.menu.settings")) {
                showWindow(page: .settings)
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(isLocked)
        }

        CommandGroup(after: .appInfo) {
            Button(l10n.t("settings.components.verge.advanced.fields.checkUpdates")) {
                Task { await model.checkForUpdates() }
            }
            .disabled(model.isCheckingUpdate || isLocked)
        }

        CommandMenu(l10n.t("native.menu.core")) {
            Button(l10n.t("native.core.start")) {
                Task { _ = await model.startCore(showErrors: true) }
            }
            .disabled(!model.canStartCore || model.isApplyingConfig || isLocked)
            Button(l10n.t("native.core.restart")) {
                Task { _ = await model.restartCore() }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.currentProfile == nil || model.isCoreBusy || model.isApplyingConfig || isLocked)
            Button(l10n.t("native.core.stop")) {
                Task { await model.stopCore() }
            }
            .disabled(!model.isCoreRunning || model.isCoreBusy || model.isApplyingConfig || isLocked)
            Divider()
            Button(l10n.t("shared.actions.refresh")) {
                Task {
                    await model.refreshProxies()
                    await model.refreshRules()
                    await model.refreshConnectionSnapshot()
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!model.isCoreRunning || isLocked)
            Button(l10n.t("shared.actions.closeAll")) {
                guard ExternalActionConfirmation.confirmCloseAllConnections(model: model, l10n: l10n) else { return }
                Task { await model.closeAllConnections(showToast: true) }
            }
            .disabled(!model.isCoreRunning || model.isApplyingConfig || isLocked)
            Button(l10n.t("native.settings.verge.copyEnv")) {
                model.copyEnvironmentExport()
            }
            .disabled(isLocked)
            Divider()
            Button(l10n.t("settings.components.verge.advanced.fields.openConfDir")) {
                model.openDirectory(model.paths.home)
            }
            .disabled(isLocked)
            Button(l10n.t("native.logs.openLogs")) {
                model.openDirectory(model.paths.logsDirectory)
            }
            .disabled(isLocked)
        }

        CommandMenu(l10n.t("native.menu.mode")) {
            ForEach(ClashMode.allCases) { mode in
                Button {
                    Task { await model.switchMode(mode) }
                } label: {
                    if model.proxyMode == mode {
                        Label(l10n.t(mode.titleKey), systemImage: "checkmark")
                    } else {
                        Text(l10n.t(mode.titleKey))
                    }
                }
                .disabled(!model.isCoreRunning || model.isApplyingConfig || isLocked)
            }
        }

        CommandGroup(replacing: .help) {
            Button(l10n.t("settings.page.actions.manual")) {
                if let url = URL(string: "https://clash-verge-rev.github.io/index.html") {
                    NSWorkspace.shared.open(url)
                }
            }
            Button(l10n.t("settings.page.actions.github")) {
                if let url = URL(string: "https://github.com/clash-verge-rev/clash-verge-rev") {
                    NSWorkspace.shared.open(url)
                }
            }
            Divider()
            Button(l10n.t("settings.components.verge.advanced.fields.exportDiagnostics")) {
                model.exportDiagnostics()
            }
            .disabled(isLocked)
            Button(l10n.t("settings.components.verge.advanced.fields.openLogsDir")) {
                model.openDirectory(model.paths.logsDirectory)
            }
            .disabled(isLocked)
        }
    }
}

// MARK: - App delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum TerminationState {
        case idle, waiting, replied
    }

    private var terminationState: TerminationState = .idle
    private var terminationTimeoutTask: Task<Void, Never>?
    private var terminationShutdownTask: Task<Void, Never>?
    private var launchCompleted = false
    private var pendingOpenURLs: [URL] = []
    private var toastCancellable: AnyCancellable?
    private let networkMonitor = NetworkChangeMonitor()

    func applicationWillFinishLaunching(_ notification: Notification) {
        let model = AppModel.shared
        SingleInstanceCoordinator.shared.setForwardHandler { [weak self] urls in
            Task { @MainActor [weak self] in
                self?.handleForwardedRequest(urls)
            }
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
        let silent = model.verge.enableSilentStart && pendingOpenURLs.isEmpty
        MainWindowPresenter.configureLaunch(silent: silent)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchCompleted = true
        if !pendingOpenURLs.isEmpty {
            let urls = pendingOpenURLs
            pendingOpenURLs.removeAll()
            processOpenURLs(urls)
        } else if MainWindowPresenter.isSuppressingAutomaticWindowDisplay {
            MainWindowPresenter.reassertSilentLaunch()
        } else {
            NSApp.setActivationPolicy(.regular)
        }
        // RootView.onAppear also calls this; invoking it here guarantees silent starts
        // (whose window is hidden before appearing) still start the core.
        AppModel.shared.bootstrapInBackground()
        observeToasts()
        networkMonitor.start()
        warnIfTranslocatedIfNeeded()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Task { @MainActor in
            MainWindowPresenter.showMainWindow()
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        if !launchCompleted {
            pendingOpenURLs.append(contentsOf: urls)
            MainWindowPresenter.cancelSilentLaunch()
        } else {
            processOpenURLs(urls)
        }
    }

    private func processOpenURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        MainWindowPresenter.cancelSilentLaunch()
        AppModel.shared.handleOpenURLs(urls)
    }

    private func handleForwardedRequest(_ urls: [URL]) {
        if urls.isEmpty {
            AppModel.shared.activateMainWindow()
        } else {
            AppModel.shared.handleOpenURLs(urls)
        }
    }

    @objc private func handleWindowWillClose(_ notification: Notification) {
        guard !AppLifecycleState.shared.isTerminating,
              let window = notification.object as? NSWindow,
              MainWindowPresenter.isMainWindow(window) else { return }
        AutoLightweightController.shared.scheduleIfNeeded()
    }

    private func observeToasts() {
        let model = AppModel.shared
        toastCancellable = model.$toast.sink { [weak self] toast in
            guard let toast else { return }
            Task { @MainActor [weak self] in
                self?.notifyIfHidden(for: toast)
            }
        }
    }

    private func notifyIfHidden(for toast: ToastMessage) {
        switch toast.style {
        case .error, .warning:
            break
        default:
            return
        }
        guard !AppLifecycleState.shared.isTerminating else { return }
        guard !NSApp.isActive || !MainWindowPresenter.hasVisibleMainWindow() else { return }
        LocalNotificationService.shared.post(title: "Clash Verge", body: toast.message)
    }

    private func warnIfTranslocatedIfNeeded() {
        #if DEBUG
        // Debug builds (including `swift run` and debug .app bundles) are never blocked.
        return
        #else
        let paths = AppModel.shared.paths
        guard !paths.isDevelopment else { return }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        guard Bundle.main.bundlePath.contains("/AppTranslocation/") else { return }

        let chinese = ["zh", "zhtw"].contains(Localization.shared.language)
        let title = chinese ? "请将 Clash Verge 移动到“应用程序”文件夹" : "Move Clash Verge to Applications"
        let message = chinese
            ? "当前应用正在从 macOS 临时位置（App Translocation）运行。请将 Clash Verge.app 拖入 /Applications 后重新打开，以便系统代理与网络扩展正常工作。"
            : "Clash Verge is running from a temporary macOS App Translocation location. Move Clash Verge.app to /Applications and reopen it so system proxy and the network extension work reliably."
        AppModel.shared.appendLog(level: "warning", category: "App", message: message)

        if MainWindowPresenter.isSuppressingAutomaticWindowDisplay {
            LocalNotificationService.shared.post(title: title, body: message)
            return
        }

        Task { @MainActor in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = message
            alert.addButton(withTitle: chinese ? "在访达中显示" : "Reveal in Finder")
            alert.addButton(withTitle: chinese ? "继续" : "Continue")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            }
        }
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch terminationState {
        case .idle:
            terminationState = .waiting
            AppLifecycleState.shared.beginTermination()
            AutoLightweightController.shared.cancel()
            startGracefulShutdown(sender)
            return .terminateLater
        case .waiting, .replied:
            // Reuse the in-flight termination (already waiting on the single reply) and never
            // send a second reply(toApplicationShouldTerminate:) call.
            return .terminateCancel
        }
    }

    private func startGracefulShutdown(_ sender: NSApplication) {
        let model = AppModel.shared
        terminationShutdownTask = Task { @MainActor [weak self] in
            await model.shutdown()
            self?.finishTermination()
        }
        // Hard cap for Network Extension / core / admin-prompt waits; always reply exactly once.
        terminationTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.finishTermination()
        }
    }

    private func finishTermination() {
        guard terminationState == .waiting else { return }
        terminationState = .replied
        terminationTimeoutTask?.cancel()
        terminationTimeoutTask = nil
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        toastCancellable = nil
        AutoLightweightController.shared.cancel()
        networkMonitor.stop()
        NotificationCenter.default.removeObserver(self)
        SingleInstanceCoordinator.shared.release()
    }
}

// MARK: - Background services

/// Delivers warning/error toasts as local notifications when the window is not visible.
final class LocalNotificationService {
    static let shared = LocalNotificationService()

    private init() {}

    func post(title: String, body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                Self.deliver(title: title, body: body, center: center)
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted {
                        Self.deliver(title: title, body: body, center: center)
                    }
                }
            default:
                break
            }
        }
    }

    private static func deliver(title: String, body: String, center: UNUserNotificationCenter) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request) { _ in }
    }
}

/// Re-applies the system proxy on the active network service after a network switch, debounced
/// and only when the user already enabled the system proxy. Silent (no error toasts).
@MainActor
final class NetworkChangeMonitor {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "io.github.clash-verge-rev.clash-verge-rev.network-monitor")
    private var lastSignature: String?
    private var debounceTask: Task<Void, Never>?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces
                .map { "\(String(describing: $0.type)):\($0.name)" }
                .sorted()
                .joined(separator: ",")
            let signature = "\(path.status == .satisfied ? "satisfied" : "unsatisfied")|\(interfaces)"
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.pathDidUpdate(signature: signature, satisfied: satisfied)
            }
        }
        monitor.start(queue: queue)
    }

    private func pathDidUpdate(signature: String, satisfied: Bool) {
        let previous = lastSignature
        lastSignature = signature
        guard previous != nil, previous != signature, satisfied else { return }
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await self?.reapplySystemProxyAfterNetworkChange()
        }
    }

    private func reapplySystemProxyAfterNetworkChange() async {
        guard !AppLifecycleState.shared.isTerminating else { return }
        let model = AppModel.shared
        guard model.isBootstrapped, !model.isShuttingDown, !model.isReloadingAfterRestore else { return }
        await model.refreshSystemProxyStatus()
        guard !Task.isCancelled else { return }
        guard model.verge.enableSystemProxy,
              model.isCoreRunning,
              !model.isApplyingConfig,
              !model.isApplyingSystemProxy else { return }
        let status = model.systemProxyStatus
        if status?.enabled != true || status?.port != model.mixedPort {
            await model.applySystemProxy(enabled: true, silent: true)
        }
    }

    func stop() {
        monitor.cancel()
        debounceTask?.cancel()
        debounceTask = nil
    }
}

// MARK: - SwiftUI helpers

struct WindowAccessor: NSViewRepresentable {
    var onResolve: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                window.identifier = NSUserInterfaceItemIdentifier("clashVergeMainWindow")
                window.tabbingMode = .disallowed
                window.minSize = AppWindowMetrics.minSize
                window.title = "Clash Verge"
                window.isReleasedWhenClosed = false
            }
        }
        return view
    }

    // Window setup happens once in makeNSView; telemetry updates never need to re-run it.
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - External link confirmation & import

/// Summary of an external remote link shown to the user before any download or write happens.
@MainActor
private enum ExternalLinkImportConfirmation {
    struct Target {
        let rawLink: String
        let action: String?
        let host: String
        let subscriptionURL: String
        let name: String?
    }

    static func target(for url: URL) -> Target? {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "clash" || scheme == "clash-verge" {
            guard let parsed = DeepLinkParser.parse(url) else { return nil }
            let action = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return Target(
                rawLink: url.absoluteString,
                action: action.isEmpty ? nil : action,
                host: host(for: parsed.subscriptionURL),
                subscriptionURL: parsed.subscriptionURL,
                name: parsed.name
            )
        }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return nil }
            return Target(
                rawLink: url.absoluteString,
                action: nil,
                host: host,
                subscriptionURL: url.absoluteString,
                name: nil
            )
        }
        return nil
    }

    private static func host(for rawURL: String) -> String {
        if let host = URLComponents(string: rawURL)?.host, !host.isEmpty { return host }
        if let host = URL(string: rawURL)?.host, !host.isEmpty { return host }
        return "—"
    }

    static func summary(for target: Target, l10n: Localization) -> String {
        var lines: [String] = []
        if target.rawLink != target.subscriptionURL {
            lines.append("\(l10n.t("native.deepLink.source")): \(target.rawLink)")
        }
        if let action = target.action, !action.isEmpty {
            lines.append("\(l10n.t("native.deepLink.action")): \(action)")
        }
        lines.append("\(l10n.t("native.deepLink.targetHost")): \(target.host)")
        lines.append("\(l10n.t("native.deepLink.targetURL")): \(target.subscriptionURL)")
        if let name = target.name, !name.isEmpty {
            lines.append("\(l10n.t("native.deepLink.name")): \(name)")
        }
        lines.append("")
        lines.append(l10n.t("native.deepLink.confirmHint"))
        return lines.joined(separator: "\n")
    }

    static func confirm(_ target: Target, l10n: Localization) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = l10n.t("native.deepLink.confirmTitle")
        alert.informativeText = summary(for: target, l10n: l10n)
        alert.addButton(withTitle: l10n.t("native.common.import"))
        alert.addButton(withTitle: l10n.t("native.common.cancel"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func showInvalidAlert(l10n: Localization) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n.t("native.deepLink.invalidTitle")
        alert.informativeText = l10n.t("native.deepLink.invalidMessage")
        alert.addButton(withTitle: l10n.t("native.common.ok"))
        NSApp.activate(ignoringOtherApps: true)
        _ = alert.runModal()
    }
}

/// Serialises confirmations and imports for URLs received while running, during cold start or
/// forwarded from a secondary instance. Nothing is fetched or written until the user confirms.
@MainActor
final class ExternalLinkImportCoordinator {
    static let shared = ExternalLinkImportCoordinator()

    private var pending: [URL] = []
    private var draining = false

    private init() {}

    func enqueue(_ urls: [URL], model: AppModel) {
        guard !urls.isEmpty else { return }
        pending.append(contentsOf: urls)
        guard !draining else { return }
        draining = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drain(model: model)
        }
    }

    private func drain(model: AppModel) async {
        defer { draining = false }
        while !pending.isEmpty {
            let url = pending.removeFirst()
            await process(url, model: model)
        }
    }

    private func process(_ url: URL, model: AppModel) async {
        let l10n = Localization.shared
        let previousError = model.lastErrorMessage
        let previousToast = model.toast?.id
        let ok: Bool
        if url.isFileURL {
            // Local files keep direct import; external remote links always require confirmation.
            ok = await model.importLocalProfile(from: url)
        } else {
            guard let target = ExternalLinkImportConfirmation.target(for: url) else {
                ExternalLinkImportConfirmation.showInvalidAlert(l10n: l10n)
                return
            }
            guard ExternalLinkImportConfirmation.confirm(target, l10n: l10n) else { return }
            ok = await model.importRemoteProfileForDeepLink(url: target.subscriptionURL, name: target.name)
        }
        guard !ok else { return }
        let toastUnchanged = model.toast?.id == previousToast || model.toast == nil
        if model.lastErrorMessage == previousError, toastUnchanged {
            model.showToast(
                Localization.shared.t("profiles.page.feedback.errors.importFailed"),
                style: .error,
                duration: 4.5
            )
        }
    }
}

extension AppModel {
    func activateMainWindow() {
        MainWindowPresenter.showMainWindow()
    }

    func handleOpenURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        currentPage = .profiles
        activateMainWindow()
        ExternalLinkImportCoordinator.shared.enqueue(urls, model: self)
    }

    /// Confirmed deep-link imports must never auto-apply to an empty runtime configuration.
    /// This mirrors `importRemoteProfile` without the empty-profile `applyConfiguration()` step.
    @discardableResult
    func importRemoteProfileForDeepLink(url: String, name: String? = nil) async -> Bool {
        if rejectIfConfigLoadFailed() { return false }
        guard await beginProfileImport() else { return false }
        defer { endProfileImport() }
        do {
            let item = try await profileService.importRemote(urlString: url, name: name, localProxy: nil)
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            profiles = await profileService.snapshot()
            guard !isShuttingDown, !isReloadingAfterRestore else { return false }
            appendLog(level: "info", category: "Profile", message: "Imported subscription \(item.name)")
            showToast(Localization.shared.t("native.profiles.imported"), style: .success)
            return true
        } catch {
            if !isShuttingDown, !isReloadingAfterRestore {
                if let profileError = error as? ProfileServiceError, profileError == .restoreInProgress {
                    return false
                }
                showError(error, prefix: Localization.shared.t("profiles.page.feedback.errors.importFailed"))
            }
            return false
        }
    }
}
