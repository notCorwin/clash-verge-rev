import Foundation
import NetworkExtension
import SystemExtensions
import ClashVergeTunnelShared

public enum NetworkExtensionState: Equatable, Sendable {
    case inactive
    case activating
    case active
    case needsApproval
    case failed(String)

    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    public var isBusy: Bool {
        switch self {
        case .activating, .needsApproval: return true
        default: return false
        }
    }
}

public enum NetworkExtensionError: LocalizedError, Equatable, Sendable {
    case invalidConfiguration
    case needsApproval
    case missingEntitlement
    case unsupportedBundleLocation
    case extensionNotFound
    case invalidSignature
    case forbiddenByPolicy
    case activationRequiresReboot
    case activationTimedOut
    case activationFailed(String)
    case connectionTimedOut
    case disconnectTimedOut

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return "The Network Extension configuration is invalid."
        case .needsApproval:
            return "Clash Verge needs to be approved in System Settings → General → Login Items & Extensions → Network Extensions, then enable TUN Mode again."
        case .missingEntitlement:
            return "This build is not authorized to use Network Extension. Sign the app and its network extension with the Network Extension entitlement and matching provisioning profiles."
        case .unsupportedBundleLocation:
            return "Move Clash Verge to /Applications before enabling TUN Mode so macOS can install the network extension."
        case .extensionNotFound:
            return "The bundled network extension is missing. Rebuild the app with the network extension target."
        case .invalidSignature:
            return "The network extension signature is invalid or its provisioning profile does not match."
        case .forbiddenByPolicy:
            return "macOS policy does not allow this network extension to be activated."
        case .activationRequiresReboot:
            return "The network extension will become available after the next restart."
        case .activationTimedOut:
            return "The network extension activation request timed out."
        case .activationFailed(let message):
            return "Could not activate the network extension: \(message)"
        case .connectionTimedOut:
            return "The network extension did not become active in time."
        case .disconnectTimedOut:
            return "The network extension did not stop in time."
        }
    }
}

