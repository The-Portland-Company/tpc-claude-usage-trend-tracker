import Foundation
import ServiceManagement

/// Start-at-login, backed by a launch agent bundled at
/// `Contents/Library/LaunchAgents/com.theportlandcompany.ClaudeMeter.Relauncher.plist`.
///
/// This used to register `SMAppService.mainApp`. A login item only ever starts the
/// app at login, so when macOS killed us mid-session to reclaim our container cache
/// (see `ResidentAgent`) the icon stayed gone until the next login — which is exactly
/// how this read to the user: "it disappears every day."
///
/// A launch agent is owned by launchd, which notices the process died and starts it
/// again within a second. `KeepAlive/SuccessfulExit = false` scopes that to *abnormal*
/// exits only: a SIGKILL from cache_delete, a jetsam kill, or a crash all come back,
/// while choosing Quit exits 0 and stays quit.
enum LaunchAtLogin {
    private static let plistName = "com.theportlandcompany.ClaudeMeter.Relauncher.plist"

    private static var service: SMAppService { .agent(plistName: plistName) }

    @MainActor
    static var isEnabled: Bool {
        // A handover unregisters the agent for a moment; that is not the user's setting.
        if let handover = LaunchdHandover.current { return handover.wantsLaunchAtLogin }
        return savedChoice != false && service.status == .enabled
    }

    /// What the user last chose, or nil if that was never recorded. Kept apart from the
    /// agent's status, which also changes when a registration fails or is under way.
    private static var savedChoice: Bool? {
        UserDefaults.standard.object(forKey: choiceKey) as? Bool
    }

    private static func saveChoice(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: choiceKey)
        UserDefaults.standard.synchronize()   // the app may quit right after
    }

    /// Records the user's choice and applies it. Call only for a change the user made.
    /// Returns an error message on failure, nil on success.
    @MainActor
    @discardableResult
    static func set(_ enabled: Bool) -> String? {
        // A handover under way owns the registration and applies the choice itself.
        if let handover = LaunchdHandover.current {
            handover.wantsLaunchAtLogin = enabled
            return nil
        }
        saveChoice(enabled)
        do {
            if enabled {
                // Registering an already-registered agent throws; treat that as success.
                guard service.status != .enabled else { return nil }
                try service.register()
            } else {
                guard service.status == .enabled else { return nil }
                try service.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Written by builds up to 27; `choiceKey` replaces it.
    private static let autoRegisteredKey = "relauncherAutoRegistered"
    private static let choiceKey = "launchAtLoginChoice"

    /// True when *this* process is the copy launchd started from the bundled agent.
    ///
    /// launchd puts the job's label in `XPC_SERVICE_NAME`; a copy opened from Finder,
    /// the Dock or LaunchServices has no such variable. This is what tells the app
    /// whether the resident role is already filled or still has to be handed over.
    static var isLaunchdCopy: Bool {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == plistName.replacingOccurrences(of: ".plist", with: "")
    }

    /// Unregisters and waits until it has finished. ServiceManagement only promises that
    /// registering again is safe once this completion handler has run; the synchronous
    /// `unregister()` returns before the old job is gone. `LaunchdHandover` bounds the wait.
    private static func unregisterAndWait() async throws {
        let service = service
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            service.unregister { error in
                if let error, (error as NSError).code != kSMErrorJobNotFound {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// The real launchd, for `LaunchdHandover`.
    ///
    /// The handover re-registers even when the agent is already enabled: `register()` is
    /// then a no-op that does *not* refresh the executable launchd recorded the first
    /// time. After the app is replaced (a TestFlight or App Store update, or a move to a
    /// different folder) launchd would keep the old one, fail to spawn with `EX_CONFIG`,
    /// and stop protecting the app while `status` still reads `.enabled`.
    @MainActor
    static var handoverSystem: LaunchdHandover.System {
        .init(
            preconditions: {
                .init(isTestHost: ResidentAgent.isTestHost,
                      isLaunchdCopy: isLaunchdCopy,
                      autoRegistered: UserDefaults.standard.bool(forKey: autoRegisteredKey),
                      savedChoice: savedChoice,
                      status: service.status)
            },
            saveChoice: { saveChoice($0) },
            unregister: { try await unregisterAndWait() },
            register: { try service.register() },
            isLaunchdCopyRunning: { ResidentAgent.isLaunchdCopyRunning() },
            releaseLock: { ResidentAgent.releaseInstanceLock() },
            reacquireLock: { ResidentAgent.reacquireInstanceLock() },
            sleep: { try? await Task.sleep(for: .seconds($0)) })
    }

    /// One-time move off the old login-item registration. Without this, a user who
    /// upgrades keeps the `mainApp` login item *and* gains the agent, and both fire at
    /// login — two copies of the app, two menu bar icons.
    ///
    /// Carries the old setting across: if the login item was on, the agent goes on.
    @MainActor
    static func migrateFromLoginItem() {
        let hadLoginItem = SMAppService.mainApp.status == .enabled
        if hadLoginItem {
            try? SMAppService.mainApp.unregister()
        }
        if hadLoginItem && savedChoice != false
            && service.status != .enabled && service.status != .requiresApproval {
            set(true)
        }
    }
}
