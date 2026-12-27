import Foundation
import AppKit
import Observation

/// One row in the popover. Built from a `UsageLimit` plus history.
struct BucketView: Identifiable, Equatable {
    let id: String            // kind + scope
    let kind: String
    let scope: String?        // scope display name, ex. "Fable" (weekly_scoped only)
    let title: String
    let percent: Double
    let resetsAt: Date?
    let projection: PaceMath.Projection?
    let trend: PaceMath.Trend
    let severity: PaceMath.Severity
    let samples: [Double]     // recent percents for the sparkline, oldest first
    let isPrimary: Bool       // shown in the menu bar title

    /// SF Symbol that represents this bucket in the menu bar.
    var menuIcon: String {
        switch kind {
        case "weekly_all": return "calendar"
        case "session": return "clock"
        case "weekly_scoped":
            if let c = scope?.lowercased().first, c.isLetter {
                return "\(c).circle.fill"   // f.circle.fill for Fable, o.circle.fill for Opus…
            }
            return "cpu"
        default: return "gauge.with.dots.needle.33percent"
        }
    }
}

/// How the menu bar renders each selected percentage.
enum MenuBarStyle: String, CaseIterable, Identifiable {
    case icon          // SF Symbol + percent
    case coloredText   // no icon, percent tinted by severity
    var id: String { rawValue }
    var label: String { self == .icon ? "Icons" : "Colored text" }
}

/// One rendered segment of the menu bar title.
struct MenuBarItem: Identifiable, Equatable {
    let id: String
    let icon: String
    let text: String
    let severity: PaceMath.Severity
}

@Observable
final class UsageModel {
    // MARK: Public state
    private(set) var buckets: [BucketView] = []
    private(set) var extraUsage: ExtraUsage?
    private(set) var lastGoodAt: Date?
    private(set) var lastError: String?
    /// True when only signing in again will bring an added account back, so the
    /// popover can offer that directly.
    private(set) var needsSignIn = false
    private(set) var isRefreshing = false
    /// True while the popover shows `DemoData` instead of a real account. Never saved.
    private(set) var isDemo = false
    /// True when the last refresh found no Claude Code sign-in for the primary account.
    private var primaryIsMissing = false
    /// True when we could not fetch and are showing the last good snapshot.
    var isStale: Bool { lastError != nil && lastGoodAt != nil }
    /// True when the numbers on screen are old enough that they may no longer
    /// be true (several missed polls). The menu bar dims itself and shows a
    /// warning glyph so a stuck reading never passes for a live one.
    var isOutdated: Bool {
        guard let last = lastGoodAt else { return false }
        return Date().timeIntervalSince(last) > Self.outdatedAfter
    }
    static let outdatedAfter: TimeInterval = 30 * 60
    /// Last known weekly-all percent. A poll that momentarily lacks the weekly
    /// bucket must never make the menu bar jump to a different window (that was
    /// the "6% vs 24%" flip between the weekly and 5-hour limits).
    private(set) var lastWeeklyPercent: Double?
    var menuTitle: String {
        if let w = buckets.first(where: { $0.kind == "weekly_all" }) {
            return "\(Int(w.percent.rounded()))% \(w.trend.rawValue)"
        }
        if let p = lastWeeklyPercent { return "\(Int(p.rounded()))%" }
        return "–"
    }

    // MARK: Menu bar selection (which percentages show, and how)

    /// Which buckets appear in the menu bar, in order. Defaults to the weekly
    /// all-models limit (the original single-item behavior).
    private(set) var menuBarBucketIDs: [String]
    /// Icons + percent, or colored percent text only.
    private(set) var menuBarStyle: MenuBarStyle

    func setMenuBarStyle(_ s: MenuBarStyle) {
        menuBarStyle = s
        defaults.set(s.rawValue, forKey: "menuBarStyle")
    }

    func isInMenuBar(_ id: String) -> Bool { menuBarBucketIDs.contains(id) }

