import Foundation
import Network
import NetworkExtension
import ClashVergeTunnelShared

protocol FlowRelay: AnyObject {
    func start()
    func stop()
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
    private var handshakeComplete = false
    private var connectionEOF = false
    private var handshakeTimeout: DispatchWorkItem?
    private var halfCloseTimeout: DispatchWorkItem?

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
        queue.async { [weak self] in
            self?.finish(error: nil)
        }
    }

    private func connect() {
        let targetHost: String
        let targetPort: UInt16
        switch mode {
        case .socks5:
            targetHost = configuration.proxyHost
            targetPort = UInt16(configuration.proxyPort)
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

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, !self.handshakeComplete else { return }
            self.finish(error: RelayError("Timed out starting relay for \(self.label)."))
        }
        handshakeTimeout = timeout
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                switch self.mode {
                case .dns:
                    self.beginSplice()
                case .socks5:
                    self.sendGreeting()
                }
            case .failed(let error), .waiting(let error):
                self.finish(error: error)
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
        guard incoming.count >= 2 else {
            if connectionEOF {
                finish(error: RelayError("SOCKS5 proxy closed before selecting an authentication method."))
            } else {
                receiveMore { [weak self] in self?.readMethodSelection() }
            }
            return
        }
        let selection = incoming.prefix(2)
        incoming.removeFirst(2)
        guard selection[selection.startIndex] == SOCKS5.version else {
            finish(error: RelayError("Malformed SOCKS5 method reply."))
            return
        }
        let method = selection[selection.startIndex + 1]
        switch method {
        case SOCKS5.noAuthentication:
            sendConnect()
        case SOCKS5.usernamePasswordAuthentication:
            guard configuration.usesAuthentication,
                  let username = configuration.proxyUsername,
                  let password = configuration.proxyPassword,
                  let request = SOCKS5.usernamePasswordRequest(username: username, password: password) else {
                finish(error: RelayError("SOCKS5 proxy requested username/password authentication but none is configured."))
                return
            }
            sendToProxy(request) { [weak self] in self?.readAuthReply() }
        default:
            finish(error: RelayError("SOCKS5 proxy rejected all offered authentication methods."))
        }
    }

    private func readAuthReply() {
        guard incoming.count >= 2 else {
            if connectionEOF {
                finish(error: RelayError("SOCKS5 proxy closed during authentication."))
            } else {
                receiveMore { [weak self] in self?.readAuthReply() }
            }
            return
        }
        let reply = incoming.prefix(2)
        incoming.removeFirst(2)
        guard reply[reply.startIndex] == 0x01, reply[reply.startIndex + 1] == 0x00 else {
            finish(error: RelayError("SOCKS5 username/password authentication failed."))
            return
        }
        sendConnect()
    }

    private func sendConnect() {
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
        switch SOCKS5.parseReply(incoming) {
        case .value(let reply):
            incoming.removeFirst(reply.consumedLength)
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
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let error {
                self.finish(error: error)
                return
            }
            if let data, !data.isEmpty {
                self.incoming.append(data)
                if isComplete { self.connectionEOF = true }
                completion()
                return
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
        ExtensionLog.debug("relay connected: \(label)")
        pumpProxyToFlow()
        pumpFlowToProxy()
    }

    private func pumpProxyToFlow() {
        guard !finished else { return }
        if !incoming.isEmpty {
            let data = incoming
            incoming.removeAll(keepingCapacity: true)
            writeToFlow(data)
            return
        }
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let error {
                self.finish(error: error)
                return
            }
            if let data, !data.isEmpty {
                self.writeToFlow(data)
                return
            }
            if isComplete {
                self.flow.closeWriteWithError(nil)
                self.finish(error: nil)
                return
            }
            self.pumpProxyToFlow()
        }
    }

    private func writeToFlow(_ data: Data) {
        flow.write(data) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                if let error {
                    self.finish(error: error)
                } else {
                    self.pumpProxyToFlow()
                }
            }
        }
    }

    private func pumpFlowToProxy() {
        guard !finished else { return }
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

    private func handleClientEOF() {
        flow.closeReadWithError(nil)
        guard let connection else {
            finish(error: nil)
            return
        }
        let timeout = DispatchWorkItem { [weak self] in
            self?.finish(error: nil)
        }
        halfCloseTimeout?.cancel()
        halfCloseTimeout = timeout
        queue.asyncAfter(deadline: .now() + 30, execute: timeout)
        connection.send(content: nil, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async {
                if let error {
                    self.finish(error: error)
                }
                // Otherwise wait for the proxy side to finish sending its response.
            }
        })
    }

    private func sendToProxy(_ data: Data, completion: @escaping () -> Void) {
        guard let connection else {
            finish(error: RelayError("Relay connection is closed."))
            return
        }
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
            let flowError = NSError(
                domain: "io.github.clash-verge-rev.clash-verge-rev.relay",
                code: 1,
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
