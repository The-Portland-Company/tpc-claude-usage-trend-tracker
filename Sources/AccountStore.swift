import Foundation

/// A Claude account the tracker can read usage for. The primary account is the
/// machine's own Claude Code sign-in; added accounts carry a token pasted from
/// another machine's Claude Code Keychain item.
struct Account: Codable, Identifiable, Equatable {
    let id: String
    var label: String
    let isPrimary: Bool

    static let primaryID = "claude-code"
    static let primary = Account(id: primaryID, label: "Claude Code", isPrimary: true)
}

/// Token blob stored in the Keychain for an ADDED account only. The primary
/// account's token is never stored here — it is read live from Claude Code's
/// own Keychain item via `CredentialStore`.
struct AccountToken: Codable, Equatable {
    var accessToken: String
    var refreshToken: String?
    /// Absolute expiry. Optional: a token pasted from another machine may not
    /// carry one, in which case we treat it as non-expiring until the API 401s.
    var expiresAt: Date?

    var isExpired: Bool { expiresAt.map { $0 <= Date() } ?? false }
}

/// Multi-account registry. Metadata (id/label/email) lives in UserDefaults;
/// tokens live only in the Keychain.
final class AccountStore {
    enum TokenError: Swift.Error, Equatable {
        /// The primary Claude Code sign-in could not be read.
        case primaryUnavailable
        /// No token stored for this added account.
        case noToken
        /// The Keychain would not say (locked, access denied). The sign-in may be fine.
        case keychainUnreadable
        /// The server rejected the refresh token, or there is none to use. Only
        /// signing in again fixes this.
        case signInExpired
        /// The server could not renew right now (rate limit, outage). The stored
        /// sign-in is kept and tried again later.
        case renewalUnavailable(status: Int)
        /// The renewal request never got an answer.
        case renewalOffline
    }

    private let defaults: UserDefaults
    private let session: URLSession
    private let tokens: TokenStorage
    private let includesPrimary: Bool
    private let gate = RenewalGate()
    /// Guards `unsaved` and `signIns`, and keeps "is this still the stored token?" and the write
    /// that depends on it together.
    private let lock = NSLock()
    /// Tokens the Keychain refused to take. Used instead of the stored ones, which
    /// may already be spent, until a later write succeeds.
    private var unsaved: [String: AccountToken] = [:]
    /// Counts new sign-ins and removals per account, so work that began before one
    /// can tell it is out of date.
    private var signIns: [String: Int] = [:]
    /// The public OAuth client id Claude Code uses.
    static let oauthClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let refreshEndpoint = URL(string: "https://console.anthropic.com/v1/oauth/token")!

    init(defaults: UserDefaults = .standard, session: URLSession = .shared, tokens: TokenStorage = .keychain,
         includesPrimary: Bool = AccountStore.includesPrimary) {
        self.defaults = defaults
        self.session = session
        self.tokens = tokens
        self.includesPrimary = includesPrimary
    }

    /// The App Store / TestFlight build is sandboxed and cannot read Claude
    /// Code's login-Keychain item, so it has no primary account — every account
    /// is one the user signed into (OAuth) or paired. The direct-download build
    /// keeps the primary "Claude Code" account read live from the Keychain.
    static var includesPrimary: Bool {
        #if APPSTORE
        return false
        #else
        return true
        #endif
    }

    // MARK: Account list

    /// Every account, primary first when this build has one.
    func accounts() -> [Account] {
        var result: [Account] = includesPrimary ? [Account.primary] : []
        result.append(contentsOf: addedAccounts())
        return result
    }

    private func addedAccounts() -> [Account] {
        guard let data = defaults.data(forKey: "accounts"),
              let list = try? JSONDecoder().decode([Account].self, from: data) else { return [] }
        return list.filter { !$0.isPrimary }
    }

    private func saveAddedAccounts(_ list: [Account]) {
        if let data = try? JSONEncoder().encode(list.filter { !$0.isPrimary }) {
            defaults.set(data, forKey: "accounts")
        }
    }

    func account(id: String) -> Account? {
        accounts().first { $0.id == id }
    }

    // MARK: Active account

    var activeAccountID: String {
        get { defaults.string(forKey: "activeAccount") ?? Account.primaryID }
        set { defaults.set(newValue, forKey: "activeAccount") }
    }

    var activeAccount: Account {
        account(id: activeAccountID) ?? .primary
    }

    // MARK: Emails

