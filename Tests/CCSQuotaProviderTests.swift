import XCTest
import SwiftUI
@testable import Codenotch

final class CCSQuotaProviderTests: XCTestCase {
    @MainActor
    func testRemoteAccountRetainsPoolWindowsAndReusesDashboardSession() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(#"{"username":"test","password":"test"}"#.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let account = CCSQuotaConfiguration.Account(email: "one@example.com", pool: "Animou", name: "One")
        let second = CCSQuotaConfiguration.Account(email: "two@example.com", pool: "Animou", name: "Two")
        let unavailable = CCSQuotaConfiguration.Account(email: "missing@example.com", pool: "Animou", name: "Missing")
        let config = CCSQuotaConfiguration(dashboardURL: URL(string: "https://ccs.test")!,
                                          credentialsFile: file.path, accounts: [account, second, unavailable])
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [CCSStub.self]
        CCSStub.paths = []
        CCSStub.refreshQueries = []
        CCSStub.poolBody = nil
        CCSStub.quotaExtra = ""
        let client = CCSQuotaClient(configuration: config, session: URLSession(configuration: network))
        let provider = CCSQuotaProvider(pool: "Animou", accounts: [second, account, unavailable], client: client, dashboardURL: config.dashboardURL)
        let snapshot = try await provider.fetchSnapshot()
        _ = try await provider.fetchSnapshot()
        XCTAssertEqual(snapshot.displayName, "Animou")
        XCTAssertEqual(snapshot.windows[1].detail, "2 / 3")
        XCTAssertEqual(snapshot.headlineText, "Animou")
        XCTAssertEqual(snapshot.windows.dropFirst(2).first?.group, "One")
        XCTAssertEqual(snapshot.windows.dropFirst(2).map(\.group), ["One", "One", "One", "Two", "Two", "Two", "Missing", "Missing", "Missing"])
        XCTAssertNil(snapshot.windows.last?.usedFraction)
        XCTAssertEqual(snapshot.windows.last?.detail, L10n.t("Unavailable"))
        XCTAssertEqual(snapshot.ccsUsage?.tokens, 120)
        XCTAssertEqual(snapshot.ccsUsage?.cost, 0.2)
        XCTAssertEqual(snapshot.usedFraction, 0.5)
        XCTAssertEqual(snapshot.windows.dropFirst(2).first?.usedFraction, 0.25)
        XCTAssertEqual(snapshot.windows[6].usedFraction, 0.7)
        XCTAssertNotNil(snapshot.windows.dropFirst(2).first?.resetsAt)
        XCTAssertNil(snapshot.weeklyID)
        XCTAssertEqual(snapshot.windows.dropFirst(2).first?.label, L10n.t("Current session"))
        XCTAssertEqual(snapshot.windows[6].label, L10n.t("All models"))
        XCTAssertEqual(snapshot.windows.dropFirst(2).first?.duration, 5 * 3600)
        XCTAssertEqual(snapshot.windows[6].duration, 7 * 86400)
        XCTAssertEqual(snapshot.status, .ok)
        XCTAssertEqual(CCSStub.paths.filter { $0 == "/api/auth/login" }.count, 1)
        XCTAssertEqual(CCSStub.paths.filter { $0.hasSuffix("one@example.com") }.count, 1)
        _ = try await provider.fetchSnapshot(freshness: .fromSource)
        XCTAssertEqual(CCSStub.paths.filter { $0.hasSuffix("one@example.com") }.count, 2)
        XCTAssertEqual(CCSStub.refreshQueries.filter { $0 == "refresh=true" }.count, 3)
        XCTAssertEqual(CCSStub.paths.filter { $0 == "/api/auth/login" }.count, 1)
        let renderer = ImageRenderer(content: TooltipCard(snapshot: snapshot, now: Date(), direction: .trailing)
            .environment(\.colorScheme, .dark)
            .environment(\.notchSurfaceStyle, .solid))
        let image = try XCTUnwrap(renderer.cgImage)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: "/tmp/codenotch-pool-preview.png"))
        // The same long pool must fit a small viewport without shrinking its rows.
        let limited = ImageRenderer(content: TooltipCard(snapshot: snapshot, maximumHeight: 400,
                                                        now: Date(), direction: .trailing)
            .environment(\.notchSurfaceStyle, .solid))
        let limitedImage = try XCTUnwrap(limited.cgImage)
        XCTAssertEqual(limitedImage.height, 400)
        let host = NSHostingView(rootView: TooltipCard(snapshot: snapshot, maximumHeight: 400,
                                                       now: Date(), direction: .trailing))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try XCTUnwrap(scrollView(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
        document.scroll(NSPoint(x: 0, y: 150))
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)


    }

    func testCloudCreditsShowBalanceAndSuppressExpiredOrLockedAmounts() {
        let credits = CCSCloudCredits(remainingDollars: 250, expiresAt: "2026-11-05T07:59:00.000Z", locked: false)
        let before = Date(timeIntervalSince1970: 1791740000)
        XCTAssertEqual(credits.windows(now: before)[0].detail, CCSCredits.Amount(value: 250, currency: "USD").text)
        XCTAssertEqual(credits.windows(now: .distantFuture)[0].detail, L10n.t("Expired"))
        XCTAssertEqual(CCSCloudCredits(remainingDollars: 250, expiresAt: nil, locked: true)
            .windows(now: before)[0].detail, L10n.t("Unavailable"))
    }

    func testCreditsKeepSpendingCapSeparateFromUnknownBalance() throws {
        let data = Data(#"{"success":true,"accountId":"one@example.com","lastUpdated":1791743749904,"windows":[],"credits":{"enabled":true,"used":{"value":80.19,"currency":"EUR"},"limit":{"value":80,"currency":"EUR"}}}"#.utf8)
        let windows = try CCSQuotaReading.parse(data, expectedAccount: "one@example.com").windows
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].usedFraction!, 80.19 / 80, accuracy: 0.0001)
        XCTAssertEqual(windows[1].detail, L10n.t("Not reported"))
        XCTAssertNil(windows[1].usedFraction)
    }

    func testScopedModelWindowsFromCCS811KeepModelNameAndDropUnknownScopes() throws {
        let data = Data(#"""
        {"success":true,"accountId":"one@example.com","lastUpdated":1760000000000,"windows":[
         {"rateLimitType":"five_hour","label":"Session limit","usedPercent":0,"resetAt":null,"scope":"account","cadence":"5h"},
         {"rateLimitType":"weekly_scoped:fable","label":"Fable weekly limit","usedPercent":12,"resetAt":"2026-11-10T00:00:00Z","scope":"model","cadence":"weekly","modelLabel":"Fable"},
         {"rateLimitType":"seven_day_cowork","label":"Cowork limit","usedPercent":3,"resetAt":"2026-11-10T00:00:00Z","scope":"unknown"}]}
        """#.utf8)
        let windows = try CCSQuotaReading.parse(data, expectedAccount: "one@example.com").windows
        XCTAssertEqual(windows.map(\.id), ["five_hour", "weekly_scoped:fable"])
        XCTAssertEqual(windows[0].duration, 5 * 3600)
        XCTAssertNil(windows[0].resetsAt)
        XCTAssertEqual(windows[1].label, "Fable")
        XCTAssertEqual(windows[1].duration, 7 * 86400)
    }

    func testUnavailableQuotaNeverBecomesAnEmptyAccount() throws {
        let data = Data(#"{"success":false,"accountId":"one@example.com","error":"unauthorized"}"#.utf8)
        XCTAssertThrowsError(try CCSQuotaReading.parse(data, expectedAccount: "one@example.com")) { error in
            guard case UsageProviderError.apiError = error else {
                return XCTFail("Expected a visible quota failure, got \(error)")
            }
        }
    }

    func testPoolStatesAndResetGrantsShowPerAccount() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(#"{"username":"test","password":"test"}"#.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let one = CCSQuotaConfiguration.Account(email: "one@example.com", pool: "Animou", name: "One")
        let two = CCSQuotaConfiguration.Account(email: "two@example.com", pool: "Animou", name: "Two")
        let config = CCSQuotaConfiguration(dashboardURL: URL(string: "https://ccs.test")!,
                                          credentialsFile: file.path, accounts: [one, two])
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [CCSStub.self]
        let until = (Date().timeIntervalSince1970 + 3600) * 1000
        CCSStub.poolBody = """
        {"drainOrder":["one@example.com","two@example.com"],"states":[
         {"accountId":"one@example.com","state":"available"},
         {"accountId":"two@example.com","state":"cooling","cooldownUntil":\(until),"cooldownSource":"proxy"}]}
        """
        CCSStub.quotaExtra = #","resetGrants":{"eligible":true,"grants":[{"id":"launch-2610-fable","label":"New model launch: one Fable reset","resetsTotal":1,"resetsLeft":1,"endsAt":"2099-03-09T07:59:00.000Z","clears":["five_hour"],"usableNow":true,"paused":false,"givesBackWeekly":true},{"id":"full-reset-2611","label":"One full limit reset","resetsTotal":1,"resetsLeft":0,"clears":["five_hour","seven_day"],"usableNow":false,"paused":false,"givesBackWeekly":false}]}"#
        defer { CCSStub.poolBody = nil; CCSStub.quotaExtra = "" }
        let client = CCSQuotaClient(configuration: config, session: URLSession(configuration: network))
        let provider = CCSQuotaProvider(pool: "Animou", accounts: [one, two], client: client,
                                        dashboardURL: config.dashboardURL)
        let snapshot = try await provider.fetchSnapshot()
        let available = try XCTUnwrap(snapshot.windows.first { $0.id == "pool-available" })
        XCTAssertEqual(available.detail, "1 / 2")
        let states = snapshot.windows.filter { $0.id.hasSuffix(":state") }
        XCTAssertEqual(states.map(\.group), ["One", "Two"])
        XCTAssertEqual(states[0].detail, L10n.t("Available"))
        XCTAssertTrue(states[1].detail?.hasPrefix(L10n.t("Cooling down") + " · ") == true)
        let resets = snapshot.windows.filter { $0.id.contains(":reset-") }
        // Spent grants are not listed.
        XCTAssertEqual(resets.map(\.label), [L10n.t("Fable reset"), L10n.t("Fable reset")])
        XCTAssertTrue(resets[0].detail?.hasPrefix(L10n.t("expires") + " ") == true)
    }

    func testPoolInfoWithoutStatesKeepsOrderOnly() throws {
        let info = try CCSPoolInfo.parse(Data(#"{"drainOrder":["a@example.com"]}"#.utf8))
        XCTAssertEqual(info.order, ["a@example.com"])
        XCTAssertTrue(info.states.isEmpty)
        let mixed = try CCSPoolInfo.parse(Data(#"{"drainOrder":[],"states":[{"accountId":"a","state":"paused","cooldownUntil":5},{"accountId":"b","state":"weird"},{"accountId":"c","state":"cooling"}]}"#.utf8))
        XCTAssertEqual(mixed.states["a"], CCSAccountState(kind: .paused, cooldownUntil: nil))
        XCTAssertNil(mixed.states["b"])
        XCTAssertEqual(mixed.states["c"]?.text(now: Date()), L10n.t("Cooling down"))
    }

    func testMalformedResetGrantsNeverHideTheQuota() throws {
        let data = Data(#"{"success":true,"accountId":"one@example.com","lastUpdated":1760000000000,"windows":[{"rateLimitType":"five_hour","label":"Session","usedPercent":10,"resetAt":null}],"resetGrants":{"eligible":"yes"}}"#.utf8)
        let reading = try CCSQuotaReading.parse(data, expectedAccount: "one@example.com")
        XCTAssertEqual(reading.windows.map(\.id), ["five_hour"])
        XCTAssertNil(reading.resetGrants)
    }

    func testResetGrantLabelsAndExpiry() throws {
        let json = #"{"eligible":true,"grants":[{"id":"full","label":"One full limit reset","resetsTotal":1,"resetsLeft":1,"endsAt":"2026-12-10T22:00:00.000Z","clears":["five_hour","seven_day"],"usableNow":false},{"id":"old","label":"Expired","resetsTotal":1,"resetsLeft":1,"endsAt":"2026-01-01T00:00:00.000Z","clears":[],"usableNow":true}]}"#
        let grants = try JSONDecoder().decode(CCSResetGrants.self, from: Data(json.utf8))
        let now = ISO8601DateFormatter().date(from: "2026-12-07T18:00:00Z")!
        let rows = grants.windows(now: now)
        XCTAssertEqual(rows.map(\.label), [L10n.t("Full limit reset")])
        XCTAssertTrue(rows[0].detail?.hasSuffix(" · " + L10n.t("Unavailable")) == true)
        let ineligible = try JSONDecoder().decode(CCSResetGrants.self, from: Data(#"{"eligible":false,"grants":[]}"#.utf8))
        XCTAssertTrue(ineligible.windows(now: now).isEmpty)
    }

    func testPoolInfoReadsPrefixesOnlyWhenEveryAccountReportsOne() throws {
        let full = try CCSPoolInfo.parse(Data(#"""
        {"drainOrder":[],"accounts":[{"id":"one@example.com","email":"one@example.com","nickname":"one","prefix":"animou"},
                                     {"id":"two@example.com","email":"two@example.com","prefix":null}]}
        """#.utf8))
        XCTAssertEqual(full.accounts, [
            .init(email: "one@example.com", nickname: "one", prefix: "animou"),
            .init(email: "two@example.com", nickname: nil, prefix: nil),
        ])
        let older = try CCSPoolInfo.parse(Data(#"{"drainOrder":[],"accounts":[{"id":"one@example.com"}]}"#.utf8))
        XCTAssertNil(older.accounts)
        XCTAssertNil(try CCSPoolInfo.parse(Data(#"{"drainOrder":[]}"#.utf8)).accounts)
    }

    func testMembersFollowTheReportedPrefixAndFlagAccountsWithoutOne() {
        let one = CCSQuotaConfiguration.Account(email: "one@example.com", pool: "Animou", name: "One")
        let moved = CCSQuotaConfiguration.Account(email: "moved@example.com", pool: "Dotsafe", name: "Moved")
        let bare = CCSQuotaConfiguration.Account(email: "bare@example.com", pool: "Animou", name: "Bare")
        let configured = [one, moved, bare]
        let client = CCSQuotaClient(configuration: CCSQuotaConfiguration(
            dashboardURL: URL(string: "https://ccs.test")!, credentialsFile: "/dev/null", accounts: configured))
        func provider(_ pool: String) -> CCSQuotaProvider {
            CCSQuotaProvider(pool: pool, accounts: configured.filter { $0.pool == pool }, client: client,
                             dashboardURL: URL(string: "https://ccs.test")!, configured: configured,
                             poolNames: ["Animou", "Dotsafe"])
        }
        let info = CCSPoolInfo(order: [], states: [:], accounts: [
            .init(email: "one@example.com", nickname: "one", prefix: "animou"),
            .init(email: "moved@example.com", nickname: "moved", prefix: "animou"),
            .init(email: "bare@example.com", nickname: "bare", prefix: nil),
            .init(email: "new@example.com", nickname: "fresh", prefix: "dotsafe"),
            .init(email: "stray@example.com", nickname: "stray", prefix: "other"),
        ])
        let animou = provider("Animou").members(info)
        XCTAssertEqual(animou.map(\.account.name), ["One", "Moved", "Bare", "stray"])
        XCTAssertEqual(animou.map(\.outsidePool), [false, false, true, true])
        XCTAssertEqual(provider("Dotsafe").members(info).map(\.account.name), ["fresh"])
        // Without prefixes (older CCS), the configured split stays.
        XCTAssertEqual(provider("Dotsafe").members(CCSPoolInfo(order: [], states: [:])).map(\.account.name), ["Moved"])
    }

    @MainActor
    func testAnAccountWithoutPrefixIsShownOutsideThePoolAndNotCounted() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(#"{"username":"test","password":"test"}"#.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let one = CCSQuotaConfiguration.Account(email: "one@example.com", pool: "Animou", name: "One")
        let two = CCSQuotaConfiguration.Account(email: "two@example.com", pool: "Animou", name: "Two")
        let config = CCSQuotaConfiguration(dashboardURL: URL(string: "https://ccs.test")!,
                                          credentialsFile: file.path, accounts: [one, two])
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [CCSStub.self]
        CCSStub.poolBody = #"""
        {"drainOrder":["one@example.com"],
         "accounts":[{"id":"one@example.com","email":"one@example.com","prefix":"animou"},
                     {"id":"two@example.com","email":"two@example.com","prefix":null}],
         "states":[{"accountId":"one@example.com","state":"available"},{"accountId":"two@example.com","state":"available"}]}
        """#
        defer { CCSStub.poolBody = nil }
        let client = CCSQuotaClient(configuration: config, session: URLSession(configuration: network))
        let provider = CCSQuotaProvider(pool: "Animou", accounts: [one, two], client: client,
                                        dashboardURL: config.dashboardURL, configured: [one, two], poolNames: ["Animou"])
        let snapshot = try await provider.fetchSnapshot()
        let outside = snapshot.windows.filter { $0.label == L10n.t("Pool") }
        XCTAssertEqual(outside.map(\.group), ["Two"])
        XCTAssertEqual(outside.first?.detail, L10n.t("Outside the pool"))
        XCTAssertEqual(snapshot.windows.first { $0.id == "pool-available" }?.detail, "1 / 1")
        XCTAssertEqual(snapshot.windows.first { $0.id == "pool-coverage" }?.detail, "1 / 1")
        XCTAssertEqual(snapshot.usedFraction, 0.25)
    }
}

private final class CCSStub: URLProtocol, @unchecked Sendable {
    static var paths: [String] = []
    static var refreshQueries: [String] = []
    /// Replaces the accounts/claude reply when set.
    static var poolBody: String?
    /// Extra JSON members appended to every successful quota reply.
    static var quotaExtra = ""
    private static let lock = NSLock()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.paths.append(request.url!.path)
        if let query = request.url?.query { Self.refreshQueries.append(query) }
        Self.lock.unlock()
        let body: String
        if request.url!.path == "/api/auth/login" {
            body = #"{"success":true}"#
        } else if request.url!.path == "/api/cliproxy/auth/accounts/claude" {
            body = Self.poolBody ?? #"{"drainOrder":["one@example.com","two@example.com"]}"#
        } else if request.url!.lastPathComponent == "account-history" {
            body = #"{"accounts":[{"accountId":"one@example.com","firstRecordedAt":"2026-10-11T00:00:00Z","lastRecordedAt":"2026-10-11T01:00:00Z","days":[{"day":"2026-10-11","tokens":120,"cost":0.2,"requests":2}]},{"accountId":"unrelated@example.com","firstRecordedAt":"2026-10-11T00:00:00Z","lastRecordedAt":"2026-10-11T01:00:00Z","days":[{"day":"2026-10-11","tokens":999,"cost":99,"requests":99}]}]}"#
        } else if request.url!.lastPathComponent == "missing@example.com" {
            body = #"{"success":false}"#
        } else {
            body = """
            {"success":true,"accountId":"\(request.url!.lastPathComponent)","lastUpdated":\(Date().timeIntervalSince1970 * 1000),
             "windows":[{"rateLimitType":"five_hour","label":"Session limit","usedPercent":\(request.url!.lastPathComponent == "two@example.com" ? 75 : 25),"resetAt":"2026-10-12T00:00:00.000Z"},
                        {"rateLimitType":"seven_day","label":"Weekly limit","usedPercent":70,"resetAt":"2026-10-16T00:00:00Z"}]\(Self.quotaExtra)}
            """
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
                                                            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
