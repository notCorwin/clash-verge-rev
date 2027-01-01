import Foundation
import Network
import NetworkExtension
import ClashVergeTunnelShared
import ClashVergeNetworkExtensionShim

/// macOS Network Extension transparent proxy provider.
///
/// It receives outbound TCP and UDP flows from the system and forwards them to the local
/// mihomo mixed port (SOCKS5) and, when enabled, mihomo's local DNS listener. Mihomo's own
/// outbound connections are excluded by pid so the proxy never feeds traffic back into itself.
final class ClashVergeTransparentProxyProvider: NETransparentProxyProvider {
    private let stateLock = NSLock()
    private let relayQueue = DispatchQueue(label: "io.github.clash-verge-rev.network-extension.relay", qos: .userInitiated)
    private let extensionPID = getpid()

    private var configuration: TransparentProxyConfiguration?
    private var matcher = TunnelBypassMatcher(rules: [])
    private var excludedPIDs = Set<Int32>()
    private var relays: [UUID: any FlowRelay] = [:]
    private var stopped = false

    // MARK: - Lifecycle

    override func startProxy(options: [String: Any]? = nil) async throws {
        let protocolConfiguration = protocolConfiguration as? NETunnelProviderProtocol
        guard let configuration = TransparentProxyConfiguration(
            providerConfiguration: protocolConfiguration?.providerConfiguration
        ), configuration.isValid else {
            throw NSError(
                domain: "io.github.clash-verge-rev.clash-verge-rev.network-extension",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The transparent proxy configuration is missing or invalid."]
            )
        }

        let matcher = TunnelBypassMatcher(rules: configuration.bypassRules)
        let excluded = configuration.effectiveExcludedPIDs
        withStateLock {
            self.configuration = configuration
            self.matcher = matcher
            self.excludedPIDs = excluded
            self.stopped = false
        }

        let settings = NETransparentProxyNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let rule: NENetworkRule
        if #available(macOS 15.0, *) {
            rule = NENetworkRule(
                remoteNetworkEndpoint: nil,
                remotePrefix: 0,
                localNetworkEndpoint: nil,
                localPrefix: 0,
                protocol: .any,
                direction: .outbound
            )
        } else {
            rule = NENetworkRule(
                remoteNetwork: nil,
                remotePrefix: 0,
                localNetwork: nil,
                localPrefix: 0,
                protocol: .any,
                direction: .outbound
            )
        }
        settings.includedNetworkRules = [rule]
        try await setTunnelNetworkSettings(settings)
        ExtensionLog.info(
            "Network Extension started: proxyPort=\(configuration.proxyPort) "
                + "dns=\(configuration.dnsPort == nil ? "off" : "on") "
                + "excludedPIDs=\(excluded.count)"
        )
    }

    override func stopProxy(with reason: NEProviderStopReason) async {
        let activeRelays: [any FlowRelay] = withStateLock {
            stopped = true
            let values = Array(relays.values)
            relays.removeAll()
            configuration = nil
            excludedPIDs.removeAll()
            return values
        }
        if !activeRelays.isEmpty {
            let group = DispatchGroup()
            for relay in activeRelays {
                group.enter()
                relay.stop {
                    group.leave()
                }
            }
            let timedOut = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = group.wait(timeout: .now() + 2.0)
                    continuation.resume(returning: result == .timedOut)
                }
            }
            if timedOut {
                ExtensionLog.error("Timed out waiting for \(activeRelays.count) relay(s) to stop.")
            }
        }
        ExtensionLog.info("Network Extension stopped: reason=\(reason.rawValue)")
    }

    // MARK: - Flow handling

    override func handleNewFlow(_ flow: NEAppProxyFlow) -> Bool {
        if let tcp = flow as? NEAppProxyTCPFlow {
            return handleTCPFlow(tcp)
        }
        if let udp = flow as? NEAppProxyUDPFlow {
            // The default UDP handling in NEAppProxyProvider forwards every UDP flow to
            // handleNewFlow on all supported macOS versions. The relay reads each
            // datagram's destination endpoint when deciding DNS/bypass/proxy routing.
            return handleUDPFlow(udp)
        }
        return false
    }

    private func handleTCPFlow(_ flow: NEAppProxyTCPFlow) -> Bool {
        guard !isStopped, !isExcluded(flow) else { return false }
        guard let configuration = currentConfiguration() else { return false }
        guard let endpoint = FlowCompat.tcpRemoteEndpoint(flow) else {
            ExtensionLog.error("TCP flow has no usable remote endpoint; passing through.")
            return false
        }
        let hostname = normalizedHostname(flow.remoteHostname)
        let matcher = currentMatcher()

        if let dnsPort = configuration.dnsPort, endpoint.port == 53, let port = UInt16(exactly: dnsPort) {
            let id = UUID()
            let relay = TCPRelay(
                flow: flow,
                configuration: configuration,
                mode: .dns(port: port),
                queue: relayQueue,
                label: "DNS TCP"
            )
            register(relay, id: id)
            return true
        }

        if matcher.shouldBypass(hostname: hostname, address: endpoint.host, port: endpoint.port) {
            ExtensionLog.debug("bypassing TCP flow")
            return false
        }

        let addressHost = hostname.flatMap { FlowEndpoint(host: $0, port: endpoint.port)?.host } ?? endpoint.host
        guard let address = SOCKS5.Address(host: addressHost) else {
            ExtensionLog.error("TCP destination is invalid; passing through.")
            return false
        }
        let id = UUID()
        let relay = TCPRelay(
            flow: flow,
            configuration: configuration,
            mode: .socks5(destination: address, port: endpoint.port),
            queue: relayQueue,
            label: "TCP"
        )
        register(relay, id: id)
        return true
    }

    private func handleUDPFlow(_ flow: NEAppProxyUDPFlow) -> Bool {
        guard !isStopped, !isExcluded(flow) else { return false }
        guard let configuration = currentConfiguration() else { return false }
        let matcher = currentMatcher()

        let id = UUID()
        let relay = UDPRelay(
            flow: flow,
            configuration: configuration,
            matcher: matcher,
            queue: relayQueue,
            label: "UDP"
        )
        register(relay, id: id)
        return true
    }

    // MARK: - Shared state helpers

    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private var isStopped: Bool {
        withStateLock { stopped }
    }

    private func currentConfiguration() -> TransparentProxyConfiguration? {
        withStateLock { configuration }
    }

    private func currentMatcher() -> TunnelBypassMatcher {
        withStateLock { matcher }
    }

    private func isExcluded(_ flow: NEAppProxyFlow) -> Bool {
        let token = flow.metaData.sourceAppAuditToken
        let pid = CLSourcePIDFromAuditToken(token)
        guard pid > 0 else {
            ExtensionLog.debug(
                "Flow audit token missing or malformed (bytes=\(token?.count ?? 0), pid=\(pid)); "
                    + "source app cannot be excluded."
            )
            return false
        }
        if pid == extensionPID { return true }
        return withStateLock { excludedPIDs.contains(pid) }
    }

    private func normalizedHostname(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    private func register(_ relay: any FlowRelay, id: UUID) {
        let accepted = withStateLock { () -> Bool in
            if stopped { return false }
            relays[id] = relay
            return true
        }
        guard accepted else {
            relay.stop()
            return
        }
        relay.start()
    }

    private func removeRelay(_ id: UUID) {
        _ = withStateLock {
            relays.removeValue(forKey: id)
        }
    }
}

extension ClashVergeTransparentProxyProvider {
    /// Creates a relay and installs its cleanup callback. Kept in a helper so the ID is
    /// captured before the relay can finish synchronously.
    fileprivate func register(_ relay: TCPRelay, id: UUID) {
        relay.onFinish = { [weak self] in self?.removeRelay(id) }
        register(relay as any FlowRelay, id: id)
    }

    fileprivate func register(_ relay: UDPRelay, id: UUID) {
        relay.onFinish = { [weak self] in self?.removeRelay(id) }
        register(relay as any FlowRelay, id: id)
    }
}
