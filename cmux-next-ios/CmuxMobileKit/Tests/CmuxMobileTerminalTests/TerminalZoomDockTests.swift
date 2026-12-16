#if os(iOS) && DEBUG
import CmuxMobileArtifacts
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// A terminal's grid card is a still of the page's rows with no dock. The page that shrank onto
/// the card kept its key row and composer until the zoom landed, where they went in one frame,
/// and they came back in one frame as the page started to grow (2026-12-15). The dock now leaves
/// as the page starts to shrink and returns as it starts to grow (`TerminalZoomDock`).
@MainActor
@Suite(.serialized) struct TerminalZoomDockTests {
    func makeHost() -> TerminalTabHost {
        let model = TerminalModel(session: MockTerminalSession(playsIntro: false), artifactSource: MockArtifactSource(), title: "zsh")
        return TerminalTabHost(model: model)
    }

    @Test func theDockLeavesWhenTheGridOpensAndReturnsWhenThePageGrows() {
        var dock = TerminalZoomDock()
        #expect(!dock.away)
        let opened = dock.take(.gridOpens)
        #expect(opened)
        #expect(dock.away, "the page that shrinks onto its card has no dock, as the card's still")
        let again = dock.take(.gridOpens)
        #expect(!again, "a second opening changes nothing")
        let heads = dock.take(.headsToPage)
        #expect(heads)
        #expect(!dock.away, "the page grows with its dock")
        let back = dock.take(.turnedBackToGrid)
        #expect(back)
        #expect(dock.away, "a zoom turned back to the grid lands on the still again")
    }

    @Test func aPageThatCoversTheGridOrTakesInputHasItsDock() {
        for event in [TerminalZoomDock.Event.gridCovered, .takesInput] {
            var dock = TerminalZoomDock()
            let kept = dock.take(event)
            #expect(!kept, "a page that never left keeps its dock as it is")
            _ = dock.take(.gridOpens)
            let returned = dock.take(event)
            #expect(returned)
            #expect(!dock.away, "\(event)")
        }
    }

    @Test func theFadeOutIsShorterThanTheFadeIn() {
        #expect(TerminalZoomDock.fade(away: true) == TerminalZoomDock.fadeOut)
        #expect(TerminalZoomDock.fade(away: false) == TerminalZoomDock.fadeIn)
        #expect(TerminalZoomDock.fadeOut < TerminalZoomDock.fadeIn)
    }

    /// The page's own dock view follows: gone for the grid, back for the page.
    @Test func thePagesDockFollowsTheZoom() async {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let host = makeHost()
        let home = TerminalPageHome(host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = home
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.claimPage(home)
        let dock = host.controller.dockView
        #expect(dock.alpha == 1)
        host.prepareCard()
        #expect(dock.alpha == 0, "the grid opens: the page becomes its card's still, which has no dock")
        host.zoomDock(.headsToPage)
        #expect(dock.alpha == 1, "the page grows with its dock")
        host.zoomDock(.turnedBackToGrid)
        #expect(dock.alpha == 0)
        host.zoomDock(.gridCovered)
        #expect(dock.alpha == 1, "a page that covers the grid has its dock")
        host.prepareCard()
        host.zoomDock(.takesInput)
        #expect(dock.alpha == 1, "a settled page has its dock")
    }

    /// Puts `home` on screen and waits for its page to have appeared.
    func show(_ home: TerminalPageHome, until done: () -> Bool) async -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = home
        window.makeKeyAndVisible()
        for _ in 0..<100 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
        return window
    }

    /// A page in no window (its card's still zooms in its place) gets its dock back as a fade
    /// when it is shown, not whole in the frame it takes the card's place.
    @Test func aPageNotShownGetsItsDockBackWhenItIs() async {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let host = makeHost()
        let home = TerminalPageHome(host: host)
        host.claimPage(home)
        home.loadViewIfNeeded()
        host.controller.loadViewIfNeeded()
        let dock = host.controller.dockView
        host.zoomDock(.gridOpens)
        #expect(dock.alpha == 0)
        host.zoomDock(.headsToPage)
        #expect(dock.alpha == 0, "not shown yet: the dock waits for the page")
        let window = await show(home) { dock.alpha == 1 }
        defer { window.isHidden = true }
        #expect(dock.alpha == 1, "the page is shown with its dock coming in")
    }

    /// A host only ever shown as a grid card has no page: the zoom makes none for it, and the
    /// page made as its card is opened starts with no dock, to fade it in.
    @Test func aPageMadeAsItsCardIsOpenedFadesItsDockIn() async {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let host = makeHost()
        host.zoomDock(.gridOpens)
        host.zoomDock(.headsToPage)
        #expect(host.scrollPlace() == nil, "no page was made")
        let home = TerminalPageHome(host: host)
        host.claimPage(home)
        home.loadViewIfNeeded()
        host.controller.loadViewIfNeeded()
        let dock = host.controller.dockView
        #expect(dock.alpha == 0, "the page that takes its card's place has no dock yet")
        host.zoomDock(.takesInput)
        #expect(dock.alpha == 0, "it waits for the page to be shown")
        let window = await show(home) { dock.alpha == 1 }
        defer { window.isHidden = true }
        #expect(dock.alpha == 1)

        let other = makeHost()
        other.zoomDock(.gridOpens)
        other.zoomDock(.gridCovered)
        // The grid is forgotten once the update that covered it is over (a turn of the main queue).
        await Task { @MainActor in }.value
        let otherHome = TerminalPageHome(host: other)
        other.claimPage(otherHome)
        other.controller.loadViewIfNeeded()
        #expect(other.controller.dockView.alpha == 1, "a page made with no grid on screen has its dock")
    }

    /// The zoom landed on this tab's card: the page is made in the update that says a page covers
    /// the grid, and that can be heard first. It is still the page of a card opened from the
    /// grid: no dock in the landing's frame, its card's text over its rows, and the dock fading in.
    @Test func aPageMadeAsTheGridIsCoveredIsItsCardOpened() async {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let host = makeHost()
        host.model.cardScreenText = "demo % ls"
        host.zoomDock(.gridOpens)
        host.zoomDock(.headsToPage)
        host.zoomDock(.gridCovered)
        let home = TerminalPageHome(host: host)
        host.claimPage(home)
        home.loadViewIfNeeded()
        host.controller.loadViewIfNeeded()
        let dock = host.controller.dockView
        #expect(dock.alpha == 0, "no dock in the frame the page takes its card's place")
        #expect(host.model.heldCardText == "demo % ls", "the card's text stays over the page")
        let window = await show(home) { dock.alpha == 1 }
        defer { window.isHidden = true }
        #expect(dock.alpha == 1, "the dock came in with the page")

        // A page made any other way holds no text.
        let plain = makeHost()
        plain.model.cardScreenText = "demo % ls"
        let plainHome = TerminalPageHome(host: plain)
        plain.claimPage(plainHome)
        #expect(plain.model.heldCardText == nil)
    }

    /// The first still of a launch finds its image context made: the warm-up draws through it.
    @Test func theStillsImageContextWarmsUp() {
        #expect(TerminalPresentedCopy.warmUp())
    }
}
#endif
