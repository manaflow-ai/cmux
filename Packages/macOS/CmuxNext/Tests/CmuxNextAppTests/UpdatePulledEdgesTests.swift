@testable import CmuxNextUpdater
import Foundation
import Testing

/// The edges of "a pulled build is never offered, kept or installed" (``UpdaterService/followPulled()``)
/// and the install click's use of earlier reads (``StagedUpdateRefresh/beforeInstall(updater:install:)``):
/// a slow refresh, an installer this app cannot cancel, and a found build that waits on its ask.
@MainActor @Suite(.serialized) struct UpdatePulledEdgesTests {
    typealias Click = UpdateClickInstallsNewestTests

    /// A pulled-list read that stays pending until ``open()``.
    struct HeldList: Sendable {
        let stream: AsyncStream<Void>
        let continuation: AsyncStream<Void>.Continuation
        // A struct cannot bind two stored properties from one initializer expression.
        init() { (stream, continuation) = AsyncStream<Void>.makeStream() }
        func fetch() async -> Data? {
            for await _ in stream { break }
            return nil
        }
        func open() { continuation.finish() }
    }

    /// A feed read already found 500. A pending pulled-list read should not delay the swap.
    @Test func aSlowPulledListDoesNotLoseANewerBuild() async throws {
        let (h, installs) = Click.make(newer: true)
        let list = HeldList()
        defer { list.open() }
        h.updater.pulledWatch.fetch = { _ in await list.fetch() }
        await Click.readAhead(h, list: false)

        h.updater.installClicked()

        #expect(installs.count == 0)
        #expect(h.sparkle.cancels == 1)
        #expect(h.updater.newestFetch == .click)
    }

    /// An unanswered refresh does not clear a prior read that marked the staged build pulled.
    @Test func aSlowPulledListStillKeepsAKnownPulledStagedBuildFromInstalling() async throws {
        let (h, installs) = Click.make(newer: false, pulled: ["300"])
        let cancel = h.updater.cancelStaged
        h.updater.cancelStaged = { false }
        await Click.readAhead(h)
        try #require(h.updater.pulledWatch.isPulled("300"))
        h.updater.cancelStaged = cancel
        let list = HeldList()
        defer { list.open() }
        h.updater.pulledWatch.fetch = { _ in await list.fetch() }
        let refresh = h.updater.pulledWatch.refresh()

        h.updater.installClicked()

        #expect(installs.count == 0)
        #expect(h.sparkle.cancels == 1)
        list.open()
        await refresh.value
    }

    /// The pulled-list check applies to the build staged when the person clicks.
    @Test func aPulledBuildStagedAfterTheReadIsNotInstalled() async throws {
        let (h, installs) = Click.make(newer: false, pulled: ["400"])
        await Click.readAhead(h)
        try #require(h.updater.pulledWatch.isPulled("400"))
        h.sparkle.staged = "400"

        h.updater.installClicked()

        #expect(h.sparkle.cancels == 1)
        #expect(installs.count == 0)
    }

    /// cmux#41013 review F2: a rollback's quit with `updates.installOnQuit` on cancels staged build
    /// 300 instead of letting it install over the build just put in place.
    @Test func aRollbackQuitCancelsTheStagedUpdate() {
        let (h, installs) = Click.make(newer: false)
        h.updater.rollbackQuitPending = true
        #expect(h.updater.prepareForQuit() == .cancelPendingInstall)
        #expect(h.sparkle.cancels == 1)
        #expect(installs.count == 0)
    }

    /// A newer build is available and the staged one is known pulled. If Sparkle holds an
    /// installer this app cannot cancel, the click opens the update sheet in the same turn.
    @Test func aNewerBuildWithNoCancellableInstallerShowsTheSheet() async throws {
        let (h, installs) = Click.make(newer: true, cancellable: false, pulled: ["300"])
        h.updater.cancelStaged = { false }
        await Click.readAhead(h)
        try #require(h.updater.pulledWatch.isPulled("300"))
        var sheets = 0
        h.updater.presentUpdateUI = { sheets += 1 }

        h.updater.installClicked()

        #expect(sheets == 1)
        #expect(installs.count == 0)
    }

    /// The list says running build 100 was pulled while a check runs: once that check ends with
    /// nothing, the newest good build is still fetched.
    @Test func aPulledRunningBuildReadDuringACheckIsNotMissed() async throws {
        let h = UpdateStagedYieldsToNewerTests.make(ring: "nightly", replaceable: false, pulled: ["100"])
        h.sparkle.staged = nil
        h.updater.debugIndicatorPhase = .hidden
        h.updater.debugIndicatorPhase = .checking
        await h.updater.pulledWatch.refresh().value
        #expect(h.sparkle.backgroundChecks == 0)
        h.updater.debugIndicatorPhase = .hidden
        #expect(h.sparkle.backgroundChecks == 1, "the pulled running build was missed until the next update cycle")
        #expect(h.updater.newestFetch == .runningPulled)
    }