    /// Toggle a bucket in/out of the menu bar, preserving selection order.
    func toggleMenuBar(_ id: String) {
        if let idx = menuBarBucketIDs.firstIndex(of: id) {
            menuBarBucketIDs.remove(at: idx)
        } else {
            menuBarBucketIDs.append(id)
        }
        saveMenuBarSelection()
    }

    /// The demo's selection is its own and is dropped on the way out.
    private func saveMenuBarSelection() {
        if !isDemo { defaults.set(menuBarBucketIDs, forKey: "menuBarBucketIDs") }
    }

    /// Reorder the selected menu-bar buckets. Array order is the left-to-right
    /// order shown in the menu bar. Matches SwiftUI's `onMove` semantics.
    func moveMenuBarItems(from source: IndexSet, to destination: Int) {
        menuBarBucketIDs.move(fromOffsets: source, toOffset: destination)
        saveMenuBarSelection()
    }

    /// The segments to render in the menu bar. Falls back to the weekly figure
    /// (even before the first live bucket) so the bar is never blank.
    var menuBarItems: [MenuBarItem] {
        let ids = menuBarBucketIDs.isEmpty ? ["weekly_all"] : menuBarBucketIDs
        let items: [MenuBarItem] = ids.compactMap { id in
            guard let b = buckets.first(where: { $0.id == id }) else { return nil }
            let arrow = b.trend.rawValue.isEmpty ? "" : " \(b.trend.rawValue)"
            return MenuBarItem(id: b.id, icon: b.menuIcon,
                               text: "\(Int(b.percent.rounded()))%\(arrow)", severity: b.severity)
        }
        if items.isEmpty {
            let text = lastWeeklyPercent.map { "\(Int($0.rounded()))%" } ?? "–"
            return [MenuBarItem(id: "weekly_all", icon: "calendar", text: text, severity: .normal)]
        }
        return items
    }
    /// The Claude account whose usage is being read (from /oauth/profile).
    private(set) var account: String?
    var menuSeverity: PaceMath.Severity { buckets.map(\.severity).max() ?? .normal }

    /// Per-account subscription start date (`organization.subscription_created_at`
    /// from /oauth/profile). The monthly billing cycle anchors to its day.
    /// Persisted so the date survives a sign-in that has since stopped working.
    private var billingAnchors: [String: Date] = [:] {
        didSet { defaults.set(billingAnchors.mapValues(\.timeIntervalSince1970), forKey: "billingAnchors") }
    }

    /// The active account's next monthly billing date (the next occurrence of
    /// the subscription's day-of-month, today included). Nil until the profile
    /// with a subscription anchor has been fetched.
    var nextBillingDate: Date? {
        let now = Date()
        let anchor = isDemo ? DemoData.billingAnchor(now: now) : billingAnchors[activeAccountID]
        return anchor.flatMap { Self.nextMonthlyBilling(anchor: $0, from: now) }
    }

    static let billingTimeZone = TimeZone(identifier: "UTC")!

