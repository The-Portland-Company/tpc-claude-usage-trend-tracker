import XCTest
@testable import ClaudeUsageTrendTracker

/// Answers every request with a canned response, or fails as if offline.
private final class StubProtocol: URLProtocol {
    static var status: Int? = 200
    static var body = ""
    static var headers: [String: String] = [:]
    static var requests = 0
    /// Runs while the request is out, before it is answered.
    static var whileInFlight: (() -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.requests += 1
        Self.whileInFlight?()
        guard let status = Self.status else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let r = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: Self.headers)!
        client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class SilentNotifier: Notifying {
    func requestPermission() {}
    func post(id: String, title: String, body: String) {}
}

final class RenewalTests: XCTestCase {
    private final class Box { var token: AccountToken?; var writable = true; var readable = true }
    private static let suite = "RenewalTests"
    private let box = Box()
    private var store: AccountStore!

    override func setUp() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let box = self.box
        box.token = AccountToken(accessToken: "old", refreshToken: "r1", expiresAt: .distantPast)
        store = AccountStore(defaults: UserDefaults(suiteName: Self.suite)!,
                             session: URLSession(configuration: config),
                             tokens: TokenStorage(load: { _ in
                                                      if !box.readable { throw AccountStore.TokenError.keychainUnreadable }
                                                      return box.token
                                                  },
                                                  save: { t, _ in
                                                      if box.writable { box.token = t }
                                                      return box.writable
                                                  },
                                                  delete: { _ in box.token = nil }))
        StubProtocol.requests = 0
        StubProtocol.whileInFlight = nil
        StubProtocol.headers = [:]
        StubProtocol.body = ""
    }

    override func tearDown() {
        StubProtocol.whileInFlight = nil
        UserDefaults.standard.removePersistentDomain(forName: Self.suite)
    }

    private func resolveError() async -> AccountStore.TokenError? {
        do { _ = try await store.resolveToken(for: "acct-test"); return nil }
        catch { return error as? AccountStore.TokenError }
    }

    func testSuccessStoresRotatedTokens() async throws {
        StubProtocol.status = 200
        StubProtocol.body = #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#
        let token = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(token, "new")
        XCTAssertEqual(box.token?.refreshToken, "r2")
    }

    func testRejectedTokenIsExpiredAndNotSentAgain() async {
        StubProtocol.status = 400
        StubProtocol.body = #"{"error":"invalid_grant"}"#
        let first = await resolveError()
        let second = await resolveError()
        XCTAssertEqual(first, .signInExpired)
        XCTAssertEqual(second, .signInExpired)
        XCTAssertEqual(StubProtocol.requests, 1)
    }

    func testRateLimitKeepsTokenAndWaitsUntilUserRetries() async throws {
        StubProtocol.status = 429
        let first = await resolveError()
        let second = await resolveError()
        XCTAssertEqual(first, .renewalUnavailable(status: 429))
        XCTAssertEqual(second, .renewalUnavailable(status: 429))
        XCTAssertEqual(StubProtocol.requests, 1)
        XCTAssertEqual(box.token?.refreshToken, "r1")

        StubProtocol.status = 200
        StubProtocol.body = #"{"access_token":"new"}"#
        store.allowImmediateRenewal(for: "acct-test")
        let token = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(token, "new")
        XCTAssertEqual(box.token?.refreshToken, "r1")
    }

    func testOfflineIsNotExpiredAndRetriesOnNextPoll() async {
        StubProtocol.status = nil
        let first = await resolveError()
        let second = await resolveError()
        XCTAssertEqual(first, .renewalOffline)
        XCTAssertEqual(second, .renewalOffline)
        XCTAssertEqual(StubProtocol.requests, 2)
    }

