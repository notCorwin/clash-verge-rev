import Foundation

public struct SubscriptionResult: Sendable {
    public let body: String
    public let suggestedName: String?
    public let home: String?
    public let updateIntervalMinutes: Int?
    public let extra: ProfileExtra?

    public init(
        body: String,
        suggestedName: String? = nil,
        home: String? = nil,
        updateIntervalMinutes: Int? = nil,
        extra: ProfileExtra? = nil
    ) {
        self.body = body
        self.suggestedName = suggestedName
        self.home = home
        self.updateIntervalMinutes = updateIntervalMinutes
        self.extra = extra
    }
}

public enum SubscriptionError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL
    case httpStatus(Int)
    case unsupportedContent
    case empty
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid subscription URL. Please enter a URL starting with http:// or https://"
        case .httpStatus(let code):
            return "Subscription server returned HTTP status \(code)"
        case .unsupportedContent:
            return "Subscription content is not a supported Clash configuration or proxy list"
        case .empty:
            return "Subscription returned empty content"
        case .network(let message):
            return "Network error: \(message)"
        }
    }
}

// MARK: - Fetcher

public final class SubscriptionFetcher: @unchecked Sendable {
    enum ProxyMode: Equatable {
        case direct
        case system
        case local(host: String, port: Int)
    }

    static let maxResponseBytes = 32 * 1024 * 1024
    static let maxRedirects = 5
    static let redirectStatusCodes: Set<Int> = [301, 302, 303, 307, 308]

    private let injectedSession: URLSession?
    private let responseLimit: Int

    public init(session: URLSession? = nil) {
        self.injectedSession = session
        self.responseLimit = Self.maxResponseBytes
    }

    init(session: URLSession?, responseLimit: Int) {
        self.injectedSession = session
        self.responseLimit = max(1, responseLimit)
    }

    /// Resolves how subscription requests should leave the app:
    /// an explicit local proxy wins, otherwise `selfProxy` uses the local mixed port,
    /// `withProxy` uses the system proxy configuration, and the default is direct.
    static func resolveProxyMode(
        option: ProfileOption?,
        localProxy: (host: String, port: Int)?,
        mixedPort: Int = ClashDefaults.mixedPort
    ) -> ProxyMode {
        if let localProxy, !localProxy.host.isEmpty, (1...65535).contains(localProxy.port) {
            return .local(host: localProxy.host, port: localProxy.port)
        }
        if option?.selfProxy == true {
            return .local(host: "127.0.0.1", port: (1...65535).contains(mixedPort) ? mixedPort : ClashDefaults.mixedPort)
        }
        if option?.withProxy == true {
            return .system
        }
        return .direct
    }

    static func makeConfiguration(proxyMode: ProxyMode, timeoutInterval: TimeInterval) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeoutInterval
        configuration.timeoutIntervalForResource = timeoutInterval
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.waitsForConnectivity = false
        switch proxyMode {
        case .direct:
            configuration.connectionProxyDictionary = [:]
        case .system:
            // nil keeps the platform's default/system proxy behaviour.
            configuration.connectionProxyDictionary = nil
        case .local(let host, let port):
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 1,
                "HTTPProxy": host,
                "HTTPPort": NSNumber(value: port),
                "HTTPSEnable": 1,
                "HTTPSProxy": host,
                "HTTPSPort": NSNumber(value: port),
            ]
        }
        return configuration
    }

    public func fetch(
        profile: ProfileItem,
        localProxy: (host: String, port: Int)? = nil,
        mixedPort: Int? = nil
    ) async throws -> SubscriptionResult {
        guard profile.type == .remote, let url = profile.url, !url.isEmpty else {
            throw SubscriptionError.invalidURL
        }
        var effectiveLocalProxy = localProxy
        if effectiveLocalProxy == nil, profile.option?.selfProxy == true {
            effectiveLocalProxy = ("127.0.0.1", mixedPort ?? ClashDefaults.mixedPort)
        }
        return try await fetch(urlString: url, option: profile.option, localProxy: effectiveLocalProxy)
    }

    public func fetch(
        urlString: String,
        option: ProfileOption? = nil,
        localProxy: (host: String, port: Int)? = nil
    ) async throws -> SubscriptionResult {
        guard let url = SubscriptionDecoder.normalize(urlString: urlString) else {
            throw SubscriptionError.invalidURL
        }

        let timeoutSeconds: Int = {
            if let value = option?.timeoutSeconds, value > 0 { return value }
            return 20
        }()
        let timeoutInterval = TimeInterval(timeoutSeconds)

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutInterval)
        request.httpMethod = "GET"
        let configuredAgent = option?.userAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let userAgent: String
        if let configuredAgent, !configuredAgent.isEmpty {
            userAgent = configuredAgent
        } else {
            userAgent = "ClashVerge/\(ClashDefaults.appVersion)"
        }
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")

        // Remote content is fetched with the system's normal TLS validation.
        // `acceptInvalidCerts` is intentionally not honoured here (no custom trust delegate).
        let proxyMode = Self.resolveProxyMode(option: option, localProxy: localProxy)
        let session: URLSession
        let ownsSession: Bool

        if let injected = injectedSession, !proxyMode.isLocal {
            session = injected
            ownsSession = false
        } else {
            let configuration = Self.makeConfiguration(proxyMode: proxyMode, timeoutInterval: timeoutInterval)
            session = URLSession(configuration: configuration)
            ownsSession = true
        }

        defer {
            if ownsSession {
                session.finishTasksAndInvalidate()
            }
        }

        guard let initialScheme = url.scheme?.lowercased(), initialScheme == "http" || initialScheme == "https" else {
            throw SubscriptionError.invalidURL
        }

        var currentURL = url
        var currentRequest = request
        var redirects = 0
        var finalData = Data()
        var finalResponse: HTTPURLResponse?
        while true {
            let delegate = SubscriptionResponseDelegate(maxBytes: responseLimit)
            let result: (Data, URLResponse)
            do {
                result = try await session.data(for: currentRequest, delegate: delegate)
            } catch {
                if delegate.exceeded {
                    throw SubscriptionError.network("Subscription response exceeded the maximum size.")
                }
                throw SubscriptionError.network(Self.safeNetworkMessage(error))
            }
            guard let http = result.1 as? HTTPURLResponse else {
                throw SubscriptionError.network("Unexpected response type")
            }
            if let rawLength = http.value(forHTTPHeaderField: "Content-Length")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               let declaredLength = Int64(rawLength),
               declaredLength > Int64(responseLimit) {
                throw SubscriptionError.network("Subscription response exceeded the maximum size.")
            }
            if delegate.exceeded || result.0.count > responseLimit {
                throw SubscriptionError.network("Subscription response exceeded the maximum size.")
            }
            if Self.redirectStatusCodes.contains(http.statusCode) {
                guard let location = http.value(forHTTPHeaderField: "Location")?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      !location.isEmpty else {
                    throw SubscriptionError.network("Redirect response is missing a Location header.")
                }
                guard redirects < Self.maxRedirects else {
                    throw SubscriptionError.network("Too many redirects.")
                }
                guard let nextURL = Self.resolveRedirect(
                    from: currentURL,
                    location: location,
                    initialScheme: initialScheme
                ) else {
                    throw SubscriptionError.network("Refusing to follow an insecure or invalid redirect.")
                }
                redirects += 1
                currentURL = nextURL
                currentRequest.url = nextURL
                continue
            }
            finalData = result.0
            finalResponse = http
            break
        }

        guard let http = finalResponse else {
            throw SubscriptionError.network("Unexpected response type")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw SubscriptionError.httpStatus(http.statusCode)
        }

        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            let name = (key as? String) ?? String(describing: key)
            let text = (value as? String) ?? String(describing: value)
            headers[name] = text
        }
        return try SubscriptionDecoder.decode(data: finalData, headers: headers, url: url)
    }

    private static func resolveRedirect(from currentURL: URL, location: String, initialScheme: String) -> URL? {
        let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let resolved = URL(string: trimmed, relativeTo: currentURL)?.absoluteURL,
              let components = URLComponents(url: resolved, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil
        else { return nil }
        let currentScheme = currentURL.scheme?.lowercased() ?? ""
        if currentScheme == "https" && scheme != "https" { return nil }
        if initialScheme == "https" && scheme != "https" { return nil }
        return resolved
    }

    /// Produces a fixed, single-line message that never echoes the subscription URL
    /// (which may contain tokens or credentials).
    private static func safeNetworkMessage(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "The request timed out."
            case .notConnectedToInternet:
                return "The Internet connection appears to be offline."
            case .cannotFindHost, .dnsLookupFailed:
                return "The server could not be found."
            case .cannotConnectToHost:
                return "Could not connect to the server."
            case .networkConnectionLost:
                return "The network connection was lost."
            case .cancelled:
                return "The request was cancelled."
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
                 .clientCertificateRequired:
                return "Secure connection failed."
            default:
                return "Network request failed (\(urlError.code.rawValue))."
            }
        }
        return "Network request failed."
    }
}