/// Small async mutex used to serialise the controller's lifecycle operations without
/// blocking any thread while a Network Extension IPC call is in flight.
private final class NetworkExtensionAsyncLock: @unchecked Sendable {
    private let lock = NSLock()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !locked {
                locked = true
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            locked = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

/// Owns the app side of the macOS Network Extension integration:
/// system-extension activation plus a `NETransparentProxyManager` configuration whose
/// provider is the bundled transparent proxy extension.
public final class NetworkExtensionController: @unchecked Sendable {
    public let extensionBundleIdentifier: String

    /// Called when the controller learns about a state change (including approval prompts).
    public var stateHandler: (@Sendable (NetworkExtensionState) -> Void)?
    /// Generation-aware variant of `stateHandler`. When set it receives a monotonically
    /// increasing generation so listeners can ignore stale reports from superseded operations.
    public var stateWithGenerationHandler: (@Sendable (NetworkExtensionState, UInt64) -> Void)?

    private static let connectionTimeout: TimeInterval = 15
    private static let disconnectTimeout: TimeInterval = 6
    private static let activationTimeout: TimeInterval = 30
    private var statusObserver: NSObjectProtocol?

    private let lifecycleLock = NetworkExtensionAsyncLock()
    private let statusLock = NSLock()
    private var operationGeneration: UInt64 = 0
    private var activeOperations = 0
    private var notificationSequence: UInt64 = 0
    private var lastReportedState: NetworkExtensionState?

    public init(extensionBundleIdentifier: String = TunnelConstants.extensionBundleIdentifier) {
        self.extensionBundleIdentifier = extensionBundleIdentifier
        self.statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { [weak self] in
                await self?.handleStatusNotification()
            }
        }
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
    }

    // MARK: - Generation bookkeeping

    /// Latest lifecycle generation. Useful for callers that also apply states returned
    /// directly by `start`/`stop`/`refreshState`.
    public var currentGeneration: UInt64 {
        statusLock.lock()
        defer { statusLock.unlock() }
        return operationGeneration
    }

    private func beginOperation() -> UInt64 {
        statusLock.lock()
        operationGeneration &+= 1
        activeOperations += 1
        let generation = operationGeneration
        statusLock.unlock()
        return generation
    }

    private func endOperation() {
        statusLock.lock()
        activeOperations = max(0, activeOperations - 1)
        statusLock.unlock()
    }

    private func report(
        _ state: NetworkExtensionState,
        generation: UInt64,
        requireIdle: Bool = false,
        notificationSequence: UInt64? = nil
    ) {
        statusLock.lock()
        guard generation == operationGeneration else {
            statusLock.unlock()
            return
        }
        if requireIdle, activeOperations > 0 {
            statusLock.unlock()
            return
        }
        if let notificationSequence, notificationSequence != self.notificationSequence {
            statusLock.unlock()
            return
        }
        if lastReportedState == state {
            statusLock.unlock()
            return
        }
        lastReportedState = state
        statusLock.unlock()
        if let stateWithGenerationHandler {
            stateWithGenerationHandler(state, generation)
        }
        stateHandler?(state)
    }

    private func withStatusLock<T>(_ body: () -> T) -> T {
        statusLock.lock()
        defer { statusLock.unlock() }
        return body()
    }

    private func handleStatusNotification() async {
        let (generation, idle, sequence): (UInt64, Bool, UInt64) = withStatusLock {
            let generation = operationGeneration
            let idle = activeOperations == 0
            notificationSequence &+= 1
            return (generation, idle, notificationSequence)
        }
        // A lifecycle operation owns the state while it runs; it reports its own result.
        guard idle else { return }
        let state = await currentState()
        report(state, generation: generation, requireIdle: true, notificationSequence: sequence)
    }

    // MARK: - Status

    public func currentState() async -> NetworkExtensionState {
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            guard let manager = matchingManager(in: managers) else { return .inactive }
            return Self.mapStatus(manager.connection.status, isEnabled: manager.isEnabled)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    static func mapStatus(_ status: NEVPNStatus, isEnabled: Bool) -> NetworkExtensionState {
        guard isEnabled else { return .inactive }
        switch status {
        case .connected, .reasserting:
            return .active
        case .connecting, .disconnecting:
            return .activating
        case .disconnected, .invalid:
            return .inactive
        @unknown default:
            return .inactive
        }
    }

    /// Removes plaintext SOCKS credentials from a persisted provider configuration.
    static func sanitizedProviderConfiguration(_ values: [String: Any]) -> [String: Any] {
        var sanitized = values
        sanitized.removeValue(forKey: "proxyUsername")
        sanitized.removeValue(forKey: "proxyPassword")
        return sanitized
    }

    /// Sleeps without observing task cancellation. Used while unwinding a
    /// cancelled/failed start, when the surrounding task is already cancelled.
    static func sleepForTeardown(_ nanoseconds: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let delay = DispatchTimeInterval.nanoseconds(Int(min(nanoseconds, UInt64(Int.max))))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                continuation.resume()
            }
        }
    }

    /// Stops a connection that was started by an attempt which then failed or was
    /// cancelled. `startVPNTunnel()` reports `.disconnected` until the system starts
    /// the tunnel, so a terminal status right after the request must not short-circuit
    /// cleanup: issue `stopVPNTunnel()` unconditionally and wait briefly for a racing
    /// `.connecting`/`.connected` transition to surface and be stopped as well.
    static func stopStartedConnection(
        status: @escaping () -> NEVPNStatus,
        stop: @escaping () -> Void,
        now: @escaping () -> Date = { Date() },
        sleep: @escaping (UInt64) async -> Void = { await NetworkExtensionController.sleepForTeardown($0) },
        timeout: TimeInterval = 6,
        gracePeriod: TimeInterval = 1.0
    ) async -> Bool {
        let startedAt = now()
        let deadline = startedAt.addingTimeInterval(timeout)
        var lastStopAt = startedAt
        var observedNonTerminal = false
        stop()

        while true {
            let current = now()
            let currentStatus = status()
            switch currentStatus {
            case .disconnected, .invalid:
                if observedNonTerminal {
                    return true
                }
                if current.timeIntervalSince(startedAt) >= gracePeriod {
                    if current.timeIntervalSince(lastStopAt) >= 0.2 {
                        stop()
                        lastStopAt = current
                    }
                    return true
                }
            default:
                observedNonTerminal = true
                if current.timeIntervalSince(lastStopAt) >= 0.2 {
                    stop()
                    lastStopAt = current
                }
            }
            if current >= deadline {
                stop()
                ExtensionAppLog.warning("Timed out stopping partially started Network Extension connection.")
                return false
            }
            let remaining = deadline.timeIntervalSince(current)
            let interval = max(0.01, min(0.1, remaining))
            await sleep(UInt64(interval * 1_000_000_000))
        }
    }

    public func refreshState() async -> NetworkExtensionState {
        let result = await refreshStateWithGeneration()
        return result.state
    }

