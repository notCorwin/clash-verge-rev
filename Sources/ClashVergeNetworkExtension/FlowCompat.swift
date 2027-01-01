import Darwin
import Foundation
import Network
import NetworkExtension
import os
import ClashVergeTunnelShared
import ClashVergeNetworkExtensionShim

enum UDPReadOutcome {
    case datagrams([(Data, FlowEndpoint)])
    case endOfFlow
    case failure(Error)
}

/// Small availability shims around the Network Extension flow APIs that changed in macOS 15.
enum FlowCompat {
    static func open(_ flow: NEAppProxyFlow, completion: @escaping (Error?) -> Void) {
        if #available(macOS 15.0, *) {
            flow.open(withLocalFlowEndpoint: nil) { error in completion(error) }
        } else {
            flow.open(withLocalEndpoint: nil) { error in completion(error) }
        }
    }

    static func tcpRemoteEndpoint(_ flow: NEAppProxyTCPFlow) -> FlowEndpoint? {
        if #available(macOS 15.0, *) {
            return FlowEndpoint(networkEndpoint: flow.remoteFlowEndpoint)
        } else {
            guard let values = CLParseLegacyHostEndpoint(flow.remoteEndpoint),
                  let host = values["hostname"],
                  let portText = values["port"],
                  let port = UInt16(portText) else { return nil }
            return FlowEndpoint(host: host, port: port)
        }
    }

    static func readUDP(
        _ flow: NEAppProxyUDPFlow,
        completion: @escaping (UDPReadOutcome) -> Void
    ) {
        if #available(macOS 15.0, *) {
            Task {
                let (pairs, error) = await flow.readDatagrams()
                if let error {
                    completion(.failure(error))
                    return
                }
                // A nil/empty read without an error means the flow was closed; treating it
                // as an empty successful batch would spin at 100 Hz until the relay exits.
                guard let pairs, !pairs.isEmpty else {
                    completion(.endOfFlow)
                    return
                }
                let mapped: [(Data, FlowEndpoint)] = pairs.compactMap { data, endpoint in
                    guard let parsed = FlowEndpoint(networkEndpoint: endpoint) else { return nil }
                    return (data, parsed)
                }
                completion(mapped.isEmpty ? .endOfFlow : .datagrams(mapped))
            }
        } else {
            flow.readDatagrams { datagrams, endpoints, error in
                if let error {
                    completion(.failure(error))
                    return
                }
                let datas = datagrams ?? []
                let rawEndpoints = endpoints ?? []
                guard !datas.isEmpty, !rawEndpoints.isEmpty else {
                    completion(.endOfFlow)
                    return
                }
                var mapped: [(Data, FlowEndpoint)] = []
                mapped.reserveCapacity(min(datas.count, rawEndpoints.count))
                for (data, endpoint) in zip(datas, rawEndpoints) {
                    guard let parsed = FlowEndpoint(legacyEndpoint: endpoint as AnyObject) else { continue }
                    mapped.append((data, parsed))
                }
                completion(mapped.isEmpty ? .endOfFlow : .datagrams(mapped))
            }
        }
    }

    /// Converts an arbitrary error into `NEAppProxyErrorDomain` as required by
    /// `NEAppProxyFlow.closeReadWithError(_:)` / `closeWriteWithError(_:)`.
    static func flowError(_ error: Error?) -> NSError? {
        guard let error else { return nil }
        let nsError = error as NSError
        if nsError.domain == NEAppProxyErrorDomain {
            return nsError
        }
        let code: NEAppProxyFlowError.Code
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ETIMEDOUT) {
            code = .timedOut
        } else if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ECONNREFUSED) {
            code = .refused
        } else if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ECONNRESET) {
            code = .peerReset
        } else {
            code = .`internal`
        }
        return NSError(
            domain: NEAppProxyErrorDomain,
            code: code.rawValue,
            userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
        )
    }

    static func closeRead(_ flow: NEAppProxyFlow, error: Error?) {
        flow.closeReadWithError(flowError(error))
    }

    static func closeWrite(_ flow: NEAppProxyFlow, error: Error?) {
        flow.closeWriteWithError(flowError(error))
    }

    static func writeUDP(
        _ flow: NEAppProxyUDPFlow,
        datagrams: [(Data, FlowEndpoint)],
        completion: @escaping (Error?) -> Void
    ) {
        guard !datagrams.isEmpty else {
            completion(nil)
            return
        }
        if #available(macOS 15.0, *) {
            Task {
                do {
                    try await flow.writeDatagrams(datagrams.map { ($0.0, $0.1.networkEndpoint) })
                    completion(nil)
                } catch {
                    completion(error)
                }
            }
        } else {
            let dataArray = datagrams.map(\.0)
            let endpointArray: [[String: String]] = datagrams.map {
                ["hostname": $0.1.host, "port": String($0.1.port)]
            }
            CLWriteLegacyDatagrams(flow, dataArray, endpointArray) { error in
                completion(error)
            }
        }
    }
}

struct RelayError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

enum ExtensionLog {
    private static let logger = Logger(
        subsystem: TunnelConstants.extensionBundleIdentifier,
        category: "TransparentProxy"
    )

    static func info(_ message: String) {
        logger.info("\(message, privacy: .private)")
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .private)")
    }

    static func debug(_ message: String) {
        logger.debug("\(message, privacy: .private)")
    }
}
