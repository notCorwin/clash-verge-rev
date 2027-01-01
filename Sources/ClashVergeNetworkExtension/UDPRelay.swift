import Foundation
import Network
import NetworkExtension
import ClashVergeTunnelShared

/// Relays one UDP conversation. Datagrams are routed per destination: DNS to mihomo's
/// local DNS listener, bypassed destinations directly, and everything else through a
/// SOCKS5 UDP ASSOCIATE session on mihomo's mixed port.
final class UDPRelay: FlowRelay {
    private enum AssociationState {
        case idle
        case connecting
        case ready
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
    private var pendingWrites: [(Data, FlowEndpoint)] = []
    private var writing = false

    // Local DNS listener relay.
    private var dnsConnection: NWConnection?
    private var dnsReady = false
    private var pendingDNSQueries: [Data: FlowEndpoint] = [:]
    private var pendingDNSOutgoing: [Data] = []

    // Direct UDP connections for bypassed destinations.
    private var directConnections: [FlowEndpoint: NWConnection] = [:]
    private var directReady: Set<FlowEndpoint> = []
    private var pendingDirect: [FlowEndpoint: [Data]] = [:]

    // SOCKS5 UDP ASSOCIATE session.
    private var associationState: AssociationState = .idle
    private var controlConnection: NWConnection?
    private var relayConnection: NWConnection?
    private var handshakeBuffer = Data()
    private var handshakeEOF = false
    private var pendingProxied: [(Data, FlowEndpoint)] = []
    private var handshakeTimeout: DispatchWorkItem?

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
        queue.async { [weak self] in
            self?.finish(error: nil)
        }
    }

    // MARK: - Reading from the flow

