import Foundation
import Network
import NetworkExtension
import ClashVergeTunnelShared

private enum UDPRelayLimits {
    static let maxPendingWrites = 1024
    static let maxPendingDNSOutgoing = 256
    static let maxPendingDNSQueries = 256
    static let maxPendingDirectPerEndpoint = 32
    static let maxPendingDirectTotal = 512
    static let maxPendingDirectBytes = 1024 * 1024
    static let maxDirectEndpoints = 256
    static let directIdleTimeout: TimeInterval = 45
    static let directCleanupInterval: TimeInterval = 5
    static let maxPendingProxied = 1024
    static let dnsQueryLifetime: TimeInterval = 10
    static let dnsSetupTimeout: TimeInterval = 10
    static let dnsCleanupInterval: TimeInterval = 1
    static let associationTimeout: TimeInterval = 10
    static let maxAssociationFailures = 4
    static let initialAssociationRetryDelay: TimeInterval = 0.25
    static let maxAssociationRetryDelay: TimeInterval = 5
    static let directSetupTimeout: TimeInterval = 10
}

private enum BoundedDirectTableConfiguration {
    static let directUDP = BoundedDirectTable<FlowEndpoint, NWConnection>.Configuration(
        maxEndpoints: UDPRelayLimits.maxDirectEndpoints,
        maxPendingPerEndpoint: UDPRelayLimits.maxPendingDirectPerEndpoint,
        maxPendingTotal: UDPRelayLimits.maxPendingDirectTotal,
        maxPendingBytes: UDPRelayLimits.maxPendingDirectBytes,
        idleTimeout: UDPRelayLimits.directIdleTimeout
    )
}

/// Relays one UDP conversation. Datagrams are routed per destination: DNS to mihomo's
/// local DNS listener, bypassed destinations directly, and everything else through a
/// SOCKS5 UDP ASSOCIATE session on mihomo's mixed port.
final class UDPRelay: FlowRelay {
    private enum AssociationState {
        case idle
        case connecting
        case ready
    }

    private struct PendingDNSOutgoing {
        let data: Data
        let expiresAt: TimeInterval
    }

    private let flow: NEAppProxyUDPFlow
    private let configuration: TransparentProxyConfiguration
    private let matcher: TunnelBypassMatcher
    private let queue: DispatchQueue
    private let label: String
    private let dnsPort: UInt16?

    private var finished = false
    var onFinish: (() -> Void)?

    // Flow write serialization.
    private var pendingWrites = BoundedQueue<(Data, FlowEndpoint)>(capacity: UDPRelayLimits.maxPendingWrites)
    private var writing = false

    // Local DNS listener relay.
    private var dnsConnection: NWConnection?
    private var dnsReady = false
    private var dnsSetupTimeout: DispatchWorkItem?
    private var dnsTracker = DNSQueryTracker<FlowEndpoint>(
        capacity: UDPRelayLimits.maxPendingDNSQueries,
        lifetime: UDPRelayLimits.dnsQueryLifetime
    )
    private var pendingDNSOutgoing = BoundedQueue<PendingDNSOutgoing>(
        capacity: UDPRelayLimits.maxPendingDNSOutgoing
    )
    private var dnsCleanupWorkItem: DispatchWorkItem?

    // Direct UDP connections for bypassed destinations, bounded by count and idle time.
    private var directTable = BoundedDirectTable<FlowEndpoint, NWConnection>(
        configuration: BoundedDirectTableConfiguration.directUDP
    )
    private var directCleanupWorkItem: DispatchWorkItem?

    // SOCKS5 UDP ASSOCIATE session.
    private var associationState: AssociationState = .idle
    private var controlConnection: NWConnection?
    private var controlReady = false
    private var relayConnection: NWConnection?
    private var handshakeBuffer = Data()
    private var handshakeEOF = false
    private var pendingProxied = BoundedQueue<(Data, FlowEndpoint)>(capacity: UDPRelayLimits.maxPendingProxied)
    private var handshakeTimeout: DispatchWorkItem?
    private var associationRetryWorkItem: DispatchWorkItem?
    private var associationRetryDelay: TimeInterval = UDPRelayLimits.initialAssociationRetryDelay
    private var consecutiveAssociationFailures = 0

