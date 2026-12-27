import ServiceManagement
import XCTest
@testable import ClaudeUsageTrendTracker

/// Stands in for launchd, the lock and the clock. Records what the handover did.
@MainActor
private final class FakeLaunchd {
    struct Failure: Error {}

    var preconditions = LaunchdHandover.Preconditions(status: .enabled)
    var status = SMAppService.Status.enabled { didSet { preconditions.status = status } }
    var log: [String] = []
    var slept: TimeInterval = 0
    var registrations = 0
    var lockHeldElsewhere = false
    var registerFails = false
    var unregisterFails = false
    /// Status reads as unregistered, but the completion waits for `finishUnregister`.
    var unregisterHangs = false
    var unregistrations = 0
    private var hung: CheckedContinuation<Void, Never>?
    func finishUnregister() { hung?.resume(); hung = nil }
    /// The registration whose job actually starts; nil when launchd never manages it.
    var spawnsOnRegistration: Int?
    var statusAfterRegister = SMAppService.Status.enabled
    var duringUnregister: () -> Void = {}
    var duringSleep: () -> Void = {}
    var copyRunning: (() -> Bool)?

    /// The app quit at this instant and was opened again: only what is saved survives.
    func relaunched() -> FakeLaunchd {
        let next = FakeLaunchd()
        next.preconditions = preconditions
        next.status = status
        next.spawnsOnRegistration = 1
        return next
    }

    var handover: LaunchdHandover {
        LaunchdHandover(system: .init(
            preconditions: { self.preconditions },
            saveChoice: { self.preconditions.savedChoice = $0 },
            unregister: {
                self.log.append("unregister began")
                self.unregistrations += 1
                self.duringUnregister()
                if self.unregisterHangs {
                    self.status = .notRegistered
                    await withCheckedContinuation { self.hung = $0 }
                }
                await Task.yield()
                if self.unregisterFails { throw Failure() }
                self.status = .notRegistered
                self.log.append("unregister finished")
            },
            register: {
                self.log.append("register")
                self.registrations += 1
                if self.registerFails { throw Failure() }
                self.status = self.statusAfterRegister
            },
            isLaunchdCopyRunning: { self.copyRunning?() ?? (self.status == .enabled && self.registrations == self.spawnsOnRegistration) },
            releaseLock: { self.log.append("release") },
            reacquireLock: { self.log.append("reacquire"); return !self.lockHeldElsewhere },
            sleep: { self.slept += $0; self.duringSleep(); await Task.yield() }))
    }
}

@MainActor
final class LaunchdHandoverTests: XCTestCase {
    private let launchd = FakeLaunchd()

    func testConfirmedHandsOverAfterUnregisterFinishes() async {
        launchd.spawnsOnRegistration = 1
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertTrue(outcome.shouldExit)
        XCTAssertEqual(launchd.log, ["release", "unregister began", "unregister finished", "register"])
        XCTAssertEqual(launchd.preconditions.savedChoice, true)
    }

    func testFreshInstallNeverRegistersOrExits() async {
        for status in [SMAppService.Status.notRegistered, .notFound] {
            launchd.status = status
            XCTAssertFalse(launchd.preconditions.wantsLaunchAtLogin)
            var outcomes: [LaunchdHandover.Outcome] = []
            launchd.handover.start { outcomes.append($0) }
            XCTAssertEqual(outcomes, [.notNeeded])
            XCTAssertFalse(outcomes.contains { $0.shouldExit })
            XCTAssertNil(LaunchdHandover.current)
        }
        XCTAssertEqual(launchd.log, [])
        XCTAssertNil(launchd.preconditions.savedChoice, "nothing was chosen")
    }

    func testChosenButUnregisteredAgentRegistersWithoutUnregistering() async {
        launchd.preconditions.savedChoice = true
        launchd.status = .notRegistered
        launchd.spawnsOnRegistration = 1
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(launchd.log, ["release", "register"])
        XCTAssertEqual(launchd.preconditions.savedChoice, true)
    }

    func testRetryRecoversWhenTheFirstRegistrationNeverSpawns() async {
        launchd.spawnsOnRegistration = 2
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(launchd.registrations, 2)
    }