    func testGateBacksOffAndHonorsRetryAfter() {
        let gate = RenewalGate(), t = Date(timeIntervalSince1970: 0)
        let busy = AccountStore.TokenError.renewalUnavailable(status: 503)
        gate.record(busy, retryAfter: nil, for: "a", now: t)
        XCTAssertNotNil(gate.blocked("a", now: t.addingTimeInterval(299)))
        XCTAssertNil(gate.blocked("a", now: t.addingTimeInterval(300)))
        gate.record(busy, retryAfter: nil, for: "a", now: t)
        XCTAssertNotNil(gate.blocked("a", now: t.addingTimeInterval(599)))
        gate.record(busy, retryAfter: 7200, for: "a", now: t)
        XCTAssertNotNil(gate.blocked("a", now: t.addingTimeInterval(7199)))
        XCTAssertNil(gate.blocked("a", now: t.addingTimeInterval(7200)))
    }

    func testGateBackoffIsCappedAtOneHour() {
        let gate = RenewalGate(), t = Date(timeIntervalSince1970: 0)
        for _ in 0..<20 { gate.record(.renewalUnavailable(status: 503), retryAfter: nil, for: "a", now: t) }
        XCTAssertNotNil(gate.blocked("a", now: t.addingTimeInterval(3599)))
        XCTAssertNil(gate.blocked("a", now: t.addingTimeInterval(3600)))
    }

    func testOfflineDoesNotLengthenTheBackoff() {
        let gate = RenewalGate(), t = Date(timeIntervalSince1970: 0)
        for _ in 0..<5 { gate.record(.renewalOffline, retryAfter: nil, for: "a", now: t) }
        gate.record(.renewalUnavailable(status: 503), retryAfter: nil, for: "a", now: t)
        XCTAssertNotNil(gate.blocked("a", now: t.addingTimeInterval(299)))
        XCTAssertNil(gate.blocked("a", now: t.addingTimeInterval(300)))
    }

    func testUnauthorizedIsExpired() async {
        StubProtocol.status = 401
        let error = await resolveError()
        XCTAssertEqual(error, .signInExpired)
    }

    func testBadRequestWithoutInvalidGrantIsNotExpired() async {
        StubProtocol.status = 400
        StubProtocol.body = #"{"error":"invalid_request"}"#
        let error = await resolveError()
        XCTAssertEqual(error, .renewalUnavailable(status: 400))
    }

    func testMissingRefreshTokenIsExpiredWithoutARequest() async {
        box.token?.refreshToken = nil
        let error = await resolveError()
        XCTAssertEqual(error, .signInExpired)
        XCTAssertEqual(StubProtocol.requests, 0)
    }

    func testRequiresSignIn() {
        for error: Error in [AccountStore.TokenError.noToken, AccountStore.TokenError.signInExpired,
                             UsageClient.Error.unauthorized] {
            XCTAssertTrue(UsageModel.requiresSignIn(error), "\(error)")
        }
        for error: Error in [AccountStore.TokenError.renewalUnavailable(status: 429),
                             AccountStore.TokenError.renewalUnavailable(status: 400),
                             AccountStore.TokenError.renewalOffline,
                             AccountStore.TokenError.keychainUnreadable, UsageClient.Error.http(500)] {
            XCTAssertFalse(UsageModel.requiresSignIn(error), "\(error)")
            XCTAssertFalse(UsageModel.describe(error, usesClaudeCode: false).contains("expired"), "\(error)")
        }
    }

    // MARK: Failed writes

    func testUnsavedTokenIsUsedAndSavedOnNextResolve() async throws {
        StubProtocol.status = 200
        StubProtocol.body = #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#
        box.writable = false
        let first = try await store.resolveToken(for: "acct-test")
        let second = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(first, "new")
        XCTAssertEqual(second, "new")
        XCTAssertEqual(StubProtocol.requests, 1)
        XCTAssertEqual(box.token?.refreshToken, "r1")

        box.writable = true
        _ = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(box.token?.refreshToken, "r2")
    }

    func testReplaceAndRemoveDropUnsavedToken() async throws {
        StubProtocol.status = 200
        StubProtocol.body = #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#
        box.writable = false
        _ = try await store.resolveToken(for: "acct-test")
        box.writable = true
        store.replaceToken(for: "acct-test", accessToken: "signed-in", refreshToken: "r3", expiresAt: nil)
        let token = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(token, "signed-in")
        XCTAssertEqual(box.token?.refreshToken, "r3")

        box.writable = false
        _ = try await store.resolveToken(for: "acct-test", forceRefresh: true)
        XCTAssertEqual(try store.storedToken(for: "acct-test")?.refreshToken, "r2")
        store.remove(id: "acct-test")
        box.writable = true
        let error = await resolveError()
        XCTAssertEqual(error, .noToken)
        XCTAssertNil(box.token)
    }

