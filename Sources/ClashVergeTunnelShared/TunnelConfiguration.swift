import Foundation

/// The subset of configuration handed from the app to the transparent proxy system extension.
///
/// The extension deliberately receives only loopback endpoints, credentials and bypass rules;
/// the mihomo profile, controller secret and subscription data never leave the app.
public struct TransparentProxyConfiguration: Codable, Equatable, Sendable {
    public var proxyHost: String
    public var proxyPort: Int
    public var proxyUsername: String?
    public var proxyPassword: String?
    public var dnsPort: Int?
    public var mihomoPID: Int32?
    public var excludedPIDs: [Int32]
    public var bypassRules: [String]
    public var logLevel: String

    public init(
        proxyHost: String = "127.0.0.1",
        proxyPort: Int,
        proxyUsername: String? = nil,
        proxyPassword: String? = nil,
        dnsPort: Int? = nil,
        mihomoPID: Int32? = nil,
        excludedPIDs: [Int32] = [],
        bypassRules: [String] = [],
        logLevel: String = "info"
    ) {
        self.proxyHost = proxyHost
        self.proxyPort = proxyPort
        self.proxyUsername = proxyUsername
        self.proxyPassword = proxyPassword
        self.dnsPort = dnsPort
        self.mihomoPID = mihomoPID
        self.excludedPIDs = excludedPIDs
        self.bypassRules = bypassRules
        self.logLevel = logLevel
    }

    public var isValid: Bool {
        !proxyHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (1...65_535).contains(proxyPort)
            && (dnsPort == nil || (1...65_535).contains(dnsPort ?? 0))
    }

    /// Credentials usable for SOCKS5 username/password authentication.
    ///
    /// Both fields must be non-empty, matching `SOCKS5.usernamePasswordRequest` and
    /// `credentials(fromAuthentication:)`; an empty password does not enable authentication.
    public var authenticationCredentials: (username: String, password: String)? {
        guard let proxyUsername, !proxyUsername.isEmpty,
              let proxyPassword, !proxyPassword.isEmpty else { return nil }
        return (proxyUsername, proxyPassword)
    }

    public var usesAuthentication: Bool {
        authenticationCredentials != nil
    }

    public var effectiveExcludedPIDs: Set<Int32> {
        var pids = Set(excludedPIDs)
        if let mihomoPID, mihomoPID > 0 { pids.insert(mihomoPID) }
        return pids
    }

    /// Property-list compatible dictionary stored in `NETunnelProviderProtocol.providerConfiguration`.
    public func providerConfiguration() -> [String: Any] {
        var values: [String: Any] = [
            "proxyHost": proxyHost,
            "proxyPort": proxyPort,
            "bypassRules": bypassRules,
            "excludedPIDs": excludedPIDs.map(Int.init),
            "logLevel": logLevel,
        ]
        if let proxyUsername { values["proxyUsername"] = proxyUsername }
        if let proxyPassword { values["proxyPassword"] = proxyPassword }
        if let dnsPort { values["dnsPort"] = dnsPort }
        if let mihomoPID { values["mihomoPID"] = Int(mihomoPID) }
        return values
    }

    public init?(providerConfiguration values: [String: Any]?) {
        guard let values else { return nil }
        guard let proxyHost = values["proxyHost"] as? String,
              let proxyPort = (values["proxyPort"] as? NSNumber)?.intValue ?? (values["proxyPort"] as? Int),
              !proxyHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...65_535).contains(proxyPort)
        else { return nil }

        let dnsPort: Int?
        if let value = values["dnsPort"] as? NSNumber {
            dnsPort = value.intValue
        } else if let value = values["dnsPort"] as? Int {
            dnsPort = value
        } else {
            dnsPort = nil
        }
        if let dnsPort, !(1...65_535).contains(dnsPort) { return nil }

        let excluded: [Int32]
        if let numbers = values["excludedPIDs"] as? [NSNumber] {
            excluded = numbers.map(\.int32Value)
        } else if let numbers = values["excludedPIDs"] as? [Int] {
            excluded = numbers.map { Int32(clamping: $0) }
        } else {
            excluded = []
        }

        var mihomoPID: Int32?
        if let number = values["mihomoPID"] as? NSNumber {
            mihomoPID = number.int32Value
        } else if let number = values["mihomoPID"] as? Int {
            mihomoPID = Int32(clamping: number)
        }

        let rules = (values["bypassRules"] as? [String]) ?? []
        let logLevel = (values["logLevel"] as? String) ?? "info"
        let username = values["proxyUsername"] as? String
        let password = values["proxyPassword"] as? String

        self.init(
            proxyHost: proxyHost,
            proxyPort: proxyPort,
            proxyUsername: username,
            proxyPassword: password,
            dnsPort: dnsPort,
            mihomoPID: mihomoPID,
            excludedPIDs: excluded,
            bypassRules: rules,
            logLevel: logLevel
        )
    }

    /// First `user:password` entry from mihomo's `authentication` list, if one exists.
    public static func credentials(fromAuthentication value: Any?) -> (username: String, password: String)? {
        let raw: String?
        if let string = value as? String {
            raw = string
        } else if let list = value as? [String], let first = list.first {
            raw = first
        } else {
            raw = nil
        }
        guard let raw, let separator = raw.firstIndex(of: ":") else { return nil }
        let username = String(raw[..<separator])
        let password = String(raw[raw.index(after: separator)...])
        guard !username.isEmpty, !password.isEmpty else { return nil }
        return (username, password)
    }
}
