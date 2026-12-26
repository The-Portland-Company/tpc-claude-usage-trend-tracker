import Foundation
import ServiceManagement

/// Moves the resident role from a hand-opened copy to the copy launchd runs.
///
/// Registering the agent does not prove launchd can start it: right after an update
/// replaces the bundle, `register()` can succeed while every spawn fails with
/// `EX_CONFIG`. So this copy keeps running until launchd's copy reports in through
/// `ResidentAgent.isLaunchdCopyRunning`, and stays for good if it never does.
@MainActor
final class LaunchdHandover {
    enum Outcome: Equatable {
        /// Nothing to hand over; the service was not touched.
        case notNeeded
        /// launchd's copy is running, so this one can go.
        case confirmed
        /// Not confirmed in time. This copy holds the single-instance lock and stays.
        case stayed
        /// Another running copy holds the single-instance lock, so this one is a duplicate.
        case duplicate

        var shouldExit: Bool { self == .confirmed || self == .duplicate }
    }

    /// Everything that decides what this launch has to do about the agent.
    struct Preconditions {
        var isTestHost = false
        var isLaunchdCopy = false
        /// The agent has been registered automatically once before. Only tells us
        /// something on installs older than `savedChoice`.
        var autoRegistered = false
        /// Whether the user wants launch at login, once that has been recorded.
        var savedChoice: Bool?
        var status: SMAppService.Status

        /// With nothing recorded, on for a fresh install; after that, whatever the agent
        /// is now, since an unregistered one was turned off by the user.
        var wantsLaunchAtLogin: Bool { savedChoice ?? (!autoRegistered || status == .enabled) }

        /// Reached only when no other copy holds the single-instance lock, so launchd is
        /// *not* running the app and something has to put that right, unless the user
        /// turned launch at login off here or in System Settings (`.requiresApproval`).
        var shouldHandOver: Bool {
            !isTestHost && !isLaunchdCopy && wantsLaunchAtLogin && status != .requiresApproval
        }

        /// Turned off, but the app quit before the agent was unregistered.
        var shouldFinishTurningOff: Bool {
            !isTestHost && !wantsLaunchAtLogin && status == .enabled
        }
    }

    /// The outside world, replaceable in tests so they never reach the real launchd.
    struct System {
        var preconditions: () -> Preconditions
        var saveChoice: (Bool) -> Void
        /// Returns once unregistration has completed, however long that takes.
        var unregister: () async throws -> Void
        var register: () throws -> Void
        var isLaunchdCopyRunning: () -> Bool
        var releaseLock: () -> Void
        /// Returns false when another running copy holds the lock.
        var reacquireLock: () -> Bool
        var sleep: (TimeInterval) async -> Void
    }

    static let maxAttempts = 3
    static let unregisterTimeout: TimeInterval = 5
    static let confirmationTimeout: TimeInterval = 5
    static let pollInterval: TimeInterval = 0.25
    /// Pause between unregistering and registering on a retry. Turning the toggle off,
    /// waiting about this long and turning it on is what recovered a stuck agent by hand.
    static let retryDelay: TimeInterval = 3

    /// The handover that owns the agent's registration, if any. Outlives `run()` while an
    /// unregistration is outstanding, so nothing registers a job its late completion
    /// would remove.
    private(set) static var current: LaunchdHandover?
    /// Posted when `current` is done and the toggle can show the real state again.
    static let didEnd = Notification.Name("LaunchdHandoverDidEnd")

    private let system: System
    private var task: Task<Void, Never>?
    private var isUnregistering = false
    private var unregisterError: Error?
    /// Set when `run()` ended first: finishes the job once unregistration completes.
    private var whenUnregistered: (() -> Void)?

    init(system: System) {
        self.system = system
    }

    /// The user's choice, read afresh at every step so a change mid-handover counts, and
    /// saved at once so quitting right after it does not lose it.
    var wantsLaunchAtLogin: Bool {
        get { system.preconditions().wantsLaunchAtLogin }
        set { system.saveChoice(newValue) }
    }
    private var status: SMAppService.Status { system.preconditions().status }

    private var isNeeded: Bool {
        let now = system.preconditions()
        return now.shouldHandOver || now.shouldFinishTurningOff
    }

