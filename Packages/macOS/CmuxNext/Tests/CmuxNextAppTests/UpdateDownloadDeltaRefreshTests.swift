import CmuxNextTestSupport
@testable import CmuxNextUpdater
import Foundation
import Testing

/// Regression tests for the manual Download button and waiting full-archive refresh path:
/// - When a release push parks Sparkle on a delta-less full archive before post-publish deltas land,
///   a later fast check refreshes the waiting prompt once when deltas appear for the same build.
/// - Clicking Download while parked on a delta-less full archive probes the feed (bounded) and
///   refreshes into the delta/newer item on the same click instead of downloading the stale full DMG.
@MainActor @Suite(.serialized) struct UpdateDownloadDeltaRefreshTests {
    typealias Base = TipUpdateCheckTests

    func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    @Test func fastCheckRefreshesWaitingFullArchiveOnceWhenDeltasAppear() async throws {
        let h = Base.make(Base.nightly, downloadAutomatically: false, xml: Base.nightlyFeed(minutesAgo: 2, deltas: true))
        var dismissed = 0
        h.updater.availableBuild = { "500" }
        h.updater.tipCheck.availableIsDelta = { false }
        h.updater.dismissAvailable = { dismissed += 1 }
        h.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.500")

        // First probe sees deltas now listed for waiting build 500: refreshes once.
        try await h.clock.waitForSleeper()
        h.clock.advance(by: .seconds(TipUpdateCheck.nightlyInterval))
        try #require(await eventually { h.checks.count == 1 }, "waiting full-archive build did not refresh when deltas appeared")
        #expect(dismissed == 1)
        await h.updater.tipCheck.task?.value

        // If the running build still has no matching delta base, a second probe must not loop.
        try await h.clock.waitForSleeper()
        h.clock.advance(by: .seconds(TipUpdateCheck.nightlyInterval))
        try #require(await eventually { h.feed.fetches >= 2 })
        await h.updater.tipCheck.task?.value
        #expect(h.checks.count == 1, "waiting build looped on subsequent probes after one delta refresh")
        #expect(dismissed == 1)
    }

    @Test func downloadClickedOnFullArchiveRefreshesWhenDeltasAppearAndCarriesClick() async throws {
        let h = Base.make(Base.nightly, downloadAutomatically: false, xml: Base.nightlyFeed(minutesAgo: 2, deltas: true))
        var dismissed = 0
        var accepted = 0
        var isDelta = false
        h.updater.availableBuild = { "500" }
        h.updater.tipCheck.availableIsDelta = { isDelta }
        h.updater.dismissAvailable = { dismissed += 1 }
        h.updater.acceptAvailable = { _ in accepted += 1; return false }
        h.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.500")

        h.updater.downloadClicked()
        try #require(await eventually { h.checks.count == 1 }, "Download click on delta-less item did not refresh when feed listed deltas")
        #expect(dismissed == 1)
        #expect(accepted == 0, "stale full-archive item must not start downloading before refresh")

        // Sparkle runs the refresh check and lands back on .available (even if still full-only, no loop).
        isDelta = false
        h.updater.debugIndicatorPhase = .hidden
        h.updater.debugIndicatorPhase = .checking
        h.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.500")
        try #require(await eventually { accepted == 1 }, "Download click did not carry over to the refreshed item")
        #expect(h.checks.count == 1, "carried Download click must not re-probe in a loop")
    }

