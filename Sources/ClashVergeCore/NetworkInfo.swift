import Darwin
import Foundation

public struct NetworkInterfaceInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let addresses: [String]
    public let macAddress: String?

    public init(id: String, name: String, addresses: [String], macAddress: String? = nil) {
        self.id = id
        self.name = name
        self.addresses = addresses
        self.macAddress = macAddress
    }
}

public struct PublicIPInfo: Equatable, Sendable {
    public let ip: String
    public let city: String?
    public let region: String?
    public let country: String?
    public let org: String?
    public let timezone: String?

    public init(
        ip: String,
        city: String? = nil,
        region: String? = nil,
        country: String? = nil,
        org: String? = nil,
        timezone: String? = nil
    ) {
        self.ip = ip
        self.city = city
        self.region = region
        self.country = country
        self.org = org
        self.timezone = timezone
    }
}

public struct SystemInformation: Equatable, Sendable {
    public let osVersion: String
    public let hostname: String
    public let architecture: String
    public let appVersion: String

    public init(osVersion: String, hostname: String, architecture: String, appVersion: String) {
        self.osVersion = osVersion
        self.hostname = hostname
        self.architecture = architecture
        self.appVersion = appVersion
    }
}

public final class NetworkInfoService: @unchecked Sendable {
    public static let shared = NetworkInfoService()

    public static let defaultPublicIPEndpoints: [URL] = [
        "https://ipinfo.io/json",
        "https://api.ip.sb/geoip",
    ].compactMap(URL.init(string:))

    static let maxPublicIPResponseBytes = 64 * 1024
    static let publicIPRequestTimeout: TimeInterval = 5

    private let session: URLSession
    private let endpoints: [URL]

