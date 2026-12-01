import CmuxNextHomeEngine
import CmuxNextWindowRules
import Observation
import Testing

/// Once the launch rule (cmux-window-rules `launch::fresh_landing`) answered Home, the first launch waits for the
/// store to list the Home workspace `ensure_home` named. Home or a New Tab workspace (classic Home, no Home
/// workspace) is the rule's decision, tested in Rust (`launch_tests.rs`).
struct FirstWorkspaceLandingTests {
    @MainActor @Test func aListedHomeLandsAtOnce() async {
        let store = ListedHome()
        store.id = "ws_home"
        #expect(await FirstWorkspaceLanding(deadline: .seconds(30)).home { store.id } == "ws_home")
    }

    /// A fresh store can answer `ensure_home` before its snapshot lists the workspace: the launch
    /// waits for the listing instead of falling back to a New Tab workspace by timing.
    @MainActor @Test func aHomeListedAfterEnsureHomeStillLands() async {
        let store = ListedHome()
        // task-owner: the test; lists Home once the wait has started
        Task { @MainActor in store.id = "ws_home" }
        let home = await FirstWorkspaceLanding(deadline: .seconds(30)).home { store.id }
        #expect(home == "ws_home")
    }

    @MainActor @Test func aHomeNeverListedFallsBackAfterTheDeadline() async {
        let store = ListedHome()
        let home = await FirstWorkspaceLanding(deadline: .milliseconds(50)).home { store.id }
        #expect(home == nil)
    }
}

/// The store's listing of the Home workspace, as `HomeService.homeWorkspace` reads it.
@MainActor @Observable
private final class ListedHome {
    var id: String?
}

/// The launch rule answers through the FFI, not the fallback for a pinned FFI without the op. Its reply is
/// `{"kind": "waitForHome"}`, which a wrapper struct around the generated `FreshLanding` (itself the tagged enum) failed to
/// decode on every launch: "window rule window_launch_fresh_landing did not answer", and a launch whose `ensure_home` was
/// not in flight yet (a slow daemon under load) opened a New Tab workspace instead of waiting for Home.
struct FreshLandingRuleAnswersTests {
    @Test func notEnsuredYetWaitsWhereTheFallbackWouldOpenANewTab() {
        let facts = WindowRules.FreshFacts(emptyTree: true, noSavedWindowOpen: false, classicHome: false,
                                           homeEnsured: false, homeNotEnsuredYet: true)
        #expect(WindowRules().freshLanding(facts, ensureInFlight: false) == .waitForHome)
    }

    @Test func eachKindDecodes() {
        let home = WindowRules.FreshFacts(emptyTree: true, noSavedWindowOpen: false, classicHome: false,
                                          homeEnsured: true, homeNotEnsuredYet: false)
        #expect(WindowRules().freshLanding(home, ensureInFlight: true) == .home)
        let saved = WindowRules.FreshFacts(emptyTree: false, noSavedWindowOpen: false, classicHome: false,
                                           homeEnsured: true, homeNotEnsuredYet: false)
        #expect(WindowRules().freshLanding(saved, ensureInFlight: true) == .saved)
        let none = WindowRules.FreshFacts(emptyTree: false, noSavedWindowOpen: true, classicHome: false,
                                          homeEnsured: true, homeNotEnsuredYet: false)
        #expect(WindowRules().freshLanding(none, ensureInFlight: true) == .newTab)
    }
}
