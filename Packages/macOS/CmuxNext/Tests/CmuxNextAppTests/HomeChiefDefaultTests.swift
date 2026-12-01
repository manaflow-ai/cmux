import AppKit
import CmuxHomeCore
@testable import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextHomeEngine
@testable import CmuxNextHomeModel

@testable import CmuxNextSettings
import Foundation
import Testing

/// The default Chief (#64, 2026-10-21): this Mac's Chief while this Mac's optchat-chief runs, the
/// Hosted (cloud) Chief otherwise. Settings > Chief's Engine row (`home.chiefEngine`, Leo's list
/// 89(3)) can force either one; it is the person's setting, no longer a Debug choice.
@MainActor @Suite(.serialized)
struct HomeChiefDefaultTests {
    static let local = "conv_local"
                                   brainPlace: .init(host: "host_mini", install: "install_1"))

    // MARK: The choice

    @Test func theEngineSettingNamesEachChoiceAndDebugNoLongerDoes() {
        #expect(HomeChiefDefault.allCases.map(\.rawValue) == ["auto", "local", "hosted"])
        #expect(HomeChiefDefault(setting: "hosted") == .hosted)
        #expect(HomeChiefDefault(setting: "cloud9") == .auto, "an unknown value is Auto")
        #expect(!HomeTunables.all.contains { $0.key == "home.chiefDefault" }, "promoted out of Debug Settings")
    }

    @Test func autoFollowsWhetherThisMacsChiefRuns() {
        #expect(HomeChiefDefault.auto.prefersLocal(localRunning: true))
        #expect(!HomeChiefDefault.auto.prefersLocal(localRunning: false))
        #expect(HomeChiefDefault.local.prefersLocal(localRunning: false), "Local is forced")
        #expect(!HomeChiefDefault.hosted.prefersLocal(localRunning: true), "Hosted is forced")
    }

    /// An update stops this Mac's optchat-chief between turns, and the next one starts some
    /// seconds later (Lawrence 2026-11-23, nightly 4529584712101: the old host handed off at
    /// 17:01:39, the new one took the lock at 17:01:55, and the relaunched app read the lock in
    /// between). Nothing holds the lock in that gap, yet this Mac's Chief is not off: Auto must
    /// keep it rather than open the cloud Chief ("when i update cmux it focuses cloud chief
    /// instead of normal chief"). Only `cmux chief shutdown` (its marker) turns it off.
    @Test func thisMacsChiefBetweenTwoHostsStillCountsAsRunning() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chief-update-gap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = ChiefHome(root: root, isolated: true)
        let state = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        // The update's gap: the old host left its lock naming a pid that is gone, and the new one has not started.
        try Data("999999\n".utf8).write(to: state.appendingPathComponent("host.lock"))
        #expect(await HomeService.localChiefRuns(home, canStart: true, gaveUp: false),
                "between the old host and the new one: still this Mac's Chief")
        // Off on purpose, or unable to run here: Auto gives the Hosted Chief.
        #expect(!(await HomeService.localChiefRuns(home, canStart: false, gaveUp: false)), "no host can start here")
        #expect(!(await HomeService.localChiefRuns(home, canStart: true, gaveUp: true)), "it kept dying, and the app stopped restarting it")
        try Data().write(to: state.appendingPathComponent("shutdown"))
        #expect(!(await HomeService.localChiefRuns(home, canStart: true, gaveUp: false)), "cmux chief shutdown")
    }

    // MARK: The Chief tab and the list's Main

    @Test func thisMacsChiefIsMainWhenItIsPreferred() {
        let rows = HomeChiefRosterTests.rows
        let roster = HomeChiefRoster.make(rows: rows, local: HomeChiefRosterTests.local, hosted: HomeChiefRosterTests.hosted,
                                          placed: HomeChiefRosterTests.placed, server: "cmux20", showsPlaced: true, prefersLocal: true)
        #expect(roster.main == HomeChiefRosterTests.local)
        // Every Chief still says where it runs.
        #expect(roster.places[HomeChiefRosterTests.hosted] == .cloud)
        #expect(roster.places[HomeChiefRosterTests.placed] == .server("cmux20"))
        #expect(roster.tag(for: HomeChiefRosterTests.local, engine: nil)
            == HomeModelStrings.mainChief + " \u{00B7} " + HomeModelStrings.placeThisMac)
    }

    /// A failed cloud read leaves `cloudChiefsRead` false for the whole launch, so the last
    /// launch's cached Main is applied the whole time. With This Mac picked and its Chief listed,
    /// that cached cloud Main must not take Main back (review of #23984).
    @Test func thisMacsMainSurvivesACachedCloudMainFromTheLastLaunch() {
        let rows = HomeChiefRosterTests.rows
        let live = HomeChiefRoster.make(rows: rows, local: HomeChiefRosterTests.local, hosted: HomeChiefRosterTests.hosted,
                                        placed: HomeChiefRosterTests.placed, server: "cmux20", showsPlaced: false,
                                        prefersLocal: true)
        #expect(live.main == HomeChiefRosterTests.local, "This Mac is picked and its Chief is listed")
        // The last launch ran on the Hosted Chief, and its roster is still the cache.
        let last = HomeChiefRoster(main: HomeChiefRosterTests.hosted,
                                   places: [HomeChiefRosterTests.hosted: .cloud,
                                            HomeChiefRosterTests.placed: .server("cmux20")])
        #expect(live.launching(last: last, keepsMain: true).main == HomeChiefRosterTests.local,
                "the cached cloud Main does not take Main back from This Mac")
        // Its places still come from the cache, so the first frame does not mistag them.
        #expect(live.launching(last: last, keepsMain: true).places[HomeChiefRosterTests.placed] == .server("cmux20"))
        // Without the current pick, the cache still leads, as it did before.
        #expect(live.launching(last: last).main == HomeChiefRosterTests.hosted)
    }

    // MARK: Home's pick

    /// The Engine row is watched, not only the preferred Chief's id: before the cloud read lands
    /// and with this Mac's Chief not listed, there is no Chief to open either side of the change,
    /// so a page that watched the id alone would never reconcile what it had opened by itself
    /// (review of #23984, finding 1).
    @Test func theEngineRowIsWatchedEvenWhileThereIsNoChiefToOpen() async throws {
        let services = Self.services()
        let home = services.home
        // No cloud Chief read yet, and this Mac's Chief is not listed.
        #expect(home.defaultChiefConversation == nil)
        #expect(TopHomePageView.chiefKey(home) == .init(chief: nil, prefersLocal: false))

        services.settings = try await Self.settings(#"{"home":{"chiefEngine":"local"}}"#).0
        #expect(home.defaultChiefConversation == nil, "still no Chief to open: the id did not change")
        #expect(TopHomePageView.chiefKey(home) == .init(chief: nil, prefersLocal: true),
                "but what the page watches did, so it reconciles what it opened")
    }

    /// Two readers of this Mac's brain liveness (a brain that started or died, and the Chief tab
    /// check) each suspend across the other's whole read, and the older answer must never land on
    /// top of the newer one: that would leave Auto on the wrong Chief for the rest of the launch
    /// (review of #23984, finding 2).
    @Test func anOlderLivenessReadNeverOverwritesANewerOne() {
        // The tab check's read is #1 and suspends; the brain change's #2 starts and publishes.
        #expect(HomeService.publishes(read: 2, published: 0), "the newer read publishes")
        // Read #1 resumes with its stale answer: it is older than what is published, so it does not.
        #expect(!HomeService.publishes(read: 1, published: 2))
        // The next read of either caller is newer than anything published, so it does.
        #expect(HomeService.publishes(read: 3, published: 2))
        // And a read never publishes twice (``readLocalChiefRunning`` sets `published` to its own).
        #expect(!HomeService.publishes(read: 3, published: 3))
    }

    /// A list a cloud Chief leads: the Hosted Chief, the placed one, then this Mac's, then a DM.
    /// Every Chief is in the Chiefs section in this order, so the first row is a cloud Chief's.
    static var cloudLedRows: [InboxRow] {
        [HomeChiefRosterTests.chief(HomeChiefRosterTests.hosted, "chief_hosted", "Chief", at: 5),
         HomeChiefRosterTests.chief(HomeChiefRosterTests.placed, "chief_placed", "Chief", at: 4),
         HomeChiefRosterTests.chief(HomeChiefRosterTests.local, "agent_mux", "Chief", at: 3),
         HomeChiefRosterTests.dm(HomeChiefRosterTests.ada, at: 1)]
    }

    static func services() -> AppServices {
        _ = NSApplication.shared
        return AppServices(environment: AppEnvironment.current([:]))
    }

    static func settings(_ json: String) async throws -> (SettingsController, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-chief-engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data(json.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        return (settings, url)
    }
}