    /// Like `refreshState`, but also returns the generation of this refresh so callers
    /// can drop the result if a newer lifecycle operation has since taken over.
    public func refreshStateWithGeneration() async -> (state: NetworkExtensionState, generation: UInt64) {
        await lifecycleLock.acquire()
        let generation = beginOperation()
        defer {
            endOperation()
            lifecycleLock.release()
        }
        let state = await currentState()
        report(state, generation: generation)
        return (state, generation)
    }

    // MARK: - Activation

    /// Activates the bundled system extension. macOS may require user approval on first use.
    public func activateExtension() async throws {
        await lifecycleLock.acquire()
        let generation = beginOperation()
        defer {
            endOperation()
            lifecycleLock.release()
        }
        try await activateExtensionLocked(generation: generation)
    }

    private func activateExtensionLocked(generation: UInt64) async throws {
        report(.activating, generation: generation)
        do {
            let result = try await SystemExtensionActivator.activate(
                identifier: extensionBundleIdentifier,
                timeout: Self.activationTimeout,
                onNeedsApproval: { [weak self] in
                    self?.report(.needsApproval, generation: generation)
                }
            )
            switch result {
            case .completed:
                return
            case .willCompleteAfterReboot:
                let error = NetworkExtensionError.activationRequiresReboot
                report(Self.state(for: error), generation: generation)
                throw error
            @unknown default:
                let error = NetworkExtensionError.activationFailed("Unknown activation result.")
                report(Self.state(for: error), generation: generation)
                throw error
            }
        } catch {
            let mapped = Self.mapActivationError(error)
            report(Self.state(for: mapped), generation: generation)
            throw mapped
        }
    }

    // MARK: - Transparent proxy lifecycle

    /// Ensures the system extension is active and starts the transparent proxy with `configuration`.
    public func start(configuration: TransparentProxyConfiguration) async throws {
        await lifecycleLock.acquire()
        let generation = beginOperation()
        defer {
            endOperation()
            lifecycleLock.release()
        }
        guard configuration.isValid else {
            let error = NetworkExtensionError.invalidConfiguration
            report(Self.state(for: error), generation: generation)
            throw error
        }
        report(.activating, generation: generation)
        var startedConnection = false
        var startedManager: NETransparentProxyManager?
        var configuredManager: NETransparentProxyManager?
        do {
            try await activateExtensionLocked(generation: generation)
            try Task.checkCancellation()
            // If activation was waiting for approval, switch back to activating while
            // the tunnel configuration is saved and started.
            report(.activating, generation: generation)
            let existingManagers = try await NETransparentProxyManager.loadAllFromPreferences()
            try Task.checkCancellation()
            let manager = matchingManager(in: existingManagers) ?? NETransparentProxyManager()
            if manager.connection.status != .disconnected && manager.connection.status != .invalid {
                manager.connection.stopVPNTunnel()
                guard try await waitForDisconnect(manager) else {
                    throw NetworkExtensionError.disconnectTimedOut
                }
            }

            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = extensionBundleIdentifier
            proto.serverAddress = "127.0.0.1"
            proto.providerConfiguration = configuration.providerConfiguration()
            proto.disconnectOnSleep = false

            manager.protocolConfiguration = proto
            manager.localizedDescription = "Clash Verge"
            manager.isEnabled = true
            try await manager.saveToPreferences()
            configuredManager = manager
            try Task.checkCancellation()
            try await manager.loadFromPreferences()
            try Task.checkCancellation()
            try manager.connection.startVPNTunnel()
            startedConnection = true
            startedManager = manager
            try await waitForConnection(manager)
            report(.active, generation: generation)
            ExtensionAppLog.info("Network Extension transparent proxy active on \(configuration.proxyHost):\(configuration.proxyPort).")
        } catch {
            // Only clean up a connection created by this start attempt. A pre-existing
            // active tunnel must not be torn down when activation/validation fails early.
            if startedConnection, let startedManager {
                await stopPartialConnection(manager: startedManager)
            }
            if let manager = startedManager ?? configuredManager {
                await clearStoredCredentialsIfNeeded(manager: manager)
            }
            let mapped: NetworkExtensionError
            if let networkError = error as? NetworkExtensionError {
                mapped = networkError
            } else {
                mapped = Self.mapActivationError(error)
            }
            report(Self.state(for: mapped), generation: generation)
            throw mapped
        }
    }

