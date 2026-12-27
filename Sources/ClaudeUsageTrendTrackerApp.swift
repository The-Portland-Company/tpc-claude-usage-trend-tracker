import SwiftUI

/// Keeps the menu-bar agent resident. Without this, macOS treats an idle
/// `LSUIElement` app with no open windows as eligible for sudden/automatic
/// termination and quietly kills it after a while — no crash report, the icon
/// just vanishes. We opt out of both and hold a background activity assertion
/// so App Nap can't suspend the poll timer into oblivion.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hosting unit tests: handing over to launchd would exit before they run,
        // and would re-point the installed app's launch agent at this build.
        if ResidentAgent.isTestHost { return }
        // Move an existing login-item registration onto the bundled launch agent,
        // which relaunches us if macOS kills the app mid-session. One-time, no-ops after.
        LaunchAtLogin.migrateFromLoginItem()
        ProcessInfo.processInfo.disableSuddenTermination()
        ProcessInfo.processInfo.disableAutomaticTermination("Menu bar agent must stay resident to track usage")
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.background, .suddenTerminationDisabled, .automaticTerminationDisabled],
            reason: "Continuous Claude usage polling")
        // Does nothing unless the user has launch at login on. If they do, reaching here
        // as a hand-opened copy means launchd is not running the app: the single-instance
        // lock was free, so either the user quit it earlier or the registered job can no
        // longer spawn — which is what happens after an update replaces the bundle launchd
        // recorded. Either way, re-register against the bundle on disk, and step aside
        // only once launchd's copy is seen running. If it never is, this copy stays.
        LaunchdHandover(system: LaunchAtLogin.handoverSystem).start { outcome in
            if outcome.shouldExit { exit(0) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct ClaudeUsageTrendTrackerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: UsageModel
    @State private var started = false
    /// Owned here, not by a view: the popover closes as soon as the sign-in window takes
    /// focus, and a sign-in under way has to outlive it.
    @StateObject private var oauth = OAuthController()

    init() {
        // Must run before anything touches `URLSession.shared` — it snapshots
        // `URLCache.shared` on first use, and UsageModel builds a UsageClient off it.
        if !ResidentAgent.isTestHost { ResidentAgent.exitIfAlreadyRunning() }
        ResidentAgent.disableURLCache()
        _model = State(initialValue: UsageModel())
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model, oauth: oauth)
                .task {
                    if !started { started = true; model.start() }
                }
        } label: {
            MenuBarLabelView(items: model.menuBarItems, style: model.menuBarStyle, outdated: model.isOutdated)
        }
        .menuBarExtraStyle(.window)

        Window("Settings", id: "settings") {
            SettingsView(model: model, oauth: oauth)
        }
        .windowResizability(.contentSize)
    }
}
