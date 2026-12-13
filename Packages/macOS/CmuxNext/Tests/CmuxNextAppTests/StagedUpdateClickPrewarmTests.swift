import CmuxNextTestSupport
@testable import CmuxNextUpdater
import Foundation
import Testing

/// Restart to Update installs at once, whatever the staged build's pre-warm is doing (#66176, Leo 2026-11-29:
/// "restart to update is sometimes unresponsive/i click and it doesnt seem to do anything"; "go restart to update
/// asap"). Until then the click waited up to 3 s for the pre-warm (#43965); the install now stops a pre-warm that
/// still runs before Sparkle moves the staged copy (cmux#63767).
@MainActor @Suite(.serialized) struct StagedUpdateClickPrewarmTests {
    /// A click while the staged build's pre-warm runs installs at once: the pre-warm is still running when the
    /// install goes to Sparkle, and nothing logs a wait for it.
    @Test func aClickWhileThePrewarmRunsInstallsAtOnce() async throws {
        let (h, installs, open) = StagedUpdatePrewarmTests.clickHarness()
        defer { open.finish() }
        h.updater.followStagedUpdate(.ready(version: "4.0.0"))
        #expect(h.updater.log.recent.contains("launch pre-warm of 400: started (staged)"), "\(h.updater.log.recent)")
        h.updater.installClicked()
        #expect(await StagedUpdatePrewarmTests().eventually(.seconds(2)) { installs.count == 1 },
                "the click held the install for the pre-warm: \(h.updater.log.recent)")
        #expect(h.updater.prewarmRun?.line == nil, "the pre-warm ended before the install, so the click may have waited")
        #expect(!h.updater.log.recent.contains { $0.hasPrefix("launch pre-warm before install:") }, "\(h.updater.log.recent)")
    }

    /// The pre-warm the click did not wait for is stopped by the install (Sparkle's will-install), and its end
    /// afterwards installs nothing again.
    @Test func theInstallStopsThePrewarmTheClickDidNotWaitFor() async throws {
        let (h, installs, open) = StagedUpdatePrewarmTests.clickHarness()
        defer { open.finish() }
        h.updater.followStagedUpdate(.ready(version: "4.0.0"))
        h.updater.installClicked()
        #expect(await StagedUpdatePrewarmTests().eventually(.seconds(2)) { installs.count == 1 },
                "the click held the install for the pre-warm: \(h.updater.log.recent)")
        h.updater.updaterWillInstallUpdate(build: "400")
        #expect(h.updater.log.recent.contains { $0.hasPrefix("launch pre-warm of 400: stopped for the install") },
                "\(h.updater.log.recent)")
        open.finish()
        #expect(await StagedUpdatePrewarmTests().eventually(.seconds(2)) { h.updater.prewarmRun?.line != nil })
        #expect(installs.count == 1, "the pre-warm's end installed a second time")
    }

    /// A click in the same turn as the staging (no pre-warm started yet) starts none: the install that follows
    /// at once would only stop it.
    @Test func aClickBeforeAnyPrewarmStartsNoneAndInstallsAtOnce() async throws {
        let (h, installs, open) = StagedUpdatePrewarmTests.clickHarness()
        defer { open.finish() }
        h.updater.installClicked()
        #expect(await StagedUpdatePrewarmTests().eventually(.seconds(2)) { installs.count == 1 },
                "the click held the install for a pre-warm it started: \(h.updater.log.recent)")
        #expect(!h.updater.log.recent.contains("launch pre-warm of 400: started (install)"), "\(h.updater.log.recent)")
    }
}