    private func emailMap() -> [String: String] {
        (defaults.dictionary(forKey: "accountEmails") as? [String: String]) ?? [:]
    }

    func email(for id: String) -> String? { emailMap()[id] }

    func setEmail(_ email: String?, for id: String) {
        var map = emailMap()
        if let email { map[id] = email } else { map.removeValue(forKey: id) }
        defaults.set(map, forKey: "accountEmails")
    }

    // MARK: Add / remove

    /// Adds a validated account. Persists the token in the Keychain and the
    /// metadata in UserDefaults. Returns the new account.
    @discardableResult
    func add(label: String, accessToken: String, refreshToken: String?, expiresAt: Date?, email: String? = nil) -> Account {
        let id = "acct-\(UUID().uuidString.prefix(8).lowercased())"
        let account = Account(id: id, label: label, isPrimary: false)
        var list = addedAccounts()
        list.append(account)
        saveAddedAccounts(list)
        let token = AccountToken(accessToken: accessToken, refreshToken: refreshToken, expiresAt: expiresAt)
        lock.withLock { write(token, for: id) }
        if let email { setEmail(email, for: id) }
        return account
    }

    /// Removes an added account and its stored token. The primary account is
    /// never removable.
    func remove(id: String) {
        guard id != Account.primaryID else { return }
        saveAddedAccounts(addedAccounts().filter { $0.id != id })
        lock.withLock {
            signIns[id, default: 0] += 1
            unsaved[id] = nil
            tokens.delete(id)
            gate.clear(id)
        }
        setEmail(nil, for: id)
        if activeAccountID == id { activeAccountID = Account.primaryID }
    }

    // MARK: Token editing

    /// Nil when there is none; throws when the Keychain can't be read.
    func storedToken(for id: String) throws -> AccountToken? { try lock.withLock { try read(id) } }

    func replaceToken(for id: String, accessToken: String, refreshToken: String?, expiresAt: Date?) {
        let token = AccountToken(accessToken: accessToken, refreshToken: refreshToken, expiresAt: expiresAt)
        lock.withLock { replace(token, for: id) }
    }

    /// Swaps only the access token. The refresh token stays as stored now, along
    /// with any wait it is under.
    func replaceAccessToken(for id: String, accessToken: String) throws {
        try lock.withLock {
            let refreshToken = try read(id)?.refreshToken
            write(AccountToken(accessToken: accessToken, refreshToken: refreshToken, expiresAt: nil), for: id)
        }
    }

    /// Exchanges a pasted refresh token and stores the result. The stored sign-in is
    /// untouched until that succeeds, so a failure has nothing to undo, and a
    /// removal or new sign-in in the meantime wins.
    func exchangeRefreshToken(_ refreshToken: String, for id: String) async throws -> String {
        let began = lock.withLock { signIns[id, default: 0] }
        let renewed = try await refresh(refreshToken: refreshToken).mapError(\.error).get()
        return try lock.withLock {
            guard signIns[id, default: 0] == began else {
                guard let newer = try read(id) else { throw TokenError.noToken }
                return newer.accessToken
            }
            replace(AccountToken(accessToken: renewed.accessToken,
                                 refreshToken: renewed.refreshToken ?? refreshToken,
                                 expiresAt: renewed.expiresAt), for: id)
            // The server just accepted it, even if it is the token that was waiting.
            gate.clear(id)
            return renewed.accessToken
        }
    }

    /// Call with `lock` held. Retries a write that failed earlier.
    private func read(_ id: String) throws -> AccountToken? {
        guard let token = unsaved[id] else { return try tokens.load(id) }
        write(token, for: id)
        return token
    }

    /// Call with `lock` held. The same refresh token keeps its wait: storing it
    /// again doesn't make a rejected one good.
    private func replace(_ token: AccountToken, for id: String) {
        if let refreshToken = token.refreshToken, (try? read(id))?.refreshToken == refreshToken {
            write(token, for: id)
            return
        }
        signIns[id, default: 0] += 1
        write(token, for: id)
        gate.clear(id)
    }

    /// Call with `lock` held.
    private func write(_ token: AccountToken, for id: String) {
        unsaved[id] = tokens.save(token, id) ? nil : token
    }

    /// Lets the next renewal go out immediately. Called when the user asks for a
    /// retry; automatic polls stay behind the wait.
    func allowImmediateRenewal(for id: String) { gate.clear(id) }

    // MARK: Token resolution

