import XCTest
@testable import ClaudeUsageTrendTracker

/// Counts requests and answers them like the usage and profile endpoints.
private final class CountingProtocol: URLProtocol {
    static var requests = 0
    static var whileInFlight: (@MainActor () -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.requests += 1
        if let action = Self.whileInFlight { DispatchQueue.main.sync { MainActor.assumeIsolated { action() } } }
        // Every threshold is crossed, so a real reading notifies.
        let body = request.url == UsageClient.endpoint
            ? #"{"limits":[{"kind":"weekly_all","percent":95,"resets_at":"2099-01-01T00:00:00Z"}]}"#
            : #"{"account":{"email":"real@example.com"},"organization":{"subscription_created_at":"2026-01-05T00:00:00Z"}}"#
        let r = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class RecordingNotifier: Notifying {
    var posts = 0
    func requestPermission() {}
    func post(id: String, title: String, body: String) { posts += 1 }
}

@MainActor
final class DemoTests: XCTestCase {
    private static let suite = "DemoTests"
    private final class Tokens { var stored: [String: AccountToken] = [:]; var uses = 0 }

    private let defaults = UserDefaults(suiteName: DemoTests.suite)!
    private let tokens = Tokens()
    private let notifier = RecordingNotifier()
    private var directory: URL!
    private var store: AccountStore!
    private var client: UsageClient!

    override func setUp() async throws {
        UserDefaults.standard.removePersistentDomain(forName: Self.suite)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("DemoTests-\(UUID().uuidString)")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CountingProtocol.self]
        let session = URLSession(configuration: config)
        let tokens = self.tokens
        // As in the App Store build, so nothing here reads Claude Code's Keychain item.
        store = AccountStore(defaults: defaults, session: session,
                             tokens: TokenStorage(load: { tokens.uses += 1; return tokens.stored[$0] },
                                                  save: { tokens.uses += 1; tokens.stored[$1] = $0; return true },
                                                  delete: { tokens.uses += 1; tokens.stored[$0] = nil }),
                             includesPrimary: false)
        client = UsageClient(session: session)
        CountingProtocol.requests = 0
        CountingProtocol.whileInFlight = nil
    }

    override func tearDown() async throws {
        CountingProtocol.whileInFlight = nil
        UserDefaults.standard.removePersistentDomain(forName: Self.suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeModel() -> UsageModel {
        UsageModel(client: client, notifier: notifier, history: HistoryStore(directory: directory),
                   accountStore: store, defaults: defaults)
    }

    private var saved: NSDictionary {
        (UserDefaults.standard.persistentDomain(forName: Self.suite) ?? [:]) as NSDictionary
    }

    private func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directory.path) }

    private func settle(_ model: UsageModel) async {
        for _ in 0..<50 { await Task.yield() }
        while model.isRefreshing { await Task.yield() }
    }

    // MARK: Sample data

    func testShowsAllThreeLimitsWithTrends() throws {
        let model = makeModel()
        model.enterDemo()
        XCTAssertEqual(model.buckets.map(\.id), ["session", "weekly_all", "weekly_scoped|Fable"])
        XCTAssertEqual(model.buckets.map(\.trend), [.rising, .steady, .rising])
        XCTAssertEqual(model.menuBarItems.map(\.id), model.buckets.map(\.id))
        for b in model.buckets {
            XCTAssertGreaterThan(b.samples.count, 20, b.id)
            XCTAssertEqual(b.samples, b.samples.sorted(), "usage only rises within a window: \(b.id)")
            XCTAssertEqual(try XCTUnwrap(b.samples.last), b.percent, accuracy: 0.001)
            XCTAssertGreaterThan(try XCTUnwrap(b.resetsAt), Date())
            XCTAssertNotNil(b.projection)
        }
        XCTAssertEqual(model.verdict, "You will not run out.")
        XCTAssertEqual(model.buckets[2].projection?.overPace, true)
        XCTAssertGreaterThan(try XCTUnwrap(model.nextBillingDate), Date())
        XCTAssertFalse(model.isOutdated)
    }

    func testResetTimesFollowNow() {
        let later = Date().addingTimeInterval(86_400)
        for (a, b) in zip(DemoData.snapshot(now: Date()).limits, DemoData.snapshot(now: later).limits) {
            XCTAssertEqual(b.resetsAt!.timeIntervalSince(a.resetsAt!), 86_400, accuracy: 1)
        }
    }

    // MARK: Isolation

    func testSignedOutDemoTouchesNothingAndLeavesNothing() async throws {
        let model = makeModel()
        XCTAssertTrue(model.isSignedOut)
        let before = saved

        model.enterDemo()
        XCTAssertTrue(model.isDemo)
        XCTAssertFalse(model.isSignedOut)
        await model.refresh()
        await model.refresh(userInitiated: true)
        model.toggleMenuBar("session")
        XCTAssertNotNil(model.buildPairing().errorText)
        XCTAssertEqual(model.buckets.count, 3)

        model.exitDemo()
        await settle(model)
        XCTAssertFalse(model.isDemo)
        XCTAssertTrue(model.isSignedOut)
        XCTAssertTrue(model.buckets.isEmpty)
        XCTAssertNil(model.lastGoodAt)
        XCTAssertNil(model.lastWeeklyPercent)
        XCTAssertNil(model.nextBillingDate)
        XCTAssertEqual(model.menuTitle, "–")
        XCTAssertTrue(model.isInMenuBar("session"), "the demo's selection is dropped")

        XCTAssertEqual(saved, before)
        XCTAssertEqual(try files(), [])
        XCTAssertEqual(CountingProtocol.requests, 0)
        XCTAssertEqual(notifier.posts, 0)
        XCTAssertEqual(tokens.uses, 0)
        XCTAssertFalse(makeModel().isDemo, "not kept across launches")
    }

    func testDemoLeavesARealAccountAlone() async throws {
        store.activeAccountID = store.add(label: "Work", accessToken: "t", refreshToken: nil, expiresAt: nil).id
        let model = makeModel()
        await model.refresh()
        let real = model.buckets
        XCTAssertEqual(real.map(\.percent), [95])
        let billing = model.nextBillingDate
        let before = saved, requests = CountingProtocol.requests, posts = notifier.posts, uses = tokens.uses
        XCTAssertGreaterThan(posts, 0)

        model.enterDemo()
        await model.refresh(userInitiated: true)
        XCTAssertEqual(saved, before)
        XCTAssertEqual(CountingProtocol.requests, requests)
        XCTAssertEqual(notifier.posts, posts)
        XCTAssertEqual(tokens.uses, uses)

        model.exitDemo()
        XCTAssertEqual(model.buckets.map(\.percent), [95])
        XCTAssertEqual(model.nextBillingDate, billing)
        XCTAssertEqual(model.account, "real@example.com")
        await settle(model)
    }

    func testRefreshAlreadyOutWhenTheDemoStartsIsDropped() async throws {
        store.activeAccountID = store.add(label: "Work", accessToken: "t", refreshToken: nil, expiresAt: nil).id
        let model = makeModel()
        let before = saved
        CountingProtocol.whileInFlight = { if !model.isDemo { model.enterDemo() } }
        await model.refresh()
        XCTAssertEqual(CountingProtocol.requests, 1, "nothing more is sent")
        XCTAssertEqual(model.buckets.count, 3)
        XCTAssertNil(model.account)
        XCTAssertEqual(saved, before)
        XCTAssertEqual(try files(), [])
        XCTAssertEqual(notifier.posts, 0)
    }

    func testSigningInEndsTheDemo() async {
        let model = makeModel()
        model.enterDemo()
        await model.finishOAuthSignIn(.init(accessToken: "t", refreshToken: nil, expiresAt: nil))
        XCTAssertFalse(model.isDemo)
        await settle(model)
        XCTAssertEqual(model.buckets.map(\.percent), [95])
        XCTAssertEqual(model.account, "real@example.com")
    }

    func testAddingAnAccountEndsTheDemo() async {
        let model = makeModel()
        model.enterDemo()
        let error = await model.validateAndAdd(label: "Work", accessToken: "t", refreshToken: nil)
        XCTAssertNil(error)
        XCTAssertFalse(model.isDemo)
        await settle(model)
        XCTAssertEqual(model.buckets.map(\.percent), [95])
    }
}