    init(
        flow: NEAppProxyUDPFlow,
        configuration: TransparentProxyConfiguration,
        matcher: TunnelBypassMatcher,
        queue: DispatchQueue,
        label: String
    ) {
        self.flow = flow
        self.configuration = configuration
        self.matcher = matcher
        self.queue = queue
        self.label = label
        self.dnsPort = configuration.dnsPort.flatMap { UInt16(exactly: $0) }
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            FlowCompat.open(self.flow) { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    guard !self.finished else { return }
                    if let error {
                        self.finish(error: error)
                    } else {
                        self.readNext()
                    }
                }
            }
        }
    }

    func stop() {
        stop(completion: {})
    }

    func stop(completion: @escaping () -> Void) {
        queue.async { [weak self] in
            self?.finish(error: nil)
            completion()
        }
    }

    // MARK: - Reading from the flow

    private func readNext() {
        guard !finished else { return }
        FlowCompat.readUDP(flow) { [weak self] outcome in
            guard let self else { return }
            self.queue.async {
                guard !self.finished else { return }
                switch outcome {
                case .failure(let error):
                    self.finish(error: error)
                case .endOfFlow:
                    self.finish(error: nil)
                case .datagrams(let datagrams):
                    guard !datagrams.isEmpty else {
                        self.finish(error: nil)
                        return
                    }
                    for (data, endpoint) in datagrams {
                        self.routeOutbound(data, to: endpoint)
                    }
                    self.readNext()
                }
            }
        }
    }

    private func routeOutbound(_ data: Data, to endpoint: FlowEndpoint) {
        if let dnsPort, endpoint.port == 53 {
            relayDNS(data, origin: endpoint, port: dnsPort)
            return
        }
        if matcher.shouldBypass(hostname: flow.remoteHostname, address: endpoint.host, port: endpoint.port) {
            relayDirect(data, to: endpoint)
            return
        }
        enqueueProxied(data, to: endpoint)
    }

    // MARK: - Writing back to the flow

    private func enqueueWrite(_ datagrams: [(Data, FlowEndpoint)]) {
        guard !datagrams.isEmpty, !finished else { return }
        pendingWrites.append(contentsOf: datagrams)
        drainWrites()
    }

    private func drainWrites() {
        guard !writing, !pendingWrites.isEmpty, !finished else { return }
        let batch = pendingWrites.takeAll()
        writing = true
        FlowCompat.writeUDP(flow, datagrams: batch) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.finished else { return }
                self.writing = false
                if let error {
                    self.finish(error: error)
                } else {
                    self.drainWrites()
                }
            }
        }
    }

    // MARK: - DNS

    private func relayDNS(_ data: Data, origin: FlowEndpoint, port: UInt16) {
        let now = Date().timeIntervalSince1970
        guard let rewritten = dnsTracker.track(query: data, endpoint: origin, now: now) else {
            ExtensionLog.debug("dropping malformed DNS query")
            return
        }
        ensureDNSConnection(port: port)
        if dnsReady {
            sendDNS(rewritten)
        } else {
            pendingDNSOutgoing.append(
                PendingDNSOutgoing(data: rewritten, expiresAt: now + UDPRelayLimits.dnsQueryLifetime)
            )
        }
        scheduleDNSCleanup()
    }

    private func ensureDNSConnection(port: UInt16) {
        guard dnsConnection == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .udp)
        dnsConnection = connection
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection, !self.finished,
                  self.dnsConnection === connection, !self.dnsReady else { return }
            self.finish(error: RelayError("Timed out starting DNS relay for \(self.label)."))
        }
        dnsSetupTimeout = timeout
        queue.asyncAfter(deadline: .now() + UDPRelayLimits.dnsSetupTimeout, execute: timeout)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, !self.finished, self.dnsConnection === connection else { return }
            switch state {
            case .ready:
                self.dnsSetupTimeout?.cancel()
                self.dnsSetupTimeout = nil
                self.dnsReady = true
                let now = Date().timeIntervalSince1970
                self.pruneDNSState(now: now)
                let pending = self.pendingDNSOutgoing.takeAll()
                for item in pending where item.expiresAt > now {
                    self.sendDNS(item.data)
                }
                self.pumpDNSReceive(connection)
            case .failed(let error):
                self.dnsSetupTimeout?.cancel()
                self.dnsSetupTimeout = nil
                self.finish(error: error)
            case .waiting(let error):
                // .waiting is recoverable; keep waiting for .ready, .failed or the timeout.
                ExtensionLog.debug("DNS relay waiting (\(self.label)): \(error.localizedDescription)")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func sendDNS(_ data: Data) {
        guard let connection = dnsConnection else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let error else { return }
            self.queue.async {
                guard !self.finished, let connection, self.dnsConnection === connection else { return }
                self.finish(error: error)
            }
        })
    }

    private func pumpDNSReceive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_535) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.finished, self.dnsConnection === connection else { return }
            if let error {
                self.finish(error: error)
                return
            }
            if let data, !data.isEmpty {
                let now = Date().timeIntervalSince1970
                if let resolved = self.dnsTracker.resolve(response: data, now: now) {
                    self.enqueueWrite([(resolved.payload, resolved.endpoint)])
                }
            }
            if isComplete {
                self.finish(error: RelayError("DNS relay closed unexpectedly."))
                return
            }
            self.pumpDNSReceive(connection)
        }
    }

    private func scheduleDNSCleanup() {
        guard dnsCleanupWorkItem == nil, !finished else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            self.dnsCleanupWorkItem = nil
            self.pruneDNSState(now: Date().timeIntervalSince1970)
        }
        dnsCleanupWorkItem = work
        queue.asyncAfter(deadline: .now() + UDPRelayLimits.dnsCleanupInterval, execute: work)
    }

    private func pruneDNSState(now: TimeInterval) {
        dnsTracker.prune(expiredAt: now)
        var kept: [PendingDNSOutgoing] = []
        for item in pendingDNSOutgoing.elements where item.expiresAt > now {
            kept.append(item)
        }
        if kept.count != pendingDNSOutgoing.count {
            pendingDNSOutgoing.removeAll()
            pendingDNSOutgoing.append(contentsOf: kept)
        }
        if !dnsTracker.isEmpty || !pendingDNSOutgoing.isEmpty {
            scheduleDNSCleanup()
        }
    }

    // MARK: - Direct UDP (bypassed destinations)

    private func relayDirect(_ data: Data, to endpoint: FlowEndpoint) {
        let now = Date().timeIntervalSince1970
        if let connection = directTable.value(forKey: endpoint) {
            directTable.touch(endpoint, now: now)
            if directTable.isReady(forKey: endpoint) {
                sendDirect(data, on: connection, to: endpoint)
            } else {
                _ = directTable.appendPending(data, forKey: endpoint, now: now)
            }
            return
        }
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { return }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .udp)
        let evicted = directTable.insert(connection, forKey: endpoint, now: now)
        for item in evicted {
            cancelDirect(item.value)
        }
        _ = directTable.appendPending(data, forKey: endpoint, now: now)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, !self.finished,
                  self.directTable.value(forKey: endpoint) === connection else { return }
            switch state {
            case .ready:
                guard let pending = self.directTable.markReady(
                    forKey: endpoint,
                    now: Date().timeIntervalSince1970
                ) else { return }
                self.pumpDirectReceive(connection, endpoint: endpoint)
                for datagram in pending {
                    self.sendDirect(datagram, on: connection, to: endpoint)
                }
            case .failed:
                self.cleanupDirect(endpoint, connection: connection)
            case .waiting(let error):
                // .waiting is recoverable; keep the setup timeout pending.
                ExtensionLog.debug("direct UDP waiting: \(error.localizedDescription)")
            default:
                break
            }
        }
        connection.start(queue: queue)
        scheduleDirectCleanup()
        queue.asyncAfter(deadline: .now() + UDPRelayLimits.directSetupTimeout) { [weak self, weak connection] in
            guard let self, let connection, !self.finished,
                  self.directTable.value(forKey: endpoint) === connection,
                  !self.directTable.isReady(forKey: endpoint) else { return }
            self.cleanupDirect(endpoint, connection: connection)
        }
    }

    private func cleanupDirect(_ endpoint: FlowEndpoint, connection: NWConnection) {
        if directTable.value(forKey: endpoint) === connection {
            _ = directTable.removeValue(forKey: endpoint)
        }
        cancelDirect(connection)
    }

    private func cancelDirect(_ connection: NWConnection) {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func scheduleDirectCleanup() {
        guard directCleanupWorkItem == nil, !finished, !directTable.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            self.directCleanupWorkItem = nil
            self.pruneDirectState(now: Date().timeIntervalSince1970)
        }
        directCleanupWorkItem = work
        queue.asyncAfter(deadline: .now() + UDPRelayLimits.directCleanupInterval, execute: work)
    }

    private func pruneDirectState(now: TimeInterval) {
        let expired = directTable.pruneExpired(now: now)
        for item in expired {
            cancelDirect(item.value)
        }
        if !directTable.isEmpty {
            scheduleDirectCleanup()
        }
    }

    private func sendDirect(_ data: Data, on connection: NWConnection, to endpoint: FlowEndpoint) {
        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection, let error else { return }
            self.queue.async {
                guard !self.finished, self.directTable.value(forKey: endpoint) === connection else { return }
                self.cleanupDirect(endpoint, connection: connection)
                ExtensionLog.debug("direct UDP send failed: \(error.localizedDescription)")
            }
        })
    }

    private func pumpDirectReceive(_ connection: NWConnection, endpoint: FlowEndpoint) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_535) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.finished,
                  self.directTable.value(forKey: endpoint) === connection else { return }
            if let error {
                self.cleanupDirect(endpoint, connection: connection)
                ExtensionLog.debug("direct UDP receive failed: \(error.localizedDescription)")
                return
            }
            if let data, !data.isEmpty {
                self.directTable.touch(endpoint, now: Date().timeIntervalSince1970)
                self.enqueueWrite([(data, endpoint)])
            }
            if isComplete {
                self.cleanupDirect(endpoint, connection: connection)
            } else {
                self.pumpDirectReceive(connection, endpoint: endpoint)
            }
        }
    }

    // MARK: - SOCKS5 UDP ASSOCIATE

    private func enqueueProxied(_ data: Data, to endpoint: FlowEndpoint) {
        guard endpoint.socks5Address != nil else {
            ExtensionLog.debug("dropping UDP datagram with an invalid endpoint")
            return
        }
        switch associationState {
        case .ready:
            if let connection = relayConnection {
                sendProxied(data, to: endpoint, on: connection)
            } else {
                associationState = .idle
                pendingProxied.append((data, endpoint))
                startAssociation()
            }
        case .idle:
            pendingProxied.append((data, endpoint))
            if associationRetryWorkItem == nil {
                startAssociation()
            }
        case .connecting:
            pendingProxied.append((data, endpoint))
        }
    }

    private func startAssociation() {
        guard !finished, associationState == .idle else { return }
        associationRetryWorkItem?.cancel()
        associationRetryWorkItem = nil
        guard let proxyPort = UInt16(exactly: configuration.proxyPort),
              let port = NWEndpoint.Port(rawValue: proxyPort) else {
            finish(error: RelayError("Invalid proxy port \(configuration.proxyPort)."))
            return
        }
        associationState = .connecting
        controlReady = false
        handshakeBuffer = Data()
        handshakeEOF = false
        let connection = NWConnection(
            host: NWEndpoint.Host(configuration.proxyHost),
            port: port,
            using: .tcp
        )
        controlConnection = connection
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection, !self.finished,
                  self.controlConnection === connection,
                  self.associationState == .connecting else { return }
            self.associationFailed(RelayError("Timed out establishing a SOCKS5 UDP association."))
        }
        handshakeTimeout?.cancel()
        handshakeTimeout = timeout
        queue.asyncAfter(deadline: .now() + UDPRelayLimits.associationTimeout, execute: timeout)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, !self.finished,
                  self.controlConnection === connection else { return }
            switch state {
            case .ready:
                guard !self.controlReady, self.associationState == .connecting else { return }
                self.controlReady = true
                let greeting = SOCKS5.greeting(
                    offersUsernamePassword: self.configuration.usesAuthentication
                )
                self.sendControl(greeting) { [weak self] in self?.readMethodSelection() }
            case .failed(let error):
                self.associationFailed(error)
            case .waiting(let error):
                // .waiting is recoverable; the association timeout or .failed decides.
                ExtensionLog.debug("SOCKS5 control waiting (\(self.label)): \(error.localizedDescription)")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func readMethodSelection() {
        guard !finished, associationState == .connecting else { return }
        guard handshakeBuffer.count >= 2 else {
            waitForControlBytes { [weak self] in self?.readMethodSelection() }
            return
        }
        let base = handshakeBuffer.startIndex
        let version = handshakeBuffer[base]
        let method = handshakeBuffer[base + 1]
        handshakeBuffer = Data(handshakeBuffer.dropFirst(2))
        guard version == SOCKS5.version else {
            associationFailed(RelayError("Malformed SOCKS5 method reply."))
            return
        }
        switch method {
        case SOCKS5.noAuthentication:
            sendUDPAssociate()
        case SOCKS5.usernamePasswordAuthentication:
            guard let credentials = configuration.authenticationCredentials,
                  let request = SOCKS5.usernamePasswordRequest(
                      username: credentials.username,
                      password: credentials.password
                  ) else {
                associationFailed(RelayError("SOCKS5 proxy requested credentials but none is configured."))
                return
            }
            sendControl(request) { [weak self] in self?.readAuthReply() }
        default:
            associationFailed(RelayError("SOCKS5 proxy rejected all authentication methods."))
        }
    }

    private func readAuthReply() {
        guard !finished, associationState == .connecting else { return }
        guard handshakeBuffer.count >= 2 else {
            waitForControlBytes { [weak self] in self?.readAuthReply() }
            return
        }
        let base = handshakeBuffer.startIndex
        let status = handshakeBuffer[base]
        let result = handshakeBuffer[base + 1]
        handshakeBuffer = Data(handshakeBuffer.dropFirst(2))
        guard status == 0x01, result == 0x00 else {
            associationFailed(RelayError("SOCKS5 authentication failed."))
            return
        }
        sendUDPAssociate()
    }

    private func sendUDPAssociate() {
        guard !finished, associationState == .connecting else { return }
        sendControl(SOCKS5.udpAssociateRequest()) { [weak self] in self?.readAssociateReply() }
    }

    private func readAssociateReply() {
        guard !finished, associationState == .connecting else { return }
        switch SOCKS5.parseReply(handshakeBuffer) {
        case .value(let reply):
            handshakeBuffer = Data(handshakeBuffer.dropFirst(reply.consumedLength))
            guard reply.succeeded else {
                associationFailed(RelayError("SOCKS5 UDP ASSOCIATE failed: \(reply.failureDescription)."))
                return
            }
            guard reply.port != 0, let address = reply.address,
                  var relayEndpoint = FlowEndpoint.fromSocksAddress(address, port: reply.port) else {
                associationFailed(RelayError("SOCKS5 UDP ASSOCIATE returned an invalid relay endpoint."))
                return
            }
            if Self.isUnspecified(address) {
                relayEndpoint = FlowEndpoint(host: configuration.proxyHost, port: reply.port) ?? relayEndpoint
            }
            startRelayConnection(to: relayEndpoint)
        case .invalid:
            associationFailed(RelayError("Malformed SOCKS5 UDP ASSOCIATE reply."))
        case .incomplete:
            waitForControlBytes { [weak self] in self?.readAssociateReply() }
        }
    }

    private func waitForControlBytes(_ next: @escaping () -> Void) {
        guard !finished, associationState == .connecting else { return }
        if handshakeEOF {
            associationFailed(RelayError("SOCKS5 proxy closed during UDP association."))
            return
        }
        guard let connection = controlConnection else {
            associationFailed(RelayError("SOCKS5 control connection is not available."))
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.finished, self.controlConnection === connection else { return }
            if let error {
                self.associationFailed(error)
                return
            }
            if let data, !data.isEmpty {
                self.handshakeBuffer.append(data)
            }
            if isComplete {
                self.handshakeEOF = true
            }
            next()
        }
    }

    private func startRelayConnection(to endpoint: FlowEndpoint) {
        guard !finished, associationState == .connecting else { return }
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            associationFailed(RelayError("Invalid SOCKS5 UDP relay port."))
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .udp)
        relayConnection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, !self.finished, self.relayConnection === connection else { return }
            switch state {
            case .ready:
                guard self.associationState == .connecting else { return }
                self.associationState = .ready
                self.handshakeTimeout?.cancel()
                self.handshakeTimeout = nil
                self.consecutiveAssociationFailures = 0
                self.associationRetryDelay = UDPRelayLimits.initialAssociationRetryDelay
                self.pumpRelayReceive(connection)
                let pending = self.pendingProxied.takeAll()
                for (data, destination) in pending {
                    self.sendProxied(data, to: destination, on: connection)
                }
            case .failed(let error):
                self.associationFailed(error)
            case .waiting(let error):
                // .waiting is recoverable; keep waiting for .ready, .failed or the timeout.
                ExtensionLog.debug("SOCKS5 UDP relay waiting (\(self.label)): \(error.localizedDescription)")
            default:
                break
            }
        }
        connection.start(queue: queue)
        monitorControlConnection()
    }

    /// After UDP ASSOCIATE succeeds, RFC 1928 ties the association lifetime to the TCP
    /// control connection. Watch for EOF/errors and rebuild (or drop) the association.
    private func monitorControlConnection() {
        guard !finished, let connection = controlConnection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.finished, self.controlConnection === connection else { return }
            if let error {
                self.associationFailed(error)
                return
            }
            if isComplete {
                self.associationFailed(RelayError("SOCKS5 control connection closed."))
                return
            }
            if let data, !data.isEmpty {
                ExtensionLog.debug("ignoring unexpected data on SOCKS5 control connection (\(self.label))")
            }
            self.monitorControlConnection()
        }
    }

    private func sendProxied(_ data: Data, to destination: FlowEndpoint, on connection: NWConnection) {
        guard let address = destination.socks5Address,
              let packet = SOCKS5.encodeUDPDatagram(address: address, port: destination.port, payload: data) else {
            ExtensionLog.debug("dropping UDP datagram that cannot be encoded")
            return
        }
        connection.send(content: packet, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection, let error else { return }
            self.queue.async {
                guard !self.finished, self.relayConnection === connection else { return }
                self.associationFailed(error)
            }
        })
    }

    private func pumpRelayReceive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_535) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.finished, self.relayConnection === connection else { return }
            if let error {
                self.associationFailed(error)
                return
            }
            if let data, !data.isEmpty {
                switch SOCKS5.parseUDPDatagram(data) {
                case .value(let datagram):
                    if let source = FlowEndpoint.fromSocksAddress(datagram.address, port: datagram.port) {
                        self.enqueueWrite([(datagram.payload, source)])
                    }
                case .invalid:
                    ExtensionLog.debug("dropping malformed SOCKS5 UDP datagram")
                case .incomplete:
                    break
                }
            }
            if isComplete {
                self.associationFailed(RelayError("SOCKS5 UDP relay closed unexpectedly."))
                return
            }
            self.pumpRelayReceive(connection)
        }
    }

    private func sendControl(_ data: Data, completion: @escaping () -> Void) {
        guard !finished, associationState == .connecting else { return }
        guard let connection = controlConnection else {
            associationFailed(RelayError("SOCKS5 control connection is not available."))
            return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self else { return }
            self.queue.async {
                guard !self.finished, let connection, self.controlConnection === connection else { return }
                if let error {
                    self.associationFailed(error)
                } else {
                    completion()
                }
            }
        })
    }

    private func associationFailed(_ error: Error) {
        guard !finished else { return }
        ExtensionLog.debug("UDP association failed (\(label)): \(error.localizedDescription)")
        cleanupAssociation()
        consecutiveAssociationFailures += 1
        if consecutiveAssociationFailures >= UDPRelayLimits.maxAssociationFailures {
            // The proxy keeps failing; drop the stale batch and let new traffic start over.
            pendingProxied.removeAll()
            consecutiveAssociationFailures = 0
            associationRetryDelay = UDPRelayLimits.initialAssociationRetryDelay
            return
        }
        guard !pendingProxied.isEmpty else {
            consecutiveAssociationFailures = 0
            associationRetryDelay = UDPRelayLimits.initialAssociationRetryDelay
            return
        }
        let delay = associationRetryDelay
        associationRetryDelay = min(associationRetryDelay * 2, UDPRelayLimits.maxAssociationRetryDelay)
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            self.associationRetryWorkItem = nil
            guard self.associationState == .idle, !self.pendingProxied.isEmpty else { return }
            self.startAssociation()
        }
        associationRetryWorkItem?.cancel()
        associationRetryWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cleanupAssociation() {
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        associationRetryWorkItem?.cancel()
        associationRetryWorkItem = nil
        controlConnection?.stateUpdateHandler = nil
        controlConnection?.cancel()
        controlConnection = nil
        relayConnection?.stateUpdateHandler = nil
        relayConnection?.cancel()
        relayConnection = nil
        handshakeBuffer = Data()
        handshakeEOF = false
        controlReady = false
        associationState = .idle
    }

    private static func isUnspecified(_ address: SOCKS5.Address) -> Bool {
        switch address {
        case .ipv4(let bytes):
            return bytes.count == 4 && bytes.allSatisfy { $0 == 0 }
        case .ipv6(let bytes):
            return bytes.count == 16 && bytes.allSatisfy { $0 == 0 }
        case .domain:
            return false
        }
    }

    // MARK: - Teardown

    private func finish(error: Error?) {
        guard !finished else { return }
        finished = true
        dnsSetupTimeout?.cancel()
        dnsSetupTimeout = nil
        dnsCleanupWorkItem?.cancel()
        dnsCleanupWorkItem = nil
        directCleanupWorkItem?.cancel()
        directCleanupWorkItem = nil
        cleanupAssociation()
        dnsConnection?.stateUpdateHandler = nil
        dnsConnection?.cancel()
        dnsConnection = nil
        dnsReady = false
        let directEvictions = directTable.removeAll()
        for item in directEvictions {
            cancelDirect(item.value)
        }
        pendingWrites.removeAll()
        pendingProxied.removeAll()
        pendingDNSOutgoing.removeAll()
        dnsTracker.removeAll()

        if let error {
            ExtensionLog.error("UDP relay failed (\(label)): \(error.localizedDescription)")
            FlowCompat.closeRead(flow, error: error)
            FlowCompat.closeWrite(flow, error: error)
        } else {
            FlowCompat.closeRead(flow, error: nil)
            FlowCompat.closeWrite(flow, error: nil)
        }
        onFinish?()
        onFinish = nil
    }
}