    public init(session: URLSession? = nil, endpoints: [URL]? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = Self.publicIPRequestTimeout
            configuration.timeoutIntervalForResource = 8
            configuration.waitsForConnectivity = false
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            self.session = URLSession(configuration: configuration)
        }
        self.endpoints = endpoints ?? Self.defaultPublicIPEndpoints
    }

    // MARK: Interfaces

    /// Enumerates non-loopback network interfaces with their addresses and MAC address.
    public static func interfaces() -> [NetworkInterfaceInfo] {
        var firstSeen: [String: Int] = [:]
        var order: [String] = []
        var addressesByName: [String: [String]] = [:]
        var macByName: [String: String] = [:]

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            defer { cursor = pointer.pointee.ifa_next }
            guard let addr = pointer.pointee.ifa_addr else { continue }

            let name = String(cString: pointer.pointee.ifa_name)
            if name == "lo0" { continue }
            let flags = pointer.pointee.ifa_flags
            guard (flags & UInt32(IFF_UP)) != 0, (flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }

            let family = addr.pointee.sa_family

            if family == UInt8(AF_LINK) {
                if macByName[name] == nil, let mac = macAddress(from: addr) {
                    macByName[name] = mac
                }
                continue
            }

            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }
            let length = family == UInt8(AF_INET)
                ? socklen_t(MemoryLayout<sockaddr_in>.size)
                : socklen_t(MemoryLayout<sockaddr_in6>.size)

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: host)
            guard !address.isEmpty else { continue }
            if address == "127.0.0.1" || address == "::1" { continue }
            // Link-local IPv6 addresses are noisy and rarely useful in the UI.
            if family == UInt8(AF_INET6), address.lowercased().hasPrefix("fe80:") { continue }

            if firstSeen[name] == nil {
                firstSeen[name] = order.count
                order.append(name)
            }
            var list = addressesByName[name] ?? []
            if !list.contains(address) {
                list.append(address)
                addressesByName[name] = list
            }
        }

        let interfaces: [NetworkInterfaceInfo] = order.compactMap { name in
            guard let addresses = addressesByName[name], !addresses.isEmpty else { return nil }
            return NetworkInterfaceInfo(id: name, name: name, addresses: addresses, macAddress: macByName[name])
        }

        return interfaces.sorted { lhs, rhs in
            let l = sortKey(lhs.name)
            let r = sortKey(rhs.name)
            if l != r { return l < r }
            return lhs.name < rhs.name
        }
    }

    private static func sortKey(_ name: String) -> (Int, Int) {
        let lower = name.lowercased()
        if lower.hasPrefix("en") {
            let suffix = lower.dropFirst(2)
            return (0, Int(suffix) ?? 0)
        }
        if lower.hasPrefix("utun") || lower.hasPrefix("awdl") || lower.hasPrefix("llw") || lower.hasPrefix("bridge") {
            let digits = lower.drop { !$0.isNumber }
            return (2, Int(digits) ?? 0)
        }
        return (1, 0)
    }

    private static func macAddress(from address: UnsafeMutablePointer<sockaddr>) -> String? {
        macAddress(rawLinkLayerAddress: UnsafeRawPointer(address))
    }

    /// Reads the link-layer address from a `sockaddr_dl`, honoring `sdl_len` so long
    /// interface names (e.g. `bridge0`) are not rejected by the 12-byte `sdl_data` array.
    static func macAddress(rawLinkLayerAddress raw: UnsafeRawPointer) -> String? {
        let link = raw.assumingMemoryBound(to: sockaddr_dl.self)
        let nameLength = Int(link.pointee.sdl_nlen)
        let addressLength = Int(link.pointee.sdl_alen)
        guard addressLength == 6 else { return nil }

        let dataOffset = MemoryLayout<sockaddr_dl>.size - MemoryLayout.size(ofValue: link.pointee.sdl_data)
        let totalLength = Int(link.pointee.sdl_len)
        let requiredLength = dataOffset + nameLength + addressLength
        guard totalLength > 0, requiredLength <= totalLength else { return nil }

        let bytes = Array(UnsafeBufferPointer(
            start: raw.advanced(by: dataOffset + nameLength).assumingMemoryBound(to: UInt8.self),
            count: addressLength
        ))
        guard bytes.contains(where: { $0 != 0 }) else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    // MARK: System information

    public static func systemInformation() -> SystemInformation {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"

        var uts = utsname()
        uname(&uts)
        let architecture: String = withUnsafePointer(to: uts.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { String(cString: $0) }
        }

        return SystemInformation(
            osVersion: osVersion,
            hostname: ProcessInfo.processInfo.hostName,
            architecture: architecture,
            appVersion: ClashDefaults.appVersion
        )
    }

    // MARK: Public IP

    public func fetchPublicIP() async -> PublicIPInfo? {
        for endpoint in endpoints {
            var request = URLRequest(url: endpoint, timeoutInterval: Self.publicIPRequestTimeout)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("ClashVerge/\(ClashDefaults.appVersion)", forHTTPHeaderField: "User-Agent")
            do {
                if let info = try await fetchPublicIP(from: request) { return info }
            } catch {
                continue
            }
        }
        return nil
    }

    private func fetchPublicIP(from request: URLRequest) async throws -> PublicIPInfo? {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            bytes.task.cancel()
            return nil
        }
        if http.expectedContentLength > Int64(Self.maxPublicIPResponseBytes) {
            bytes.task.cancel()
            return nil
        }

        var data = Data()
        data.reserveCapacity(4096)
        for try await byte in bytes {
            guard data.count < Self.maxPublicIPResponseBytes else {
                bytes.task.cancel()
                return nil
            }
            data.append(byte)
        }
        guard data.count <= Self.maxPublicIPResponseBytes else { return nil }
        return Self.parsePublicIP(data)
    }

    /// Validates an IPv4/IPv6 address using `inet_pton`.
    public static func isValidIPAddress(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("%") else { return false }
        var v4 = in_addr()
        let isV4 = trimmed.withCString { inet_pton(AF_INET, $0, &v4) } == 1
        if isV4 { return true }
        var v6 = in6_addr()
        let isV6 = trimmed.withCString { inet_pton(AF_INET6, $0, &v6) } == 1
        return isV6
    }

    /// Parses either ipinfo.io or api.ip.sb JSON payloads.
    public static func parsePublicIP(_ data: Data) -> PublicIPInfo? {
        guard data.count <= Self.maxPublicIPResponseBytes else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        func string(_ keys: String...) -> String? {
            for key in keys {
                if let value = object[key] as? String {
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }

        guard let ip = string("ip"), isValidIPAddress(ip) else { return nil }
        return PublicIPInfo(
            ip: ip,
            city: string("city"),
            region: string("region", "region_name"),
            country: string("country", "country_code"),
            org: string("org", "organization"),
            timezone: string("timezone")
        )
    }
}