    private func readNext() {
        guard !finished else { return }
        FlowCompat.readUDP(flow) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.finished else { return }
                switch result {
                case .failure(let error):
                    self.finish(error: error)
                case .success(let datagrams):
                    if datagrams.isEmpty {
                        self.queue.asyncAfter(deadline: .now() + 0.01) { [weak self] in
                            self?.readNext()
                        }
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
        guard !datagrams.isEmpty else { return }
        pendingWrites.append(contentsOf: datagrams)
        drainWrites()
    }

    private func drainWrites() {
        guard !writing, !pendingWrites.isEmpty, !finished else { return }
        let batch = pendingWrites
        pendingWrites.removeAll(keepingCapacity: true)
        writing = true
        FlowCompat.writeUDP(flow, datagrams: batch) { [weak self] error in
            guard let self else { return }
            self.queue.async {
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
        ensureDNSConnection(port: port)
        pendingDNSQueries[Self.transactionKey(data)] = origin
        if dnsReady {
            sendDNS(data)
        } else {
            pendingDNSOutgoing.append(data)
        }
    }

    private func ensureDNSConnection(port: UInt16) {
        guard dnsConnection == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .udp)
        dnsConnection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.dnsReady = true
                let pending = self.pendingDNSOutgoing
                self.pendingDNSOutgoing.removeAll()
                for datagram in pending { self.sendDNS(datagram) }
                self.pumpDNSReceive(connection)
            case .failed(let error), .waiting(let error):
                self.finish(error: error)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func sendDNS(_ data: Data) {
        guard let connection = dnsConnection else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async {
                if let error {
                    self.finish(error: error)
                }
            }
        })
    }

    private func pumpDNSReceive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_535) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished, self.dnsConnection === connection else { return }
            if let error {
                self.finish(error: error)
                return
            }
            if let data, !data.isEmpty {
                let key = Self.transactionKey(data)
                if let origin = self.pendingDNSQueries.removeValue(forKey: key) {
                    self.enqueueWrite([(data, origin)])
                }
            }
            if isComplete {
                self.finish(error: RelayError("DNS relay closed unexpectedly."))
                return
            }
            self.pumpDNSReceive(connection)
        }
    }

    private static func transactionKey(_ data: Data) -> Data {
        data.count >= 2 ? Data(data.prefix(2)) : data
    }

    // MARK: - Direct UDP (bypassed destinations)

    private func relayDirect(_ data: Data, to endpoint: FlowEndpoint) {
        if let connection = directConnections[endpoint] {
            if directReady.contains(endpoint) {
                sendDirect(data, on: connection, to: endpoint)
            } else {
                if pendingDirect[endpoint, default: []].count < 32 {
                    pendingDirect[endpoint, default: []].append(data)
                }
            }
            return
        }
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { return }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .udp)
        directConnections[endpoint] = connection
        pendingDirect[endpoint] = [data]
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.directReady.insert(endpoint)
                self.pumpDirectReceive(connection, endpoint: endpoint)
                let pending = self.pendingDirect.removeValue(forKey: endpoint) ?? []
                for datagram in pending {
                    self.sendDirect(datagram, on: connection, to: endpoint)
                }
            case .failed, .waiting:
                self.cleanupDirect(endpoint, connection: connection)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func cleanupDirect(_ endpoint: FlowEndpoint, connection: NWConnection) {
        if directConnections[endpoint] === connection {
            directConnections.removeValue(forKey: endpoint)
        }
        directReady.remove(endpoint)
        pendingDirect.removeValue(forKey: endpoint)
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func sendDirect(_ data: Data, on connection: NWConnection, to endpoint: FlowEndpoint) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, let error else { return }
            self.queue.async {
                self.cleanupDirect(endpoint, connection: connection)
                ExtensionLog.debug("direct UDP send failed to \(endpoint): \(error.localizedDescription)")
            }
        })
    }

    private func pumpDirectReceive(_ connection: NWConnection, endpoint: FlowEndpoint) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_535) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.finished,
                  self.directConnections[endpoint] === connection else { return }
            if let error {
                self.cleanupDirect(endpoint, connection: connection)
                ExtensionLog.debug("direct UDP receive failed from \(endpoint): \(error.localizedDescription)")
                return
            }
            if let data, !data.isEmpty {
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
            ExtensionLog.debug("dropping UDP datagram to invalid endpoint \(endpoint)")
            return
        }
        if pendingProxied.count >= 1024 {
            pendingProxied.removeFirst(pendingProxied.count - 1023)
        }
        pendingProxied.append((data, endpoint))
        switch associationState {
        case .idle:
            startAssociation()
        case .connecting, .ready:
            break
        }
    }

    private func startAssociation() {
        associationState = .connecting
        handshakeBuffer.removeAll()
        handshakeEOF = false
        guard let port = NWEndpoint.Port(rawValue: UInt16(configuration.proxyPort)) else {
            finish(error: RelayError("Invalid proxy port."))
            return
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(configuration.proxyHost),
            port: port,
            using: .tcp
        )
        controlConnection = connection
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, self.associationState != .ready else { return }
            self.finish(error: RelayError("Timed out establishing a SOCKS5 UDP association."))
        }
        handshakeTimeout = timeout
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let greeting = SOCKS5.greeting(offersUsernamePassword: self.configuration.usesAuthentication)
                self.sendControl(greeting) { [weak self] in self?.readMethodSelection() }
            case .failed(let error), .waiting(let error):
                self.finish(error: error)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func readMethodSelection() {
        guard handshakeBuffer.count >= 2 else {
            waitForControlBytes { [weak self] in self?.readMethodSelection() }
            return
        }
        let selection = handshakeBuffer.prefix(2)
        handshakeBuffer.removeFirst(2)
        guard selection[selection.startIndex] == SOCKS5.version else {
            finish(error: RelayError("Malformed SOCKS5 method reply."))
            return
        }
        let method = selection[selection.startIndex + 1]
        switch method {
        case SOCKS5.noAuthentication:
            sendUDPAssociate()
        case SOCKS5.usernamePasswordAuthentication:
            guard configuration.usesAuthentication,
                  let username = configuration.proxyUsername,
                  let password = configuration.proxyPassword,
                  let request = SOCKS5.usernamePasswordRequest(username: username, password: password) else {
                finish(error: RelayError("SOCKS5 proxy requested credentials but none is configured."))
                return
            }
            sendControl(request) { [weak self] in self?.readAuthReply() }
        default:
            finish(error: RelayError("SOCKS5 proxy rejected all authentication methods."))
        }
    }

    private func readAuthReply() {
        guard handshakeBuffer.count >= 2 else {
            waitForControlBytes { [weak self] in self?.readAuthReply() }
            return
        }
        let reply = handshakeBuffer.prefix(2)
        handshakeBuffer.removeFirst(2)
        guard reply[reply.startIndex] == 0x01, reply[reply.startIndex + 1] == 0x00 else {
            finish(error: RelayError("SOCKS5 authentication failed."))
            return
        }
        sendUDPAssociate()
    }

    private func sendUDPAssociate() {
        sendControl(SOCKS5.udpAssociateRequest()) { [weak self] in self?.readAssociateReply() }
    }

    private func readAssociateReply() {
        switch SOCKS5.parseReply(handshakeBuffer) {
        case .value(let reply):
            handshakeBuffer.removeFirst(reply.consumedLength)
            guard reply.succeeded else {
                finish(error: RelayError("SOCKS5 UDP ASSOCIATE failed: \(reply.failureDescription)."))
                return
            }
            guard reply.port != 0, let address = reply.address,
                  var relayEndpoint = FlowEndpoint.fromSocksAddress(address, port: reply.port) else {
                finish(error: RelayError("SOCKS5 UDP ASSOCIATE returned an invalid relay endpoint."))
                return
            }
            if Self.isUnspecified(address) {
                relayEndpoint = FlowEndpoint(host: configuration.proxyHost, port: reply.port) ?? relayEndpoint
            }
            startRelayConnection(to: relayEndpoint)
        case .invalid:
            finish(error: RelayError("Malformed SOCKS5 UDP ASSOCIATE reply."))
        case .incomplete:
            waitForControlBytes { [weak self] in self?.readAssociateReply() }
        }
    }

    private func waitForControlBytes(_ next: @escaping () -> Void) {
        if handshakeEOF {
            finish(error: RelayError("SOCKS5 proxy closed during UDP association."))
            return
        }
        guard let connection = controlConnection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let error {
                self.finish(error: error)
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
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            finish(error: RelayError("Invalid SOCKS5 UDP relay port."))
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .udp)
        relayConnection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.associationState = .ready
                self.handshakeTimeout?.cancel()
                self.handshakeTimeout = nil
                self.pumpRelayReceive(connection)
                let pending = self.pendingProxied
                self.pendingProxied.removeAll()
                for (data, destination) in pending {
                    self.sendProxied(data, to: destination, on: connection)
                }
            case .failed(let error), .waiting(let error):
                self.finish(error: error)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func sendProxied(_ data: Data, to destination: FlowEndpoint, on connection: NWConnection) {
        guard let address = destination.socks5Address,
              let packet = SOCKS5.encodeUDPDatagram(address: address, port: destination.port, payload: data) else {
            ExtensionLog.debug("dropping UDP datagram that cannot be encoded for \(destination)")
            return
        }
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self, let error else { return }
            self.queue.async {
                self.finish(error: error)
            }
        })
    }

    private func pumpRelayReceive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_535) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.finished, self.relayConnection === connection else { return }
            if let error {
                self.finish(error: error)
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
                self.finish(error: RelayError("SOCKS5 UDP relay closed unexpectedly."))
                return
            }
            self.pumpRelayReceive(connection)
        }
    }

    private func sendControl(_ data: Data, completion: @escaping () -> Void) {
        guard let connection = controlConnection else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async {
                if let error {
                    self.finish(error: error)
                } else {
                    completion()
                }
            }
        })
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
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        dnsConnection?.stateUpdateHandler = nil
        dnsConnection?.cancel()
        dnsConnection = nil
        controlConnection?.stateUpdateHandler = nil
        controlConnection?.cancel()
        controlConnection = nil
        relayConnection?.stateUpdateHandler = nil
        relayConnection?.cancel()
        relayConnection = nil
        for connection in directConnections.values {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        directConnections.removeAll()
        directReady.removeAll()
        pendingDirect.removeAll()
        pendingWrites.removeAll()
        pendingProxied.removeAll()
        pendingDNSQueries.removeAll()
        pendingDNSOutgoing.removeAll()

        if let error {
            ExtensionLog.error("UDP relay failed (\(label)): \(error.localizedDescription)")
            let flowError = NSError(
                domain: "io.github.clash-verge-rev.clash-verge-rev.relay",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
            )
            flow.closeReadWithError(flowError)
            flow.closeWriteWithError(flowError)
        } else {
            flow.closeReadWithError(nil)
            flow.closeWriteWithError(nil)
        }
        onFinish?()
        onFinish = nil
    }
}