    /// The token to use for a given account. Primary reads Claude Code live;
    /// added accounts read the stored token and best-effort refresh it.
    /// A rejected refresh token surfaces as `.signInExpired`; a temporary failure
    /// surfaces as `.renewalUnavailable` / `.renewalOffline`. After either, further
    /// automatic renewals wait, so polling can't keep a rate limit alive.
    /// `forceRefresh` renews even when the stored expiry hasn't passed, for a
    /// token the server has already rejected.
    func resolveToken(for id: String, forceRefresh: Bool = false) async throws -> String {
        if id == Account.primaryID {
            #if APPSTORE
            // No primary account in the sandboxed build.
            throw TokenError.primaryUnavailable
            #else
            guard let creds = try? CredentialStore.readAccessToken() else {
                throw TokenError.primaryUnavailable
            }
            return creds.token
            #endif
        }
        guard var token = try storedToken(for: id) else { throw TokenError.noToken }
        if !token.isExpired && !forceRefresh { return token.accessToken }

        guard let refreshToken = token.refreshToken else { throw TokenError.signInExpired }
        if let waiting = gate.blocked(id, now: Date()) { throw waiting }

        let began = lock.withLock { signIns[id, default: 0] }
        let result = await refresh(refreshToken: refreshToken)
        // A sign-in or removal while the request was out makes its answer moot.
        let isCurrent = lock.withLock {
            guard signIns[id, default: 0] == began else { return false }
            var unreadable = false
            do {
                guard try read(id)?.refreshToken == refreshToken else { return false }
            } catch {
                // Can't tell, so don't lose a rotated token over it.
                unreadable = true
            }
            switch result {
            case .success(let renewed):
                gate.clear(id)
                token.accessToken = renewed.accessToken
                if let rt = renewed.refreshToken { token.refreshToken = rt }
                token.expiresAt = renewed.expiresAt
                write(token, for: id)
                if unreadable { unsaved[id] = token }
            case .failure(let failure):
                gate.record(failure.error, retryAfter: failure.retryAfter, for: id, now: Date())
            }
            return true
        }
        guard isCurrent else {
            guard let newer = try storedToken(for: id) else { throw TokenError.noToken }
            return newer.accessToken
        }
        if case .failure(let failure) = result { throw failure.error }
        return token.accessToken
    }

    /// Fetches the raw token material for the pairing QR (never persisted or
    /// logged, used once to build the payload). Throws the same `TokenError`s
    /// as `resolveToken`.
    func pairingCredentials(for id: String) throws -> (accessToken: String, refreshToken: String?, expiresAt: Date?, scopes: [String]) {
        if id == Account.primaryID {
            #if APPSTORE
            throw TokenError.primaryUnavailable
            #else
            guard let full = try? CredentialStore.readFullCredentials() else {
                throw TokenError.primaryUnavailable
            }
            return (full.token, full.refreshToken, full.expiresAt, full.scopes ?? Self.defaultScopes)
            #endif
        }
        guard let token = try storedToken(for: id) else { throw TokenError.noToken }
        return (token.accessToken, token.refreshToken, token.expiresAt, Self.defaultScopes)
    }

    /// The scopes Claude Code requests; used when the stored credential
    /// doesn't carry its own scope list.
    static let defaultScopes = ["user:profile", "user:inference"]

    // MARK: Renewal

    struct RenewedToken {
        let accessToken: String
        let refreshToken: String?
        let expiresAt: Date?
    }

    struct RenewalFailure: Swift.Error {
        let error: TokenError
        /// Seconds the server asked us to wait, from `Retry-After`.
        let retryAfter: TimeInterval?
    }

    private func refresh(refreshToken: String) async -> Result<RenewedToken, RenewalFailure> {
        var request = URLRequest(url: Self.refreshEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(UsageClient.userAgent, forHTTPHeaderField: "User-Agent")
        let body: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": Self.oauthClientID,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await session.data(for: request),
              let http = resp as? HTTPURLResponse else {
            return .failure(RenewalFailure(error: .renewalOffline, retryAfter: nil))
        }
        guard (200..<300).contains(http.statusCode) else {
            let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap { Self.parseRetryAfter($0, now: Date()) }
            return .failure(RenewalFailure(error: Self.classifyRenewal(status: http.statusCode, body: data),
                                           retryAfter: wait))
        }
        struct R: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: Double?
        }
        guard let r = try? JSONDecoder().decode(R.self, from: data) else {
            return .failure(RenewalFailure(error: .renewalUnavailable(status: http.statusCode), retryAfter: nil))
        }
        let expiresAt = r.expires_in.map { Date().addingTimeInterval($0) }
        return .success(RenewedToken(accessToken: r.access_token, refreshToken: r.refresh_token, expiresAt: expiresAt))
    }

