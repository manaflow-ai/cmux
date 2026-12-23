@testable import CmuxTabsKit
import Testing

/// A card opened from the grid (Safari-style tab zoom, 2026-12-14): the tapped tab's live page was
/// built, and the page before it taken down, in the update that started the zoom, so a tap on
/// another tab's card waited 160 to 730 ms before its first frame. The card is what zooms now and
/// the pages swap once the zoom has landed.
struct LandingPageTests {
    /// Another tab's card: its card stands in for its page, and the page that was mounted stays.
    @Test func anotherTabsCardZoomsAsItsCardAndKeepsThePageBefore() {
        var page = LandingPage()
        page.open("b", active: "a", reduceMotion: false)
        #expect(page.cardStandsIn(for: "b"))
        #expect(!page.cardStandsIn(for: "a"))
        // The source made "b" active: "a"'s page is mounted, unseen.
        #expect(page.keepsUnseen("a", active: "b"))
        #expect(!page.keepsUnseen("b", active: "b"))
    }

    /// The page's rows fade in as a zoom lands, and go at once as one starts: no frame of the
    /// zoom or the pinch keeps them, nor a neighbour's row on its way off.
    @Test func pageRowsFadeOnlyOnTheWayIn() {
        #expect(LandingPage.rowFade(onPage: true) == LandingPage.fade)
        #expect(LandingPage.rowFade(onPage: false) == nil)
    }

    /// The tab the grid was opened from has its page: it zooms itself, as before.
    @Test func theActiveTabsCardZoomsItsLivePage() {
        var page = LandingPage()
        page.open("a", active: "a", reduceMotion: false)
        #expect(page == LandingPage())
        #expect(!page.cardStandsIn(for: "a"))
    }

    /// The zoom landed: the live page is built and the kept one goes.
    @Test func landingSwapsThePages() {
        var page = LandingPage()
        page.open("b", active: "a", reduceMotion: false)
        page.activeChanged(to: "b")
        #expect(page.cardStandsIn(for: "b"))
        page.landed()
        #expect(!page.cardStandsIn(for: "b"))
        #expect(!page.keepsUnseen("a", active: "b"))
    }

    /// Turned back to the grid before it landed, the tab still has no page: its card is what
    /// zooms when it is opened again, and the first page is still the one kept.
    @Test func aZoomTurnedBackKeepsTheCardAndTheFirstPage() {
        var page = LandingPage()
        page.open("b", active: "a", reduceMotion: false)
        page.activeChanged(to: "b")
        // Back on the grid, "b" is active and has no page; it is opened again.
        page.open("b", active: "b", reduceMotion: false)
        #expect(page.cardStandsIn(for: "b"))
        #expect(page.keepsUnseen("a", active: "b"))
        // A third tab instead: the page kept is still "a"'s, the only one mounted.
        page.open("c", active: "b", reduceMotion: false)
        #expect(page.cardStandsIn(for: "c"))
        #expect(!page.cardStandsIn(for: "b"))
        #expect(page.keepsUnseen("a", active: "c"))
        #expect(page.departing == "a")
    }

    /// Back to the tab whose page was kept: it is mounted, so it zooms itself and nothing waits.
    @Test func openingTheKeptPageAgainZoomsItLive() {
        var page = LandingPage()
        page.open("b", active: "a", reduceMotion: false)
        page.activeChanged(to: "b")
        page.open("a", active: "b", reduceMotion: false)
        #expect(page == LandingPage())
    }

    /// A tab made active another way (a new tab, a closed tab's neighbour, a link) gets its page
    /// the usual way.
    @Test func anotherActiveTabEndsTheLanding() {
        var page = LandingPage()
        page.open("b", active: "a", reduceMotion: false)
        page.activeChanged(to: "c")
        #expect(page == LandingPage())
    }

    /// Reduce Motion: the zoom is a dissolve with no flight, so the pages swap at once.
    @Test func reduceMotionSwapsAtOnce() {
        var page = LandingPage()
        page.open("b", active: "a", reduceMotion: true)
        #expect(page == LandingPage())
    }

    /// The card dissolves into the page about as fast as Safari's snapshot does (80 to 100 ms).
    @Test func theCardDissolvesAsFastAsSafaris() {
        #expect((0.08...0.1).contains(LandingPage.fade))
    }
}