    func testTimedOutStaysWithTheLockAfterBoundedRetries() async {
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .stayed)
        XCTAssertFalse(outcome.shouldExit)
        XCTAssertEqual(launchd.registrations, LaunchdHandover.maxAttempts)
        XCTAssertEqual(launchd.log.last, "reacquire")
        // Confirming and pausing take 21 s; waiting for unregistration adds at most 5 s a try.
        XCTAssertGreaterThanOrEqual(launchd.slept, 21)
        XCTAssertLessThanOrEqual(launchd.slept, 36)
        XCTAssertEqual(launchd.status, .enabled, "launch at login stays on for the next login")
    }

    func testTimedOutExitsWhenAnotherCopyHoldsTheLock() async {
        launchd.lockHeldElsewhere = true
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .duplicate)
        XCTAssertTrue(outcome.shouldExit)
    }

    func testRegistrationFailureStaysAndIsRetriedNextLaunch() async {
        launchd.registerFails = true
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .stayed)
        XCTAssertGreaterThanOrEqual(launchd.registrations, LaunchdHandover.maxAttempts)
        XCTAssertLessThanOrEqual(launchd.registrations, LaunchdHandover.maxAttempts + 1)
        XCTAssertTrue(launchd.preconditions.shouldHandOver, "a failure must not read as the user's choice")
    }

    func testNeverRegistersWhenUnregistrationDoesNotComplete() async {
        launchd.unregisterFails = true
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .stayed)
        XCTAssertEqual(launchd.registrations, 0)
    }

    func testNeverRegistersWhileAnUnregistrationIsOutstanding() async {
        launchd.unregisterHangs = true
        var outcome: LaunchdHandover.Outcome?
        launchd.handover.start { outcome = $0 }
        await LaunchdHandover.waitUntilSettled()
        XCTAssertEqual(outcome, .stayed)
        XCTAssertEqual(launchd.unregistrations, 1, "keeps waiting for the one under way")
        XCTAssertEqual(launchd.registrations, 0)
        XCTAssertLessThanOrEqual(launchd.slept, 36)
        XCTAssertTrue(launchd.preconditions.shouldHandOver, "the next launch tries again")
        // The toggle must not register over it either.
        XCTAssertNotNil(LaunchdHandover.current)
        if LaunchdHandover.current != nil { XCTAssertNil(LaunchAtLogin.set(true)) }
        XCTAssertEqual(launchd.registrations, 0)

        await finishUnregister()
        XCTAssertEqual(launchd.registrations, 1, "restored once it is safe")
    }

    func testRegistersOnceALateUnregistrationCompletes() async {
        launchd.unregisterHangs = true
        launchd.spawnsOnRegistration = 1
        launchd.duringSleep = { [launchd] in
            if launchd.slept > LaunchdHandover.unregisterTimeout + 1 { launchd.finishUnregister() }
        }
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(launchd.log, ["release", "unregister began", "unregister finished", "register"])
    }

    func testStopsWhenApprovalIsNeeded() async {
        launchd.statusAfterRegister = .requiresApproval
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .stayed)
        XCTAssertEqual(launchd.registrations, 1)
        XCTAssertFalse(launchd.preconditions.shouldHandOver)
    }

    func testLaunchAtLoginOffTouchesNothing() async {
        for status in [SMAppService.Status.notRegistered, .requiresApproval, .notFound] {
            launchd.status = status
            let outcome = await launchd.handover.run()
            XCTAssertEqual(outcome, .notNeeded)
        }
        XCTAssertEqual(launchd.log, [])
    }

    func testTestHostTouchesNothing() async {
        launchd.preconditions.isTestHost = true
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertFalse(outcome.shouldExit)
        XCTAssertEqual(launchd.log, [])
        XCTAssertTrue(ResidentAgent.isTestHost)
    }

    func testLaunchdCopyNeverHandsOver() async {
        launchd.preconditions.isLaunchdCopy = true
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertEqual(launchd.log, [])
    }

    func testTurningOffWhileWaitingUnregistersAndStays() async {
        let handover = launchd.handover
        launchd.duringSleep = { [launchd] in
            if launchd.registrations > 0 { handover.wantsLaunchAtLogin = false }
        }
        let outcome = await handover.run()
        XCTAssertEqual(outcome, .stayed)
        XCTAssertEqual(launchd.registrations, 1)
        XCTAssertEqual(launchd.status, .notRegistered)
        XCTAssertFalse(launchd.preconditions.shouldHandOver)
    }

    func testTurningOffDuringUnregisterIsNotReRegistered() async {
        let handover = launchd.handover
        launchd.duringUnregister = { handover.wantsLaunchAtLogin = false }
        let outcome = await handover.run()
        XCTAssertEqual(outcome, .stayed)
        XCTAssertEqual(launchd.registrations, 0)
        XCTAssertFalse(launchd.preconditions.shouldHandOver)
    }

    func testToggleDuringAHandoverIsRoutedToItAndWaitersSeeItSettle() async {
        let handover = launchd.handover
        var outcome: LaunchdHandover.Outcome?
        handover.start { outcome = $0 }
        XCTAssertTrue(LaunchAtLogin.isEnabled)
        XCTAssertNil(LaunchAtLogin.set(false))
        XCTAssertFalse(handover.wantsLaunchAtLogin)
        await LaunchdHandover.waitUntilSettled()
        XCTAssertEqual(outcome, .stayed)
        XCTAssertNil(LaunchdHandover.current)
    }

    // MARK: The user's choice survives quitting

    private enum Phase: CaseIterable { case beforeUnregister, stalledUnregister, pause, confirming }

    private func finishUnregister() async {
        launchd.finishUnregister()
        for _ in 0..<100 where LaunchdHandover.current != nil { await Task.yield() }
        XCTAssertNil(LaunchdHandover.current)
    }

    /// Starts a handover on a fresh launchd and uses the toggle once it reaches `phase`.
    /// Returns what a relaunch at that instant would find.
    private func use(_ choices: [Bool], in phase: Phase) async -> (launchd: FakeLaunchd, relaunch: FakeLaunchd?) {
        let launchd = FakeLaunchd()
        var relaunch: FakeLaunchd?
        let useToggle = {
            guard relaunch == nil, LaunchdHandover.current != nil else { return }
            for choice in choices { XCTAssertNil(LaunchAtLogin.set(choice)) }
            relaunch = launchd.relaunched()
        }
        launchd.unregisterHangs = phase == .stalledUnregister
        launchd.duringSleep = {
            switch phase {
            case .beforeUnregister: break
            case .stalledUnregister: if launchd.slept > 2 { useToggle() }
            case .pause: if launchd.registrations == 1 && launchd.status == .notRegistered { useToggle() }
            case .confirming: if launchd.registrations == 1 && launchd.status == .enabled { useToggle() }
            }
        }
        launchd.handover.start { _ in }
        if phase == .beforeUnregister {
            XCTAssertEqual(launchd.unregistrations, 0)
            useToggle()
        }
        await LaunchdHandover.waitUntilSettled()
        launchd.finishUnregister()
        for _ in 0..<100 where LaunchdHandover.current != nil { await Task.yield() }
        XCTAssertNil(LaunchdHandover.current)
        return (launchd, relaunch)
    }

    func testTurningOffInAnyPhaseSurvivesQuitting() async throws {
        for phase in Phase.allCases {
            let (launchd, relaunched) = await use([false], in: phase)
            let relaunch = try XCTUnwrap(relaunched, "\(phase) not reached")
            XCTAssertFalse(relaunch.preconditions.shouldHandOver, "\(phase)")
            let outcome = await relaunch.handover.run()
            XCTAssertFalse(outcome.shouldExit, "\(phase)")
            XCTAssertEqual(relaunch.registrations, 0, "\(phase)")
            XCTAssertEqual(relaunch.status, .notRegistered, "\(phase)")
            // And had it not quit:
            XCTAssertEqual(launchd.status, .notRegistered, "\(phase)")
        }
    }

    func testTurningOffThenOnInAnyPhaseIsRestored() async throws {
        for phase in Phase.allCases {
            let (launchd, relaunched) = await use([false, true], in: phase)
            let relaunch = try XCTUnwrap(relaunched, "\(phase) not reached")
            XCTAssertTrue(relaunch.preconditions.shouldHandOver, "\(phase)")
            let outcome = await relaunch.handover.run()
            XCTAssertEqual(outcome, .confirmed, "\(phase)")
            XCTAssertEqual(launchd.status, .enabled, "\(phase)")
        }
    }

    func testOffThenLaterOnDuringAStalledUnregisterIsRestored() async {
        launchd.unregisterHangs = true
        launchd.handover.start { _ in }
        await Task.yield()
        XCTAssertNil(LaunchAtLogin.set(false))
        await LaunchdHandover.waitUntilSettled()
        guard LaunchdHandover.current != nil else { return XCTFail("still outstanding") }
        XCTAssertFalse(LaunchAtLogin.isEnabled)
        XCTAssertNil(LaunchAtLogin.set(true))
        XCTAssertTrue(LaunchAtLogin.isEnabled)
        await finishUnregister()
        XCTAssertEqual(launchd.status, .enabled)
    }

    func testNoSavedChoiceKeepsTheCurrentSetting() {
        func wants(_ status: SMAppService.Status) -> Bool {
            LaunchdHandover.Preconditions(status: status).shouldHandOver
        }
        XCTAssertTrue(wants(.enabled), "on in an older build")
        XCTAssertFalse(wants(.notRegistered), "fresh install, or turned off in an older build")
        XCTAssertFalse(wants(.notFound), "fresh install")
        XCTAssertFalse(wants(.requiresApproval))
    }

    func testSavedChoiceWinsOverTheAgentsStatus() {
        for status in [SMAppService.Status.enabled, .notRegistered, .notFound] {
            for choice in [true, false] {
                let now = LaunchdHandover.Preconditions(savedChoice: choice, status: status)
                XCTAssertEqual(now.wantsLaunchAtLogin, choice, "\(status)")
                XCTAssertEqual(now.shouldHandOver, choice, "\(status)")
            }
        }
    }

    func testTurnedOffInSystemSettingsTouchesNothing() async {
        launchd.status = .requiresApproval
        for choice in [nil, true, false] {
            launchd.preconditions.savedChoice = choice
            let outcome = await launchd.handover.run()
            XCTAssertEqual(outcome, .notNeeded)
            XCTAssertEqual(launchd.preconditions.savedChoice, choice)
        }
        XCTAssertEqual(launchd.log, [])
    }

    // MARK: Another copy while unregistering

    func testWaitsForTheLockWhileUnregistering() async {
        launchd.unregisterHangs = true
        launchd.lockHeldElsewhere = true
        // Completing kills the copy that held the lock.
        launchd.duringSleep = { [launchd] in
            guard launchd.log.contains("reacquire") else { return }
            launchd.lockHeldElsewhere = false
            launchd.finishUnregister()
        }
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .stayed)
    }

    func testDuplicateIsOnlyDecidedOnceUnregistrationCompletes() async {
        launchd.unregisterHangs = true
        launchd.lockHeldElsewhere = true
        var outcomes: [LaunchdHandover.Outcome] = []
        launchd.handover.start { outcomes.append($0) }
        await LaunchdHandover.waitUntilSettled()
        XCTAssertEqual(outcomes, [.stayed])
        await finishUnregister()
        XCTAssertEqual(outcomes, [.stayed, .duplicate])
        XCTAssertEqual(launchd.registrations, 0)
    }

    func testALateCopyIsNotUnregisteredByARetry() async {
        var checks = 0
        launchd.copyRunning = {
            checks += 1
            return checks > Int(LaunchdHandover.confirmationTimeout / LaunchdHandover.pollInterval) + 1
        }
        let outcome = await launchd.handover.run()
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(launchd.unregistrations, 1)
    }

    func testMarkerIsHeldOnlyWhileItsOwnerIsAlive() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(ResidentAgent.isLaunchdMarkerHeld(at: url))
        let fd = ResidentAgent.holdLaunchdMarker(at: url)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertTrue(ResidentAgent.isLaunchdMarkerHeld(at: url))
        close(fd)
        XCTAssertFalse(ResidentAgent.isLaunchdMarkerHeld(at: url), "a leftover file is not a running copy")
    }
}