    // MARK: Unreadable Keychain

    func testUnreadableKeychainIsNotExpired() async {
        box.readable = false
        let error = await resolveError()
        XCTAssertEqual(error, .keychainUnreadable)
        XCTAssertEqual(StubProtocol.requests, 0)
    }

    func testOnlyItemNotFoundMeansNoToken() throws {
        XCTAssertNil(try AccountKeychain.decode(status: errSecItemNotFound, data: nil))
        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled] {
            XCTAssertThrowsError(try AccountKeychain.decode(status: status, data: nil)) {
                XCTAssertEqual($0 as? AccountStore.TokenError, .keychainUnreadable)
            }
        }
    }

    func testRotatedTokenSurvivesKeychainFailingMidRenewal() async throws {
        StubProtocol.status = 200
        StubProtocol.body = #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#
        let box = self.box
        StubProtocol.whileInFlight = { box.readable = false; box.writable = false }
        let first = try await store.resolveToken(for: "acct-test")
        let second = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(first, "new")
        XCTAssertEqual(second, "new")
        XCTAssertEqual(box.token?.refreshToken, "r1")

        box.readable = true
        box.writable = true
        _ = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(box.token?.refreshToken, "r2")
        XCTAssertEqual(StubProtocol.requests, 1)
    }

    // MARK: Signing in while a renewal is out

    private func signInWhileInFlight() {
        let store = self.store!
        StubProtocol.whileInFlight = {
            store.replaceToken(for: "acct-test", accessToken: "signed-in", refreshToken: "r9", expiresAt: nil)
        }
    }

    func testLateFailureDoesNotTouchNewSignIn() async throws {
        StubProtocol.status = 401
        signInWhileInFlight()
        let token = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(token, "signed-in")

        // No wait was recorded, so the new sign-in can still renew.
        StubProtocol.whileInFlight = nil
        StubProtocol.status = 200
        StubProtocol.body = #"{"access_token":"new"}"#
        let renewed = try await store.resolveToken(for: "acct-test", forceRefresh: true)
        XCTAssertEqual(renewed, "new")
    }

    func testLateSuccessDoesNotOverwriteNewSignIn() async throws {
        StubProtocol.status = 200
        StubProtocol.body = #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#
        signInWhileInFlight()
        let token = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(token, "signed-in")
        XCTAssertEqual(box.token?.refreshToken, "r9")
    }

    func testLateSuccessDoesNotBringBackRemovedAccount() async {
        StubProtocol.status = 200
        StubProtocol.body = #"{"access_token":"new","refresh_token":"r2"}"#
        let box = self.box
        StubProtocol.whileInFlight = { box.token = nil }
        let error = await resolveError()
        XCTAssertEqual(error, .noToken)
        XCTAssertNil(box.token)
    }

    // MARK: Pasted refresh tokens

    @MainActor
    func testFailedPasteKeepsEarlierRejection() async {
        StubProtocol.status = 401
        _ = await resolveError()
        let model = UsageModel(notifier: SilentNotifier(), accountStore: store)
        StubProtocol.status = 429
        let message = await model.updateTokens(id: "acct-test", accessToken: "", refreshToken: "pasted")
        XCTAssertEqual(message?.contains("Try again"), true)
        XCTAssertEqual(StubProtocol.requests, 2)
        XCTAssertEqual(box.token?.refreshToken, "r1")

        let error = await resolveError()
        XCTAssertEqual(error, .signInExpired)
        XCTAssertEqual(StubProtocol.requests, 2)
    }

    @MainActor
    func testFailedPasteDoesNotBringBackRemovedAccount() async {
        let store = self.store!
        let model = UsageModel(notifier: SilentNotifier(), accountStore: store)
        StubProtocol.whileInFlight = { store.remove(id: "acct-test") }
        for status in [401, 200] {
            box.token = AccountToken(accessToken: "old", refreshToken: "r1", expiresAt: nil)
            StubProtocol.status = status
            StubProtocol.body = #"{"access_token":"new","refresh_token":"p2"}"#
            let message = await model.updateTokens(id: "acct-test", accessToken: "", refreshToken: "pasted")
            XCTAssertNotNil(message)
            XCTAssertNil(box.token)
        }
    }

    func testPasteStoresExchangedTokens() async throws {
        StubProtocol.status = 200
        StubProtocol.body = #"{"access_token":"new","refresh_token":"p2","expires_in":3600}"#
        let token = try await store.exchangeRefreshToken("pasted", for: "acct-test")
        XCTAssertEqual(token, "new")
        XCTAssertEqual(box.token?.refreshToken, "p2")
    }

    /// The stored token is renewed while a paste is out, and the paste then fails.
    func testFailedPasteKeepsTokenRotatedMeanwhile() async {
        let store = self.store!
        StubProtocol.status = 401
        StubProtocol.whileInFlight = {
            // As an automatic renewal finishing now would leave it.
            store.replaceToken(for: "acct-test", accessToken: "new", refreshToken: "r2", expiresAt: nil)
        }
        do {
            _ = try await store.exchangeRefreshToken("pasted", for: "acct-test")
            XCTFail("expected a rejection")
        } catch {
            XCTAssertEqual(error as? AccountStore.TokenError, .signInExpired)
        }
        XCTAssertEqual(box.token?.refreshToken, "r2")
    }

    func testNewAccessTokenKeepsRejectedRefreshTokenWaiting() async throws {
        StubProtocol.status = 401
        _ = await resolveError()
        try store.replaceAccessToken(for: "acct-test", accessToken: "pasted")
        let token = try await store.resolveToken(for: "acct-test")
        XCTAssertEqual(token, "pasted")
        store.replaceToken(for: "acct-test", accessToken: "again", refreshToken: "r1", expiresAt: .distantPast)
        let error = await resolveError()
        XCTAssertEqual(error, .signInExpired)
        XCTAssertEqual(StubProtocol.requests, 1)
    }

    func testPastedTokenMessagesNeverPromiseARetry() {
        let errors: [AccountStore.TokenError] = [.renewalUnavailable(status: 429), .renewalUnavailable(status: 503),
                                                 .renewalOffline]
        for error in errors {
            let message = UsageModel.describePastedRenewal(error)
            XCTAssertTrue(message.contains("Try again"), message)
            XCTAssertFalse(message.contains("automatically"), message)
        }
    }

    // MARK: Retry-After

    func testParsesRetryAfter() {
        let now = Date(timeIntervalSince1970: 784_111_777) // Sun, 06 Nov 1994 08:49:37 GMT
        func parse(_ value: String) -> TimeInterval? { AccountStore.parseRetryAfter(value, now: now) }
        XCTAssertEqual(parse("120"), 120)
        XCTAssertEqual(parse("Sun, 06 Nov 1994 09:49:37 GMT"), 3600)
        for bad in ["Sun, 06 Nov 1994 07:49:37 GMT", "-5", "nan", "inf", "-inf", "soon", ""] {
            XCTAssertNil(parse(bad), bad)
        }
    }

    /// Exercises the real Keychain under a throwaway id.
    func testKeychainSavesUpdatesAndDeletes() {
        let id = "test-\(UUID().uuidString)"
        defer { AccountKeychain.delete(for: id) }
        XCTAssertNil(try AccountKeychain.load(for: id))
        XCTAssertTrue(AccountKeychain.save(AccountToken(accessToken: "a1", refreshToken: "r1", expiresAt: nil), for: id))
        XCTAssertEqual(try AccountKeychain.load(for: id)?.accessToken, "a1")
        XCTAssertTrue(AccountKeychain.save(AccountToken(accessToken: "a2", refreshToken: "r2", expiresAt: nil), for: id))
        XCTAssertEqual(try AccountKeychain.load(for: id)?.accessToken, "a2")
        XCTAssertEqual(try AccountKeychain.load(for: id)?.refreshToken, "r2")
        AccountKeychain.delete(for: id)
        XCTAssertNil(try AccountKeychain.load(for: id))
    }
}
