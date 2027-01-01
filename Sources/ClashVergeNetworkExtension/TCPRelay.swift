import Foundation
import Network
import NetworkExtension
import ClashVergeTunnelShared

protocol FlowRelay: AnyObject {
    func start()
    func stop()
    func stop(completion: @escaping () -> Void)
}

/// Relays one TCP flow to mihomo through SOCKS5, or directly to mihomo's local DNS listener.
final class TCPRelay: FlowRelay {
    enum Mode {
        case socks5(destination: SOCKS5.Address, port: UInt16)
        case dns(port: UInt16)
    }

    private let flow: NEAppProxyTCPFlow
    private let configuration: TransparentProxyConfiguration
    private let mode: Mode
    private let queue: DispatchQueue
    private let label: String

    private var connection: NWConnection?
    private var incoming = Data()
    private var finished = false
    private var transportReady = false
    private var handshakeComplete = false
    private var connectionEOF = false
    private var clientEOF = false
    private var proxyEOF = false
    private var flowReadClosed = false
    private var flowWriteClosed = false
    private var handshakeTimeout: DispatchWorkItem?
    private var halfCloseTimeout: DispatchWorkItem?

    private static let handshakeTimeoutInterval: TimeInterval = 10
    private static let halfCloseTimeoutInterval: TimeInterval = 30

    var onFinish: (() -> Void)?

    init(
        flow: NEAppProxyTCPFlow,
        configuration: TransparentProxyConfiguration,
        mode: Mode,
        queue: DispatchQueue,
        label: String
    ) {
        self.flow = flow
        self.configuration = configuration
        self.mode = mode
        self.queue = queue
        self.label = label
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
                        self.connect()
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

    private func connect() {
        guard !finished, connection == nil else { return }
        let targetHost: String
        let targetPort: UInt16
        switch mode {
        case .socks5:
            targetHost = configuration.proxyHost
            guard let port = UInt16(exactly: configuration.proxyPort) else {
                finish(error: RelayError("Invalid relay port \(configuration.proxyPort)."))
                return
            }
            targetPort = port
        case .dns(let port):
            targetHost = "127.0.0.1"
            targetPort = port
        }
        guard let port = NWEndpoint.Port(rawValue: targetPort) else {
            finish(error: RelayError("Invalid relay port \(targetPort)."))
            return
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(targetHost),
            port: port,
            using: .tcp
        )
        self.connection = connection
        transportReady = false

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, !self.handshakeComplete else { return }
            self.finish(error: RelayError("Timed out starting relay for \(self.label)."))
        }
        handshakeTimeout = timeout
        queue.asyncAfter(deadline: .now() + Self.handshakeTimeoutInterval, execute: timeout)

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, !self.finished, self.connection === connection else { return }
            switch state {
            case .ready:
                guard !self.transportReady else { return }
                self.transportReady = true
                switch self.mode {
                case .dns:
                    self.beginSplice()
                case .socks5:
                    self.sendGreeting()
                }
            case .failed(let error):
                self.finish(error: error)
            case .waiting(let error):
                // .waiting is recoverable; the handshake timeout or a later .failed decides.
                ExtensionLog.debug("TCP relay waiting (\(self.label)): \(error.localizedDescription)")
            case .cancelled:
                break
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    // MARK: - SOCKS5 handshake

    private func sendGreeting() {
        let offersAuth = configuration.usesAuthentication
        sendToProxy(SOCKS5.greeting(offersUsernamePassword: offersAuth)) { [weak self] in
            self?.readMethodSelection()
        }
    }

    private func readMethodSelection() {
        guard !finished else { return }
        guard incoming.count >= 2 else {
            if connectionEOF {
                finish(error: RelayError("SOCKS5 proxy closed before selecting an authentication method."))
            } else {
                receiveMore { [weak self] in self?.readMethodSelection() }
            }
            return
        }
        let base = incoming.startIndex
        let version = incoming[base]
        let method = incoming[base + 1]
        incoming = Data(incoming.dropFirst(2))
        guard version == SOCKS5.version else {
            finish(error: RelayError("Malformed SOCKS5 method reply."))
            return
        }
        switch method {
        case SOCKS5.noAuthentication:
            sendConnect()
        case SOCKS5.usernamePasswordAuthentication:
            guard let credentials = configuration.authenticationCredentials,
                  let request = SOCKS5.usernamePasswordRequest(
                      username: credentials.username,
                      password: credentials.password
                  ) else {
                finish(error: RelayError("SOCKS5 proxy requested username/password authentication but none is configured."))
                return
            }
            sendToProxy(request) { [weak self] in self?.readAuthReply() }
        default:
            finish(error: RelayError("SOCKS5 proxy rejected all offered authentication methods."))
        }
    }

    private func readAuthReply() {
        guard !finished else { return }
        guard incoming.count >= 2 else {
            if connectionEOF {
                finish(error: RelayError("SOCKS5 proxy closed during authentication."))
            } else {
                receiveMore { [weak self] in self?.readAuthReply() }
            }
            return
        }
        let base = incoming.startIndex
        let status = incoming[base]
        let result = incoming[base + 1]
        incoming = Data(incoming.dropFirst(2))
        guard status == 0x01, result == 0x00 else {
            finish(error: RelayError("SOCKS5 username/password authentication failed."))
            return
        }
        sendConnect()
    }

    private func sendConnect() {
        guard !finished else { return }
        guard case .socks5(let destination, let port) = mode else {
            finish(error: RelayError("Internal relay mode mismatch."))
            return
        }
        guard let request = SOCKS5.connectRequest(to: destination, port: port) else {
            finish(error: RelayError("Invalid destination address for \(label)."))
            return
        }
        sendToProxy(request) { [weak self] in self?.readConnectReply() }
    }

    private func readConnectReply() {
        guard !finished else { return }
        switch SOCKS5.parseReply(incoming) {
        case .value(let reply):
            incoming = Data(incoming.dropFirst(reply.consumedLength))
            guard reply.succeeded else {
                finish(error: RelayError("SOCKS5 CONNECT failed for \(label): \(reply.failureDescription)."))
                return
            }
            beginSplice()
        case .invalid:
            finish(error: RelayError("Malformed SOCKS5 CONNECT reply for \(label)."))
        case .incomplete:
            if connectionEOF {
                finish(error: RelayError("SOCKS5 proxy closed before the CONNECT reply completed."))
            } else {
                receiveMore { [weak self] in self?.readConnectReply() }
            }
        }
    }

    private func receiveMore(_ completion: @escaping () -> Void) {
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.finished, self.connection === connection else { return }
            if let error {
                self.finish(error: error)
                return
            }
            if let data, !data.isEmpty {
                self.incoming.append(data)
            }
            if isComplete {
                self.connectionEOF = true
            }
            completion()
        }
    }

    // MARK: - Bidirectional relay

    private func beginSplice() {
        guard !handshakeComplete, !finished else { return }
        handshakeComplete = true
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        ExtensionLog.debug("TCP relay connected")
        pumpProxyToFlow()
        pumpFlowToProxy()
    }

    private func pumpProxyToFlow() {
        guard !finished, !proxyEOF else { return }
        if !incoming.isEmpty {
            let data = incoming
            incoming = Data()
            writeToFlow(data) { [weak self] in self?.pumpProxyToFlow() }
            return
        }
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection, !self.finished, self.connection === connection else { return }
            if let error {
                self.finish(error: error)
                return
            }
            if let data, !data.isEmpty {
                self.writeToFlow(data) { [weak self] in
                    guard let self else { return }
                    if isComplete {
                        self.handleProxyEOF()
                    } else {
                        self.pumpProxyToFlow()
                    }
                }
                return
            }
            if isComplete {
                self.handleProxyEOF()
            } else {
                self.pumpProxyToFlow()
            }
        }
    }

