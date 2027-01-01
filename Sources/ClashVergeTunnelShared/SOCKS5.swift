import Darwin
import Foundation

/// Minimal, allocation-conscious SOCKS5 wire codec shared by the transparent proxy extension.
///
/// Only the unauthenticated and username/password methods, CONNECT and UDP ASSOCIATE are
/// implemented; that is the complete subset mihomo's mixed port exposes to the extension.
public enum SOCKS5 {
    public static let version: UInt8 = 0x05
    public static let noAuthentication: UInt8 = 0x00
    public static let usernamePasswordAuthentication: UInt8 = 0x02
    public static let connectCommand: UInt8 = 0x01
    public static let udpAssociateCommand: UInt8 = 0x03

    public enum Address: Equatable, Sendable {
        case ipv4([UInt8])
        case ipv6([UInt8])
        case domain(String)

        public init?(host: String) {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            var host = trimmed
            if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
                host = String(host[host.index(after: host.startIndex)..<close])
            }
            var v4 = in_addr()
            if host.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
                self = .ipv4(withUnsafeBytes(of: v4) { Array($0) })
                return
            }
            var v6 = in6_addr()
            if host.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
                self = .ipv6(withUnsafeBytes(of: v6) { Array($0) })
                return
            }
            let bytes = Array(host.utf8)
            guard !bytes.isEmpty, bytes.count <= 255,
                  !bytes.contains(where: { $0 == 0 || $0 < 0x20 || $0 == 0x7F }) else { return nil }
            self = .domain(host)
        }

        /// The address component without the port, used for logging and diagnostics.
        public var description: String {
            switch self {
            case .ipv4(let bytes):
                return bytes.map(String.init).joined(separator: ".")
            case .ipv6(let bytes):
                return "[" + bytes.map { String(format: "%02x", $0) }.joined() + "]"
            case .domain(let name):
                return name
            }
        }

        fileprivate func append(to data: inout Data) -> Bool {
            switch self {
            case .ipv4(let bytes):
                guard bytes.count == 4 else { return false }
                data.append(0x01)
                data.append(contentsOf: bytes)
            case .ipv6(let bytes):
                guard bytes.count == 16 else { return false }
                data.append(0x04)
                data.append(contentsOf: bytes)
            case .domain(let name):
                let bytes = Array(name.utf8)
                guard !bytes.isEmpty, bytes.count <= 255 else { return false }
                data.append(0x03)
                data.append(UInt8(bytes.count))
                data.append(contentsOf: bytes)
            }
            return true
        }

        fileprivate enum ParseOutcome {
            case incomplete
            case invalid
            case value(address: Address, consumed: Int)
        }

        /// Reads a byte at a byte offset relative to the start of `data`, regardless of
        /// whether `data` is a slice with a non-zero `startIndex`.
        private static func byte(in data: Data, at offset: Int) -> UInt8? {
            guard offset >= 0, offset < data.count else { return nil }
            return data[data.startIndex + offset]
        }

        /// Parses ATYP + ADDR from `data` starting at byte `offset` (relative to
        /// `data.startIndex`). Returns bytes consumed or a malformed/incomplete outcome.
        fileprivate static func parse(data: Data, offset: Int) -> ParseOutcome {
            guard let type = byte(in: data, at: offset) else { return .incomplete }
            let start = offset + 1
            switch type {
            case 0x01:
                guard data.count >= start + 4 else { return .incomplete }
                let lower = data.startIndex + start
                return .value(address: .ipv4(Array(data[lower..<(lower + 4)])), consumed: 1 + 4)
            case 0x04:
                guard data.count >= start + 16 else { return .incomplete }
                let lower = data.startIndex + start
                return .value(address: .ipv6(Array(data[lower..<(lower + 16)])), consumed: 1 + 16)
            case 0x03:
                guard data.count >= start + 1 else { return .incomplete }
                let length = Int(byte(in: data, at: start) ?? 0)
                guard length > 0 else { return .invalid }
                let nameStart = start + 1
                guard data.count >= nameStart + length else { return .incomplete }
                let lower = data.startIndex + nameStart
                let nameData = Data(data[lower..<(lower + length)])
                guard let name = String(data: nameData, encoding: .utf8),
                      !name.isEmpty,
                      !name.unicodeScalars.contains(where: { scalar in
                          scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F
                      }) else {
                    return .invalid
                }
                return .value(address: .domain(name), consumed: 2 + length)
            default:
                return .invalid
            }
        }
    }

    public enum ParseResult<Value: Equatable & Sendable>: Equatable, Sendable {
        case incomplete
        case invalid
        case value(Value)
    }

    public struct Reply: Equatable, Sendable {
        public let code: UInt8
        public let address: Address?
        public let port: UInt16
        public let consumedLength: Int

        public var succeeded: Bool { code == 0x00 }

        public var failureDescription: String {
            switch code {
            case 0x01: return "general SOCKS server failure"
            case 0x02: return "connection not allowed by ruleset"
            case 0x03: return "network unreachable"
            case 0x04: return "host unreachable"
            case 0x05: return "connection refused"
            case 0x06: return "TTL expired"
            case 0x07: return "command not supported"
            case 0x08: return "address type not supported"
            default: return "SOCKS5 error \(code)"
            }
        }

        public init(code: UInt8, address: Address? = nil, port: UInt16 = 0, consumedLength: Int = 0) {
            self.code = code
            self.address = address
            self.port = port
            self.consumedLength = consumedLength
        }
    }

    public struct UDPDatagram: Equatable, Sendable {
        public let address: Address
        public let port: UInt16
        public let payload: Data

        public init(address: Address, port: UInt16, payload: Data) {
            self.address = address
            self.port = port
            self.payload = payload
        }
    }

    // MARK: Client handshake

    public static func greeting(offersUsernamePassword: Bool) -> Data {
        if offersUsernamePassword {
            return Data([version, 2, noAuthentication, usernamePasswordAuthentication])
        }
        return Data([version, 1, noAuthentication])
    }

    public static func parseMethodSelection(_ data: Data) -> ParseResult<UInt8> {
        guard data.count >= 2 else { return .incomplete }
        let base = data.startIndex
        guard data[base] == version else { return .invalid }
        let method = data[base + 1]
        guard method == noAuthentication || method == usernamePasswordAuthentication else {
            return .invalid
        }
        return .value(method)
    }

    public static func usernamePasswordRequest(username: String, password: String) -> Data? {
        let user = Array(username.utf8)
        let pass = Array(password.utf8)
        guard !user.isEmpty, user.count <= 255, !pass.isEmpty, pass.count <= 255 else { return nil }
        var data = Data([0x01, UInt8(user.count)])
        data.append(contentsOf: user)
        data.append(UInt8(pass.count))
        data.append(contentsOf: pass)
        return data
    }

    public static func parseUsernamePasswordReply(_ data: Data) -> ParseResult<Bool> {
        guard data.count >= 2 else { return .incomplete }
        let base = data.startIndex
        guard data[base] == 0x01 else { return .invalid }
        return .value(data[base + 1] == 0x00)
    }

    public static func connectRequest(to address: Address, port: UInt16) -> Data? {
        request(command: connectCommand, address: address, port: port)
    }

    public static func udpAssociateRequest() -> Data {
        Data([version, udpAssociateCommand, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
    }

    private static func request(command: UInt8, address: Address, port: UInt16) -> Data? {
        var data = Data([version, command, 0x00])
        guard address.append(to: &data) else { return nil }
        data.append(UInt8(port >> 8))
        data.append(UInt8(port & 0xFF))
        return data
    }

    public static func parseReply(_ data: Data) -> ParseResult<Reply> {
        guard data.count >= 4 else { return .incomplete }
        let base = data.startIndex
        guard data[base] == version, data[base + 2] == 0x00 else { return .invalid }
        let code = data[base + 1]
        let parsed: Address.ParseOutcome = Address.parse(data: data, offset: 3)
        switch parsed {
        case .incomplete:
            return .incomplete
        case .invalid:
            return .invalid
        case .value(let address, let addressLength):
            let portOffset = 3 + addressLength
            guard data.count >= portOffset + 2 else { return .incomplete }
            let portIndex = base + portOffset
            let port = UInt16(data[portIndex]) << 8 | UInt16(data[portIndex + 1])
            let consumed = portOffset + 2
            return .value(Reply(code: code, address: address, port: port, consumedLength: consumed))
        }
    }

    // MARK: UDP encapsulation

    public static func encodeUDPDatagram(address: Address, port: UInt16, payload: Data) -> Data? {
        var data = Data([0x00, 0x00, 0x00])
        guard address.append(to: &data) else { return nil }
        data.append(UInt8(port >> 8))
        data.append(UInt8(port & 0xFF))
        data.append(payload)
        return data
    }

    public static func parseUDPDatagram(_ data: Data) -> ParseResult<UDPDatagram> {
        guard data.count >= 4 else { return .incomplete }
        let base = data.startIndex
        guard data[base] == 0x00, data[base + 1] == 0x00 else { return .invalid }
        guard data[base + 2] == 0x00 else { return .invalid } // fragmentation is not supported
        switch Address.parse(data: data, offset: 3) {
        case .incomplete:
            return .incomplete
        case .invalid:
            return .invalid
        case .value(let address, let addressLength):
            let portOffset = 3 + addressLength
            guard data.count >= portOffset + 2 else { return .incomplete }
            let portIndex = base + portOffset
            let port = UInt16(data[portIndex]) << 8 | UInt16(data[portIndex + 1])
            let payloadStart = portOffset + 2
            let payload: Data
            if payloadStart < data.count {
                payload = Data(data[(base + payloadStart)..<data.endIndex])
            } else {
                payload = Data()
            }
            return .value(UDPDatagram(address: address, port: port, payload: payload))
        }
    }
}
