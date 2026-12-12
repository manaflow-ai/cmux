import CmuxNextCompat
import Testing

/// A `cmux app try` copy never outlives its launch by coming back at login, and never adds a second menu bar
/// icon (Leo 2026-12-03: "why are there 3 opened things?").
@Suite struct GuestLaunchTests {
    static let side = "com.cmuxterm.app.nightly.side-try-lane-antigravity-connect-rep-96c151-f7de48"
    static let freshSide = "com.cmuxterm.app.nightly.side-pr-1-f7de48-f0a1b2c"

    @Test func aSideInstanceNeverRelaunchesAtLogin() {
        #expect(!GuestLaunch.relaunchesAtLogin(noActivate: false, bundleID: Self.side))
        #expect(!GuestLaunch.relaunchesAtLogin(noActivate: true, bundleID: Self.side))
        #expect(!GuestLaunch.relaunchesAtLogin(noActivate: false, bundleID: Self.freshSide))
        #expect(!GuestLaunch.showsMenuBarExtra(noActivate: false, bundleID: Self.freshSide, environment: [:]))
        #expect(GuestLaunch.showsMenuBarExtra(noActivate: false, bundleID: Self.freshSide, environment: [GuestLaunch.menuBarOverrideKey: "1"]))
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
