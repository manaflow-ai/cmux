#if os(iOS)
import Testing
@testable import CmuxMobileWorkspaces

/// The Workspaces stack keeps the last workspaces' sources warm between pushes (`KeptPages`): a push
/// built every tab's view inside its first frame, 140 to 220 ms on an iPhone 17 Pro simulator (the
/// chat bench's `open` pass, `open.over100` 7 to 8 on the base). These pin which page a push gets.
@MainActor
@Suite struct KeptPagesTests {
    final class Page {
        let name: String
        var reusable = true
        init(_ name: String) { self.name = name }
    }

    @Test func aWorkspacePushedAgainGetsThePageItWasLeftWith() {
        let kept = KeptPages<Page>()
        let first = kept.page("a", generation: 0) { Page("a1") }
        #expect(!first.reused)
        let again = kept.page("a", generation: 0) { Page("a2") }
        #expect(again.reused)
        #expect(again.page === first.page)
    }

    @Test func keepsThePageUpAndTheOneBeforeItNewestLast() {
        let kept = KeptPages<Page>()
        _ = kept.page("a", generation: 0) { Page("a") }
        _ = kept.page("b", generation: 0) { Page("b") }
        #expect(kept.ids == ["a", "b"])
        _ = kept.page("a", generation: 0) { Page("a") }
        #expect(kept.ids == ["b", "a"])
        // A third lets the oldest go: its tabs' views are freed.
        _ = kept.page("c", generation: 0) { Page("c") }
        #expect(kept.ids == ["a", "c"])
        #expect(!kept.page("b", generation: 0) { Page("b2") }.reused)
    }

    /// A link or notification that shows a workspace anew (the shell's `workspacePage` counts up)
    /// builds its page again, as a push built a new page before.
    @Test func aWorkspaceShownAnewIsBuiltAgain() {
        let kept = KeptPages<Page>()
        _ = kept.page("a", generation: 3) { Page("a3") }
        let anew = kept.page("a", generation: 4) { Page("a4") }
        #expect(!anew.reused)
        #expect(anew.page.name == "a4")
        #expect(kept.ids == ["a"])
    }

    /// A workspace that closed under the person is not served from the cache.
    @Test func aPageThatIsNoLongerReusableIsBuiltAgain() {
        let kept = KeptPages<Page>()
        let first = kept.page("a", generation: 0) { Page("a1") }.page
        first.reusable = false
        let next = kept.page("a", generation: 0, reusable: \.reusable) { Page("a2") }
        #expect(!next.reused)
        #expect(next.page.name == "a2")
    }

    @Test func anotherTeamKeepsOnlyThePageUp() {
        let kept = KeptPages<Page>()
        _ = kept.page("a", generation: 0) { Page("a") }
        _ = kept.page("b", generation: 0) { Page("b") }
        kept.keepOnly("b")
        #expect(kept.ids == ["b"])
        kept.keepOnly(nil)
        #expect(kept.ids.isEmpty)
    }
}
#endif