    /// `Retry-After` is either seconds or an HTTP date. Nil when it is neither, or
    /// not a wait at all.
    static func parseRetryAfter(_ value: String, now: Date) -> TimeInterval? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let wait = TimeInterval(value) ?? formatter.date(from: value)?.timeIntervalSince(now),
              wait.isFinite, wait >= 0 else { return nil }
        return wait
    }

    /// Only a 401, or a 400 naming `invalid_grant`, means the refresh token itself
    /// is dead. Everything else says nothing about the sign-in.
    static func classifyRenewal(status: Int, body: Data) -> TokenError {
        if status == 401 { return .signInExpired }
        if status == 400, String(decoding: body, as: UTF8.self).contains("invalid_grant") { return .signInExpired }
        return .renewalUnavailable(status: status)
    }
}

/// Holds back automatic renewals after a failure. Waits double from 5 minutes to
/// 1 hour (or longer if the server says so); a rejected refresh token is not sent
/// again until the user retries or signs in. In memory only.
final class RenewalGate {
    private struct Entry {
        let error: AccountStore.TokenError
        let until: Date
        let failures: Int
    }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func blocked(_ id: String, now: Date) -> AccountStore.TokenError? {
        lock.withLock {
            guard let e = entries[id], now < e.until else { return nil }
            return e.error
        }
    }

    func record(_ error: AccountStore.TokenError, retryAfter: TimeInterval?, for id: String, now: Date) {
        lock.withLock {
            var failures = entries[id]?.failures ?? 0
            let until: Date
            switch error {
            case .signInExpired:
                failures += 1
                until = .distantFuture
            case .renewalOffline:
                // Nothing reached the server; the next poll may try again, and it
                // doesn't count toward the backoff.
                until = now
            default:
                failures += 1
                let backoff = min(300 * pow(2, Double(min(failures, 10) - 1)), 3600)
                until = now.addingTimeInterval(max(backoff, min(retryAfter ?? 0, 24 * 3600)))
            }
            entries[id] = Entry(error: error, until: until, failures: failures)
        }
    }

    func clear(_ id: String) { lock.withLock { entries[id] = nil } }
}

/// Where added-account tokens are kept. Tests substitute memory for the Keychain.
struct TokenStorage {
    /// Nil when there is no token; throws when that can't be determined.
    var load: (String) throws -> AccountToken?
    /// Returns whether the token was stored.
    var save: (AccountToken, String) -> Bool
    var delete: (String) -> Void

    static let keychain = TokenStorage(
        load: { try AccountKeychain.load(for: $0) },
        save: { AccountKeychain.save($0, for: $1) },
        delete: { AccountKeychain.delete(for: $0) })
}

/// Keychain storage for added-account tokens. Mirrors `CredentialStore`'s
/// query style; works inside the App Store sandbox because it uses the app's
/// own default keychain access group with `kSecClassGenericPassword`.
enum AccountKeychain {
    static func service(for id: String) -> String { "ClaudeUsageTrendTracker.account.\(id)" }

    /// Returns whether the token was stored.
    @discardableResult
    static func save(_ token: AccountToken, for id: String) -> Bool {
        guard let data = try? JSONEncoder().encode(token) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service(for: id),
        ]
        // Update in place. Deleting first would lose the sign-in if the write
        // that follows failed.
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        // An item this build may not modify: replace it, or a rotated refresh token
        // is lost and the stored one is already spent.
        if status != errSecItemNotFound, SecItemDelete(query as CFDictionary) != errSecSuccess { return false }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// Nil when nothing is stored; throws `.keychainUnreadable` when the Keychain
    /// won't answer.
    static func load(for id: String) throws -> AccountToken? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service(for: id),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return try decode(status: status, data: item as? Data)
    }

    static func decode(status: OSStatus, data: Data?) throws -> AccountToken? {
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw AccountStore.TokenError.keychainUnreadable }
        return data.flatMap { try? JSONDecoder().decode(AccountToken.self, from: $0) }
    }

    static func delete(for id: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service(for: id),
        ]
        SecItemDelete(query as CFDictionary)
    }
}