    /// A legacy feed reads two lists: both are read at once, so the click waits one request's time, not two.
    @Test func theLegacyFeedsListsAreReadAtOnce() async {
        let legacy = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
        let started = Started()
        let watch = PulledBuildWatch(build: "300", feedURL: { legacy }, fetch: { _ in
            await started.add()
            try? await Task.sleep(for: .milliseconds(400))
            return nil
        })
        let clock = ContinuousClock(), begin = clock.now
        await watch.refresh().value
        #expect(await started.count == 2)
        #expect(clock.now - begin < .milliseconds(750), "the two lists were read one after the other")
    }

    actor Started {
        var count = 0
        func add() { count += 1 }
    }

    /// A staged build known pulled that no installer this app holds can cancel: no card or footer
    /// pill offers it, and a quit does not claim to have cancelled an installer it could not cancel.
    @Test func aPulledStagedBuildNoOneCanCancelIsNotOffered() async throws {
        let (h, installs) = Click.make(newer: false, pulled: ["300"])
        h.updater.stagedRefresh.cancellable = { false }
        h.updater.cancelStaged = { false }
        await h.updater.pulledWatch.refresh().value
        try #require(h.updater.pulledWatch.isPulled("300"))
        h.updater.debugIndicatorPhase = .ready(version: "3.0.0")
        #expect(h.updater.card == nil, "pulled build 300 shows as Update Ready")
        #expect(h.updater.footerPill == nil, "pulled build 300 shows as Restart to Update")
        #expect(h.updater.readyCard == nil, "pulled build 300 shows as Update Ready")
        h.updater.checkForUpdates()
        h.updater.debugIndicatorPhase = .ready(version: "3.0.0")
        #expect(h.updater.readyCard == nil, "a check the person asked for offers pulled build 300")
        h.updater.preferences.installOnQuit = true
        #expect(h.updater.prepareForQuit() == .proceed, "a quit reports an installer it could not cancel as cancelled")
        #expect(installs.count == 0)
    }

    /// A staged build known pulled whose installer this app holds: a quit with install on quit on
    /// cancels it instead of installing it.
    @Test func aQuitCancelsAPulledStagedBuildItsInstallerHolds() async throws {
        let (h, installs) = Click.make(newer: false, pulled: ["300"])
        // Held while Sparkle's silent cycle resumed; by the quit this app holds the installer.
        h.updater.cancelStaged = { false }
        await h.updater.pulledWatch.refresh().value
        try #require(h.updater.pulledWatch.isPulled("300"))
        h.updater.debugIndicatorPhase = .ready(version: "3.0.0")
        var cancels = 0
        h.updater.cancelStaged = { cancels += 1; return true }
        h.updater.preferences.installOnQuit = true
        #expect(h.updater.prepareForQuit() == .cancelPendingInstall, "a quit installs pulled build 300")
        #expect(cancels == 1, "the quit did not cancel pulled build 300's installer")
        #expect(installs.count == 0)
    }

    /// The click hands off the staged build in the same turn when its first pulled-list read
    /// is still pending, including when this app holds no cancellable installer.
    @Test func anUnreadPulledListDoesNotDelayAnInstallerSparkleHolds() async {
        let (h, installs) = Click.make(newer: false, cancellable: false)
        h.updater.cancelStaged = { false }
        let list = HeldList()
        defer { list.open() }
        h.updater.pulledWatch.fetch = { _ in await list.fetch() }

        h.updater.installClicked()

        #expect(installs.count == 1)
    }

    /// With downloads asking, a cached appcast offers known-pulled build 500: it is not shown as
    /// "Update Available" and never downloads.
    @Test func aPulledFoundBuildIsNotOffered() async throws {
        let (h, installs) = Click.make(newer: false, downloadsAsk: true, pulled: ["500"])
        await h.updater.pulledWatch.refresh().value
        try #require(h.updater.pulledWatch.isPulled("500"))
        var dismissed = 0
        h.updater.availableBuild = { "500" }
        h.updater.dismissAvailable = { dismissed += 1 }
        h.sparkle.staged = nil
        h.updater.debugIndicatorPhase = .hidden
        h.updater.debugIndicatorPhase = .checking
        h.updater.debugIndicatorPhase = .available(version: "5.0.0")
        #expect(dismissed == 1, "pulled build 500 is offered")
        #expect(installs.downloads == 0, "pulled build 500 downloaded")
    }

    /// A carried fetch for the newest build (here a pulled running build's) that finds a known-pulled
    /// build ends when that prompt ends: "Getting the Newest Build…" never stays up.
    @Test func aPulledFoundBuildEndsTheNewestFetch() async throws {
        let (h, installs) = Click.make(newer: false, downloadsAsk: true, pulled: ["500"])
        await h.updater.pulledWatch.refresh().value
        h.updater.availableBuild = { "500" }
        h.sparkle.staged = nil
        h.updater.newestFetch = .runningPulled
        h.updater.debugIndicatorPhase = .hidden
        h.updater.debugIndicatorPhase = .checking
        h.updater.debugIndicatorPhase = .available(version: "5.0.0")
        h.updater.debugIndicatorPhase = .hidden
        #expect(installs.downloads == 0, "pulled build 500 downloaded")
        #expect(h.updater.newestFetch == nil, "the fetch for the newest build never ended")
        #expect(h.updater.newestCard == nil)
    }
}
