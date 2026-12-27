import XCTest
@testable import ClaudeUsageTrendTracker

@MainActor
private final class FakeWebSession: WebSignInSession {
    let url: URL
    let end: @MainActor (WebSignInEnd) -> Void
    var starts = true
    var isOpen = false

    init(url: URL, end: @escaping @MainActor (WebSignInEnd) -> Void) {
        self.url = url
        self.end = end
    }

    func start() -> Bool { isOpen = starts; return starts }
    func cancel() { isOpen = false }

    func query(_ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }
}

/// Answers the token exchange, once `whileInFlight` has run.
private final class TokenProtocol: URLProtocol {
    static var status = 200
    static var bodies: [[String: String]] = []
    static var whileInFlight: (@MainActor () -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        if let stream = request.httpBodyStream {
            stream.open()
            if let body = try? JSONSerialization.jsonObject(with: stream) as? [String: String] { Self.bodies.append(body) }
            stream.close()
        }
        if let action = Self.whileInFlight { DispatchQueue.main.sync { MainActor.assumeIsolated { action() } } }
        let r = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"access_token":"a","refresh_token":"r","expires_in":60}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class OAuthControllerTests: XCTestCase {
    private var windows: [FakeWebSession] = []
    private var starts = true
    private lazy var oauth: OAuthController = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TokenProtocol.self]
        return OAuthController(session: URLSession(configuration: config)) { url, end in
            let window = FakeWebSession(url: url, end: end)
            window.starts = self.starts
            self.windows.append(window)
            return window
        }
    }()

    override func setUp() async throws {
        TokenProtocol.status = 200
        TokenProtocol.bodies = []
        TokenProtocol.whileInFlight = nil
    }

    func testSubmittingTwiceAtOnceSendsTheCodeOnce() async {
        oauth.beginSignIn()
        let oauth = self.oauth
        let first = Task { await oauth.completeManualEntry(pasted: "code") }
        let second = Task { await oauth.completeManualEntry(pasted: "code") }
        let results = [await first.value, await second.value]
        XCTAssertEqual(TokenProtocol.bodies.count, 1)
        XCTAssertEqual(results.compactMap { $0 }.count, 1)
    }

    func testPastingNoCodeKeepsTheSignInPending() async {
        oauth.beginSignIn()
        for pasted in [" # ", "##", "#state"] {
            let result = await oauth.completeManualEntry(pasted: pasted)
            XCTAssertNil(result)
        }
        XCTAssertNotNil(oauth.errorMessage)
        XCTAssertTrue(oauth.isAwaitingCode)
        XCTAssertTrue(TokenProtocol.bodies.isEmpty)
    }

    func testBeginOpensTheWindowWithTheUnchangedRequest() throws {
        oauth.beginSignIn()
        XCTAssertTrue(oauth.isAwaitingCode)
        XCTAssertNil(oauth.errorMessage)
        let window = try XCTUnwrap(windows.first)
        XCTAssertTrue(window.isOpen)
        XCTAssertEqual(window.query("redirect_uri"), OAuthController.redirectURI)
        XCTAssertEqual(window.query("code_challenge_method"), "S256")
        XCTAssertNotNil(window.query("state"))
    }

    func testStartFailureShowsAnErrorAndNoPasteField() async {
        starts = false
        oauth.beginSignIn()
        XCTAssertFalse(oauth.isAwaitingCode)
        XCTAssertNotNil(oauth.errorMessage)
        // Its own late completion changes nothing.
        let error = oauth.errorMessage
        windows[0].end(.closed)
        XCTAssertEqual(oauth.errorMessage, error)

        starts = true
        oauth.beginSignIn()
        XCTAssertTrue(oauth.isAwaitingCode)
        XCTAssertNil(oauth.errorMessage)
    }

    func testWindowThatCouldNotBeShownIsAFailure() {
        oauth.beginSignIn()
        windows[0].end(.notShown)
        XCTAssertFalse(oauth.isAwaitingCode)
        XCTAssertNotNil(oauth.errorMessage)
    }

    func testClosingTheWindowKeepsThePendingSignIn() async throws {
        oauth.beginSignIn()
        oauth.pastedCode = "half-typed"
        windows[0].end(.closed)
        XCTAssertTrue(oauth.isAwaitingCode)
        XCTAssertNil(oauth.errorMessage)
        XCTAssertEqual(oauth.pastedCode, "half-typed")

        let state = try XCTUnwrap(windows[0].query("state"))
        let result = await oauth.completeManualEntry(pasted: "code#\(state)")
        XCTAssertEqual(result?.accessToken, "a")
        let body = try XCTUnwrap(TokenProtocol.bodies.first)
        XCTAssertEqual(OAuthController.codeChallenge(for: try XCTUnwrap(body["code_verifier"])),
                       windows[0].query("code_challenge"))
    }

    func testSuccessClosesTheWindow() async {
        oauth.beginSignIn()
        let result = await oauth.completeManualEntry(pasted: "code")
        XCTAssertNotNil(result)
        XCTAssertFalse(windows[0].isOpen)
        XCTAssertFalse(oauth.isAwaitingCode)
        XCTAssertFalse(oauth.isExchanging)
        XCTAssertEqual(oauth.pastedCode, "")
    }

    func testRejectedCodeKeepsTheSignInOpen() async {
        TokenProtocol.status = 400
        oauth.beginSignIn()
        let result = await oauth.completeManualEntry(pasted: "code")
        XCTAssertNil(result)
        XCTAssertTrue(windows[0].isOpen)
        XCTAssertTrue(oauth.isAwaitingCode)
        XCTAssertFalse(oauth.isExchanging)
        XCTAssertNotNil(oauth.errorMessage)
    }

    func testWrongStateIsRefusedWithoutARequest() async {
        oauth.beginSignIn()
        let result = await oauth.completeManualEntry(pasted: "code#someone-else")
        XCTAssertNil(result)
        XCTAssertNotNil(oauth.errorMessage)
        XCTAssertEqual(TokenProtocol.bodies.count, 0)
    }

    func testCancelClosesTheWindowAndForgetsTheSignIn() async {
        oauth.beginSignIn()
        oauth.pastedCode = "code"
        oauth.cancel()
        XCTAssertFalse(windows[0].isOpen)
        XCTAssertFalse(oauth.isAwaitingCode)
        XCTAssertEqual(oauth.pastedCode, "")
        let result = await oauth.completeManualEntry(pasted: "code")
        XCTAssertNil(result)
        XCTAssertEqual(TokenProtocol.bodies.count, 0)
    }

    func testStaleCompletionDoesNotTouchANewerSignIn() {
        oauth.beginSignIn()
        oauth.beginSignIn()
        XCTAssertFalse(windows[0].isOpen, "only one window at a time")
        for end in [WebSignInEnd.closed, .notShown] {
            windows[0].end(end)
            XCTAssertTrue(oauth.isAwaitingCode)
            XCTAssertTrue(windows[1].isOpen)
            XCTAssertNil(oauth.errorMessage)
        }
    }

    func testExchangeFinishingAfterCancelOrRestartIsIgnored() async {
        for status in [200, 400] {
            TokenProtocol.status = status
            oauth.beginSignIn()
            TokenProtocol.whileInFlight = { self.oauth.cancel() }
            var result = await oauth.completeManualEntry(pasted: "code")
            XCTAssertNil(result)
            XCTAssertNil(oauth.errorMessage)
            XCTAssertFalse(oauth.isAwaitingCode)

            oauth.beginSignIn()
            TokenProtocol.whileInFlight = { self.oauth.beginSignIn(); self.oauth.pastedCode = "newer" }
            result = await oauth.completeManualEntry(pasted: "code")
            XCTAssertNil(result)
            XCTAssertNil(oauth.errorMessage)
            XCTAssertTrue(oauth.isAwaitingCode)
            XCTAssertEqual(oauth.pastedCode, "newer")
            XCTAssertEqual(windows.last?.isOpen, true)
        }
    }
}
