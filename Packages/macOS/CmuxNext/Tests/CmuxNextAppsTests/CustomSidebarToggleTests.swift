import CmuxNextApps
import Foundation
import Testing

/// The one toggle for the user's custom sidebar (`sidebar.custom.toggle`, Lawrence 2026-11-09: "make it
/// easier to toggle the custom sidebar"): what one press does in each state. With no
/// customize app there is nothing to flip, and the toggle never creates one.
struct CustomSidebarToggleTests {
    private func record(installed: Bool = true, enabled: Bool = true, hidden: Bool = false) throws -> AppRecord {
        let manifest = try #require(AppManifest(json: ["id": "local/customize", "manifestVersion": 2, "version": "1.0.0"]))
        return AppRecord(manifest: manifest, tier: .unverified, installed: installed, enabled: enabled, hidden: hidden, source: .local)
    }

    @Test func aShownSidebarHidesInOnePress() throws {
        let state = CustomSidebarState(record: try record())
        #expect(state == .shown)
        #expect(state.toggleChange == .hide(true))
    }

    @Test func aHiddenSidebarShowsInOnePress() throws {
        let state = CustomSidebarState(record: try record(hidden: true))
        #expect(state == .hidden)
        #expect(state.toggleChange == AppChange(enabled: true, hidden: false))
    }

    /// Turned off in the App Store reads as hidden, and one press turns it back on too.
    @Test func aTurnedOffSidebarShowsAndTurnsOn() throws {
        let off = try record(enabled: false)
        let state = CustomSidebarState(record: off)
        #expect(state == .hidden)
        #expect(state.toggleChange?.applied(to: off).isVisible == true)
    }

    @Test func noInstalledAppHasNothingToToggle() throws {
        #expect(CustomSidebarState(record: nil) == .missing)
        #expect(CustomSidebarState(record: try record(installed: false)) == .missing)
        #expect(CustomSidebarState.missing.toggleChange == nil)
    }
}