    @Test func downloadClickedOnFullArchiveDownloadsWhenNoDeltasAndOnProbeTimeout() async throws {
        // Case 1: feed still has no deltas -> downloads right after probe finishes.
        let h1 = Base.make(Base.nightly, downloadAutomatically: false, xml: Base.nightlyFeed(minutesAgo: 2, deltas: false))
        var accepted1 = 0
        h1.updater.availableBuild = { "500" }
        h1.updater.tipCheck.availableIsDelta = { false }
        h1.updater.acceptAvailable = { _ in accepted1 += 1; return false }
        h1.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.500")

        h1.updater.downloadClicked()
        try #require(await eventually { accepted1 == 1 }, "Download click did not fall through when feed still had no deltas")
        #expect(h1.checks.count == 0)

        // Case 2: hung feed -> downloadClickProbeDeadline (3 s) falls through without hanging.
        let h2 = Base.make(Base.nightly, downloadAutomatically: false, held: true, xml: Base.nightlyFeed(minutesAgo: 2, deltas: true))
        var accepted2 = 0
        h2.updater.availableBuild = { "500" }
        h2.updater.tipCheck.availableIsDelta = { false }
        h2.updater.acceptAvailable = { _ in accepted2 += 1; return false }
        h2.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.500")

        h2.updater.downloadClicked()
        let deadline = h2.clock.now.advanced(by: TipUpdateCheck.downloadClickProbeDeadline)
        try #require(await eventually { h2.clock.sleeperDeadlines.contains(deadline) }, "Download click probe did not arm its 3 s deadline")
        #expect(accepted2 == 0)
        h2.clock.advance(by: TipUpdateCheck.downloadClickProbeDeadline)
        try #require(await eventually { accepted2 == 1 }, "Download click did not fall through when the feed probe timed out")
        h2.feed.release()
    }

    @Test func downloadRefreshCarriesUserAskedAndSurfacesFailureWithoutInstallRequest() async throws {
        let h = Base.make(Base.nightly, downloadAutomatically: false, xml: Base.nightlyFeed(minutesAgo: 2, deltas: true))
        var presented = 0
        h.updater.availableBuild = { "500" }
        h.updater.tipCheck.availableIsDelta = { false }
        h.updater.presentUpdateUI = { presented += 1 }
        h.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.500")

        h.updater.downloadClicked()
        try #require(await eventually { h.checks.count == 1 })

        h.updater.debugIndicatorPhase = .hidden
        h.updater.debugIndicatorPhase = .checking
        #expect(h.updater.flow.userAsked, "replacement check lost userAsked")
        #expect(!h.updater.flow.installRequested, "download-only click became an install request")
        h.updater.debugIndicatorPhase = .note(.init(text: "Network error", isError: true))
        #expect(presented == 1, "failed replacement check ended silently without presenting error UI")
        #expect(h.updater.card != nil, "failed replacement check hid its error card")
    }

    @Test func subsequentDownloadClickAfterRefreshStillProbesFeed() async throws {
        let h = Base.make(Base.nightly, downloadAutomatically: false, xml: Base.nightlyFeed(minutesAgo: 2, deltas: true))
        var accepted = 0
        var waiting = "500"
        h.updater.availableBuild = { waiting }
        h.updater.tipCheck.availableIsDelta = { false }
        h.updater.acceptAvailable = { _ in accepted += 1; return false }
        h.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.500")

        h.updater.downloadClicked()
        try #require(await eventually { h.checks.count == 1 })
        h.updater.debugIndicatorPhase = .hidden
        h.updater.debugIndicatorPhase = .checking
        h.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.500")
        try #require(await eventually { accepted == 1 })

        waiting = "600"
        h.feed.xml = """
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>cmux NEXT</title>
        <item><title>nightly</title><sparkle:version>600</sparkle:version><pubDate>\(TipUpdateCheckTests.Base.pubDate(minutesAgo: 1))</pubDate>
        <sparkle:deltas><enclosure url="https://files-next.cmux.com/d600.delta" sparkle:version="600" sparkle:deltaFrom="500"/></sparkle:deltas></item>
        </channel></rss>
        """
        h.updater.debugIndicatorPhase = .hidden
        h.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.600")
        h.updater.downloadClicked()
        try #require(await eventually { h.checks.count == 2 }, "subsequent Download click skipped feed probe")
    }

    @Test func downloadClickedOnDeltaStartsSynchronouslyWithoutProbing() {
        let h = Base.make(Base.nightly, downloadAutomatically: false, xml: Base.nightlyFeed(minutesAgo: 2, deltas: true))
        var accepted = 0
        h.updater.availableBuild = { "500" }
        h.updater.tipCheck.availableIsDelta = { true }
        h.updater.acceptAvailable = { _ in accepted += 1; return false }
        h.updater.debugIndicatorPhase = .available(version: "2.0.0-nightly.500")

        h.updater.downloadClicked()
        #expect(accepted == 1, "Download click on an already-delta item must start in the same turn")
        #expect(h.feed.fetches == 0, "Download click on an already-delta item must not re-probe the feed")
    }
}
