import CmuxNextSettings
import CmuxNextTestSupport
@testable import CmuxNextUpdater
import CmuxUpdater
import Foundation
import Testing

/// The read-only probe (`updates.check`, tagged DEV builds) offers what Sparkle would on the
/// Mac's release ring: items tagged for a faster ring are skipped, untagged items always count.
@Suite struct UpdateRingProbeTests {
    struct StaticFeed: AppcastFetching {
        let xml: String
        func fetch(_ url: URL) async throws -> Data { Data(xml.utf8) }
    }

    static let feed = """
    <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>cmux NEXT</title>
    <item><title>stable</title><sparkle:version>200</sparkle:version><sparkle:channel>cmux-next-stable</sparkle:channel></item>
    <item><title>nightly</title><sparkle:version>300</sparkle:version><sparkle:channel>cmux-next</sparkle:channel></item>
    <item><title>canary</title><sparkle:version>400</sparkle:version><sparkle:channel>cmux-next-canary</sparkle:channel></item>
    <item><title>dev</title><sparkle:version>500</sparkle:version><sparkle:channel>cmux-next-dev</sparkle:channel></item>
    </channel></rss>
    """

    static let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.debug.update-ring", shortVersion: "1.0.0",
                                              build: "100", minimumSystemVersion: nil,
                                              infoFeedURL: "https://files-next.cmux.com/nightly-next/next/appcast-arm64.xml",
                                              hasPublicKey: false)

    @Test func parserReadsEachItemsSparkleChannel() throws {
        let items = try AppcastParser.parse(Data(Self.feed.utf8))
        #expect(items.map(\.sparkleChannel) == ["cmux-next-stable", "cmux-next", "cmux-next-canary", "cmux-next-dev"])
    }

    @Test(arguments: [(UpdateRing.stable, "200"), (.nightly, "300"), (.canary, "400"), (.dev, "500")])
    func probeOffersTheNewestItemOfTheRingOrASlowerOne(ring: UpdateRing, offered: String) async throws {
        let result = try await UpdateProber(fetcher: StaticFeed(xml: Self.feed), architecture: .arm64)
            .probe(Self.identity, allowedChannels: Self.identity.feed().channel.allowedSparkleChannels(ring: ring), system: SystemVersion(major: 26, minor: 0, patch: 0))
        guard case .updateAvailable(let item) = result.outcome else {
            Issue.record("\(ring): \(result.outcome)")
            return
        }
        #expect(item.version == offered)
    }

    /// A test feed's URL has no `/nightly-next/` path, but Sparkle's `allowedChannels` reads the
    /// baked feed, so the probe filters by the baked cmux-next feed's ring too.
    @MainActor @Test func probeOfATestFeedFiltersByTheBakedFeedsRing() async throws {
        let defaults = try #require(UserDefaults(testSuiteName: "UpdateRingProbeTests.\(UUID().uuidString)"))
        let updater = UpdaterService(identity: Self.identity, policy: ManagedUpdatePolicy { false },
                                     prober: UpdateProber(fetcher: StaticFeed(xml: Self.feed), architecture: .arm64),
                                     defaults: defaults, enableSparkle: false, recordsUpdates: false)
        updater.announcementsFetch = false
        try updater.useTestFeed("http://127.0.0.1:8080/appcast.xml", pinned: false)
        updater.follow(ring: "canary")
        #expect(await updater.probe().value == nil)
        guard case .updateAvailable(let item) = updater.lastProbe?.outcome else {
            Issue.record("\(String(describing: updater.lastProbe))")
            return
        }
        #expect(item.version == "400")
    }

    @Test func untaggedItemsAreOfferedOnEveryRing() {
        let item = AppcastItem(version: "1")
        for ring in UpdateRing.allCases {
            #expect(item.isOffered(allowing: ring.acceptedSparkleChannels))
        }
        #expect(!AppcastItem(version: "1", sparkleChannel: "cmux-next-dev").isOffered(allowing: UpdateRing.canary.acceptedSparkleChannels))
    }

    /// `updates.channel` defaults to Nightly (unchanged behavior) and its values name the rings.
    @Test func channelSettingDefaultsToNightlyAndMapsOntoRings() {
        #expect(UpdatesSettings().channel == .nightly)
        for setting in UpdatesChannelSetting.allCases {
            #expect(UpdateRing(rawValue: setting.rawValue) != nil, "\(setting)")
        }
        #expect(UpdatesChannelSetting.allCases.map(\.rawValue) == UpdateRing.allCases.map(\.rawValue))
    }

    /// Issue #91897: a stable 2.0.0 (117) build checks only the stable feed and has no release
    /// rings. `updates.channel` must not change its ring or trigger a misleading check, and
    /// `settingsPageJSON` must report the actual track and lock state.
    @MainActor @Test func stableBuildIgnoresRingSettingAndReportsFixedTrack() throws {
        let stableIdentity = UpdateBuildIdentity(
            bundleIdentifier: "com.cmuxterm.app",
            shortVersion: "2.0.0",
            build: "117",
            minimumSystemVersion: nil,
            infoFeedURL: "https://github.com/manaflow-ai/cmux/releases/latest/download/appcast.xml",
            hasPublicKey: true
        )
        let suiteName = "UpdateRingProbeTests.stable.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let updater = UpdaterService(
            identity: stableIdentity,
            policy: ManagedUpdatePolicy { false },
            prober: UpdateProber(fetcher: StaticFeed(xml: Self.feed), architecture: .arm64),
            defaults: defaults,
            enableSparkle: false,
            recordsUpdates: false
        )
        updater.announcementsFetch = false

        #expect(updater.ring == .stable)
        #expect(updater.settingsPageJSON["track"] == .string("stable"))
        #expect(updater.settingsPageJSON["supports_rings"] == .bool(false))
        #expect(updater.settingsPageJSON["channel_locked_label"] == .string("Stable"))
        #expect(updater.settingsPageJSON["channel_locked_reason"]?.stringValue?.isEmpty == false)

        // Launch value and subsequent user picks must leave the ring alone and trigger no check.
        // Repeated identical settings reloads must not spam the updater log.
        updater.follow(ring: "nightly")
        updater.follow(ring: "nightly")
        #expect(updater.ring == .stable)
        #expect(updater.log.recent.filter { $0.contains("update ring ignored:") }.isEmpty)
        updater.follow(ring: "canary")
        updater.follow(ring: "canary")
        #expect(updater.ring == .stable)
        #expect(updater.log.recent.filter { $0.contains("update ring ignored:") }.count == 1)
        #expect(!updater.isProbing)
        #expect(!updater.log.recent.contains { $0.contains("update ring picked:") })
    }

    @MainActor @Test func rcBuildReportsReleaseCandidateLockedLabel() throws {
        let rcIdentity = UpdateBuildIdentity(
            bundleIdentifier: "com.cmuxterm.app.rc",
            shortVersion: "2.0.0-rc.1",
            build: "118",
            minimumSystemVersion: nil,
            infoFeedURL: "https://files.cmux.com/rc/appcast.xml",
            hasPublicKey: true
        )
        let suiteName = "UpdateRingProbeTests.rc.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let updater = UpdaterService(
            identity: rcIdentity,
            policy: ManagedUpdatePolicy { false },
            prober: UpdateProber(fetcher: StaticFeed(xml: Self.feed), architecture: .arm64),
            defaults: defaults,
            enableSparkle: false,
            recordsUpdates: false
        )
        updater.announcementsFetch = false

        #expect(updater.settingsPageJSON["track"] == .string("rc"))
        #expect(updater.settingsPageJSON["supports_rings"] == .bool(false))
        #expect(updater.settingsPageJSON["channel_locked_label"] == .string("Release Candidate"))
        #expect(updater.settingsPageJSON["channel_locked_reason"]?.stringValue?.isEmpty == false)
    }

    @MainActor @Test func nightlyNextBuildReportsRingSupportAndUpdatesRing() throws {
        let nightlyNextIdentity = UpdateBuildIdentity(
            bundleIdentifier: "com.cmuxterm.app.nightly.cmux-next",
            shortVersion: "2.0.0",
            build: "200",
            minimumSystemVersion: nil,
            infoFeedURL: "https://files-next.cmux.com/nightly-next/next/appcast-arm64.xml",
            hasPublicKey: true
        )
        let suiteName = "UpdateRingProbeTests.next.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let updater = UpdaterService(
            identity: nightlyNextIdentity,
            policy: ManagedUpdatePolicy { false },
            prober: UpdateProber(fetcher: StaticFeed(xml: Self.feed), architecture: .arm64),
            defaults: defaults,
            enableSparkle: false,
            recordsUpdates: false
        )
        updater.announcementsFetch = false

        #expect(updater.settingsPageJSON["track"] == .string("nightly-next"))
        #expect(updater.settingsPageJSON["supports_rings"] == .bool(true))
        #expect(updater.settingsPageJSON["channel_locked_label"] == nil)
        #expect(updater.settingsPageJSON["channel_locked_reason"] == nil)
        updater.follow(ring: "canary")
        #expect(updater.ring == .canary)
    }

    /// Issue #91897: `onNewerThanLatestVersion` must not render as "Up to date".
    @MainActor @Test func newerThanLatestNotFoundMapsToNewerThanLatestNote() {
        let state = UpdateState.notFound(.init(acknowledgement: {}, isNewerThanLatest: true, latestVersion: "0.65.2"))
        #expect(UpdateIndicatorPhase(state, version: nil) == .note(.newerThanLatest(latestVersion: "0.65.2")))
        #expect(UpdateCard.note(.newerThanLatest(latestVersion: "0.65.2")).kind == "newer_than_latest")
        let presented = UpdateCard.note(.newerThanLatest(latestVersion: "0.65.2")).presentation(version: "2.0.0", build: "117")
        #expect(presented.title != UpdaterStrings.upToDate)
        #expect(presented.detail?.contains("0.65.2") == true)
    }
}
