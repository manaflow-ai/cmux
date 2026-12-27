import AppKit
@testable import CmuxNextApp
@testable import CmuxNextOnboarding
import CmuxNextUpdater
import Foundation
import Testing

@MainActor
struct ClassicRestoreProgressCoordinatorTests {
    private func result(_ outcome: ClassicMigrationOutcome?, total: Int = 2) -> ClassicRestoreDisplay? {
        ClassicRestoreProgressCoordinator.conclusion(outcome, total: total, failure: "retry") { _ in "left in Classic" }
    }

    @Test func onlyTheConfirmedPlanCanShowSuccess() {
        let complete = result(.init(opened: ["workspace", "dock"]))
        #expect(complete?.restored == true)
        #expect(complete?.fraction == 1)
        #expect(complete?.notice == nil)
        #expect(result(.init(), total: 0) == nil)
        #expect(result(.init(opened: ["workspace"]))?.notice == "retry")
        #expect(result(.init(confirmed: false, opened: ["one", "two"]))?.restored == false)
    }

    @Test func partialAndThrownFailuresKeepTheRecoveryNotice() {
        let partial = result(.init(opened: ["workspace"], failures: ["dock": "failed"]))
        #expect(partial?.handled == 1)
        #expect(partial?.restored == false)
        #expect(partial?.notice == "retry")
        #expect(result(nil)?.notice == "retry")
        #expect(result(nil, total: 0)?.notice == "retry")
    }

    @Test func workLeftBehindIsReportedEvenWhenEveryWorkspaceOpened() {
        let summaries: [ClassicImportSummary] = [
            .init(leftCloudVMs: true), .init(leftSSH: true), .init(leftSSHScrollback: true), .init(leftTabs: true)
        ]
        for summary in summaries {
            let final = result(.init(summary: summary, opened: ["one", "two"]))
            #expect(final?.restored == false)
            #expect(final?.notice == "left in Classic")
        }
        let skipped = result(.init(summary: .init(leftCloudVMs: true)), total: 0)
        #expect(skipped?.notice == "left in Classic")
    }

    @Test func workLeftInClassicDoesNotGetAnAllHereMessage() {
        #expect(ClassicImportStrings.notice(.init(leftCloudVMs: true, alreadyHere: 1)) == ClassicImportStrings.cloudVMsStay)
        #expect(ClassicImportStrings.notice(.init(alreadyHere: 1)) == ClassicImportStrings.allHere)
    }

    @Test func backgroundLaunchDefersTheRestorePanel() {
        _ = NSApplication.shared
        let environment = AppEnvironment.current(["CMUX_NEXT_NO_ACTIVATE": "1"], arguments: ["cmux"])
        let services = AppServices(environment: environment)
        #expect(services.onboarding.classicRestoreProgress.waitingForWelcome)
    }

    /// A relaunch behind another app holds the progress for the welcome only when a welcome is due: a launch that
    /// finishes a cut-off restore after the welcome was seen shows it, and a failure, right away.
    @Test(arguments: [true, false]) func aRelaunchBehindWaitsOnlyForAWelcomeThatIsDue(due: Bool) {
        _ = NSApplication.shared
        var environment = AppEnvironment.current([:], arguments: ["cmux"])
        environment.relaunchBehind = UpdateRelaunchFocus(targetBuild: nil, recordedAt: .now, frontmostPID: nil, frontmostBundleID: nil)
        environment.showsClassicWelcome = due
        #expect(AppServices(environment: environment).onboarding.classicRestoreProgress.waitingForWelcome == due)
    }

    @Test func silentUpdateKeepsFailureUntilTheWelcomeIsVisible() {
        let coordinator = ClassicRestoreProgressCoordinator(
            waitingForWelcome: true, modal: { nil }, showPanel: { _ in Issue.record("Unexpected background panel") },
            updatePanel: { _ in Issue.record("Unexpected background update") }, dismissPanel: {})
        coordinator.publish(.init(fraction: 0, handled: 0, total: 2))
        coordinator.modalDidClose()
        coordinator.finish(nil, failure: "retry") { _ in "left in Classic" }
        let state = SetupModalState(model: OnboardingModel(services: MockOnboardingServices(), step: .makeItYours))
        defer { state.stop() }
        coordinator.welcomeDidOpen(in: state)
        #expect(state.classicRestoreProgress?.notice == "retry")
        #expect(!coordinator.waitingForWelcome)
    }

    /// The run ends before its last rows reach a sidebar: they show under a resting pointer too, then rows hold still.
    @Test func aRunFillsTheSidebarUntilItsLastRowsHadTimeToArrive() async {
        var now = ContinuousClock.now
        let coordinator = ClassicRestoreProgressCoordinator(modal: { nil }, showPanel: { _ in }, updatePanel: { _ in },
                                                            dismissPanel: {}, now: { now })
        #expect(!coordinator.fillsSidebar)
        await coordinator.restoring { #expect(coordinator.fillsSidebar) }
        #expect(!coordinator.isRestoring)
        #expect(coordinator.fillsSidebar)
        now += ClassicRestoreProgressCoordinator.lastRows + .seconds(1)
        #expect(!coordinator.fillsSidebar)
    }

    @Test func closingDuringTheFinalLedgerWriteDoesNotShowPrematureSuccessOrLoseTheFailure() {
        var shown: [Int] = []
        var dismissed = 0
        let coordinator = ClassicRestoreProgressCoordinator(
            modal: { nil }, showPanel: { shown.append($0.handled) }, updatePanel: { _ in },
            dismissPanel: { dismissed += 1 })
        coordinator.publish(.init(fraction: 0.5, handled: 1, total: 2))
        coordinator.publish(.init(fraction: 1, handled: 2, total: 2))
        coordinator.modalDidClose()
        #expect(shown == [1, 1])
        let issue = coordinator.finish(nil, failure: "retry") { _ in "left in Classic" }
        #expect(issue == "retry")
        #expect(dismissed == 1)
        coordinator.modalDidClose()
        #expect(shown == [1, 1])
    }
}
