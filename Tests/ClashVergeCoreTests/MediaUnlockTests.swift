import XCTest
@testable import ClashVergeCore

final class UnlockMockStore: @unchecked Sendable {
    private let lock = NSLock()
    private var storedHandler: ((URLRequest) -> Result<UnlockMockURLProtocol.Stub, Error>)?
    private var storedRequests: [URLRequest] = []

    func setHandler(_ handler: @escaping (URLRequest) -> Result<UnlockMockURLProtocol.Stub, Error>) {
        lock.lock()
        storedHandler = handler
        storedRequests = []
        lock.unlock()
    }

    func reset() {
        lock.lock()
        storedHandler = nil
        storedRequests = []
        lock.unlock()
    }

    var handler: ((URLRequest) -> Result<UnlockMockURLProtocol.Stub, Error>)? {
        lock.lock()
        defer { lock.unlock() }
        return storedHandler
    }

    func record(_ request: URLRequest) {
        lock.lock()
        storedRequests.append(request)
        lock.unlock()
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }
}

class UnlockMockURLProtocol: URLProtocol {
    struct Stub {
        let status: Int
        let body: Data
        let finalURL: URL?
        let contentType: String
        let dripChunk: Data?
        let dripInterval: TimeInterval
        let dripCount: Int

        init(status: Int, body: String = "", finalURL: URL? = nil) {
            self.status = status
            self.body = Data(body.utf8)
            self.finalURL = finalURL
            self.contentType = "text/html; charset=utf-8"
            self.dripChunk = nil
            self.dripInterval = 0
            self.dripCount = 0
        }

        init(status: Int, bodyData: Data, finalURL: URL? = nil) {
            self.status = status
            self.body = bodyData
            self.finalURL = finalURL
            self.contentType = "text/html; charset=utf-8"
            self.dripChunk = nil
            self.dripInterval = 0
            self.dripCount = 0
        }

        init(status: Int, dripChunk: Data, dripInterval: TimeInterval, dripCount: Int, finalURL: URL? = nil) {
            self.status = status
            self.body = Data()
            self.finalURL = finalURL
            self.contentType = "text/html; charset=utf-8"
            self.dripChunk = dripChunk
            self.dripInterval = dripInterval
            self.dripCount = dripCount
        }
    }

    private static let sharedStore = UnlockMockStore()

    class var store: UnlockMockStore { sharedStore }

    private let stateLock = NSLock()
    private var stopped = false
    private var dripChunk = Data()
    private var dripRemaining = 0
    private var dripInterval: TimeInterval = 0

    class func setHandler(_ handler: @escaping (URLRequest) -> Result<Stub, Error>) {
        Self.store.setHandler(handler)
    }

    class func reset() {
        Self.store.reset()
    }

    class var requests: [URLRequest] {
        Self.store.requests
    }

    class func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [self as AnyClass]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let activeStore = type(of: self).store
        activeStore.record(request)
        guard let handler = activeStore.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch handler(request) {
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .success(let stub):
            let response = HTTPURLResponse(
                url: stub.finalURL ?? request.url ?? URL(string: "https://example.com")!,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": stub.contentType]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let chunk = stub.dripChunk, stub.dripCount > 0 {
                stateLock.lock()
                dripChunk = chunk
                dripRemaining = stub.dripCount
                dripInterval = stub.dripInterval
                stateLock.unlock()
                scheduleNextDrip()
                return
            }
            if !isStopped {
                if !stub.body.isEmpty {
                    client?.urlProtocol(self, didLoad: stub.body)
                }
                if !isStopped {
                    client?.urlProtocolDidFinishLoading(self)
                }
            }
        }
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    private func scheduleNextDrip() {
        stateLock.lock()
        let isStopped = stopped
        let interval = dripInterval
        stateLock.unlock()
        if isStopped { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + interval) { [weak self] in
            self?.sendNextDrip()
        }
    }

