#if os(iOS)
@testable import CmuxMobileDesign
import Testing
import UIKit

/// A UIKit list under the connection banner (T40): it carries the banner's slot as extra top inset,
/// only the difference each time (pull to refresh's slot keeps its own), a list at its top stays at
/// its top, and a list scrolled into its rows does not move.
@MainActor @Suite struct BannerContentInsetTests {
    private func list() -> UIScrollView {
        let view = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        view.contentSize = CGSize(width: 390, height: 4000)
        view.contentInsetAdjustmentBehavior = .never
        return view
    }

    /// "Updating…" takes no room: it is drawn over the rows, so toggling it never moves a row (the
    /// rig, 2026-12-08: each toggle slid the list a row down and back up). The connection states
    /// keep their room (T40).
    @Test func updatingTakesNoRoomAndTheConnectionStatesDo() {
        // `== false`, not `!`: #expect's expansion of a negated static call never evaluates it
        // (kit 48171807755: "takesRoom(...) → <not evaluated>", and a warning that its result is unused).
        #expect(BannerSlot.takesRoom(.updating(id: "workspaces.updating")) == false)
        #expect(BannerSlot.takesRoom(nil) == false)
        #expect(BannerSlot.takesRoom(.reconnecting(to: "Mac")))
        #expect(BannerSlot.takesRoom(.offline))
    }

    @Test func aBannerInsetsTheListAndKeepsItAtItsTop() {
        let view = list()
        var banner = BannerContentInset()
        banner.apply(52, to: view, animated: false)
        #expect(view.contentInset.top == 52)
        #expect(view.verticalScrollIndicatorInsets.top == 52)
        #expect(view.contentOffset.y == -52, "the first line starts under the banner")
        banner.apply(0, to: view, animated: false)
        #expect(view.contentInset.top == 0)
        #expect(view.contentOffset.y == 0, "no banner: the list is back under the bar")
    }

    @Test func otherInsetOwnersKeepTheirs() {
        let view = list()
        view.contentInset.top = 40 // pull to refresh holding its slot open
        view.contentOffset.y = -40
        var banner = BannerContentInset()
        banner.apply(52, to: view, animated: false)
        #expect(view.contentInset.top == 92)
        #expect(view.contentOffset.y == -92, "still at its top, the refresh's slot and the banner's above it")
        banner.apply(70, to: view, animated: false) // the banner wrapped to two lines
        #expect(view.contentInset.top == 110)
        banner.apply(0, to: view, animated: false)
        #expect(view.contentInset.top == 40)
        #expect(view.contentOffset.y == -40)
    }

    @Test func aScrolledListDoesNotMove() {
        let view = list()
        view.contentOffset.y = 600
        var banner = BannerContentInset()
        banner.apply(52, to: view, animated: false)
        #expect(view.contentOffset.y == 600, "rows read mid-list stay where they are")
        banner.apply(0, to: view, animated: false)
        #expect(view.contentOffset.y == 600)
    }

    @Test func aListLeftInsideTheSlotSettlesOnItsNewTop() {
        let view = list()
        var banner = BannerContentInset()
        banner.apply(52, to: view, animated: false)
        view.contentOffset.y = -30 // scrolled 22 pt into the rows, still within the banner's room
        banner.apply(0, to: view, animated: false)
        #expect(view.contentOffset.y == 0, "no gap left over the first line when the banner goes")
    }

    @Test func aSmallChangeIsNotApplied() {
        let view = list()
        var banner = BannerContentInset()
        banner.apply(52, to: view, animated: false)
        banner.apply(52.1, to: view, animated: false)
        #expect(banner.applied == 52)
        #expect(view.contentInset.top == 52)
    }
}
#endif