    /// The next monthly anniversary of `anchor`'s day-of-month on/after `now`.
    /// Days past the end of a short month clamp to that month's last day.
    /// Works in UTC: the billing day is the anchor's UTC date, so a subscription
    /// started at 05:13Z on the 17th renews on the 17th, not the local 16th.
    static func nextMonthlyBilling(anchor: Date, from now: Date) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = billingTimeZone
        let anchorDay = cal.component(.day, from: anchor)
        let base = cal.dateComponents([.year, .month], from: now)
        for offset in 0...12 {
            var c = DateComponents()
            c.year = base.year
            c.month = (base.month ?? 1) + offset
            guard let firstOfMonth = cal.date(from: c),
                  let range = cal.range(of: .day, in: .month, for: firstOfMonth) else { continue }
            c.day = min(anchorDay, range.count)
            guard let candidate = cal.date(from: c) else { continue }
            if cal.startOfDay(for: candidate) >= cal.startOfDay(for: now) { return candidate }
        }
        return nil
    }

    // MARK: Accounts (multi-account)
    private(set) var accounts: [Account] = []
    private(set) var activeAccountID: String = Account.primaryID
    var activeAccount: Account {
        accounts.first { $0.id == activeAccountID } ?? accounts.first ?? .primary
    }
    /// True when there is no account to read usage for — the sandboxed build
    /// before the user signs in. Drives the popover's sign-in empty state.
    var hasNoAccounts: Bool { accounts.isEmpty }
    /// True when there is nothing real to show: no account, or only a primary account
    /// whose Claude Code sign-in was never found. This is when the demo is offered.
    var isSignedOut: Bool {
        guard !isDemo else { return false }
        return hasNoAccounts || (accounts == [.primary] && primaryIsMissing && lastGoodAt == nil)
    }

    /// The prominent top-of-popover verdict. Computed from the active account's
    /// weekly_all bucket.
    var verdict: String {
        guard let w = buckets.first(where: { $0.kind == "weekly_all" }) else {
            return lastError ?? "Waiting for first reading…"
        }
        if w.percent >= 100 {
            return "You're over the weekly limit."
        }
        if let p = w.projection, p.overPace, let h = p.hits100At {
            let f = DateFormatter(); f.dateFormat = "EEEE, MMM d 'at' h:mm a"
            return "You're going to run out by \(f.string(from: h))."
        }
        return "You will not run out."
    }
    /// Severity that colors the verdict line (from the weekly_all bucket).
    var verdictSeverity: PaceMath.Severity {
        buckets.first(where: { $0.kind == "weekly_all" })?.severity ?? .normal
    }

    // MARK: Settings (UserDefaults-backed)
    var notifyWeeklyReset: Bool {
        get { defaults.object(forKey: "notifyWeeklyReset") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "notifyWeeklyReset") }
    }
    var notifySessionReset: Bool {
        get { defaults.bool(forKey: "notifySessionReset") }
        set { defaults.set(newValue, forKey: "notifySessionReset") }
    }

    // MARK: Internals
    private let client: UsageClient
    private let notifier: Notifying
    private let accountStore: AccountStore
    private var histories: [String: HistoryStore] = [:]
    private var snapshots: [String: UsageSnapshot] = [:]
    private let defaults: UserDefaults
    private static let defaultMenuBarOrder = ["session", "weekly_all", "weekly_scoped|Fable"]
    private var timer: Timer?
    private var staleNotified = false
    private let pollInterval: TimeInterval = 5 * 60
    private let paceScale: Double = Double(ProcessInfo.processInfo.environment["CLAUDE_USAGE_TREND_TRACKER_PACE_SCALE"] ?? "") ?? 1

    private func cacheKey(_ id: String) -> String { "lastSnapshot.\(id)" }

    private func history(for id: String) -> HistoryStore {
        if let h = histories[id] { return h }
        let h = HistoryStore(filename: id == Account.primaryID ? "history.json" : "history-\(id).json")
        histories[id] = h
        return h
    }

    init(client: UsageClient = UsageClient(), notifier: Notifying = Notifier(),
         history: HistoryStore = HistoryStore(), accountStore: AccountStore = AccountStore(),
         defaults: UserDefaults = .standard) {
        self.client = client
        self.notifier = notifier
        self.accountStore = accountStore
        self.defaults = defaults
        self.menuBarBucketIDs = defaults.stringArray(forKey: "menuBarBucketIDs") ?? Self.defaultMenuBarOrder
        // One-time migration: apply the session/weekly/Fable default order to
        // existing installs that still carry the old single-item preference.
        if !defaults.bool(forKey: "menuBarDefaultV2Applied") {
            self.menuBarBucketIDs = Self.defaultMenuBarOrder
            defaults.set(Self.defaultMenuBarOrder, forKey: "menuBarBucketIDs")
            defaults.set(true, forKey: "menuBarDefaultV2Applied")
        }
        self.menuBarStyle = MenuBarStyle(rawValue: defaults.string(forKey: "menuBarStyle") ?? "") ?? .icon
        self.histories[Account.primaryID] = history
        if let saved = defaults.dictionary(forKey: "billingAnchors") as? [String: Double] {
            self.billingAnchors = saved.mapValues(Date.init(timeIntervalSince1970:))
        }
        #if APPSTORE
        // The sandboxed build has no primary account. Purge any snapshot cached
        // by a previous Keychain-reading build so its stale usage numbers can
        // never surface (in the menu bar or popover).
        defaults.removeObject(forKey: "lastSnapshot")
        defaults.removeObject(forKey: cacheKey(Account.primaryID))
        #else
        // Migrate the legacy single-account snapshot cache onto the primary key.
        if defaults.data(forKey: cacheKey(Account.primaryID)) == nil,
           let legacy = defaults.data(forKey: "lastSnapshot") {
            defaults.set(legacy, forKey: cacheKey(Account.primaryID))
        }
        #endif
        reloadAccounts()
        loadActiveFromCache(now: Date())
    }

    private func reloadAccounts() {
        accounts = accountStore.accounts()
        activeAccountID = accountStore.activeAccountID
        // The stored active account may no longer exist (e.g. the sandboxed
        // build has no primary, or an account was removed). Fall back to the
        // first available so we never point at a phantom account.
        if accounts.first(where: { $0.id == activeAccountID }) == nil {
            let fallback = accounts.first?.id ?? Account.primaryID
            activeAccountID = fallback
            accountStore.activeAccountID = fallback
        }
    }

    /// Rebuild the visible state from the active account's cached snapshot. This is
    /// always real state, so it also ends the demo.
    private func loadActiveFromCache(now: Date) {
        if isDemo {
            isDemo = false
            lastWeeklyPercent = nil
            menuBarBucketIDs = defaults.stringArray(forKey: "menuBarBucketIDs") ?? Self.defaultMenuBarOrder
        }
        primaryIsMissing = false
        let id = activeAccountID
        // Never show a cached reading that isn't tied to a real account in THIS
        // build. The sandboxed build has no primary account, but a snapshot
        // cached by a previous (Keychain-reading) build can still be on disk —
        // displaying it would be stale/fake data. Show nothing until sign-in.
        guard accounts.contains(where: { $0.id == id }) else {
            account = nil
            lastError = nil
            needsSignIn = false
            lastGoodAt = nil
            lastWeeklyPercent = nil
            buckets = []
            extraUsage = nil
            return
        }
        account = accountStore.email(for: id)
        lastError = nil
        needsSignIn = false
        if let snap = snapshots[id]
            ?? (defaults.data(forKey: cacheKey(id)).flatMap { try? JSONDecoder.usage.decode(UsageSnapshot.self, from: $0) }) {
            snapshots[id] = snap
            lastGoodAt = snap.fetchedAt
            rebuild(from: snap, now: now)
        } else {
            lastGoodAt = nil
            lastWeeklyPercent = nil
            buckets = []
            extraUsage = nil
        }
    }

    // MARK: Demo

    /// Shows sample data in place of an account. Nothing it does is saved or sent.
    @MainActor
    func enterDemo() {
        isDemo = true
        menuBarBucketIDs = Self.defaultMenuBarOrder
        showDemoData(now: Date())
    }

    @MainActor
    func exitDemo() {
        guard isDemo else { return }
        loadActiveFromCache(now: Date())
        Task { await refresh() }
    }

    /// Rebuilt on every refresh, so reset times stay relative to now.
    private func showDemoData(now: Date) {
        account = nil
        lastError = nil
        needsSignIn = false
        lastGoodAt = now.addingTimeInterval(-60)   // reads "1 min. ago", as between real polls
        rebuild(from: DemoData.snapshot(now: now), store: DemoData.history(now: now), now: now)
    }

    // MARK: Account actions

    func setActiveAccount(_ id: String) {
        guard accountStore.account(id: id) != nil else { return }
        accountStore.activeAccountID = id
        activeAccountID = id
        staleNotified = false
        loadActiveFromCache(now: Date())
        Task { await refresh() }
    }

    func email(for id: String) -> String? { accountStore.email(for: id) }

    /// Stores a token obtained via "Sign in with Claude" (OAuth manual flow) as
    /// a new account in the app's own Keychain, makes it active, and refreshes.
    /// The sign-in window + code-paste steps live in `OAuthController`, owned by the
    /// app; this just persists the result.
    @MainActor
    func finishOAuthSignIn(_ result: OAuthController.TokenResult) async {
        if isDemo { loadActiveFromCache(now: Date()) }
        let email = await client.fetchAccount(token: result.accessToken)
        // Signing in again as an existing account renews its sign-in rather
        // than adding a duplicate.
        if let email, let existing = accounts.first(where: { !$0.isPrimary && accountStore.email(for: $0.id) == email }) {
            accountStore.replaceToken(for: existing.id, accessToken: result.accessToken,
                                      refreshToken: result.refreshToken, expiresAt: result.expiresAt)
            billingAnchors.removeValue(forKey: existing.id)
            setActiveAccount(existing.id)
            return
        }
        let account = accountStore.add(label: email ?? "Claude",
                                       accessToken: result.accessToken,
                                       refreshToken: result.refreshToken,
                                       expiresAt: result.expiresAt,
                                       email: email)
        reloadAccounts()
        setActiveAccount(account.id)
    }

    func removeAccount(id: String) {
        accountStore.remove(id: id)
        histories.removeValue(forKey: id)
        snapshots.removeValue(forKey: id)
        billingAnchors.removeValue(forKey: id)
        defaults.removeObject(forKey: cacheKey(id))
        reloadAccounts()
        loadActiveFromCache(now: Date())
        Task { await refresh() }
    }

    /// Validate a pasted token against the usage API and, if it works, store it
    /// as a new account. Returns nil on success or a human error string.
    @MainActor
    func validateAndAdd(label: String, accessToken: String, refreshToken: String?) async -> String? {
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return "Paste an access token first." }
        do {
            _ = try await client.fetch(token: token)
        } catch {
            return "That token didn't work: \(Self.describe(error))"
        }
        let email = await client.fetchAccount(token: token)
        let rt = refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = cleanLabel.isEmpty ? (email ?? "Added account") : cleanLabel
        accountStore.add(label: finalLabel, accessToken: token,
                         refreshToken: (rt?.isEmpty ?? true) ? nil : rt,
                         expiresAt: nil, email: email)
        reloadAccounts()
        exitDemo()
        return nil
    }

    /// Replace an added account's stored sign-in. A pasted access token is
    /// validated against the usage API; with only a refresh token, it is
    /// exchanged for a new access token. A blank refresh token keeps the stored
    /// one. Returns nil on success or a human error string.
    @MainActor
    func updateTokens(id: String, accessToken: String, refreshToken: String) async -> String? {
        let at = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let rt = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !at.isEmpty || !rt.isEmpty else { return "Paste an access token or a refresh token." }
        let token: String
        if at.isEmpty {
            do {
                token = try await accountStore.exchangeRefreshToken(rt, for: id)
            } catch {
                return Self.describePastedRenewal(error)
            }
        } else {
            do {
                _ = try await client.fetch(token: at)
            } catch {
                return "That token didn't work: \(Self.describe(error, usesClaudeCode: false))"
            }
            if rt.isEmpty {
                do {
                    try accountStore.replaceAccessToken(for: id, accessToken: at)
                } catch {
                    return Self.describe(error, usesClaudeCode: false)
                }
            } else {
                accountStore.replaceToken(for: id, accessToken: at, refreshToken: rt, expiresAt: nil)
            }
            token = at
        }
        if let profile = await client.fetchProfile(token: token) {
            if let email = profile.email { accountStore.setEmail(email, for: id) }
            if let anchor = profile.subscriptionCreatedAt { billingAnchors[id] = anchor }
        }
        if id == activeAccountID {
            account = accountStore.email(for: id)
            await refresh()
        }
        return nil
    }

    /// Builds a fresh QR pairing payload + backup code for the active
    /// account. Never cached — call again each time the sheet is shown.
    func buildPairing() -> (payload: PairingPayload?, backupCode: String?, errorText: String?) {
        guard !isDemo else { return (nil, nil, "Not available in the demo.") }
        do {
            let result = try PairingQR.build(accountStore: accountStore, account: activeAccount)
            return (result.payload, result.backupCode, nil)
        } catch let e as PairingQR.Error {
            switch e {
            case .noToken(let message): return (nil, nil, message)
            }
        } catch {
            return (nil, nil, Self.describe(error))
        }
    }

    func start() {
        notifier.requestPermission()
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { await self?.refresh() }
        }
    }

    /// `userInitiated` skips the wait that follows a failed sign-in renewal.
    @MainActor
    func refresh(userInitiated: Bool = false) async {
        if isDemo { return showDemoData(now: Date()) }
        if isRefreshing || hasNoAccounts { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await LaunchdHandover.waitUntilSettled()
        // The demo can start at any await below; from then on nothing more is sent or saved.
        guard !isDemo else { return }
        let id = activeAccountID
        if userInitiated { accountStore.allowImmediateRenewal(for: id) }
        if account == nil || billingAnchors[id] == nil {
            if let token = try? await accountStore.resolveToken(for: id), !isDemo,
               let profile = await client.fetchProfile(token: token), !isDemo {
                if let a = profile.email {
                    account = a; accountStore.setEmail(a, for: id)
                }
                if let anchor = profile.subscriptionCreatedAt { billingAnchors[id] = anchor }
            }
        }
        guard !isDemo else { return }
        let now = Date()
        do {
            var snap: UsageSnapshot
            do {
                let token = try await accountStore.resolveToken(for: id)
                guard !isDemo else { return }
                snap = try await client.fetch(token: token)
            } catch UsageClient.Error.unauthorized where id != Account.primaryID {
                // The token was rejected before its stored expiry (revoked, or
                // rotated by another client). Renew once before giving up.
                guard !isDemo else { return }
                let token = try await accountStore.resolveToken(for: id, forceRefresh: true)
                guard !isDemo else { return }
                snap = try await client.fetch(token: token)
            }
            // Guard against a stale switch: only apply if still the active account.
            guard id == activeAccountID, !isDemo else { return }
            if paceScale != 1 {
                snap = UsageSnapshot(fetchedAt: snap.fetchedAt,
                                     limits: snap.limits.map { l in
                                        var m = l; m.percent = min(100, l.percent * paceScale); return m },
                                     extraUsage: snap.extraUsage)
            }
            lastError = nil
            needsSignIn = false
            primaryIsMissing = false
            staleNotified = false
            lastGoodAt = now
            if let data = try? JSONEncoder.usage.encode(snap) { defaults.set(data, forKey: cacheKey(id)) }
            history(for: id).append(snapshot: snap)
            planNotifications(new: snap, previous: snapshots[id], now: now)
            snapshots[id] = snap
            rebuild(from: snap, now: now)
        } catch {
            guard id == activeAccountID, !isDemo else { return }
            let usesClaudeCode = id == Account.primaryID
            primaryIsMissing = error as? AccountStore.TokenError == .primaryUnavailable
            lastError = Self.describe(error, usesClaudeCode: usesClaudeCode)
            needsSignIn = !usesClaudeCode && Self.requiresSignIn(error)
            if let good = lastGoodAt, now.timeIntervalSince(good) > 2 * 3600, !staleNotified {
                staleNotified = true
                notifier.post(id: "stale", title: "Claude Usage Trend Tracker data is stale",
                              body: staleBody(usesClaudeCode: usesClaudeCode))
            }
            if let snap = snapshots[id] { rebuild(from: snap, now: now) }
        }
    }

    private func staleBody(usesClaudeCode: Bool) -> String {
        #if !APPSTORE
        if usesClaudeCode {
            return "Open Claude Code once so it refreshes your sign-in, then Claude Usage Trend Tracker will catch up."
        }
        #endif
        return needsSignIn
            ? "Your Claude sign-in stopped working. Open Claude Usage Trend Tracker and sign in again to resume updates."
            : "\(lastError ?? "Usage could not be read.") Claude Usage Trend Tracker will keep trying."
    }

    private func rebuild(from snap: UsageSnapshot, store: HistoryStore? = nil, now: Date) {
        let store = store ?? history(for: activeAccountID)
        buckets = snap.limits.map { l in
            let id = l.scopeDisplayName.map { "\(l.kind)|\($0)" } ?? l.kind
            let proj = PaceMath.project(percent: l.percent, kind: l.kind, resetsAt: l.resetsAt, now: now)
            let samples = store.samples(for: id)
            return BucketView(id: id, kind: l.kind, scope: l.scopeDisplayName, title: Self.title(for: l), percent: l.percent, resetsAt: l.resetsAt,
                              projection: proj,
                              trend: PaceMath.trend(samples: samples, kind: l.kind, now: now),
                              severity: PaceMath.severity(percent: l.percent, projection: proj),
                              samples: samples.sorted { $0.0 < $1.0 }.suffix(48).map(\.1),
                              isPrimary: l.kind == "weekly_all")
        }
        extraUsage = snap.extraUsage
        if let w = buckets.first(where: { $0.kind == "weekly_all" }) { lastWeeklyPercent = w.percent }
    }

    private func planNotifications(new: UsageSnapshot, previous: UsageSnapshot?, now: Date) {
        func toBuckets(_ s: UsageSnapshot) -> [NotificationPlanner.Bucket] {
            s.limits.map { .init(kind: $0.kind, title: Self.title(for: $0), percent: $0.percent, resetsAt: $0.resetsAt) }
        }
        let armed = Set(defaults.stringArray(forKey: "armedNotifications") ?? [])
        var settings = NotificationPlanner.Settings()
        settings.notifyResetForWeekly = notifyWeeklyReset
        settings.notifyResetForSession = notifySessionReset
        let result = NotificationPlanner.plan(now: now, buckets: toBuckets(new),
                                              previous: previous.map(toBuckets) ?? [],
                                              armed: armed, settings: settings)
        for n in result.send { notifier.post(id: n.key, title: n.title, body: n.body) }
        defaults.set(Array(result.armed), forKey: "armedNotifications")
    }

    static func title(for l: UsageLimit) -> String {
        switch l.kind {
        case "session": return "5-hour session"
        case "weekly_all": return "Week · all models"
        case "weekly_scoped": return "Week · \(l.scopeDisplayName ?? "scoped")"
        default: return l.kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Whether an added account's failure can only be fixed by signing in again.
    static func requiresSignIn(_ error: Error) -> Bool {
        switch error {
        case AccountStore.TokenError.noToken, AccountStore.TokenError.signInExpired,
             UsageClient.Error.unauthorized: return true
        default: return false
        }
    }

    /// Why a pasted refresh token wasn't accepted. It isn't kept, so unlike
    /// `describe` this never promises an automatic retry.
    static func describePastedRenewal(_ error: Error) -> String {
        switch error {
        case AccountStore.TokenError.signInExpired: return "That refresh token didn't work."
        case AccountStore.TokenError.renewalUnavailable(429):
            return "Anthropic is rate limiting sign-in renewal. Your token wasn't saved. Try again in a few minutes."
        case AccountStore.TokenError.renewalUnavailable(let code):
            return "Sign-in renewal failed (HTTP \(code)). Your token wasn't saved. Try again in a few minutes."
        case AccountStore.TokenError.renewalOffline:
            return "No network. Your token wasn't saved. Try again when you're back online."
        default: return describe(error, usesClaudeCode: false)
        }
    }

    #if APPSTORE
    /// This build has no primary account; the user's own sign-in is the only kind.
    static let primaryUnavailableMessage = "Not signed in. Sign in with Claude in Settings."
    #else
    static let primaryUnavailableMessage = "Claude Code sign-in not found in Keychain."
    #endif

    /// `usesClaudeCode` is true for the primary account, whose token comes from
    /// Claude Code's Keychain item; added accounts hold their own sign-in, so
    /// "open Claude Code" would not fix them.
    static func describe(_ error: Error, usesClaudeCode: Bool = true) -> String {
        if let e = error as? AccountStore.TokenError {
            switch e {
            case .primaryUnavailable: return primaryUnavailableMessage
            case .noToken, .signInExpired: return "Sign-in expired. Sign in again to resume updates."
            case .keychainUnreadable: return "Keychain could not be read. Unlock it or allow access, then click Retry."
            case .renewalUnavailable(429): return "Anthropic is rate limiting sign-in renewal. Retrying automatically."
            case .renewalUnavailable(let code): return "Sign-in renewal failed (HTTP \(code)). Retrying automatically."
            case .renewalOffline: return "No network."
            }
        }
        #if !APPSTORE
        if let e = error as? CredentialStore.Error {
            switch e {
            case .notFound: return primaryUnavailableMessage
            case .accessDenied: return "Keychain access denied. Click Retry and choose Always Allow."
            case .malformed: return "Claude Code credential could not be read."
            }
        }
        #endif
        if let e = error as? UsageClient.Error {
            switch e {
            case .unauthorized:
                #if !APPSTORE
                if usesClaudeCode { return "Sign-in expired. Open Claude Code to refresh it." }
                #endif
                return "Sign-in expired — sign in again to resume updates."
            case .http(let code): return "Anthropic returned HTTP \(code)."
            case .transport: return "No network."
            }
        }
        return error.localizedDescription
    }
}

/// 7-day ring buffer of (date, bucketId, percent) in Application Support.
final class HistoryStore {
    struct Sample: Codable { let t: Date; let id: String; let p: Double }
    private var samples: [Sample] = []
    /// Nil for the demo's history, which is never written.
    private let url: URL?
    private let keep: TimeInterval = 7 * 24 * 3600

    init(directory: URL? = nil, filename: String = "history.json") {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Claude Usage Trend Tracker", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(filename)
        self.url = url
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder.usage.decode([Sample].self, from: d) { samples = s }
    }

    /// In memory only.
    init(samples: [Sample]) {
        self.samples = samples
        url = nil
    }

    func append(snapshot: UsageSnapshot) {
        let cutoff = snapshot.fetchedAt.addingTimeInterval(-keep)
        samples.removeAll { $0.t < cutoff }
        for l in snapshot.limits {
            let id = l.scopeDisplayName.map { "\(l.kind)|\($0)" } ?? l.kind
            samples.append(Sample(t: snapshot.fetchedAt, id: id, p: l.percent))
        }
        if let url, let d = try? JSONEncoder.usage.encode(samples) { try? d.write(to: url, options: .atomic) }
    }

    func samples(for id: String) -> [(Date, Double)] {
        samples.filter { $0.id == id }.map { ($0.t, $0.p) }
    }
}

extension JSONDecoder {
    static var usage: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
extension JSONEncoder {
    static var usage: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}