    private func sendNextDrip() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        let remaining = dripRemaining
        if remaining <= 0 {
            stateLock.unlock()
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        dripRemaining -= 1
        let chunk = dripChunk
        stateLock.unlock()
        client?.urlProtocol(self, didLoad: chunk)
        scheduleNextDrip()
    }

    override func stopLoading() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
    }
}

final class UnlockOverrideURLProtocol: UnlockMockURLProtocol {
    private static let overrideStore = UnlockMockStore()
    override class var store: UnlockMockStore { overrideStore }
}

final class MediaUnlockTests: XCTestCase {
    override func setUp() {
        super.setUp()
        UnlockMockURLProtocol.reset()
        UnlockOverrideURLProtocol.reset()
    }

    override func tearDown() {
        UnlockMockURLProtocol.reset()
        UnlockOverrideURLProtocol.reset()
        super.tearDown()
    }

    // MARK: Providers

    func testBuiltInProvidersCoverageAndUniqueIDs() {
        let providers = MediaUnlockService.builtInProviders
        XCTAssertEqual(providers.count, 13)
        let ids = providers.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(
            Set(ids),
            [
                "netflix", "youtube", "disney_plus", "chatgpt", "claude", "gemini", "spotify",
                "tiktok", "bilibili", "bilibili_hk_mc_tw", "bahamut", "prime_video", "muse",
            ]
        )
        for provider in providers {
            XCTAssertFalse(provider.name.isEmpty, "Missing name for \(provider.id)")
            XCTAssertFalse(provider.systemImage.isEmpty, "Missing icon for \(provider.id)")
            XCTAssertEqual(provider.id, provider.id.lowercased())
        }
        let youtube = providers.first { $0.id == "youtube" }
        XCTAssertEqual(youtube?.name, "YouTube Premium")
        let hk = providers.first { $0.id == "bilibili_hk_mc_tw" }
        XCTAssertNotNil(hk)
        XCTAssertTrue(hk?.name.contains("HK") ?? false)
    }

    // MARK: Pure classifiers