private extension SubscriptionFetcher.ProxyMode {
    var isLocal: Bool {
        if case .local = self { return true }
        return false
    }
}

private final class SubscriptionResponseDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var exceededFlag = false
    private var receivedBytes = 0

    init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
    }

    var exceeded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return exceededFlag
    }

    private func markExceeded() {
        lock.lock()
        exceededFlag = true
        lock.unlock()
    }

    private static func declaredContentLength(of response: HTTPURLResponse) -> Int64? {
        guard let raw = response.value(forHTTPHeaderField: "Content-Length")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let value = Int64(raw),
              value >= 0 else { return nil }
        return value
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            if let declared = Self.declaredContentLength(of: http), declared > Int64(maxBytes) {
                markExceeded()
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > Int64(maxBytes) {
                markExceeded()
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if data.count > maxBytes || receivedBytes > maxBytes - data.count {
            exceededFlag = true
            lock.unlock()
            dataTask.cancel()
            return
        }
        receivedBytes += data.count
        lock.unlock()
    }
}

// MARK: - Decoder

public enum SubscriptionDecoder {
    public static func normalize(urlString: String) -> URL? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else { return nil }
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        guard let host = components.host, !host.isEmpty else { return nil }
        components.scheme = scheme
        if components.query == nil {
            let path = components.percentEncodedPath
            if let separator = path.firstIndex(of: "&") {
                let prefix = String(path[..<separator])
                let suffix = String(path[path.index(after: separator)...])
                components.percentEncodedPath = prefix
                components.percentEncodedQuery = encodeFormPairs(suffix)
            }
        }
        return components.url
    }

    public static func decode(data: Data, headers: [String: String], url: URL) throws -> SubscriptionResult {
        guard !data.isEmpty else { throw SubscriptionError.empty }
        guard let rawText = String(data: data, encoding: .utf8) else {
            throw SubscriptionError.unsupportedContent
        }
        let text = stripBOM(rawText)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SubscriptionError.empty }

        let metadata = parseMetadata(headers: headers, url: url)
        let body: String

        if try isValidClashYAML(trimmed) {
            body = text
        } else if isProxyURIListCandidate(trimmed) {
            body = try convertProxyURIs(trimmed)
        } else if let decodedData = decodeBase64Data(trimmed) {
            guard let decodedRaw = String(data: decodedData, encoding: .utf8) else {
                throw SubscriptionError.unsupportedContent
            }
            let decoded = stripBOM(decodedRaw)
            let decodedTrimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !decodedTrimmed.isEmpty else { throw SubscriptionError.empty }
            if try isValidClashYAML(decodedTrimmed) {
                body = decoded
            } else if isProxyURIListCandidate(decodedTrimmed) {
                body = try convertProxyURIs(decodedTrimmed)
            } else {
                throw SubscriptionError.unsupportedContent
            }
        } else {
            throw SubscriptionError.unsupportedContent
        }

        return SubscriptionResult(
            body: body,
            suggestedName: metadata.suggestedName,
            home: metadata.home,
            updateIntervalMinutes: metadata.updateInterval,
            extra: metadata.extra
        )
    }
}

// MARK: - Metadata helpers

private struct SubscriptionMetadata {
    var suggestedName: String?
    var home: String?
    var updateInterval: Int?
    var extra: ProfileExtra?
}

