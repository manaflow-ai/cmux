import CmuxNextCompat
import Testing

/// A `cmux app try` copy never outlives its launch by coming back at login, and never adds a second menu bar
/// icon (Leo 2026-12-03: "why are there 3 opened things?").
@Suite struct GuestLaunchTests {
    static let side = "com.cmuxterm.app.nightly.side-try-lane-antigravity-connect-rep-96c151-f7de48"

    @Test func aSideInstanceNeverRelaunchesAtLogin() {
        #expect(!GuestLaunch.relaunchesAtLogin(noActivate: false, bundleID: Self.side))
        #expect(!GuestLaunch.relaunchesAtLogin(noActivate: true, bundleID: Self.side))
    }

    @Test func anAgentLaunchNeverRelaunchesAtLogin() {
        #expect(!GuestLaunch.relaunchesAtLogin(noActivate: true, bundleID: "com.cmuxterm.app.nightly"))
    }

    @Test("The person's own cmux keeps its relaunch and menu bar item", arguments: ["com.cmuxterm.app", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.side-panel"])
    func thePersonsOwnApp(bundleID: String) {
        #expect(GuestLaunch.relaunchesAtLogin(noActivate: false, bundleID: bundleID))
        #expect(GuestLaunch.showsMenuBarExtra(noActivate: false, bundleID: bundleID, environment: [:]))
        #expect(!GuestLaunch.isGuest(noActivate: false, bundleID: bundleID))
    }

    @Test func aSideInstanceShowsNoMenuBarItemUnlessAsked() {
        #expect(!GuestLaunch.showsMenuBarExtra(noActivate: false, bundleID: Self.side, environment: [:]))
        #expect(!GuestLaunch.showsMenuBarExtra(noActivate: false, bundleID: Self.side, environment: [GuestLaunch.menuBarOverrideKey: "0"]))
        #expect(GuestLaunch.showsMenuBarExtra(noActivate: false, bundleID: Self.side, environment: [GuestLaunch.menuBarOverrideKey: "1"]))
    }

    @Test func anAgentLaunchShowsNoMenuBarItem() {
        #expect(!GuestLaunch.showsMenuBarExtra(noActivate: true, bundleID: "com.cmuxterm.app.nightly", environment: [GuestLaunch.menuBarOverrideKey: "1"]))
    }
}