    /// Runs in the background so this copy works normally meanwhile. `completion` can be
    /// called a second time, with `.duplicate`, if that only became clear later.
    func start(completion: @escaping @MainActor (Outcome) -> Void) {
        guard isNeeded else { return completion(.notNeeded) }
        Self.current = self
        task = Task {
            let outcome = await run()
            if isUnregistering {
                whenUnregistered = { [self] in
                    let isAlone = system.reacquireLock()
                    if isAlone { restoreRegistration() }
                    end()
                    if !isAlone { completion(.duplicate) }
                }
            } else {
                end()
            }
            completion(outcome)
        }
    }

    private func end() {
        whenUnregistered = nil
        Self.current = nil
        NotificationCenter.default.post(name: Self.didEnd, object: nil)
    }

    /// Returns when no other copy is about to take over. Two copies overlap briefly during
    /// a handover, and both renewing the same single-use refresh token would sign the
    /// user out.
    static func waitUntilSettled() async {
        await current?.task?.value
    }

    func run() async -> Outcome {
        guard isNeeded else { return .notNeeded }
        if system.preconditions().shouldHandOver {
            // Record it before the agent's status stops reflecting it.
            wantsLaunchAtLogin = true
            // Drop the lock before registering, or launchd's copy finds it held and exits.
            system.releaseLock()
            for attempt in 1...Self.maxAttempts where wantsLaunchAtLogin {
                // Do not unregister, and so kill, a copy that showed up late.
                if attempt > 1, !isUnregistering, system.isLaunchdCopyRunning() { return .confirmed }
                if await register(isRetry: attempt > 1), await launchdCopyAppears() { return .confirmed }
                // Turned off in System Settings: only the user can change that.
                if status == .requiresApproval { break }
            }
        }
        if !wantsLaunchAtLogin && status == .enabled { _ = await unregister() }

        let outcome = await takeLock()
        if outcome == .stayed { restoreRegistration() }
        return outcome
    }

    /// Decides whether this copy is the one that stays. Another holder of the lock only
    /// counts once no unregistration of ours can still kill it.
    private func takeLock() async -> Outcome {
        for _ in 0..<Int(Self.unregisterTimeout / Self.pollInterval) {
            if system.reacquireLock() { return .stayed }
            guard isUnregistering else { return .duplicate }
            await system.sleep(Self.pollInterval)
        }
        return system.reacquireLock() || isUnregistering ? .stayed : .duplicate
    }

    /// Leaves the agent registered for the next login when the user wants it, such as
    /// after turning it off and back on while it was being unregistered.
    private func restoreRegistration() {
        guard wantsLaunchAtLogin, !isUnregistering,
              status != .enabled, status != .requiresApproval else { return }
        try? system.register()
    }

    /// One registration against the bundle on disk. `register()` does nothing useful while
    /// the service is enabled, so an enabled one is unregistered first, to completion.
    private func register(isRetry: Bool) async -> Bool {
        // An unregistration still outstanding from the last attempt counts whatever the
        // status says, which can already read as not registered.
        if isUnregistering || status == .enabled {
            guard await unregister() else { return false }
        }
        if isRetry && wantsLaunchAtLogin { await system.sleep(Self.retryDelay) }
        guard wantsLaunchAtLogin else { return false }
        do {
            try system.register()
            return true
        } catch {
            return false
        }
    }

    /// Unregisters, or keeps waiting for the unregistration already under way. Returns
    /// false if it failed or is still outstanding after `unregisterTimeout`.
    private func unregister() async -> Bool {
        if !isUnregistering {
            isUnregistering = true
            unregisterError = nil
            Task {
                do { try await system.unregister() } catch { unregisterError = error }
                isUnregistering = false
                whenUnregistered?()
            }
        }
        for _ in 0..<Int(Self.unregisterTimeout / Self.pollInterval) where isUnregistering {
            await system.sleep(Self.pollInterval)
        }
        return !isUnregistering && unregisterError == nil
    }

    private func launchdCopyAppears() async -> Bool {
        for _ in 0..<Int(Self.confirmationTimeout / Self.pollInterval) {
            guard wantsLaunchAtLogin else { return false }
            if system.isLaunchdCopyRunning() { return true }
            await system.sleep(Self.pollInterval)
        }
        return wantsLaunchAtLogin && system.isLaunchdCopyRunning()
    }
}
