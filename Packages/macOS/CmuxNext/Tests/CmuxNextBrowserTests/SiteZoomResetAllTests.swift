@testable import CmuxNextBrowser
import Foundation
import Testing

/// Reset Zoom for All Sites (the omnibar Zoom popover, https://github.com/manaflow-ai/cmux/issues/78889): every
/// site of every profile is back at 100%, a page showing one follows at once, and nothing comes back from the
/// files at the next launch.
@MainActor @Suite(.serialized) struct SiteZoomResetAllTests {
    static let cloud = BrowserProfileID(rawValue: UUID())

    @Test func resetForgetsEveryLevelOfEveryProfileAndTellsTheFollowers() {
        let levels = SiteZoomLevels(directory: nil, offTheRecord: OffTheRecordProfiles())
        levels.set(0.9, host: "github.com", profile: .default)
        levels.set(0.8, host: "docs.google.com", profile: .default)
        levels.set(0.9, host: "github.com", profile: Self.cloud)
        var told: [String] = []
        levels.observe { profile, host in
            told.append("\(profile == .default ? "default" : "cloud") \(host)")
            return true
        }

        levels.resetAll()

        #expect(levels.level(host: "github.com", profile: .default) == nil)
        #expect(levels.level(host: "docs.google.com", profile: .default) == nil)
        #expect(levels.level(host: "github.com", profile: Self.cloud) == nil)
        #expect(Set(told) == ["default github.com", "default docs.google.com", "cloud github.com"],
                "a page showing a zoomed site goes back to 100% at once: \(told)")

        levels.set(1.1, host: "github.com", profile: .default)
        #expect(levels.level(host: "github.com", profile: .default) == 1.1, "zooming after the reset stores again")
    }

    @Test func resetRemovesTheFilesSoALaterLaunchReadsNothing() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "site-zoom-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: SiteZoomLevels.fileName(for: .default))
        let levels = SiteZoomLevels(directory: directory, offTheRecord: OffTheRecordProfiles())
        await levels.load(.default)
        levels.set(0.9, host: "github.com", profile: .default)
        try await Self.until { FileManager.default.fileExists(atPath: file.path) }

        levels.resetAll()
        try await Self.until { !FileManager.default.fileExists(atPath: file.path) }

        let relaunched = SiteZoomLevels(directory: directory, offTheRecord: OffTheRecordProfiles())
        await relaunched.load(.default)
        #expect(relaunched.level(host: "github.com", profile: .default) == nil)
    }

    /// A profile's file read that a reset overtook brings nothing back.
    @Test func aFileReadOvertakenByAResetBringsNothingBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "site-zoom-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"github.com":0.9}"#.utf8).write(to: directory.appending(path: SiteZoomLevels.fileName(for: .default)))

        let levels = SiteZoomLevels(directory: directory, offTheRecord: OffTheRecordProfiles())
        let reading = Task { await levels.load(.default) }
        await Task.yield() // the load asked for the file (its read waits for the main actor to come back)
        levels.resetAll()
        await reading.value
        #expect(levels.level(host: "github.com", profile: .default) == nil)
    }

    /// Switching a chrome's SiteZoomFollower onto a hidden tab whose zoom was still 150% from before
    /// Cmd-0 (single-site reset) or Reset Zoom for All Sites must reset that tab to 100%, never write
    /// 150% back into SiteZoomLevels.
    @Test func switchingToHiddenTabAfterResetNeverResurrectsOldZoom() throws {
        let levels = SiteZoomLevels(directory: nil, offTheRecord: OffTheRecordProfiles())
        let url = try #require(URL(string: "https://github.com/manaflow-ai/cmux"))
        levels.set(1.5, host: "github.com", profile: .default)

        // Single-site reset (Cmd-0) on Tab 1 while Tab 2 was hidden with stale zoom 1.5.
        levels.set(1.0, host: "github.com", profile: .default)
        let hiddenTab = DeferredBrowserTab(id: .random(), engine: .cef, profile: .default, url: url, title: nil, siteZoom: levels)
        hiddenTab.setZoom(1.5)
        let follower = SiteZoomFollower()
        follower.follow(hiddenTab)
        #expect(levels.level(host: "github.com", profile: .default) == nil, "must not resurrect reset zoom")
        #expect(hiddenTab.state.zoom == 1.0, "hidden tab resets to 100% when followed")

        // Reset Zoom for All Sites while another site's tab was hidden with stale zoom 1.25.
        let docsURL = try #require(URL(string: "https://docs.google.com/document/d/1"))
        levels.set(1.25, host: "docs.google.com", profile: .default)
        levels.resetAll()
        let hiddenDocs = DeferredBrowserTab(id: .random(), engine: .cef, profile: .default, url: docsURL, title: nil, siteZoom: levels)
        hiddenDocs.setZoom(1.25)
        follower.follow(hiddenDocs)
        #expect(levels.level(host: "docs.google.com", profile: .default) == nil, "must not resurrect after resetAll")
        #expect(hiddenDocs.state.zoom == 1.0)
    }

    static func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "timed out")
    }
}
