import CmuxConnectivityTelemetry
import CmuxSentryReporting
import CmuxTelemetryUplink
import Foundation
import os
import Testing

@testable import CmuxMobileSentry

/// The controller against a recording runtime: when it starts and stops Sentry, never the SDK itself.
@MainActor
@Suite struct IOSSentryControllerTests {
    private let dsn = "https://0123456789abcdef@o123.ingest.us.sentry.io/456"

    /// A controller whose audience and Share choice the test sets.
    private struct Rig {
        let sentry: IOSSentry
        let runtime: RecordingSentryRuntime
        let audience: OSAllocatedUnfairLock<ConnectivityAudience>
        let shares: OSAllocatedUnfairLock<Bool>
        let center: NotificationCenter
        let connectivity: ConnectivityTelemetry
    }

    private func rig(audience: ConnectivityAudience = .everyone, shares: Bool = false) -> Rig {
        let runtime = RecordingSentryRuntime()
        let audienceBox = OSAllocatedUnfairLock(initialState: audience)
        let sharesBox = OSAllocatedUnfairLock(initialState: shares)
        let center = NotificationCenter()
        let connectivity = ConnectivityTelemetry()
        let sentry = IOSSentry(
            runtime: runtime,
            audience: { audienceBox.withLock { $0 } },
            appStoreShares: { sharesBox.withLock { $0 } },
            userChoice: { nil },
            connectivity: connectivity,
            notificationCenter: center
        )
        return Rig(sentry: sentry, runtime: runtime, audience: audienceBox, shares: sharesBox, center: center, connectivity: connectivity)
    }

    private func build(_ config: IOSSentryConfig, dsn: String?) -> IOSSentryBuild {
        IOSSentryBuild(config: config, dsn: dsn, version: "1.2.0", build: "450")
    }

    @Test(arguments: IOSSentryConfig.allCases)
    func noDSNMeansNothingStarts(config: IOSSentryConfig) async {
        let rig = rig(audience: .team, shares: true)
        #expect(rig.sentry.launch(build(config, dsn: nil)) == false)
        #expect(rig.sentry.evaluate() == false)
        #expect(rig.runtime.snapshot.starts.isEmpty)
        // A record kept now reaches no breadcrumb.
        rig.connectivity.record(.link, "dial_failed", outcome: .failure)
        await rig.connectivity.flush()
        #expect(rig.runtime.snapshot.breadcrumbs.isEmpty)
    }

    @Test func aTestFlightBuildStartsAtLaunchWithItsOptionsAndTags() throws {
        let rig = rig()
        #expect(rig.sentry.launch(build(.testFlight, dsn: dsn)))
        let state = rig.runtime.snapshot
        let options = try #require(state.starts.first)
        #expect(state.starts.count == 1)
        #expect(options.release == "cmux-ios@1.2.0+450")
        #expect(options.dist == "450")
        #expect(options.environment == "nightly")
        #expect(state.startTags.first == ["cmux.config": "TestFlight", "cmux.audience": "everyone"])
    }

    @Test func anAppStoreBuildStaysOffUntilTheTeamSignsInOrSharingIsOn() {
        let rig = rig()
        #expect(rig.sentry.launch(build(.appStore, dsn: dsn)) == false)
        #expect(rig.runtime.snapshot.starts.isEmpty)
        rig.audience.withLock { $0 = .team }
        #expect(rig.sentry.evaluate())
        #expect(rig.runtime.snapshot.starts.count == 1)
    }

    @Test func theShareSwitchStartsAndStopsAnAppStoreBuildWithoutARelaunch() throws {
        let rig = rig()
        rig.sentry.launch(build(.appStore, dsn: dsn))
        #expect(rig.runtime.isRunning == false)

        // The person turns Share diagnostics on: UserDefaults announces the change.
        rig.shares.withLock { $0 = true }
        rig.center.post(name: UserDefaults.didChangeNotification, object: nil)
        // The observer runs on the main queue.
        try waitForMainQueue()
        #expect(rig.runtime.isRunning)
        #expect(rig.runtime.snapshot.starts.count == 1)

        // And off again.
        rig.shares.withLock { $0 = false }
        rig.center.post(name: UserDefaults.didChangeNotification, object: nil)
        try waitForMainQueue()
        #expect(rig.runtime.isRunning == false)
        #expect(rig.runtime.snapshot.stops == 1)
    }

    @Test func aTeamAccountStaysOnWhenShareIsOffInAnAppStoreBuild() {
        let rig = rig(audience: .team, shares: false)
        #expect(rig.sentry.launch(build(.appStore, dsn: dsn)))
        #expect(rig.runtime.snapshot.stops == 0)
    }

    @Test func signingOutOfTheTeamStopsAProductionBuildAndSignInStartsIt() {
        let rig = rig(audience: .team)
        #expect(rig.sentry.launch(build(.production, dsn: dsn)))
        rig.audience.withLock { $0 = .everyone }
        #expect(rig.sentry.evaluate() == false)
        #expect(rig.runtime.snapshot.stops == 1)
        rig.audience.withLock { $0 = .team }
        #expect(rig.sentry.evaluate())
        #expect(rig.runtime.snapshot.starts.count == 2)
    }

    @Test func evaluatingAgainChangesNothing() {
        let rig = rig()
        rig.sentry.launch(build(.testFlight, dsn: dsn))
        for _ in 0..<5 { rig.sentry.evaluate() }
        #expect(rig.runtime.snapshot.starts.count == 1)
        #expect(rig.runtime.snapshot.stops == 0)
        #expect(rig.runtime.snapshot.clears == 0)
    }

    @Test func leavingTheTeamForgetsTheTeamsBreadcrumbsAndRetagsTheAudience() {
        let rig = rig(audience: .team)
        rig.sentry.launch(build(.testFlight, dsn: dsn))
        rig.audience.withLock { $0 = .everyone }
        rig.sentry.evaluate()
        #expect(rig.runtime.isRunning)
        #expect(rig.runtime.snapshot.clears == 1)
        #expect(rig.runtime.snapshot.tags["cmux.audience"] == "everyone")
        // Becoming the team keeps what is there (everyone's records hold no free text).
        rig.audience.withLock { $0 = .team }
        rig.sentry.evaluate()
        #expect(rig.runtime.snapshot.clears == 1)
        #expect(rig.runtime.snapshot.tags["cmux.audience"] == "team")
    }

    @Test func keptConnectivityRecordsBecomeBreadcrumbsWhileRunning() async {
        let rig = rig()
        rig.sentry.launch(build(.testFlight, dsn: dsn))
        rig.connectivity.record(.link, "dial_failed", outcome: .failure,
                                fields: ["transport": .code("wireguard"), "attempt": .number(3), "error": .text("udp 100.70.1.2 refused")])
        await rig.connectivity.flush()
        let crumbs = rig.runtime.snapshot.breadcrumbs
        #expect(crumbs.count == 1)
        #expect(crumbs.first?.message == "link.dial_failed failure")
        #expect(crumbs.first?.data == ["transport": "wireguard", "attempt": "3"])
    }

    @Test func nothingIsAddedWhileSentryIsStopped() async {
        let rig = rig()
        rig.sentry.launch(build(.appStore, dsn: dsn))
        rig.connectivity.record(.link, "dial_failed", outcome: .failure)
        await rig.connectivity.flush()
        #expect(rig.runtime.snapshot.breadcrumbs.isEmpty)
    }

    /// Lets the main queue run what the notification observer queued.
    private func waitForMainQueue() throws {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }
}
