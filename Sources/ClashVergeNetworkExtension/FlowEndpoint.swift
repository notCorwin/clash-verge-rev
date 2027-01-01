import Foundation
import Network
import ClashVergeTunnelShared
import ClashVergeNetworkExtensionShim

/// A resolved destination endpoint as seen by the transparent proxy extension.
struct FlowEndpoint: Hashable, Sendable, CustomStringConvertible {
    let host: String
    let port: UInt16

    init?(host: String, port: UInt16) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, port > 0 else { return nil }
        let normalized = TunnelBypassMatcher.normalizedIPAddress(trimmed) ?? trimmed.lowercased()
        self.host = normalized
        self.port = port
    }

    init?(networkEndpoint: Network.NWEndpoint) {
        guard case .hostPort(let host, let port) = networkEndpoint else { return nil }
        let hostString: String
        switch host {
        case .ipv4(let address):
            hostString = "\(address)"
        case .ipv6(let address):
            hostString = "\(address)"
        case .name(let name, _):
            hostString = name
        @unknown default:
            return nil
        }
        self.init(host: hostString, port: port.rawValue)
    }

    init?(legacyEndpoint: AnyObject) {
        guard let values = CLParseLegacyHostEndpoint(legacyEndpoint),
              let host = values["hostname"],
              let portText = values["port"],
              let portValue = UInt16(portText) else { return nil }
        self.init(host: host, port: portValue)
    }

    var socks5Address: SOCKS5.Address? {
        SOCKS5.Address(host: host)
    }

    var networkEndpoint: Network.NWEndpoint {
        let portValue = Network.NWEndpoint.Port(rawValue: port)!
        return .hostPort(host: Network.NWEndpoint.Host(host), port: portValue)
    }

    var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    static func fromSocksAddress(_ address: SOCKS5.Address, port: UInt16) -> FlowEndpoint? {
        switch address {
        case .ipv4(let bytes):
            guard bytes.count == 4 else { return nil }
            return FlowEndpoint(host: bytes.map(String.init).joined(separator: "."), port: port)
        case .ipv6(let bytes):
            guard bytes.count == 16 else { return nil }
            var address = in6_addr()
            bytes.withUnsafeBytes { raw in
                withUnsafeMutableBytes(of: &address) { destination in
                    destination.copyBytes(from: raw)
                }
            }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &text, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            return FlowEndpoint(host: String(cString: text), port: port)
        case .domain(let name):
            return FlowEndpoint(host: name, port: port)
        }
    }
}

extension FlowEndpoint {
    var isIPv4: Bool { host.contains(".") && !host.contains(":") }
    var isIPv6: Bool { host.contains(":") }
}
