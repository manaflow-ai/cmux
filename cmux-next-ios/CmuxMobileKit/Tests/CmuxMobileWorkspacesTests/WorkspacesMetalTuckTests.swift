#if os(iOS)
@testable import CmuxMobileDesign
import Testing
import UIKit

/// The search drawer's tuck at open never leaves the Metal list resting past its top for a turn. The tuck moves the
/// list the field's height down; the navigation bar collapses the drawer in the next layout and UIKit keeps the content
/// where it was, so the list rests the field's height past its new top until the tuck settles it. A UICollectionView
/// draws only at the run loop's commit, after the settle; the Metal list draws on its own display link and drew one
/// frame there, 54 pt past its top (its n5000 open clip at 69ac7ef7; the open trace: offset -62 against a top of 116,
/// 2.4 ms before the settle, and 8 ms when UIKit collapsed the drawer after the tuck returned). Such a list tells
/// `PullDownSearchLists.offsetChanged` of each move, as the Metal controller's offset observer does, and the collapse's
/// own move settles it in that turn.
@MainActor
@Suite(.serialized) struct WorkspacesMetalTuckTests {
    static let field: CGFloat = 54
    static let openTop: CGFloat = 170

    /// The navigation bar's part, faked: once the offset passes half the field, the next layout collapses the drawer
    /// (the top inset loses the field) and the content stays where it was on screen, as UIKit's did in the trace.
    final class DrawerScroll: UIScrollView {
        var collapsed = false
        /// The moves that settled the tuck: the Metal controller draws that frame with the commit for each.
        var settles = 0
        override var contentOffset: CGPoint {
            didSet {
                setNeedsLayout()
                if PullDownSearchLists.offsetChanged(self) { settles += 1 }
            }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            WorkspacesMetalTuckTests.collapse(self, &collapsed)
        }
    }

    final class DrawerCollection: UICollectionView {
        var collapsed = false
        override var contentOffset: CGPoint { didSet { setNeedsLayout() } }
        override func layoutSubviews() {
            super.layoutSubviews()
            WorkspacesMetalTuckTests.collapse(self, &collapsed)
        }
    }

    static func collapse(_ scroll: UIScrollView, _ collapsed: inout Bool) {
        guard !collapsed, scroll.contentOffset.y > -openTop + field / 2 else { return }
        collapsed = true
        scroll.contentInset.top = openTop - field
        scroll.contentOffset.y += field
    }

    private func shown(_ scroll: UIScrollView) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        scroll.frame = window.bounds
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentInset.top = Self.openTop
        scroll.contentSize = CGSize(width: 402, height: 20_000)
        window.rootViewController?.view.addSubview(scroll)
        scroll.contentOffset = CGPoint(x: 0, y: -Self.openTop)
        window.layoutIfNeeded()
        return window
    }

    @Test func aListOnItsOwnDisplayLinkSettlesInTheTucksTurn() {
        let scroll = DrawerScroll()
        let window = shown(scroll)
        defer { window.isHidden = true }
        #expect(PullDownSearchLists.settlesAtOnce(scroll))
        PullDownSearchLists.tuck(scroll, field: Self.field)
        // The bar collapses the drawer in a layout after the tuck returned, as UIKit's did; no turn of the run loop
        // yet, and the list already rests on its new top.
        window.layoutIfNeeded()
        #expect(scroll.collapsed)
        #expect(scroll.adjustedContentInset.top == Self.openTop - Self.field)
        #expect(scroll.contentOffset.y == -(Self.openTop - Self.field))
        // One move settled it, and only one says so: the list draws that frame with the collapse's commit, once.
        #expect(scroll.settles == 1)
        scroll.contentOffset.y += 1
        #expect(scroll.settles == 1)
    }

    @Test func aCollectionViewKeepsItsTuckAsItWas() async throws {
        let scroll = DrawerCollection(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
        let window = shown(scroll)
        defer { window.isHidden = true }
        #expect(!PullDownSearchLists.settlesAtOnce(scroll))
        PullDownSearchLists.tuck(scroll, field: Self.field)
        // The UIKit list's path is unchanged: its settle comes a turn later, before its commit draws.
        #expect(scroll.contentOffset.y == -Self.openTop + Self.field)
        window.layoutIfNeeded()
        // The settle is a main-queue block (`DispatchQueue.main.async`). This test runs as a main-actor job on the main
        // queue, which does not drain inside its own job: a nested run loop never ran the block, and the list stayed
        // at -62 (the kit run at f56475fc). Sleeping lets the main queue run it.
        try await Task.sleep(for: .milliseconds(50))
        #expect(scroll.contentOffset.y == -(Self.openTop - Self.field))
    }

    @Test func aDrawerThatDoesNotCollapseAtOnceSettlesAsBefore() async throws {
        // No navigation bar collapses it in this turn: the list keeps the field's offset and settles a turn later.
        let scroll = UIScrollView()
        let window = shown(scroll)
        defer { window.isHidden = true }
        PullDownSearchLists.tuck(scroll, field: Self.field)
        #expect(scroll.contentOffset.y == -Self.openTop + Self.field)
        // The settle is a main-queue block, which a nested run loop inside this main-actor test never runs: the test
        // lets the main actor go for it.
        try await Task.sleep(for: .milliseconds(50))
        #expect(scroll.contentOffset.y == -Self.openTop)
    }
}
#endif