private extension SubscriptionDecoder {
    static func stripBOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") { return String(text.dropFirst()) }
        return text
    }

    static func parseMetadata(headers: [String: String], url: URL) -> SubscriptionMetadata {
        var lowered: [String: String] = [:]
        for (key, value) in headers {
            lowered[key.trimmingCharacters(in: .whitespaces).lowercased()] = value
        }

        var metadata = SubscriptionMetadata()

        // subscription-userinfo (also accept provider-prefixed variants such as x-amz-meta-...).
        if let userInfoValue = headerValue(matchingSuffix: "subscription-userinfo", in: lowered) {
            let upload = usageField(userInfoValue, "upload") ?? 0
            let download = usageField(userInfoValue, "download") ?? 0
            let total = usageField(userInfoValue, "total") ?? 0
            let expire = usageField(userInfoValue, "expire") ?? 0
            metadata.extra = ProfileExtra(upload: upload, download: download, total: total, expire: expire)
        }

        // `Profile-Update-Interval` is expressed in hours by Clash subscriptions and
        // converted to minutes for the profile option / scheduler.
        if let rawInterval = lowered["profile-update-interval"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let hours = Int(rawInterval), hours >= 0 {
            let cappedHours = min(hours, ProfileUpdateLimits.maxIntervalMinutes / 60)
            metadata.updateInterval = cappedHours * 60
        }

        if let rawHome = lowered["profile-web-page-url"] {
            metadata.home = normalizeHomeURL(rawHome)
        }

        if let disposition = lowered["content-disposition"],
           let filename = contentDispositionFilename(disposition) {
            metadata.suggestedName = filename
        } else if let fallback = urlFilename(url) {
            metadata.suggestedName = fallback
        }

        return metadata
    }

    static func headerValue(matchingSuffix suffix: String, in headers: [String: String]) -> String? {
        if let direct = headers[suffix] { return direct }
        for (key, value) in headers {
            guard key.hasSuffix(suffix) else { continue }
            let prefix = key.dropLast(suffix.count)
            if prefix.isEmpty || prefix.hasSuffix("-") {
                return value
            }
        }
        return nil
    }

    static func usageField(_ header: String, _ name: String) -> Int? {
        for part in header.split(separator: ";") {
            let field = part.trimmingCharacters(in: .whitespaces)
            guard let equals = field.firstIndex(of: "=") else { continue }
            let key = field[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == name else { continue }
            let value = field[field.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if let integer = Int(value), integer >= 0 { return min(integer, ProfileExtra.maxUsageValue) }
            if let double = Double(value), double.isFinite, double >= 0 {
                return min(Int(min(double, Double(ProfileExtra.maxUsageValue))), ProfileExtra.maxUsageValue)
            }
            return nil
        }
        return nil
    }

    static func normalizeHomeURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else { return nil }
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        guard let host = components.host, !host.isEmpty else { return nil }
        components.scheme = scheme
        if components.path.isEmpty {
            components.path = "/"
        }
        return components.url?.absoluteString
    }

    static func contentDispositionFilename(_ header: String) -> String? {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in header {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if inQuotes && ch == "\\" {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if ch == ";" && !inQuotes {
                fields.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        fields.append(current)

        var plain: String?
        for field in fields {
            guard let equals = field.firstIndex(of: "=") else { continue }
            let key = field[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = field[field.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if key == "filename*" {
                let segments = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                let encoded = segments.count >= 3 ? String(segments[2]) : String(value)
                if let decoded = encoded.removingPercentEncoding,
                   !decoded.trimmingCharacters(in: .whitespaces).isEmpty {
                    return decoded
                }
            } else if key == "filename" && plain == nil {
                let name = unquoteFilename(String(value))
                if !name.trimmingCharacters(in: .whitespaces).isEmpty {
                    plain = name
                }
            }
        }
        return plain
    }

    static func unquoteFilename(_ value: String) -> String {
        let chars = Array(value)
        guard chars.count >= 2, chars.first == "\"", chars.last == "\"" else { return value }
        let inner = chars[1..<(chars.count - 1)]
        var result = ""
        var index = inner.startIndex
        while index < inner.endIndex {
            let ch = inner[index]
            if ch == "\\" {
                let next = inner.index(after: index)
                if next < inner.endIndex {
                    result.append(inner[next])
                    index = inner.index(after: next)
                    continue
                }
            }
            result.append(ch)
            index = inner.index(after: index)
        }
        return result
    }

    static func urlFilename(_ url: URL) -> String? {
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        guard let last = parts.last else { return nil }
        var name = String(last)
        if name.isEmpty { return nil }
        if let decoded = name.removingPercentEncoding { name = decoded }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : name
    }

    static func encodeFormPairs(_ raw: String) -> String {
        let pairs = raw.split(separator: "&", omittingEmptySubsequences: false)
        return pairs.map { pair -> String in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = parts.first.map(String.init) ?? ""
            let value = parts.count > 1 ? String(parts[1]) : ""
            return formEncode(formDecode(key)) + "=" + formEncode(formDecode(value))
        }.joined(separator: "&")
    }

    static func formDecode(_ raw: String) -> String {
        let replaced = raw.replacingOccurrences(of: "+", with: " ")
        return replaced.removingPercentEncoding ?? replaced
    }

    static func formEncode(_ raw: String) -> String {
        var out = ""
        for byte in raw.utf8 {
            switch byte {
            case UInt8(ascii: " "):
                out.append("+")
            case UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
                out.append(Character(UnicodeScalar(byte)))
            default:
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }
}

// MARK: - Body detection

private extension SubscriptionDecoder {
    static func isValidClashYAML(_ text: String) throws -> Bool {
        let lines = text.split(whereSeparator: { $0 == "\n" })
        let firstSignificant = lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") }
        let wanted = ["proxies", "proxy-providers", "proxy-groups", "rules", "rule-providers"]
        let wantedSet = Set(wanted)
        var candidate = false
        if let first = firstSignificant, first.hasPrefix("{") {
            candidate = true
        } else {
            for rawLine in lines {
                let line = rawLine.trimmingCharacters(in: .whitespaces).lowercased()
                if wanted.contains(where: { line.hasPrefix($0 + ":") }) {
                    candidate = true
                    break
                }
            }
        }
        guard candidate else { return false }
        let parsed: YAMLValue
        do {
            parsed = try YAMLValue.parse(text)
        } catch {
            throw SubscriptionError.unsupportedContent
        }
        guard let map = parsed.objectValue else {
            throw SubscriptionError.unsupportedContent
        }
        var lowered: [String: YAMLValue] = [:]
        for (key, value) in map {
            lowered[key.lowercased()] = value
        }
        let presentKeys = Set(lowered.keys).intersection(wantedSet)
        guard !presentKeys.isEmpty else {
            if firstSignificant?.hasPrefix("{") == true {
                return false
            }
            throw SubscriptionError.unsupportedContent
        }
        for key in ["proxies", "proxy-groups", "rules", "sub-rules"] {
            if let value = lowered[key], value.arrayValue == nil {
                throw SubscriptionError.unsupportedContent
            }
        }
        for key in ["proxy-providers", "rule-providers"] {
            if let value = lowered[key], value.objectValue == nil {
                throw SubscriptionError.unsupportedContent
            }
        }
        return true
    }

    static func schemeOf(_ line: String) -> String? {
        guard let range = line.range(of: "://") else { return nil }
        let scheme = line[..<range.lowerBound].trimmingCharacters(in: .whitespaces).lowercased()
        guard !scheme.isEmpty else { return nil }
        return scheme
    }

    static let supportedSchemes: Set<String> = [
        "ss", "ssr", "vmess", "vless", "trojan", "hysteria2", "hy2", "hysteria", "hy", "anytls", "tuic",
        "socks", "socks5", "socks5h", "http", "https", "wireguard", "wg",
    ]

    static func isProxyURIListCandidate(_ text: String) -> Bool {
        var found = false
        for rawLine in text.split(whereSeparator: { $0 == "\n" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if let scheme = schemeOf(line), supportedSchemes.contains(scheme) {
                found = true
            }
        }
        return found
    }

    static func decodeBase64Data(_ input: String) -> Data? {
        var s = String(input.filter { !$0.isWhitespace })
        guard !s.isEmpty else { return nil }
        s = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.hasSuffix("=") { s.removeLast() }
        guard !s.isEmpty, s.count % 4 != 1 else { return nil }
        let padding = (4 - s.count % 4) % 4
        if padding > 0 { s += String(repeating: "=", count: padding) }
        return Data(base64Encoded: s)
    }

    static func decodeBase64String(_ input: String) -> String? {
        guard let data = decodeBase64Data(input) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func percentDecode(_ text: String) -> String {
        text.removingPercentEncoding ?? text
    }
}

// MARK: - Proxy URI conversion

private struct RawProxyURI {
    let scheme: String
    let body: String
    let query: [String: String]
    let fragment: String?
}

private extension SubscriptionDecoder {
    static func convertProxyURIs(_ text: String) throws -> String {
        var proxies: [YAMLValue] = []
        var usedNames = Set<String>()
        for rawLine in text.split(whereSeparator: { $0 == "\n" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let parsed = parseProxyURI(line) else { continue }
            let fallback = "\(parsed.server):\(parsed.port)"
            var map = parsed.fields
            let rawName = parsed.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseName = (rawName?.isEmpty == false) ? rawName! : fallback
            var name = baseName
            var suffix = 2
            while usedNames.contains(name) {
                name = "\(baseName) \(suffix)"
                suffix += 1
            }
            usedNames.insert(name)
            map["name"] = .string(name)
            proxies.append(.object(map))
        }
        guard !proxies.isEmpty else { throw SubscriptionError.unsupportedContent }
        return YAMLValue.object(["proxies": .array(proxies)]).serialize()
    }

    struct ParsedProxy {
        let fields: [String: YAMLValue]
        let name: String?
        let server: String
        let port: Int
    }

    static func parseURI(_ line: String) -> RawProxyURI? {
        guard let range = line.range(of: "://") else { return nil }
        let scheme = line[..<range.lowerBound].trimmingCharacters(in: .whitespaces).lowercased()
        guard !scheme.isEmpty else { return nil }
        var rest = String(line[range.upperBound...])
        var fragment: String?
        if let hash = rest.firstIndex(of: "#") {
            fragment = percentDecode(String(rest[rest.index(after: hash)...]))
            rest = String(rest[..<hash])
        }
        var queryString: String?
        if let question = rest.firstIndex(of: "?") {
            queryString = String(rest[rest.index(after: question)...])
            rest = String(rest[..<question])
        }
        var query: [String: String] = [:]
        if let queryString {
            for pair in queryString.split(separator: "&", omittingEmptySubsequences: true) {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = percentDecode(String(parts[0])).lowercased()
                let value = parts.count > 1 ? percentDecode(String(parts[1])) : ""
                if !key.isEmpty, query[key] == nil {
                    query[key] = value
                }
            }
        }
        return RawProxyURI(scheme: scheme, body: rest, query: query, fragment: fragment)
    }

    static func parseHostPort(_ raw: String) -> (host: String, port: Int)? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            let host = percentDecode(String(s[s.index(after: s.startIndex)..<close]))
            let rest = s[s.index(after: close)...]
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65535).contains(port), !host.isEmpty else {
                return nil
            }
            return (host, port)
        }
        guard let colon = s.lastIndex(of: ":") else { return nil }
        let host = String(s[..<colon])
        let portText = String(s[s.index(after: colon)...])
        guard !host.isEmpty, !host.contains("/"), !host.contains(" "),
              let port = Int(portText), (1...65535).contains(port) else { return nil }
        return (percentDecode(host), port)
    }

    /// Parses `host[:port[,port...]|host[:start-end]]` for Hysteria-family share links.
    /// Returns the first port as the primary node port and the original port expression
    /// as `ports` when a port hopping list/range was supplied.
    static func parseHostPortList(_ raw: String, defaultPort: Int? = nil) -> (host: String, port: Int, ports: String?)? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        while s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty else { return nil }

        var hostPart: String
        var portPart: String?
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            hostPart = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if rest.isEmpty {
                portPart = nil
            } else if rest.hasPrefix(":") {
                portPart = String(rest.dropFirst())
            } else {
                return nil
            }
        } else if let colon = s.lastIndex(of: ":") {
            let before = String(s[..<colon])
            let after = String(s[s.index(after: colon)...])
            if before.contains(":") {
                // Unbracketed IPv6 literal; only valid when a default port is allowed.
                guard defaultPort != nil else { return nil }
                hostPart = s
                portPart = nil
            } else {
                hostPart = before
                portPart = after
            }
        } else {
            hostPart = s
            portPart = nil
        }

        hostPart = percentDecode(hostPart.trimmingCharacters(in: .whitespaces))
        guard !hostPart.isEmpty, !hostPart.contains("/"), !hostPart.contains(" ") else { return nil }

        if let portPart {
            let entries = portPart.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard !entries.isEmpty else { return nil }
            func parseEntry(_ entry: String) -> Int? {
                if let dash = entry.firstIndex(of: "-") {
                    let lower = String(entry[..<dash])
                    let upper = String(entry[entry.index(after: dash)...])
                    guard let start = Int(lower), let end = Int(upper),
                          (1...65535).contains(start), (1...65535).contains(end),
                          start <= end else { return nil }
                    return start
                }
                guard let value = Int(entry), (1...65535).contains(value) else { return nil }
                return value
            }
            guard let first = parseEntry(entries[0]) else { return nil }
            for entry in entries.dropFirst() {
                guard parseEntry(entry) != nil else { return nil }
            }
            let isList = entries.count > 1 || entries[0].contains("-")
            let ports = isList ? entries.joined(separator: ",") : nil
            return (hostPart, first, ports)
        }

        guard let defaultPort, (1...65535).contains(defaultPort) else { return nil }
        return (hostPart, defaultPort, nil)
    }

    static func boolOrPresence(_ query: [String: String], _ key: String) -> Bool? {
        guard let raw = query[key] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if trimmed.isEmpty { return true }
        return trimmed == "true" || trimmed == "1"
    }

    static func splitUserInfo(_ body: String) -> (userInfo: String?, hostPort: String) {
        if let at = body.lastIndex(of: "@") {
            return (String(body[..<at]), String(body[body.index(after: at)...]))
        }
        return (nil, body)
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func makeName(fragment: String?, query: [String: String], fallback: String, extra: String? = nil) -> String {
        if let fragment = nonEmpty(fragment) { return fragment }
        if let remarks = nonEmpty(query["remarks"] ?? query["remark"]) { return remarks }
        if let extra = nonEmpty(extra) { return extra }
        return fallback
    }

    static func queryBool(_ query: [String: String], _ keys: [String]) -> Bool? {
        for key in keys {
            guard let raw = query[key] else { continue }
            let value = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if value.isEmpty { return true }
            if ["1", "true", "yes", "on"].contains(value) { return true }
            if ["0", "false", "no", "off", "none"].contains(value) { return false }
        }
        return nil
    }

    static func alpnValues(_ raw: String) -> [YAMLValue] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { YAMLValue.string($0) }
    }

    static func parseProxyURI(_ line: String) -> ParsedProxy? {
        guard let uri = parseURI(line) else { return nil }
        switch uri.scheme {
        case "ss":
            return parseShadowsocks(uri)
        case "ssr":
            return parseShadowsocksR(uri)
        case "vmess":
            return parseVMess(uri)
        case "vless":
            return parseVLESS(uri)
        case "trojan":
            return parseTrojan(uri)
        case "hysteria2", "hy2":
            return parseHysteria2(uri)
        case "hysteria", "hy":
            return parseHysteria(uri)
        case "anytls":
            return parseAnyTLS(uri)
        case "tuic":
            return parseTUIC(uri)
        case "socks", "socks5", "socks5h":
            return parseSOCKS(uri)
        case "http", "https":
            return parseHTTP(uri)
        case "wireguard", "wg":
            return parseWireGuard(uri)
        default:
            return nil
        }
    }

    static func applyTransport(
        _ map: inout [String: YAMLValue],
        network rawNetwork: String?,
        host: String?,
        path: String?,
        serviceName: String?
    ) {
        guard let rawNetwork = nonEmpty(rawNetwork) else { return }
        var network = rawNetwork.lowercased()
        if network == "websocket" { network = "ws" }
        if network.isEmpty { return }
        map["network"] = .string(network)
        switch network {
        case "ws":
            var opts: [String: YAMLValue] = [:]
            opts["path"] = .string(nonEmpty(path) ?? "/")
            if let host = nonEmpty(host) {
                opts["headers"] = .object(["Host": .string(host)])
            }
            map["ws-opts"] = .object(opts)
        case "grpc":
            let service = nonEmpty(serviceName) ?? nonEmpty(path)
            if let service = service {
                map["grpc-opts"] = .object(["grpc-service-name": .string(service)])
            }
        case "h2":
            var opts: [String: YAMLValue] = [:]
            if let host = nonEmpty(host) {
                let hosts = host.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .map { YAMLValue.string($0) }
                if !hosts.isEmpty { opts["host"] = .array(hosts) }
            }
            if let path = nonEmpty(path) { opts["path"] = .string(path) }
            if !opts.isEmpty { map["h2-opts"] = .object(opts) }
        default:
            break
        }
    }

    static func parseShadowsocks(_ uri: RawProxyURI) -> ParsedProxy? {
        var body = uri.body.trimmingCharacters(in: .whitespaces)
        while body.hasSuffix("/") { body.removeLast() }
        guard !body.isEmpty else { return nil }

        var userInfoRaw: String?
        var hostPortRaw: String
        if let at = body.lastIndex(of: "@") {
            userInfoRaw = String(body[..<at])
            hostPortRaw = String(body[body.index(after: at)...])
        } else {
            guard let decoded = decodeBase64String(body) else { return nil }
            guard let at = decoded.lastIndex(of: "@") else { return nil }
            userInfoRaw = String(decoded[..<at])
            hostPortRaw = String(decoded[decoded.index(after: at)...])
        }
        guard let hostPort = parseHostPort(hostPortRaw), let userInfoRaw else { return nil }

        let userInfo = percentDecode(userInfoRaw)
        var method: String
        var password: String
        if let colon = userInfo.firstIndex(of: ":") {
            method = String(userInfo[..<colon])
            password = String(userInfo[userInfo.index(after: colon)...])
        } else if let decoded = decodeBase64String(userInfo), let colon = decoded.firstIndex(of: ":") {
            method = String(decoded[..<colon])
            password = String(decoded[decoded.index(after: colon)...])
        } else {
            return nil
        }
        guard !method.isEmpty else { return nil }

        let name = makeName(fragment: uri.fragment, query: uri.query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("ss"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
            "cipher": .string(method),
            "password": .string(password),
        ]
        applyShadowsocksPlugin(&map, plugin: nonEmpty(uri.query["plugin"]))
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }

    static func applyShadowsocksPlugin(_ map: inout [String: YAMLValue], plugin: String?) {
        guard let plugin = nonEmpty(plugin) else { return }
        let parts = plugin.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let rawName = parts.first, !rawName.isEmpty else { return }
        var params: [String: String] = [:]
        for part in parts.dropFirst() where !part.isEmpty {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = kv.count > 1 ? kv[1].trimmingCharacters(in: .whitespaces) : ""
            params[key] = String(value)
        }
        switch rawName.lowercased() {
        case "obfs-local", "simple-obfs", "obfs":
            map["plugin"] = .string("obfs")
            var opts: [String: YAMLValue] = [:]
            if let mode = nonEmpty(params["obfs"] ?? params["mode"]) { opts["mode"] = .string(mode) }
            if let host = nonEmpty(params["obfs-host"] ?? params["host"]) { opts["host"] = .string(host) }
            if !opts.isEmpty { map["plugin-opts"] = .object(opts) }
        case "v2ray-plugin":
            map["plugin"] = .string("v2ray-plugin")
            var opts: [String: YAMLValue] = [:]
            opts["mode"] = .string(nonEmpty(params["mode"]) ?? "websocket")
            if params["tls"] != nil { opts["tls"] = .bool(true) }
            if let host = nonEmpty(params["host"]) { opts["host"] = .string(host) }
            if let path = nonEmpty(params["path"]) { opts["path"] = .string(path) }
            if params["mux"] != nil { opts["mux"] = .bool(true) }
            map["plugin-opts"] = .object(opts)
        case "shadow-tls":
            map["plugin"] = .string("shadow-tls")
            var opts: [String: YAMLValue] = [:]
            if let host = nonEmpty(params["host"]) { opts["host"] = .string(host) }
            if let password = nonEmpty(params["password"]) { opts["password"] = .string(password) }
            if let version = nonEmpty(params["version"]) {
                if let intValue = Int(version) { opts["version"] = .int(intValue) }
                else { opts["version"] = .string(version) }
            }
            if !opts.isEmpty { map["plugin-opts"] = .object(opts) }
        default:
            map["plugin"] = .string(rawName)
            if !params.isEmpty {
                var opts: [String: YAMLValue] = [:]
                for (key, value) in params {
                    if value.isEmpty { opts[key] = .bool(true) }
                    else { opts[key] = .string(value) }
                }
                map["plugin-opts"] = .object(opts)
            }
        }
    }

    static func parseShadowsocksR(_ uri: RawProxyURI) -> ParsedProxy? {
        guard let data = decodeBase64Data(uri.body),
              let decoded = String(data: data, encoding: .utf8) else { return nil }
        var main = decoded
        var queryString: String?
        if let range = decoded.range(of: "/?") {
            main = String(decoded[..<range.lowerBound])
            queryString = String(decoded[range.upperBound...])
        } else if let question = decoded.firstIndex(of: "?") {
            main = String(decoded[..<question])
            queryString = String(decoded[decoded.index(after: question)...])
        }
        let parts = main.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 6 else { return nil }
        let host = parts[0].trimmingCharacters(in: .whitespaces)
        guard let port = Int(parts[1]), (1...65535).contains(port), !host.isEmpty else { return nil }
        let proto = parts[2]
        let method = parts[3]
        let obfs = parts[4]
        let passwordRaw = parts[5]
        guard !method.isEmpty else { return nil }
        let password = decodeBase64String(passwordRaw) ?? passwordRaw

        var params: [String: String] = [:]
        if let queryString {
            for pair in queryString.split(separator: "&", omittingEmptySubsequences: true) {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0]).lowercased()
                let rawValue = kv.count > 1 ? String(kv[1]) : ""
                params[key] = decodeBase64String(rawValue) ?? rawValue
            }
        }
        let remarks = nonEmpty(params["remarks"])
        let name = makeName(fragment: uiFragmentOrRemarks(uri.fragment, remarks), query: [:], fallback: "\(host):\(port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("ssr"),
            "server": .string(host),
            "port": .int(port),
            "cipher": .string(method),
            "password": .string(password),
            "protocol": .string(proto),
            "obfs": .string(obfs),
        ]
        if let value = nonEmpty(params["protoparam"]) { map["protocol-param"] = .string(value) }
        if let value = nonEmpty(params["obfsparam"]) { map["obfs-param"] = .string(value) }
        return ParsedProxy(fields: map, name: name, server: host, port: port)
    }

    static func uiFragmentOrRemarks(_ fragment: String?, _ remarks: String?) -> String? {
        if let remarks = nonEmpty(remarks) { return remarks }
        return fragment
    }

    static func parseVMess(_ uri: RawProxyURI) -> ParsedProxy? {
        let body = uri.body.trimmingCharacters(in: .whitespaces)
        let stripped = body.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let jsonText = decodeBase64String(stripped) ?? decodeBase64String(percentDecode(stripped))
                ?? (stripped.hasPrefix("{") ? stripped : nil) else { return nil }
        guard let data = jsonText.data(using: .utf8),
              let parsed = try? YAMLValue.parseJSON(data),
              let obj = parsed.objectValue else { return nil }

        func text(_ key: String) -> String? {
            guard let value = obj[key] else { return nil }
            if let string = value.stringValue { return nonEmpty(string) }
            if let scalar = value.scalarString { return nonEmpty(scalar) }
            return nil
        }

        guard let server = text("add") else { return nil }
        let portValue = obj["port"]?.intValue ?? Int(text("port") ?? "") ?? 0
        guard (1...65535).contains(portValue) else { return nil }
        guard let uuid = text("id") else { return nil }
        let alterId = obj["aid"]?.intValue ?? Int(text("aid") ?? "") ?? 0
        let cipher = text("scy") ?? text("cipher") ?? "auto"

        var tlsEnabled = false
        if let bool = obj["tls"]?.boolValue {
            tlsEnabled = bool
        } else if let raw = text("tls")?.lowercased() {
            tlsEnabled = !(raw.isEmpty || raw == "none" || raw == "false" || raw == "0")
        }

        let ps = text("ps")
        let name = makeName(fragment: uri.fragment, query: uri.query, fallback: "\(server):\(portValue)", extra: ps)
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("vmess"),
            "server": .string(server),
            "port": .int(portValue),
            "uuid": .string(uuid),
            "alterId": .int(alterId),
            "cipher": .string(cipher),
        ]
        if tlsEnabled {
            map["tls"] = .bool(true)
            if let sni = text("sni") ?? text("servername") {
                map["sni"] = .string(sni)
            } else {
                map["sni"] = .string(server)
            }
            if let alpn = text("alpn") {
                let values = alpnValues(alpn)
                if !values.isEmpty { map["alpn"] = .array(values) }
            }
        }
        if let skip = obj["skip-cert-verify"]?.boolValue ?? obj["allowInsecure"]?.boolValue, skip {
            map["skip-cert-verify"] = .bool(true)
        }
        if let fp = text("fp") {
            map["client-fingerprint"] = .string(fp)
        }
        let network = text("net") ?? "tcp"
        applyTransport(
            &map,
            network: network,
            host: text("host"),
            path: text("path"),
            serviceName: text("path")
        )
        return ParsedProxy(fields: map, name: name, server: server, port: portValue)
    }

    static func parseVLESS(_ uri: RawProxyURI) -> ParsedProxy? {
        guard let at = uri.body.lastIndex(of: "@") else { return nil }
        let uuid = percentDecode(String(uri.body[..<at])).trimmingCharacters(in: .whitespaces)
        let hostPortRaw = String(uri.body[uri.body.index(after: at)...])
        guard !uuid.isEmpty, let hostPort = parseHostPort(hostPortRaw) else { return nil }
        let query = uri.query
        let name = makeName(fragment: uri.fragment, query: query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("vless"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
            "uuid": .string(uuid),
        ]
        if let flow = nonEmpty(query["flow"]) { map["flow"] = .string(flow) }
        let security = (query["security"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let tlsEnabled = security == "tls" || security == "reality" || queryBool(query, ["tls"]) == true
        if tlsEnabled { map["tls"] = .bool(true) }
        if let sni = nonEmpty(query["sni"] ?? query["peer"] ?? query["servername"]) {
            map["sni"] = .string(sni)
        } else if tlsEnabled {
            map["sni"] = .string(hostPort.host)
        }
        if security == "reality" {
            var opts: [String: YAMLValue] = [:]
            if let pbk = nonEmpty(query["pbk"]) { opts["public-key"] = .string(pbk) }
            if let sid = nonEmpty(query["sid"]) { opts["short-id"] = .string(sid) }
            if !opts.isEmpty { map["reality-opts"] = .object(opts) }
        }
        if let fp = nonEmpty(query["fp"]) { map["client-fingerprint"] = .string(fp) }
        if queryBool(query, ["allowinsecure", "allow_insecure", "insecure", "skip-cert-verify"]) == true {
            map["skip-cert-verify"] = .bool(true)
        }
        if let alpn = nonEmpty(query["alpn"]) {
            let values = alpnValues(alpn)
            if !values.isEmpty { map["alpn"] = .array(values) }
        }
        let network = nonEmpty(query["type"]) ?? "tcp"
        applyTransport(
            &map,
            network: network,
            host: nonEmpty(query["host"]),
            path: nonEmpty(query["path"]),
            serviceName: nonEmpty(query["servicename"] ?? query["service-name"])
        )
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }

    static func parseTrojan(_ uri: RawProxyURI) -> ParsedProxy? {
        guard let at = uri.body.lastIndex(of: "@") else { return nil }
        let password = percentDecode(String(uri.body[..<at]))
        let hostPortRaw = String(uri.body[uri.body.index(after: at)...])
        guard !password.isEmpty, let hostPort = parseHostPort(hostPortRaw) else { return nil }
        let query = uri.query
        let name = makeName(fragment: uri.fragment, query: query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("trojan"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
            "password": .string(password),
        ]
        map["sni"] = .string(nonEmpty(query["sni"] ?? query["peer"]) ?? hostPort.host)
        if queryBool(query, ["allowinsecure", "allow_insecure", "insecure", "skip-cert-verify"]) == true {
            map["skip-cert-verify"] = .bool(true)
        }
        if let alpn = nonEmpty(query["alpn"]) {
            let values = alpnValues(alpn)
            if !values.isEmpty { map["alpn"] = .array(values) }
        }
        if let fp = nonEmpty(query["fp"]) { map["client-fingerprint"] = .string(fp) }
        let network = nonEmpty(query["type"]) ?? "tcp"
        applyTransport(
            &map,
            network: network,
            host: nonEmpty(query["host"]),
            path: nonEmpty(query["path"]),
            serviceName: nonEmpty(query["servicename"] ?? query["service-name"])
        )
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }

    static func parseHysteria2(_ uri: RawProxyURI) -> ParsedProxy? {
        let query = uri.query
        var password = ""
        var hostPortRaw = uri.body
        if let at = uri.body.lastIndex(of: "@") {
            password = percentDecode(String(uri.body[..<at]))
            hostPortRaw = String(uri.body[uri.body.index(after: at)...])
        } else {
            password = nonEmpty(query["auth"] ?? query["password"]) ?? ""
        }
        guard let hostPort = parseHostPortList(hostPortRaw, defaultPort: 443), !password.isEmpty else { return nil }
        let name = makeName(fragment: uri.fragment, query: query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("hysteria2"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
            "password": .string(password),
        ]
        if let ports = nonEmpty(query["mport"]) ?? hostPort.ports {
            map["ports"] = .string(ports)
        }
        map["sni"] = .string(nonEmpty(query["sni"] ?? query["peer"]) ?? hostPort.host)
        if queryBool(query, ["insecure", "allowinsecure", "allow_insecure", "skip-cert-verify"]) == true {
            map["skip-cert-verify"] = .bool(true)
        }
        if let obfs = nonEmpty(query["obfs"]), obfs.lowercased() != "none" {
            map["obfs"] = .string(obfs)
            if let obfsPassword = nonEmpty(query["obfs-password"] ?? query["obfs_password"]) {
                map["obfs-password"] = .string(obfsPassword)
            }
        }
        if let alpn = nonEmpty(query["alpn"]) {
            let values = alpnValues(alpn)
            if !values.isEmpty { map["alpn"] = .array(values) }
        }
        if let fastOpen = boolOrPresence(query, "fastopen") ?? boolOrPresence(query, "fast-open") {
            map["tfo"] = .bool(fastOpen)
        }
        if let fingerprint = nonEmpty(query["pinsha256"] ?? query["fingerprint"]) {
            map["fingerprint"] = .string(fingerprint)
        }
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }

    static func parseHysteria(_ uri: RawProxyURI) -> ParsedProxy? {
        let query = uri.query
        var hostPortRaw = uri.body
        if let at = uri.body.lastIndex(of: "@") {
            hostPortRaw = String(uri.body[uri.body.index(after: at)...])
        }
        guard let hostPort = parseHostPortList(hostPortRaw, defaultPort: 443) else { return nil }
        let name = makeName(fragment: uri.fragment, query: query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("hysteria"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
        ]
        if let auth = nonEmpty(query["auth"]) { map["auth-str"] = .string(auth) }
        if let ports = nonEmpty(query["mport"]) ?? hostPort.ports { map["ports"] = .string(ports) }
        if let sni = nonEmpty(query["sni"] ?? query["peer"]) { map["sni"] = .string(sni) }
        if let alpn = nonEmpty(query["alpn"]) {
            let values = alpnValues(alpn)
            if !values.isEmpty { map["alpn"] = .array(values) }
        }
        if let insecure = boolOrPresence(query, "insecure") {
            map["skip-cert-verify"] = .bool(insecure)
        }
        if let obfs = nonEmpty(query["obfsparam"] ?? query["obfs-param"] ?? query["obfs"]) {
            map["obfs"] = .string(obfs)
        }
        if let up = nonEmpty(query["upmbps"] ?? query["up"]) { map["up"] = .string(up) }
        if let down = nonEmpty(query["downmbps"] ?? query["down"]) { map["down"] = .string(down) }
        if let fastOpen = boolOrPresence(query, "fast-open") ?? boolOrPresence(query, "fastopen") {
            map["fast-open"] = .bool(fastOpen)
        }
        if let value = nonEmpty(query["recv-window-conn"]), let intValue = Int(value) {
            map["recv-window-conn"] = .int(intValue)
        }
        if let value = nonEmpty(query["recv-window"]), let intValue = Int(value) {
            map["recv-window"] = .int(intValue)
        }
        if let ca = nonEmpty(query["ca"]) { map["ca"] = .string(ca) }
        if let caStr = nonEmpty(query["ca-str"]) { map["ca-str"] = .string(caStr) }
        if let disable = boolOrPresence(query, "disable-mtu-discovery") {
            map["disable-mtu-discovery"] = .bool(disable)
        }
        if let fingerprint = nonEmpty(query["fingerprint"]) { map["fingerprint"] = .string(fingerprint) }
        map["protocol"] = .string(nonEmpty(query["protocol"]) ?? "udp")
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }

    static func parseAnyTLS(_ uri: RawProxyURI) -> ParsedProxy? {
        let query = uri.query
        let (userInfoRaw, hostPortRaw) = splitUserInfo(uri.body)
        guard let hostPort = parseHostPortList(hostPortRaw, defaultPort: 443) else { return nil }
        let name = makeName(fragment: uri.fragment, query: query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("anytls"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
        ]
        if let userInfoRaw = nonEmpty(userInfoRaw) {
            let auth = percentDecode(userInfoRaw)
            if let colon = auth.firstIndex(of: ":") {
                let password = String(auth[auth.index(after: colon)...])
                if !password.isEmpty { map["password"] = .string(password) }
            } else if !auth.isEmpty {
                map["password"] = .string(auth)
            }
        }
        if let sni = nonEmpty(query["sni"]) { map["sni"] = .string(sni) }
        if let alpn = nonEmpty(query["alpn"]) {
            let values = alpnValues(alpn)
            if !values.isEmpty { map["alpn"] = .array(values) }
        }
        if let fingerprint = nonEmpty(query["fingerprint"] ?? query["hpkp"]) {
            map["fingerprint"] = .string(fingerprint)
        }
        if let clientFingerprint = nonEmpty(query["client-fingerprint"] ?? query["fp"]) {
            map["client-fingerprint"] = .string(clientFingerprint)
        }
        if let skip = boolOrPresence(query, "skip-cert-verify") ?? boolOrPresence(query, "insecure") {
            map["skip-cert-verify"] = .bool(skip)
        }
        map["udp"] = .bool(boolOrPresence(query, "udp") ?? true)
        if let value = nonEmpty(query["idle-session-check-interval"]), let intValue = Int(value) {
            map["idle-session-check-interval"] = .int(intValue)
        }
        if let value = nonEmpty(query["idle-session-timeout"]), let intValue = Int(value) {
            map["idle-session-timeout"] = .int(intValue)
        }
        if let value = nonEmpty(query["min-idle-session"]), let intValue = Int(value) {
            map["min-idle-session"] = .int(intValue)
        }
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }

    static func parseTUIC(_ uri: RawProxyURI) -> ParsedProxy? {
        guard let at = uri.body.lastIndex(of: "@") else { return nil }
        let credentials = percentDecode(String(uri.body[..<at]))
        let hostPortRaw = String(uri.body[uri.body.index(after: at)...])
        guard let hostPort = parseHostPort(hostPortRaw) else { return nil }
        let query = uri.query
        var uuid: String
        var password: String
        if let colon = credentials.firstIndex(of: ":") {
            uuid = String(credentials[..<colon])
            password = String(credentials[credentials.index(after: colon)...])
        } else {
            uuid = credentials
            password = nonEmpty(query["password"]) ?? ""
        }
        guard !uuid.isEmpty else { return nil }
        let name = makeName(fragment: uri.fragment, query: query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("tuic"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
            "uuid": .string(uuid),
        ]
        if !password.isEmpty { map["password"] = .string(password) }
        map["sni"] = .string(nonEmpty(query["sni"]) ?? hostPort.host)
        if let alpn = nonEmpty(query["alpn"]) {
            let values = alpnValues(alpn)
            if !values.isEmpty { map["alpn"] = .array(values) }
        }
        if let congestion = nonEmpty(query["congestion_control"] ?? query["congestion-control"] ?? query["congestion-controller"]) {
            map["congestion-controller"] = .string(congestion)
        }
        if let relay = nonEmpty(query["udp_relay_mode"] ?? query["udp-relay-mode"]) {
            map["udp-relay-mode"] = .string(relay)
        }
        if queryBool(query, ["allow_insecure", "allowinsecure", "insecure", "skip-cert-verify"]) == true {
            map["skip-cert-verify"] = .bool(true)
        }
        if queryBool(query, ["reduce_rtt", "reduce-rtt"]) == true {
            map["reduce-rtt"] = .bool(true)
        }
        if queryBool(query, ["disable_sni", "disable-sni"]) == true {
            map["disable-sni"] = .bool(true)
        }
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }

    static func parseSOCKS(_ uri: RawProxyURI) -> ParsedProxy? {
        let (userInfo, hostPortRaw) = splitUserInfo(uri.body)
        guard let hostPort = parseHostPort(hostPortRaw) else { return nil }
        let name = makeName(fragment: uri.fragment, query: uri.query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("socks5"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
        ]
        if let userInfo = nonEmpty(userInfo) {
            let decoded = percentDecode(userInfo)
            if let colon = decoded.firstIndex(of: ":") {
                let user = String(decoded[..<colon])
                let pass = String(decoded[decoded.index(after: colon)...])
                if !user.isEmpty { map["username"] = .string(user) }
                if !pass.isEmpty { map["password"] = .string(pass) }
            } else {
                map["username"] = .string(decoded)
            }
        }
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }

    static func parseHTTP(_ uri: RawProxyURI) -> ParsedProxy? {
        let (userInfo, hostPortRaw) = splitUserInfo(uri.body)
        guard let hostPort = parseHostPort(hostPortRaw) else { return nil }
        let name = makeName(fragment: uri.fragment, query: uri.query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("http"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
        ]
        if let userInfo = nonEmpty(userInfo) {
            let decoded = percentDecode(userInfo)
            if let colon = decoded.firstIndex(of: ":") {
                let user = String(decoded[..<colon])
                let pass = String(decoded[decoded.index(after: colon)...])
                if !user.isEmpty { map["username"] = .string(user) }
                if !pass.isEmpty { map["password"] = .string(pass) }
            } else {
                map["username"] = .string(decoded)
            }
        }
        if uri.scheme == "https" { map["tls"] = .bool(true) }
        if queryBool(uri.query, ["allowinsecure", "allow_insecure", "insecure", "skip-cert-verify"]) == true {
            map["skip-cert-verify"] = .bool(true)
        }
        if let sni = nonEmpty(uri.query["sni"]) { map["sni"] = .string(sni) }
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }

    static func parseWireGuard(_ uri: RawProxyURI) -> ParsedProxy? {
        let query = uri.query
        var privateKey = ""
        var hostPortRaw = uri.body
        if let at = uri.body.lastIndex(of: "@") {
            privateKey = percentDecode(String(uri.body[..<at]))
            hostPortRaw = String(uri.body[uri.body.index(after: at)...])
        }
        if privateKey.isEmpty {
            privateKey = nonEmpty(query["privatekey"] ?? query["private-key"]) ?? ""
        }
        guard let hostPort = parseHostPort(hostPortRaw), !privateKey.isEmpty else { return nil }
        let name = makeName(fragment: uri.fragment, query: query, fallback: "\(hostPort.host):\(hostPort.port)")
        var map: [String: YAMLValue] = [
            "name": .string(name),
            "type": .string("wireguard"),
            "server": .string(hostPort.host),
            "port": .int(hostPort.port),
            "private-key": .string(privateKey),
        ]
        if let publicKey = nonEmpty(query["publickey"] ?? query["public-key"] ?? query["pub"]) {
            map["public-key"] = .string(publicKey)
        }
        if let preshared = nonEmpty(query["presharedkey"] ?? query["preshared-key"] ?? query["pre-shared-key"] ?? query["psk"]) {
            map["pre-shared-key"] = .string(preshared)
        }
        if let address = nonEmpty(query["address"] ?? query["ip"] ?? query["local-address"]) {
            let first = address.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? address
            if !first.isEmpty { map["ip"] = .string(first) }
        }
        if let mtuText = nonEmpty(query["mtu"]), let mtu = Int(mtuText) {
            map["mtu"] = .int(mtu)
        }
        if let reserved = nonEmpty(query["reserved"]) {
            let values = reserved.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if !values.isEmpty { map["reserved"] = .array(values.map { .int($0) }) }
        }
        return ParsedProxy(fields: map, name: name, server: hostPort.host, port: hostPort.port)
    }
}
