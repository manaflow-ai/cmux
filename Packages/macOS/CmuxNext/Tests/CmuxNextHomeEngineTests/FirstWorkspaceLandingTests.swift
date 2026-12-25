import CmuxNextHomeEngine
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

    /// The create's reply can come before the store lists the workspace: the launch goes on only once it is listed,
    /// so it has a workspace to land on and the window does not stay on Home.
    @MainActor @Test func aMadeWorkspaceIsWaitedForUntilTheStoreListsIt() async {
        let store = ListedHome()
        // task-owner: the test; lists the workspace once the wait has started
        Task { @MainActor in store.id = "ws_first" }
        let made = await FirstWorkspaceLanding(deadline: .seconds(30)).made("ws_first") { store.id == "ws_first" }
        #expect(made == "ws_first")
        #expect(store.id == "ws_first", "the launch went on before the store listed its workspace")
    }

    @MainActor @Test func aMadeWorkspaceNeverListedIsStillReturnedAtTheDeadline() async {
        #expect(await FirstWorkspaceLanding(deadline: .milliseconds(50)).made("ws_first") { false } == "ws_first")
    }
}

/// The store's listing of the Home workspace, as `HomeService.homeWorkspace` reads it.
@MainActor @Observable
private final class ListedHome {
    var id: String?
}
