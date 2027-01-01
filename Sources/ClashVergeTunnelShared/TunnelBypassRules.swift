import Darwin
import Foundation

/// Matches destinations that must bypass the transparent proxy and keep using the system path.
///
/// It understands the same entries as the system proxy bypass list: CIDR networks, IP
/// literals, exact and subdomain host entries, `*.suffix` wildcards and `<local>`.
public struct TunnelBypassMatcher: Equatable, Sendable {
    private enum Rule: Equatable, Sendable {
        case cidr(family: Int32, network: [UInt8], prefix: Int)
        case ip(family: Int32, bytes: [UInt8])
        case suffix(String)
        case exact(String)
        case local
    }

    private let rules: [Rule]

    /// Link-local, multicast and broadcast destinations are never useful to send through a
    /// remote proxy; keeping them on the system path preserves Bonjour, mDNS and LAN discovery.
    private static let implicitRules: [Rule] = [
        .cidr(family: AF_INET, network: [169, 254, 0, 0], prefix: 16),
        .cidr(family: AF_INET, network: [224, 0, 0, 0], prefix: 4),
        .ip(family: AF_INET, bytes: [255, 255, 255, 255]),
        .cidr(family: AF_INET6, network: [0xFE, 0x80] + [UInt8](repeating: 0, count: 14), prefix: 10),
        .cidr(family: AF_INET6, network: [0xFF] + [UInt8](repeating: 0, count: 15), prefix: 8),
    ]

    public init(rules: [String]) {
        var parsed: [Rule] = Self.implicitRules
        for raw in rules {
            let pieces = raw.split(whereSeparator: { character in
                character == "," || character == ";" || character.isNewline
            })
            for piece in pieces {
                let token = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty, let rule = Self.parse(token) else { continue }
                parsed.append(rule)
            }
        }
        self.rules = parsed
    }

    public var isEmpty: Bool { rules.count == Self.implicitRules.count }

    public func shouldBypass(hostname: String?, address: String? = nil, port: UInt16? = nil) -> Bool {
        let normalizedHost = Self.normalizeHostname(hostname)
        if let normalizedHost, !normalizedHost.isEmpty, matchesHost(normalizedHost) { return true }
        let parsedAddress = address.flatMap(Self.parseAddress)
            ?? normalizedHost.flatMap(Self.parseAddress)
        if let parsedAddress, matchesIP(parsedAddress.family, parsedAddress.bytes) { return true }
        return false
    }

    private func matchesHost(_ host: String) -> Bool {
        for rule in rules {
            switch rule {
            case .local:
                if !host.contains(".") && !Self.isIPLiteral(host) { return true }
            case .exact(let value):
                if host == value || host.hasSuffix("." + value) { return true }
            case .suffix(let value):
                if host.hasSuffix(value) && host.count > value.count { return true }
            case .cidr, .ip:
                break
            }
        }
        return false
    }

    private func matchesIP(_ family: Int32, _ bytes: [UInt8]) -> Bool {
        for rule in rules {
            switch rule {
            case .ip(let ruleFamily, let ruleBytes):
                if family == ruleFamily && bytes == ruleBytes { return true }
            case .cidr(let ruleFamily, let network, let prefix):
                guard family == ruleFamily, bytes.count == network.count else { continue }
                if Self.matchesPrefix(bytes, network, prefix: prefix) { return true }
            case .suffix, .exact, .local:
                break
            }
        }
        return false
    }

    private static func matchesPrefix(_ lhs: [UInt8], _ rhs: [UInt8], prefix: Int) -> Bool {
        let fullBytes = prefix / 8
        let remainingBits = prefix % 8
        if fullBytes > 0, lhs[0..<fullBytes] != rhs[0..<fullBytes] { return false }
        guard remainingBits > 0, fullBytes < lhs.count else { return true }
        let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - remainingBits))
        return (lhs[fullBytes] & mask) == (rhs[fullBytes] & mask)
    }

    private struct ParsedAddress {
        let family: Int32
        let bytes: [UInt8]
    }

    private static func normalizeHostname(_ value: String?) -> String? {
        guard let value else { return nil }
        var host = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            host = String(host[host.index(after: host.startIndex)..<close])
        }
        if let percent = host.firstIndex(of: "%") {
            host = String(host[..<percent])
        }
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    private static func isIPLiteral(_ value: String) -> Bool {
        parseAddress(value) != nil
    }

    private static func parseAddress(_ value: String) -> ParsedAddress? {
        let host = normalizeHostname(value) ?? ""
        guard !host.isEmpty else { return nil }
        if let bytes = parseIPv4(host) { return ParsedAddress(family: AF_INET, bytes: bytes) }
        if let bytes = parseIPv6(host) { return ParsedAddress(family: AF_INET6, bytes: bytes) }
        return nil
    }

    private static func parse(_ token: String) -> Rule? {
        let lower = token.lowercased()
        if lower == "<local>" { return .local }
        if lower.hasPrefix("*.") {
            let suffix = String(lower.dropFirst())
            guard suffix.count > 1 else { return nil }
            return .suffix(suffix)
        }
        if lower.hasPrefix(".") {
            let suffix = lower
            guard suffix.count > 1 else { return nil }
            return .suffix(suffix)
        }
        if lower.contains("/") {
            let parts = lower.split(separator: "/", maxSplits: 1)
            guard parts.count == 2, let prefix = Int(parts[1]) else { return nil }
            let host = String(parts[0])
            if let bytes = parseIPv4(host), (0...32).contains(prefix) {
                return .cidr(family: AF_INET, network: bytes, prefix: prefix)
            }
            if let bytes = parseIPv6(host), (0...128).contains(prefix) {
                return .cidr(family: AF_INET6, network: bytes, prefix: prefix)
            }
            return nil
        }
        if let bytes = parseIPv4(lower) { return .ip(family: AF_INET, bytes: bytes) }
        if let bytes = parseIPv6(lower) { return .ip(family: AF_INET6, bytes: bytes) }
        guard !lower.isEmpty, !lower.contains(where: { $0.isWhitespace }) else { return nil }
        return .exact(lower)
    }

    private static func parseIPv4(_ host: String) -> [UInt8]? {
        var address = in_addr()
        let result = host.withCString { inet_pton(AF_INET, $0, &address) }
        guard result == 1 else { return nil }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    private static func parseIPv6(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        let result = host.withCString { inet_pton(AF_INET6, $0, &address) }
        guard result == 1 else { return nil }
        return withUnsafeBytes(of: address) { Array($0) }
    }
}

extension TunnelBypassMatcher {
    /// Normalizes an IP literal (including bracketed or scoped IPv6) to its canonical text.
    public static func normalizedIPAddress(_ value: String?) -> String? {
        guard let value else { return nil }
        let host = normalizeHostname(value) ?? ""
        guard let parsed = parseAddress(host) else { return nil }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let converted: Bool
        if parsed.family == AF_INET {
            converted = parsed.bytes.withUnsafeBytes { raw in
                inet_ntop(AF_INET, raw.baseAddress, &output, socklen_t(INET_ADDRSTRLEN)) != nil
            }
        } else {
            converted = parsed.bytes.withUnsafeBytes { raw in
                inet_ntop(AF_INET6, raw.baseAddress, &output, socklen_t(INET6_ADDRSTRLEN)) != nil
            }
        }
        guard converted else { return host }
        return String(cString: output)
    }
}