    /// Stops the transparent proxy connection and returns the final reported state.
    /// The saved configuration stays in place for faster subsequent starts and can be
    /// managed by the user in System Settings.
    @discardableResult
    public func stop() async -> NetworkExtensionState {
        await lifecycleLock.acquire()
        let generation = beginOperation()
        defer {
            endOperation()
            lifecycleLock.release()
        }
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            for manager in managers where isMatchingManager(manager) {
                let status = manager.connection.status
                if status != .disconnected && status != .invalid {
                    manager.connection.stopVPNTunnel()
                    guard try await waitForDisconnect(manager) else {
                        throw NetworkExtensionError.disconnectTimedOut
                    }
                }
                await clearStoredCredentialsIfNeeded(manager: manager)
            }
            report(.inactive, generation: generation)
            return .inactive
        } catch {
            ExtensionAppLog.warning("Failed to stop Network Extension: \(error.localizedDescription)")
            if let managers = try? await NETransparentProxyManager.loadAllFromPreferences() {
                for manager in managers where isMatchingManager(manager) {
                    await clearStoredCredentialsIfNeeded(manager: manager)
                }
            }
            let state: NetworkExtensionState
            if let networkError = error as? NetworkExtensionError {
                state = Self.state(for: networkError)
            } else {
                state = .failed(error.localizedDescription)
            }
            report(state, generation: generation)
            return state
        }
    }

    // MARK: - Helpers

    private func isMatchingManager(_ manager: NETransparentProxyManager) -> Bool {
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
            == extensionBundleIdentifier
    }

    private func matchingManager(in managers: [NETransparentProxyManager]) -> NETransparentProxyManager? {
        managers.first { isMatchingManager($0) }
    }

    private func waitForConnection(_ manager: NETransparentProxyManager) async throws {
        let started = Date()
        let deadline = started.addingTimeInterval(Self.connectionTimeout)
        while Date() < deadline {
            if Task.isCancelled { throw CancellationError() }
            switch manager.connection.status {
            case .connected:
                return
            case .disconnected, .invalid:
                // Right after startVPNTunnel() the connection may still report its old
                // state for a moment; fail fast only if it never left that state.
                if Date().timeIntervalSince(started) > 1 {
                    throw NetworkExtensionError.connectionTimedOut
                }
            default:
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        throw NetworkExtensionError.connectionTimedOut
    }

    private func stopPartialConnection(manager: NETransparentProxyManager) async {
        let stopped = await Self.stopStartedConnection(
            status: { manager.connection.status },
            stop: { manager.connection.stopVPNTunnel() },
            timeout: Self.disconnectTimeout,
            gracePeriod: 1.0
        )
        if stopped {
            ExtensionAppLog.info("Stopped partially started Network Extension connection.")
        }
    }

    /// Persisted `NETunnelProviderProtocol.providerConfiguration` must not keep
    /// plaintext proxy credentials after the tunnel is stopped. The next start
    /// rebuilds the configuration from the current runtime settings.
    private func clearStoredCredentialsIfNeeded(manager: NETransparentProxyManager) async {
        guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
              let values = proto.providerConfiguration,
              values["proxyUsername"] != nil || values["proxyPassword"] != nil else { return }
        let sanitized = Self.sanitizedProviderConfiguration(values)
        proto.providerConfiguration = sanitized
        manager.protocolConfiguration = proto
        do {
            try await manager.saveToPreferences()
            try? await manager.loadFromPreferences()
            ExtensionAppLog.info("Cleared stored transparent proxy credentials.")
        } catch {
            ExtensionAppLog.warning("Failed to clear stored transparent proxy credentials: \(error.localizedDescription)")
        }
    }

    private func waitForDisconnect(_ manager: NETransparentProxyManager) async throws -> Bool {
        let deadline = Date().addingTimeInterval(Self.disconnectTimeout)
        while Date() < deadline {
            let status = manager.connection.status
            if status == .disconnected || status == .invalid { return true }
            if Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let status = manager.connection.status
        return status == .disconnected || status == .invalid
    }

    static func mapActivationError(_ error: Error) -> NetworkExtensionError {
        if let error = error as? NetworkExtensionError { return error }
        let code: OSSystemExtensionError.Code?
        if let extensionError = error as? OSSystemExtensionError {
            code = extensionError.code
        } else {
            let nsError = error as NSError
            if nsError.domain == OSSystemExtensionErrorDomain || nsError.domain == OSSystemExtensionError.errorDomain {
                code = OSSystemExtensionError.Code(rawValue: nsError.code)
            } else {
                code = nil
            }
        }
        guard let code else {
            return .activationFailed(error.localizedDescription)
        }
        switch code {
        case .missingEntitlement:
            return .missingEntitlement
        case .unsupportedParentBundleLocation:
            return .unsupportedBundleLocation
        case .extensionNotFound:
            return .extensionNotFound
        case .codeSignatureInvalid, .validationFailed:
            return .invalidSignature
        case .forbiddenBySystemPolicy:
            return .forbiddenByPolicy
        case .authorizationRequired:
            return .needsApproval
        case .requestCanceled, .requestSuperseded:
            return .activationFailed(error.localizedDescription)
        case .extensionMissingIdentifier, .duplicateExtensionIdentifer, .unknownExtensionCategory, .unknown:
            return .activationFailed(error.localizedDescription)
        @unknown default:
            return .activationFailed(error.localizedDescription)
        }
    }

    /// Chooses the failure for an activation request timeout. A plain hang is never
    /// reported as awaiting user approval; only an explicit approval callback qualifies.
    static func timeoutError(awaitingApproval: Bool) -> NetworkExtensionError {
        awaitingApproval ? .needsApproval : .activationTimedOut
    }

    public static func state(for error: NetworkExtensionError) -> NetworkExtensionState {
        switch error {
        case .needsApproval:
            return .needsApproval
        default:
            return .failed(error.localizedDescription)
        }
    }
}

/// Small app logging helper kept independent from the UI's file logger so the controller can
/// be used from tests and background tasks.
enum ExtensionAppLog {
    static func info(_ message: String) {
        NSLog("[ClashVerge] %@", message)
    }

    static func warning(_ message: String) {
        NSLog("[ClashVerge] warning: %@", message)
    }
}

// MARK: - System extension request bridge

private final class SystemExtensionActivator: NSObject, OSSystemExtensionRequestDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<OSSystemExtensionRequest.Result, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var selfReference: SystemExtensionActivator?
    private var awaitingApproval = false
    private let onNeedsApproval: @Sendable () -> Void
    private let callbackQueue = DispatchQueue(label: "io.github.clash-verge-rev.system-extension-activation")

    private init(onNeedsApproval: @escaping @Sendable () -> Void) {
        self.onNeedsApproval = onNeedsApproval
    }

    static func activate(
        identifier: String,
        timeout: TimeInterval,
        onNeedsApproval: @escaping @Sendable () -> Void = {}
    ) async throws -> OSSystemExtensionRequest.Result {
        let activator = SystemExtensionActivator(onNeedsApproval: onNeedsApproval)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                activator.lock.lock()
                activator.continuation = continuation
                activator.selfReference = activator
                activator.lock.unlock()

                if Task.isCancelled {
                    activator.finish(.failure(CancellationError()))
                    return
                }
                let request = OSSystemExtensionRequest.activationRequest(
                    forExtensionWithIdentifier: identifier,
                    queue: activator.callbackQueue
                )
                request.delegate = activator
                OSSystemExtensionManager.shared.submitRequest(request)

                let timeoutItem = DispatchWorkItem { [weak activator] in
                    guard let activator else { return }
                    activator.lock.lock()
                    let awaiting = activator.awaitingApproval
                    activator.lock.unlock()
                    // Only report needsApproval when the delegate explicitly told us the
                    // system is waiting for the user; a plain timeout is not an approval prompt.
                    activator.finish(.failure(NetworkExtensionController.timeoutError(awaitingApproval: awaiting)))
                }
                activator.lock.lock()
                if activator.continuation == nil {
                    activator.lock.unlock()
                    timeoutItem.cancel()
                    return
                }
                activator.timeoutWorkItem = timeoutItem
                activator.lock.unlock()
                activator.callbackQueue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
            }
        } onCancel: {
            activator.finish(.failure(CancellationError()))
        }
    }

    private func finish(_ result: Result<OSSystemExtensionRequest.Result, Error>) {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        selfReference = nil
        awaitingApproval = false
        lock.unlock()
        continuation.resume(with: result)
    }

    func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        // Per the SDK the request stays pending until the user approves; keep the delegate
        // alive and the continuation pending while reporting the approval state.
        lock.lock()
        let active = continuation != nil
        let shouldNotify = active && !awaitingApproval
        if active { awaitingApproval = true }
        lock.unlock()
        if shouldNotify {
            onNeedsApproval()
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        finish(.failure(error))
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        finish(.success(result))
    }
}