    func testTraceAndQuotedFieldParsing() {
        XCTAssertEqual(MediaUnlockService.parseTraceLocation("fl=abc\nh=chat.openai.com\nip=1.2.3.4\nts=123\nvisit_scheme=https\nloc=US\ntls=TLSv1.3"), "US")
        XCTAssertEqual(MediaUnlockService.parseTraceLocation("loc=jp\n"), "JP")
        XCTAssertNil(MediaUnlockService.parseTraceLocation("no location here"))
        XCTAssertNil(MediaUnlockService.parseTraceLocation("loc=\n"))

        XCTAssertEqual(MediaUnlockService.extractQuotedField(#"{"region":"US","x":1}"#, key: "region"), "US")
        XCTAssertEqual(MediaUnlockService.extractQuotedField(#"{"region" : "GB-CA" }"#, key: "region"), "GB-CA")
        XCTAssertNil(MediaUnlockService.extractQuotedField(#"{"region":123}"#, key: "region"))
        XCTAssertNil(MediaUnlockService.extractQuotedField(#"{"other":"US"}"#, key: "region"))
    }

    func testRestrictedStatusClassification() {
        XCTAssertEqual(MediaUnlockService.classifyRestrictedStatus(403), .no)
        XCTAssertEqual(MediaUnlockService.classifyRestrictedStatus(451), .no)
        XCTAssertEqual(MediaUnlockService.classifyRestrictedStatus(404), .failed)
        XCTAssertEqual(MediaUnlockService.classifyRestrictedStatus(500), .failed)
        XCTAssertNil(MediaUnlockService.classifyRestrictedStatus(200))
        XCTAssertNil(MediaUnlockService.classifyRestrictedStatus(204))
    }

    func testYouTubeVerdicts() {
        let available = MediaUnlockService.youtubePremiumVerdict(
            status: 200,
            body: #"<html><title>YouTube Premium</title><script>"GL":"GB"</script></html>"#
        )
        XCTAssertEqual(available.status, .yes)
        XCTAssertTrue(available.detail.contains("GB"))

        let blocked = MediaUnlockService.youtubePremiumVerdict(
            status: 200,
            body: #"<html><title>YouTube Premium</title><p>YouTube Premium is not available in your country</p><script>"GL":"CN"</script></html>"#
        )
        XCTAssertEqual(blocked.status, .no)
        XCTAssertTrue(blocked.detail.contains("CN"))

        let regionOnly = MediaUnlockService.youtubePremiumVerdict(
            status: 200,
            body: #"<span id="country-code">DE</span><div>ad-free</div>"#
        )
        XCTAssertEqual(regionOnly.status, .yes)
        XCTAssertTrue(regionOnly.detail.contains("DE"))

        let inconclusive = MediaUnlockService.youtubePremiumVerdict(status: 200, body: "<html>nothing useful</html>")
        XCTAssertEqual(inconclusive.status, .failed)

        let serverError = MediaUnlockService.youtubePremiumVerdict(status: 500, body: "YouTube Premium")
        XCTAssertEqual(serverError.status, .failed)
    }

    func testNetflixHelpers() {
        XCTAssertEqual(MediaUnlockService.netflixTitleVerdict(status1: 404, status2: 404), .originalsOnly)
        XCTAssertEqual(MediaUnlockService.netflixTitleVerdict(status1: 403, status2: 200), .no)
        XCTAssertEqual(MediaUnlockService.netflixTitleVerdict(status1: 200, status2: 404), .yes)
        XCTAssertEqual(MediaUnlockService.netflixTitleVerdict(status1: 301, status2: 404), .yes)
        XCTAssertEqual(MediaUnlockService.netflixTitleVerdict(status1: 500, status2: 500), .failed)

        let fastJSON = #"{"targets":[{"location":{"country":"JP"}}]}"#
        XCTAssertEqual(MediaUnlockService.fastCountry(from: Data(fastJSON.utf8)), "JP")
        XCTAssertNil(MediaUnlockService.fastCountry(from: Data("{}".utf8)))
        XCTAssertNil(MediaUnlockService.fastCountry(from: Data("not json".utf8)))

        XCTAssertEqual(MediaUnlockService.netflixRegion(from: URL(string: "https://www.netflix.com/us/title/80018499")), "US")
        XCTAssertNil(MediaUnlockService.netflixRegion(from: URL(string: "https://www.netflix.com/title/80018499")))
        XCTAssertNil(MediaUnlockService.netflixRegion(from: nil))
    }

    func testGeminiSpotifyTikTokBahamutClassifiers() {
        XCTAssertEqual(MediaUnlockService.geminiRegion(from: #"prefix,2,1,200,"USA",suffix"#), "USA")
        XCTAssertNil(MediaUnlockService.geminiRegion(from: #"prefix,2,1,200,"usa",suffix"#))
        XCTAssertNil(MediaUnlockService.geminiRegion(from: "no marker"))

        XCTAssertEqual(MediaUnlockService.spotifyVerdict(status: 403, body: ""), .no)
        XCTAssertEqual(MediaUnlockService.spotifyVerdict(status: 500, body: ""), .failed)
        XCTAssertEqual(MediaUnlockService.spotifyVerdict(status: 200, body: "Not available in your country"), .no)
        XCTAssertEqual(MediaUnlockService.spotifyVerdict(status: 200, body: "{\"countryCode\":\"US\"}"), .yes)

        let tiktokOK = MediaUnlockService.tiktokVerdict(status: 200, body: #"loc=US"#)
        XCTAssertEqual(tiktokOK.status, .yes)

        let tiktokRegion = MediaUnlockService.tiktokVerdict(status: 200, body: #"{"region":"US-CA"}"#)
        XCTAssertEqual(tiktokRegion.status, .yes)
        XCTAssertEqual(tiktokRegion.region, "US")

        let tiktokBlocked = MediaUnlockService.tiktokVerdict(status: 200, body: "Access Denied")
        XCTAssertEqual(tiktokBlocked.status, .no)

        let tiktok403 = MediaUnlockService.tiktokVerdict(status: 403, body: "")
        XCTAssertEqual(tiktok403.status, .no)

        XCTAssertEqual(MediaUnlockService.regionLabel("US"), "🇺🇸 US")
        XCTAssertEqual(MediaUnlockService.regionLabel("jp"), "🇯🇵 JP")
        XCTAssertEqual(MediaUnlockService.regionLabel("USA"), "🇺🇸 USA")
        XCTAssertEqual(MediaUnlockService.regionLabel(""), "")
    }

    func testRegionLabelValidatesISOAndAlpha3() {
        XCTAssertEqual(MediaUnlockService.regionLabel("GB"), "🇬🇧 GB")
        XCTAssertEqual(MediaUnlockService.regionLabel("JPN"), "🇯🇵 JPN")
        XCTAssertEqual(MediaUnlockService.regionLabel("DEU"), "🇩🇪 DEU")
        XCTAssertEqual(MediaUnlockService.regionLabel("ZZ"), "ZZ")
        XCTAssertEqual(MediaUnlockService.regionLabel("XYZ"), "XYZ")
        XCTAssertEqual(MediaUnlockService.regionLabel("  us  "), "🇺🇸 US")
    }

    func testJSONRecursiveLookup() {
        let json: [String: Any] = [
            "outer": [
                "nested": [
                    ["unrelated": 1, "countryCode": "NL"],
                    ["inSupportedLocation": true],
                ],
            ],
        ]
        XCTAssertEqual(MediaUnlockService.findJSONString(json, key: "countryCode"), "NL")
        XCTAssertEqual(MediaUnlockService.findJSONBool(json, key: "inSupportedLocation"), true)
        XCTAssertNil(MediaUnlockService.findJSONString(json, key: "missing"))
        XCTAssertNil(MediaUnlockService.findJSONBool(json, key: "missing"))
    }

    // MARK: testCustom with URLProtocol mock

    func testCustomURLCheck() async {
        UnlockMockURLProtocol.setHandler { request in
            if request.url?.path == "/ok" {
                return .success(.init(status: 204))
            }
            if request.url?.path == "/redirect" {
                return .success(.init(status: 302))
            }
            if request.url?.path == "/missing" {
                return .success(.init(status: 404))
            }
            return .failure(URLError(.notConnectedToInternet))
        }
        let session = UnlockMockURLProtocol.makeSession()
        let service = MediaUnlockService(session: session)

        let ok = await service.testCustom(urlString: "https://example.com/ok")
        XCTAssertEqual(ok.providerID, "custom")
        XCTAssertEqual(ok.status, .yes)
        XCTAssertTrue(ok.detail.contains("204"))

        let redirect = await service.testCustom(urlString: "https://example.com/redirect")
        XCTAssertEqual(redirect.status, .yes)
        XCTAssertTrue(redirect.detail.contains("302"))

        let missing = await service.testCustom(urlString: "https://example.com/missing")
        XCTAssertEqual(missing.status, .failed)
        XCTAssertTrue(missing.detail.contains("404"))

        let offline = await service.testCustom(urlString: "https://example.com/offline")
        XCTAssertEqual(offline.status, .failedNetwork)

        let invalid = await service.testCustom(urlString: "not a url")
        XCTAssertEqual(invalid.status, .failed)
        XCTAssertEqual(invalid.providerID, "custom")

        let unknownScheme = await service.testCustom(urlString: "ftp://example.com/file")
        XCTAssertEqual(unknownScheme.status, .failed)
    }

    func testCustomURLCheckDoesNotBufferLargeBody() async {
        UnlockMockURLProtocol.setHandler { _ in
            .success(.init(status: 200, bodyData: Data(repeating: 0x61, count: 3 * 1024 * 1024)))
        }
        let service = MediaUnlockService(session: UnlockMockURLProtocol.makeSession())
        let started = Date()
        let result = await service.testCustom(urlString: "https://example.com/large")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
        XCTAssertEqual(result.status, .yes)
        XCTAssertEqual(result.detail, "HTTP 200")
    }

    // MARK: Provider checks with URLProtocol mock

    func testProviderChecksUseSessionOverride() async {
        UnlockMockURLProtocol.setHandler { _ in
            .success(.init(status: 403, body: "blocked"))
        }
        UnlockOverrideURLProtocol.setHandler { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("chat.openai.com/cdn-cgi/trace") {
                return .success(.init(status: 200, body: "loc=US\n"))
            }
            if url.contains("api.openai.com/compliance/cookie_requirements") {
                return .success(.init(status: 200, body: "{\"error\":\"unsupported_country\"}"))
            }
            if url.contains("youtube.com/premium") {
                return .success(.init(status: 200, body: "<title>YouTube Premium</title> \"GL\":\"GB\""))
            }
            if url.contains("claude.ai/cdn-cgi/trace") {
                return .success(.init(status: 200, body: "loc=CN\n"))
            }
            if url.contains("gemini.google.com") {
                return .success(.init(status: 200, body: ",2,1,200,\"RUS\",rest"))
            }
            if url.contains("api.bilibili.com") {
                return .success(.init(status: 200, body: #"{"code":0}"#))
            }
            if url.contains("primevideo.com") {
                return .success(.init(status: 200, body: #"{"currentTerritory":"JP"}"#))
            }
            if url.contains("muse.ai") {
                return .success(.init(status: 200, body: "ok", finalURL: URL(string: "https://auth.muse.ai/login")))
            }
            if url.contains("spotify.com") {
                return .success(.init(status: 200, body: #"{"countryCode":"SE"}"#))
            }
            return .success(.init(status: 403, body: "blocked"))
        }

        let overrideSession = UnlockOverrideURLProtocol.makeSession()
        let defaultSession = UnlockMockURLProtocol.makeSession()
        let service = MediaUnlockService(session: defaultSession)

        let chatgpt = await service.test(providerID: "chatgpt", sessionOverride: overrideSession)
        XCTAssertEqual(chatgpt.providerID, "chatgpt")
        XCTAssertEqual(chatgpt.status, .no)
        XCTAssertTrue(chatgpt.detail.contains("US"))

        let youtube = await service.test(providerID: "youtube", sessionOverride: overrideSession)
        XCTAssertEqual(youtube.status, .yes)
        XCTAssertTrue(youtube.detail.contains("GB"))

        let claude = await service.test(providerID: "claude", sessionOverride: overrideSession)
        XCTAssertEqual(claude.status, .no)
        XCTAssertTrue(claude.detail.contains("CN"))

        let gemini = await service.test(providerID: "gemini", sessionOverride: overrideSession)
        XCTAssertEqual(gemini.status, .no)
        XCTAssertTrue(gemini.detail.contains("RUS"))

        let bilibili = await service.test(providerID: "bilibili", sessionOverride: overrideSession)
        XCTAssertEqual(bilibili.status, .yes)

        let prime = await service.test(providerID: "prime_video", sessionOverride: overrideSession)
        XCTAssertEqual(prime.status, .yes)
        XCTAssertTrue(prime.detail.contains("JP"))

        let muse = await service.test(providerID: "muse", sessionOverride: overrideSession)
        XCTAssertEqual(muse.status, .risky)

        let spotify = await service.test(providerID: "spotify", sessionOverride: overrideSession)
        XCTAssertEqual(spotify.status, .yes)
        XCTAssertTrue(spotify.detail.contains("SE"))

        let netflix = await service.test(providerID: "netflix", sessionOverride: overrideSession)
        XCTAssertEqual(netflix.status, .no)

        let unknown = await service.test(providerID: "nope", sessionOverride: overrideSession)
        XCTAssertEqual(unknown.status, .failed)
        XCTAssertTrue(unknown.detail.contains("Unknown provider"))

        // The default session was not used while an override was supplied.
        XCTAssertTrue(UnlockMockURLProtocol.requests.isEmpty)
        XCTAssertFalse(UnlockOverrideURLProtocol.requests.isEmpty)

        // Without an override the service must use its own session, flipping the result.
        let defaultYoutube = await service.test(providerID: "youtube")
        XCTAssertEqual(defaultYoutube.status, .failed)
        XCTAssertFalse(defaultYoutube.detail.contains("GB"))
        XCTAssertFalse(UnlockMockURLProtocol.requests.isEmpty)

        let overrideCountBefore = UnlockOverrideURLProtocol.requests.count
        let overriddenYoutube = await service.test(providerID: "youtube", sessionOverride: overrideSession)
        XCTAssertEqual(overriddenYoutube.status, .yes)
        XCTAssertTrue(overriddenYoutube.detail.contains("GB"))
        XCTAssertGreaterThan(UnlockOverrideURLProtocol.requests.count, overrideCountBefore)
    }

    func testBilibiliMainlandAndHkMcTwEntries() async {
        UnlockMockURLProtocol.setHandler { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("api.bilibili.com") else {
                return .success(.init(status: 403, body: "blocked"))
            }
            if url.contains("ep_id=183799") {
                return .success(.init(status: 200, body: #"{"code":-10403}"#))
            }
            if url.contains("ep_id=307247") {
                return .success(.init(status: 200, body: #"{"code":0}"#))
            }
            return .success(.init(status: 200, body: #"{"code":-1}"#))
        }
        let service = MediaUnlockService(session: UnlockMockURLProtocol.makeSession())

        let mainland = await service.test(providerID: "bilibili")
        XCTAssertEqual(mainland.status, .yes)
        XCTAssertTrue(mainland.detail.contains("mainland"))

        let hkRestricted = await service.test(providerID: "bilibili_hk_mc_tw")
        XCTAssertEqual(hkRestricted.providerID, "bilibili_hk_mc_tw")
        XCTAssertEqual(hkRestricted.status, .no)
        XCTAssertTrue(hkRestricted.detail.contains("-10403"))

        let requests = UnlockMockURLProtocol.requests
        XCTAssertTrue(requests.contains { ($0.url?.absoluteString ?? "").contains("avid=18281381") && ($0.url?.absoluteString ?? "").contains("ep_id=183799") })
        XCTAssertTrue(requests.contains { ($0.url?.absoluteString ?? "").contains("ep_id=307247") })
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Referer") == "https://www.bilibili.com/" })

        // Flip the HK/MC/TW response to verify the verdict is driven by the mock.
        UnlockMockURLProtocol.setHandler { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("ep_id=183799") {
                return .success(.init(status: 200, body: #"{"code":0}"#))
            }
            return .success(.init(status: 200, body: #"{"code":-10403}"#))
        }
        let hkAvailable = await service.test(providerID: "bilibili_hk_mc_tw")
        XCTAssertEqual(hkAvailable.status, .yes)
        XCTAssertTrue(hkAvailable.detail.contains("Hong Kong"))
    }

    func testUserAgentsAreRealBrowsersAndBahamutUsesShippingUA() async throws {
        XCTAssertTrue(MediaUnlockService.browserUserAgent.contains("Chrome/"))
        XCTAssertTrue(MediaUnlockService.browserUserAgent.contains("AppleWebKit"))
        XCTAssertFalse(MediaUnlockService.browserUserAgent.contains("AppleBrowser"))
        XCTAssertTrue(MediaUnlockService.bahamutUserAgent.contains("Windows NT"))

        UnlockMockURLProtocol.setHandler { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("ani.gamer.com.tw/ajax/getdeviceid.php") {
                return .success(.init(status: 200, body: #"{"deviceid":"dev1"}"#))
            }
            if url.contains("ani.gamer.com.tw/ajax/token.php") {
                return .success(.init(status: 200, body: #"{"animeSn":1}"#))
            }
            if url.contains("ani.gamer.com.tw") {
                return .success(.init(status: 200, body: "data-geo=\"TW\""))
            }
            if url.contains("claude.ai/cdn-cgi/trace") {
                return .success(.init(status: 200, body: "loc=US\n"))
            }
            return .success(.init(status: 403, body: "blocked"))
        }
        let service = MediaUnlockService(session: UnlockMockURLProtocol.makeSession())
        let bahamut = await service.test(providerID: "bahamut")
        XCTAssertEqual(bahamut.status, .yes)
        XCTAssertTrue(bahamut.detail.contains("TW"))

        let claude = await service.test(providerID: "claude")
        XCTAssertEqual(claude.status, .yes)

        let requests = UnlockMockURLProtocol.requests
        let gamerRequests = requests.filter { $0.url?.host == "ani.gamer.com.tw" }
        XCTAssertGreaterThanOrEqual(gamerRequests.count, 3)
        for request in gamerRequests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), MediaUnlockService.bahamutUserAgent)
        }
        let claudeRequest = try XCTUnwrap(requests.first { $0.url?.host == "claude.ai" })
        XCTAssertEqual(claudeRequest.value(forHTTPHeaderField: "User-Agent"), MediaUnlockService.browserUserAgent)
    }

    func testTikTokTraceNetworkFailureFallsBackToHomepage() async {
        UnlockMockURLProtocol.setHandler { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/cdn-cgi/trace") {
                return .failure(URLError(.cannotConnectToHost))
            }
            if url == "https://www.tiktok.com/" {
                return .success(.init(status: 200, body: #"{"region":"US-CA"}"#))
            }
            return .success(.init(status: 403, body: "blocked"))
        }
        let service = MediaUnlockService(session: UnlockMockURLProtocol.makeSession())
        let fallback = await service.test(providerID: "tiktok")
        XCTAssertEqual(fallback.status, .yes)
        XCTAssertTrue(fallback.detail.contains("US"))
        let urls = UnlockMockURLProtocol.requests.compactMap { $0.url?.absoluteString }
        XCTAssertTrue(urls.contains(where: { $0.contains("/cdn-cgi/trace") }))
        XCTAssertTrue(urls.contains("https://www.tiktok.com/"))

        UnlockMockURLProtocol.setHandler { _ in
            .failure(URLError(.notConnectedToInternet))
        }
        let unreachable = await service.test(providerID: "tiktok")
        XCTAssertEqual(unreachable.status, .failedNetwork)

        UnlockMockURLProtocol.setHandler { request in
            if (request.url?.absoluteString ?? "").contains("/cdn-cgi/trace") {
                return .success(.init(status: 200, body: "loc=JP\n"))
            }
            return .failure(URLError(.badServerResponse))
        }
        let traceOnly = await service.test(providerID: "tiktok")
        XCTAssertEqual(traceOnly.status, .yes)
        XCTAssertTrue(traceOnly.detail.contains("JP"))
    }

    func testSlowTrickleTimesOutAtProviderDeadline() async {
        UnlockMockURLProtocol.setHandler { _ in
            .success(.init(status: 200, dripChunk: Data("a".utf8), dripInterval: 0.05, dripCount: 200))
        }
        let service = MediaUnlockService(session: UnlockMockURLProtocol.makeSession(), providerTimeout: 0.35)
        let started = Date()
        let result = await service.test(providerID: "claude")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 2.0)
        XCTAssertTrue(result.status == .failedNetwork || result.status == .failed, "\(result.status) \(result.detail)")
        let detail = result.detail.lowercased()
        XCTAssertTrue(detail.contains("timed out") || detail.contains("cancel"), result.detail)
    }

    func testLargeResponseBodyIsRejected() async {
        UnlockMockURLProtocol.setHandler { _ in
            .success(.init(status: 200, bodyData: Data(repeating: 0x61, count: 100_000)))
        }
        let service = MediaUnlockService(session: UnlockMockURLProtocol.makeSession(), providerTimeout: 2)
        let started = Date()
        let result = await service.test(providerID: "claude")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 2.0)
        XCTAssertTrue(result.status == .failedNetwork || result.status == .failed, "\(result.status) \(result.detail)")
        let detail = result.detail.lowercased()
        XCTAssertTrue(detail.contains("exceed") || detail.contains("limit"), result.detail)
    }

    func testDisneySequentialRequestsShareProviderDeadline() async {
        UnlockMockURLProtocol.setHandler { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/devices") {
                return .success(.init(status: 200, body: #"{"assertion":"assertion-token"}"#))
            }
            if url.hasSuffix("/token") {
                return .success(.init(status: 200, dripChunk: Data("a".utf8), dripInterval: 0.05, dripCount: 200))
            }
            if url.contains("disneyplus.com") {
                return .success(.init(status: 200, body: "region"))
            }
            return .success(.init(status: 500, body: ""))
        }
        let service = MediaUnlockService(session: UnlockMockURLProtocol.makeSession(), providerTimeout: 0.4)
        let started = Date()
        let result = await service.test(providerID: "disney_plus")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 2.0)
        XCTAssertTrue(result.status == .failedNetwork || result.status == .failed, "\(result.status) \(result.detail)")
        let detail = result.detail.lowercased()
        XCTAssertTrue(detail.contains("timed out") || detail.contains("cancel"), result.detail)
    }

    func testNetflixOriginalsOnlyPathWithMock() async {
        UnlockMockURLProtocol.setHandler { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("api.fast.com") {
                return .success(.init(status: 500))
            }
            if url.contains("/title/") {
                return .success(.init(status: 404))
            }
            return .success(.init(status: 200))
        }
        let session = UnlockMockURLProtocol.makeSession()
        let service = MediaUnlockService(session: session)
        let result = await service.test(providerID: "netflix")
        XCTAssertEqual(result.status, .originalsOnly)
    }

    func testTestAllReturnsEveryProviderInOrder() async {
        UnlockMockURLProtocol.setHandler { _ in
            .success(.init(status: 403, body: ""))
        }
        let session = UnlockMockURLProtocol.makeSession()
        let service = MediaUnlockService(session: session)

        let results = await service.testAll()
        XCTAssertEqual(results.count, MediaUnlockService.builtInProviders.count)
        XCTAssertEqual(results.map(\.providerID), MediaUnlockService.builtInProviders.map(\.id))
        XCTAssertTrue(results.allSatisfy { $0.status != .pending })
        XCTAssertFalse(results.contains { $0.testedAt.timeIntervalSince1970 < 0 })

        let netflix = results.first { $0.providerID == "netflix" }
        XCTAssertEqual(netflix?.status, .no)
        let disney = results.first { $0.providerID == "disney_plus" }
        XCTAssertEqual(disney?.status, .noDisney)
    }

    func testProviderNetworkFailureIsReportedNotThrown() async {
        UnlockMockURLProtocol.setHandler { _ in
            .failure(URLError(.cannotFindHost))
        }
        let session = UnlockMockURLProtocol.makeSession()
        let service = MediaUnlockService(session: session)
        let result = await service.test(providerID: "claude")
        XCTAssertEqual(result.status, .failedNetwork)
        XCTAssertEqual(result.providerID, "claude")
    }
}
