#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A workspace page is kept built over the list instead of pushed (`KeptPages`, the shell's
/// `keptLayer`): a push built the page inside its first frame, 120 to 230 ms on an iPhone 17 Pro
/// simulator (the chat bench's `open` pass, `open.over100` 7 to 8 on the base). These pin what the
/// layer keeps, which identity each page has, and how its back swipe decides.
@MainActor
@Suite struct KeptPagesTests {
    private func ws(_ id: String) -> Workspace {
        Workspace(id: id, macID: "mac-1", title: id, directory: "~", tabs: [], lastActivityAt: Date())
    }

    @Test func keepsThePageUpAndTheOneBeforeItNewestLast() {
        var kept = KeptPages()
        kept.show(ws("a"), page: 0)
        kept.show(ws("b"), page: 0)
        #expect(kept.pages.map(\.id) == ["a", "b"])
        // Shown again: newest, nothing dropped.
        kept.show(ws("a"), page: 0)
        #expect(kept.pages.map(\.id) == ["b", "a"])
        // A third lets the oldest go (its tabs, transcripts and web views are freed).
        kept.show(ws("c"), page: 0)
        #expect(kept.pages.map(\.id) == ["a", "c"])
        #expect(KeptPages.limit == 2)
        #expect(!kept.contains("b"))
    }

    /// A link shows another workspace by code (`workspacePage` counts up): the page up is built
    /// again with it, as a pushed page was, but a page kept off screen keeps its identity, so the
    /// count never rebuilds what is not on screen.
    @Test func aPageKeptOffScreenKeepsTheIdentityItWasBuiltWith() {
        var kept = KeptPages()
        kept.show(ws("a"), page: 3)
        kept.show(ws("b"), page: 4)
        #expect(kept.identity(of: "a", up: false, page: 4) == "a#3")
        #expect(kept.identity(of: "b", up: true, page: 4) == "b#4")
        #expect(kept.identity(of: "b", up: true, page: 5) == "b#5")
        // A page not kept yet takes the current count.
        #expect(kept.identity(of: "z", up: false, page: 5) == "z#5")
    }

    /// The page asked for is drawn last (above the rest) before it is kept, but it is not up until it
    /// is: it is built off screen on that pass and slides in on the next.
    @Test func aNewPageIsBuiltOffScreenBeforeItSlidesIn() {
        var kept = KeptPages()
        kept.show(ws("a"), page: 0)
        let first = kept.layer(top: ws("b")) { _ in true }
        #expect(first.pages.map(\.id) == ["a", "b"])
        #expect(first.up == nil)
        kept.show(ws("b"), page: 0)
        let next = kept.layer(top: ws("b")) { _ in true }
        #expect(next.pages.map(\.id) == ["a", "b"])
        #expect(next.up == "b")
        // Back on the list: both stay built, neither is up.
        let list = kept.layer(top: nil) { _ in true }
        #expect(list.pages.map(\.id) == ["a", "b"])
        #expect(list.up == nil)
    }

    @Test func aClosedWorkspacesPageIsLetGo() {
        var kept = KeptPages()
        kept.show(ws("a"), page: 0)
        kept.show(ws("b"), page: 0)
        let layer = kept.layer(top: nil) { $0 != "a" }
        #expect(layer.pages.map(\.id) == ["b"])
    }

    @Test func anotherTeamKeepsOnlyThePageUp() {
        var kept = KeptPages()
        kept.show(ws("a"), page: 1)
        kept.show(ws("b"), page: 2)
        kept.keepOnly("b")
        #expect(kept.pages.map(\.id) == ["b"])
        kept.keepOnly(nil)
        #expect(kept.pages.isEmpty)
    }

    /// UIKit's interactive pop: let go past half way, or flicked after a start, goes back; else the
    /// page springs back with nothing about it changed.
    @Test func theBackSwipeCommitsAsUIKitsPopDoes() {
        let width: CGFloat = 402
        #expect(KeptBackSwipe.commits(across: 202, velocity: 0, width: width))
        #expect(!KeptBackSwipe.commits(across: 200, velocity: 0, width: width))
        #expect(KeptBackSwipe.commits(across: 40, velocity: 800, width: width))
        #expect(!KeptBackSwipe.commits(across: 10, velocity: 800, width: width))
        #expect(!KeptBackSwipe.commits(across: 120, velocity: -900, width: width))
    }

    /// The kept page is its own stack's root, so its back swipe is its own recognizer: the edge rule
    /// (`EdgeBackSwipe`) finds it for that navigation, and only while both live.
    @Test func aRootPagesBackSwipeIsFoundForItsNavigation() {
        let navigation = UINavigationController(rootViewController: UIViewController())
        let pan = UIPanGestureRecognizer()
        EdgeBackSwipe.registerRootPop(pan, for: navigation)
        #expect(EdgeBackSwipe.rootPop(of: navigation) === pan)
        let other = UINavigationController(rootViewController: UIViewController())
        #expect(EdgeBackSwipe.rootPop(of: other) == nil)
        // Registered again: the new recognizer replaces the old.
        let again = UIPanGestureRecognizer()
        EdgeBackSwipe.registerRootPop(again, for: navigation)
        #expect(EdgeBackSwipe.rootPop(of: navigation) === again)
    }
}
#endif
