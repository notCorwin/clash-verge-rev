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
        case .activationFailed(let message):
            return "Could not activate the network extension: \(message)"
        case .connectionTimedOut:
            return "The network extension did not become active in time."
        case .disconnectTimedOut:
            return "The network extension did not stop in time."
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

    private static let connectionTimeout: TimeInterval = 15
    private static let disconnectTimeout: TimeInterval = 6
    private static let activationTimeout: TimeInterval = 30
    private var statusObserver: NSObjectProtocol?

    public init(extensionBundleIdentifier: String = TunnelConstants.extensionBundleIdentifier) {
        self.extensionBundleIdentifier = extensionBundleIdentifier
        self.statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                let state = await self.currentState()
                self.report(state)
            }
        }
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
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

    // MARK: - Activation

    /// Activates the bundled system extension. macOS may require user approval on first use.
    public func activateExtension() async throws {
        report(.activating)
        do {
            let result = try await SystemExtensionActivator.activate(
                identifier: extensionBundleIdentifier,
                timeout: Self.activationTimeout
            )
            switch result {
            case .completed:
                return
            case .willCompleteAfterReboot:
                report(.failed(NetworkExtensionError.activationRequiresReboot.localizedDescription))
                throw NetworkExtensionError.activationRequiresReboot
            @unknown default:
                report(.failed("Unknown system extension activation result."))
                throw NetworkExtensionError.activationFailed("Unknown activation result.")
            }
        } catch {
            let mapped = Self.mapActivationError(error)
            report(Self.state(for: mapped))
            throw mapped
        }
    }

    // MARK: - Transparent proxy lifecycle

    /// Ensures the system extension is active and starts the transparent proxy with `configuration`.
    public func start(configuration: TransparentProxyConfiguration) async throws {
        guard configuration.isValid else {
            report(.failed(NetworkExtensionError.invalidConfiguration.localizedDescription))
            throw NetworkExtensionError.invalidConfiguration
        }
        report(.activating)
        do {
            try await activateExtension()
            let existingManagers = try await NETransparentProxyManager.loadAllFromPreferences()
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
            try await manager.loadFromPreferences()
            try manager.connection.startVPNTunnel()
            try await waitForConnection(manager)
            report(.active)
            ExtensionAppLog.info("Network Extension transparent proxy active on \(configuration.proxyHost):\(configuration.proxyPort).")
        } catch let error as NetworkExtensionError {
            await stopPartialConnection()
            report(Self.state(for: error))
            throw error
        } catch {
            let mapped = Self.mapActivationError(error)
            await stopPartialConnection()
            report(Self.state(for: mapped))
            throw mapped
        }
    }

    /// Stops the transparent proxy connection. The saved configuration stays in place for
    /// faster subsequent starts and can be managed by the user in System Settings.
    public func stop() async {
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            for manager in managers where matchingManager(in: [manager]) != nil {
                if manager.connection.status != .disconnected && manager.connection.status != .invalid {
                    manager.connection.stopVPNTunnel()
                    guard try await waitForDisconnect(manager) else {
                        throw NetworkExtensionError.disconnectTimedOut
                    }
                }
            }
            report(.inactive)
        } catch {
            ExtensionAppLog.warning("Failed to stop Network Extension: \(error.localizedDescription)")
            report(.failed(error.localizedDescription))
        }
    }

    // MARK: - Helpers

    private func matchingManager(in managers: [NETransparentProxyManager]) -> NETransparentProxyManager? {
        managers.first { manager in
            (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                == extensionBundleIdentifier
        }
    }

    private func waitForConnection(_ manager: NETransparentProxyManager) async throws {
        let started = Date()
        let deadline = started.addingTimeInterval(Self.connectionTimeout)
        while Date() < deadline {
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

    private func stopPartialConnection() async {
        do {
            let managers = try await NETransparentProxyManager.loadAllFromPreferences()
            if let manager = matchingManager(in: managers),
               manager.connection.status != .disconnected && manager.connection.status != .invalid {
                manager.connection.stopVPNTunnel()
                _ = try? await waitForDisconnect(manager)
            }
        } catch {
            // Best-effort cleanup for a failed start.
        }
    }

    private func waitForDisconnect(_ manager: NETransparentProxyManager) async throws -> Bool {
        let deadline = Date().addingTimeInterval(Self.disconnectTimeout)
        while Date() < deadline {
            let status = manager.connection.status
            if status == .disconnected || status == .invalid { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let status = manager.connection.status
        return status == .disconnected || status == .invalid
    }


    private func report(_ state: NetworkExtensionState) {
        stateHandler?(state)
    }

    public func refreshState() async -> NetworkExtensionState {
        let state = await currentState()
        report(state)
        return state
    }

    static func mapActivationError(_ error: Error) -> NetworkExtensionError {
        if let error = error as? NetworkExtensionError { return error }
        let nsError = error as NSError
        guard nsError.domain == OSSystemExtensionErrorDomain else {
            return .activationFailed(error.localizedDescription)
        }
        switch nsError.code {
        case 2: return .missingEntitlement
        case 3: return .unsupportedBundleLocation
        case 4: return .extensionNotFound
        case 8, 9: return .invalidSignature
        case 10: return .forbiddenByPolicy
        case 11, 12: return .activationFailed(nsError.localizedDescription)
        case 13: return .needsApproval
        default: return .activationFailed(nsError.localizedDescription)
        }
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
    private let callbackQueue = DispatchQueue(label: "io.github.clash-verge-rev.system-extension-activation")

    static func activate(
        identifier: String,
        timeout: TimeInterval
    ) async throws -> OSSystemExtensionRequest.Result {
        let activator = SystemExtensionActivator()
        return try await withCheckedThrowingContinuation { continuation in
            activator.lock.lock()
            activator.continuation = continuation
            activator.selfReference = activator
            activator.lock.unlock()

            let request = OSSystemExtensionRequest.activationRequest(
                forExtensionWithIdentifier: identifier,
                queue: activator.callbackQueue
            )
            request.delegate = activator
            OSSystemExtensionManager.shared.submitRequest(request)

            let timeoutItem = DispatchWorkItem { [weak activator] in
                guard let activator else { return }
                activator.finish(.failure(NetworkExtensionError.needsApproval))
            }
            activator.lock.lock()
            activator.timeoutWorkItem = timeoutItem
            activator.lock.unlock()
            activator.callbackQueue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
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
        // Fail promptly so the app can point the user to System Settings. The request
        // remains with the system and the extension becomes usable once approved.
        finish(.failure(NetworkExtensionError.needsApproval))
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        finish(.failure(error))
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        finish(.success(result))
    }
}