    private func writeToFlow(_ data: Data, completion: @escaping () -> Void) {
        guard !finished else { return }
        flow.write(data) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.finished else { return }
                if let error {
                    self.finish(error: error)
                } else {
                    completion()
                }
            }
        }
    }

    private func pumpFlowToProxy() {
        guard !finished, !clientEOF else { return }
        flow.readData { [weak self] data, error in
            guard let self else { return }
            self.queue.async {
                guard !self.finished else { return }
                if let error {
                    self.finish(error: error)
                    return
                }
                guard let data, !data.isEmpty else {
                    self.handleClientEOF()
                    return
                }
                self.sendToProxy(data) { [weak self] in
                    self?.pumpFlowToProxy()
                }
            }
        }
    }

    /// The proxy/server finished sending (FIN). Propagate the half-close to the flow but
    /// keep reading the client upload until it also sends EOF or the timeout fires.
    private func handleProxyEOF() {
        guard !finished, !proxyEOF else { return }
        proxyEOF = true
        closeFlowWrite(error: nil)
        if clientEOF {
            finish(error: nil)
            return
        }
        armHalfCloseTimeout()
    }

    /// The client finished sending (EOF). Propagate FIN to the proxy and wait for the
    /// proxy response direction to finish, bounded by the half-close timeout.
    private func handleClientEOF() {
        guard !finished, !clientEOF else { return }
        clientEOF = true
        closeFlowRead(error: nil)
        armHalfCloseTimeout()
        guard let connection else {
            finish(error: nil)
            return
        }
        connection.send(content: nil, isComplete: true, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self else { return }
            self.queue.async {
                guard !self.finished, let connection, self.connection === connection else { return }
                if let error {
                    self.finish(error: error)
                } else if self.proxyEOF {
                    self.finish(error: nil)
                }
            }
        })
    }

    private func armHalfCloseTimeout() {
        guard !finished else { return }
        halfCloseTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            self?.finish(error: nil)
        }
        halfCloseTimeout = timeout
        queue.asyncAfter(deadline: .now() + Self.halfCloseTimeoutInterval, execute: timeout)
    }

    private func sendToProxy(_ data: Data, completion: @escaping () -> Void) {
        guard !finished else { return }
        guard let connection else {
            finish(error: RelayError("Relay connection is closed."))
            return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self else { return }
            self.queue.async {
                guard !self.finished, let connection, self.connection === connection else { return }
                if let error {
                    self.finish(error: error)
                } else {
                    completion()
                }
            }
        })
    }

    private func closeFlowRead(error: Error?) {
        guard !flowReadClosed else { return }
        flowReadClosed = true
        FlowCompat.closeRead(flow, error: error)
    }

    private func closeFlowWrite(error: Error?) {
        guard !flowWriteClosed else { return }
        flowWriteClosed = true
        FlowCompat.closeWrite(flow, error: error)
    }

    private func finish(error: Error?) {
        guard !finished else { return }
        finished = true
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        halfCloseTimeout?.cancel()
        halfCloseTimeout = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        if let error {
            ExtensionLog.error("TCP relay failed (\(label)): \(error.localizedDescription)")
            closeFlowRead(error: error)
            closeFlowWrite(error: error)
        } else {
            closeFlowRead(error: nil)
            closeFlowWrite(error: nil)
        }
        onFinish?()
        onFinish = nil
    }
}
