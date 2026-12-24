#if os(iOS)
import SwiftUI
import UIKit

/// Lists that are not a UICollectionView (the Metal Workspaces list's scroll view): the search drawer tucks over
/// them as it does over a UICollectionView.
@MainActor
public enum PullDownSearchLists {
    private final class Emptiness {
        let isEmpty: @MainActor () -> Bool
        init(_ isEmpty: @escaping @MainActor () -> Bool) { self.isEmpty = isEmpty }
    }

    private static let lists = NSMapTable<UIScrollView, Emptiness>.weakToStrongObjects()

    /// Makes `scroll` a list the search drawer tucks over; `isEmpty` says when it shows no rows (its empty screen).
    public static func register(_ scroll: UIScrollView, isEmpty: @escaping @MainActor () -> Bool) {
        lists.setObject(Emptiness(isEmpty), forKey: scroll)
    }

    static func contains(_ scroll: UIScrollView) -> Bool { lists.object(forKey: scroll) != nil }

    /// Whether the registered `scroll` shows no rows. Over an empty list the drawer stays open, as over the
    /// UICollectionView list's empty screen (Search shows); over any list with rows, however short, the tuck hides
    /// the field, as the collection view's does (the mock list at launch: 553 pt in an 874 pt screen, tucked;
    /// WorkspacesMetalParityUITests.testLaunchDrawer). The first rule, "the content must fill the screen with the
    /// field hidden", left Search showing over the short Metal list at launch.
    static func isEmpty(_ scroll: UIScrollView) -> Bool { lists.object(forKey: scroll)?.isEmpty() ?? false }

    /// Registered lists that were empty when the screen came up: their tuck waits for their rows.
    private static let waiting = NSHashTable<UIScrollView>.weakObjects()

    static func waitForRows(_ scroll: UIScrollView) { waiting.add(scroll) }

    /// The registered list's content changed. A tuck held because the list was empty as the screen came up happens
    /// once its rows arrive and it still rests at its top: a UICollectionView tucks over whatever it shows then, and
    /// its rows come in under the hidden field.
    public static func contentChanged(_ scroll: UIScrollView) {
        guard waiting.contains(scroll), !isEmpty(scroll), scroll.window != nil else { return }
        waiting.remove(scroll)
        guard fieldHeight > 0, !isTucked(scroll), !scroll.isTracking, !scroll.isDecelerating,
              abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) < 0.5 else {
            return SearchDrawerLedger.note("tuck.rows.skip")
        }
        SearchDrawerLedger.note("tuck.rows:\(Int(scroll.contentSize.height))")
        tuck(scroll, field: fieldHeight)
    }

    /// Hides the field: the list starts the field's height down, and UIKit collapses the drawer once its offset
    /// passes the field; then the list settles on the new top so its first row sits right under the bar.
    ///
    /// Between the two the list rests the field's height past its new top. A UICollectionView never shows that: it
    /// draws at the run loop's commit, after the settle. A list that draws on its own display link (the Metal
    /// Workspaces list) drew a frame there, a drawer's height past its top (its n5000 clip at 69ac7ef7; its open trace:
    /// UIKit collapsed the drawer after the tuck returned, later in that turn, and the async settle came 8 ms on). Such
    /// a list tells `offsetChanged` of each move, and the collapse's own move settles it, in the same turn.
    static func tuck(_ scroll: UIScrollView, field: CGFloat) {
        let open = scroll.adjustedContentInset.top
        if settlesAtOnce(scroll) { settling.setObject(NSNumber(value: Double(open - field / 2)), forKey: scroll) }
        scroll.setContentOffset(CGPoint(x: 0, y: -open + field), animated: false)
        DispatchQueue.main.async {
            settling.removeObject(forKey: scroll)
            scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
        }
    }

    /// Whether the tuck settles as the drawer collapses: every list but a UICollectionView, which draws only at the
    /// commit (its path stays as it was).
    static func settlesAtOnce(_ scroll: UIScrollView) -> Bool { !(scroll is UICollectionView) }

    /// Lists whose tuck waits for the drawer to collapse, with the top inset under which it has.
    private static let settling = NSMapTable<UIScrollView, NSNumber>.weakToStrongObjects()

    /// A list that draws on its own display link calls this from its offset's observer: once the drawer of a tuck in
    /// flight has collapsed and the list rests past its new top, the list settles on that top at once. Returns whether
    /// it settled (the list then draws that frame with the turn's commit, beside the collapsed drawer).
    ///
    /// The collapse's new inset tells the offset's observers first, the offset unchanged and already at the new top
    /// (a scroll view's `setContentInset:` sets its offset again), and only then does the content move past it. The
    /// settle went on that first call, a move too early: the list stayed 54 pt past its top (offset -62 against a top
    /// of 116, `WorkspacesMetalTuckTests` in the kit run at f56475fc).
    @discardableResult
    public static func offsetChanged(_ scroll: UIScrollView) -> Bool {
        guard let below = settling.object(forKey: scroll),
              Double(scroll.adjustedContentInset.top) < below.doubleValue,
              scroll.contentOffset.y > -scroll.adjustedContentInset.top + 0.5 else { return false }
        settling.removeObject(forKey: scroll)
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
        return true
    }

    /// The drawer's field height as the tuck measured it (0: no tuck yet).
    static var fieldHeight: CGFloat = 0

    /// The list's top inset with the drawer open, as the tuck found it (0: no tuck yet).
    static var openTop: CGFloat = 0

    /// Whether the drawer over `scroll` is tucked: its top inset is short of the open one by the field. The field's
    /// own bounds keep their height while it is tucked, so they cannot tell.
    static func isTucked(_ scroll: UIScrollView) -> Bool {
        openTop > 0 && fieldHeight > 0 && scroll.adjustedContentInset.top < openTop - fieldHeight / 2
    }

    /// Whether a list whose drawer is tucked should open it: it rests at its top (no finger, no fling) and its rows
    /// went. The UICollectionView list's empty screen shows Search.
    static func needsReveal(_ field: CGFloat, over scroll: UIScrollView, fieldHidden: Bool) -> Bool {
        guard fieldHidden, field > 0, !scroll.isTracking, !scroll.isDecelerating,
              abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) < 0.5 else { return false }
        return isEmpty(scroll)
    }

    /// Opens the tucked drawer over `scroll` when it `needsReveal`: the list is pulled down by the field's height, the
    /// move a person's pull makes, and the navigation bar opens the drawer.
    public static func revealIfShort(_ scroll: UIScrollView) {
        guard contains(scroll), scroll.window != nil else { return SearchDrawerLedger.note("reveal.skip.list") }
        guard let bar = PullDownSearch.searchBar(over: scroll), bar.window != nil else { return SearchDrawerLedger.note("reveal.skip.bar") }
        guard needsReveal(fieldHeight, over: scroll, fieldHidden: isTucked(scroll)) else { return }
        SearchDrawerLedger.note("reveal:\(Int(scroll.contentSize.height))")
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top - fieldHeight), animated: false)
    }
}

public extension View {
    /// The app's list search (Home and Workspaces alike): the native
    /// navigation-bar drawer, tucked under the bar on launch so it appears on
    /// a pull-down (ChatGPT, Mail). One modifier so both tabs look and behave
    /// the same.
    func cmuxMobilePullDownSearch(text: Binding<String>) -> some View {
        searchable(text: text, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .background { PullDownSearch() }
    }

    /// The same search, which the caller can also open: `isPresented` set brings the field out of
    /// its tuck, active (the bar's Search tab opening the Workspaces list's search).
    func cmuxMobilePullDownSearch(text: Binding<String>, isPresented: Binding<Bool>) -> some View {
        searchable(text: text, isPresented: isPresented, placement: .navigationBarDrawer(displayMode: .automatic),
                   prompt: "Search")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .background { PullDownSearch() }
    }
}

/// Starts the list with the search field tucked under the navigation bar,
/// so it appears on a pull-down (ChatGPT, Mail). `.searchable`'s drawer is
/// otherwise open at the top on launch; UIKit hides it once the list's
/// offset passes the field, so the list starts that far down, once.
struct PullDownSearch: UIViewRepresentable {
    /// The search field of the navigation item (this controller's or an ancestor's) that carries
    /// the search controller: `.searchable`'s drawer.
    static func searchBar(from start: UIViewController) -> UISearchBar? {
        var controller: UIViewController? = start
        while let current = controller {
            if let search = current.navigationItem.searchController { return search.searchBar }
            controller = current.parent
        }
        return nil
    }

    /// The drawer's search field over a view of the screen (its list): from the first controller up
    /// the view's responder chain.
    static func searchBar(over view: UIView) -> UISearchBar? {
        var responder: UIResponder? = view
        while let next = responder?.next {
            if let controller = next as? UIViewController { return searchBar(from: controller) }
            responder = next
        }
        return nil
    }

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ uiView: Probe, context: Context) {}

    final class Probe: UIView {
        private var done = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, !done else { return }
            DispatchQueue.main.async { [weak self] in self?.tuck() }
        }

        private func tuck() {
            guard !done, let controller = owningController(),
                  let search = PullDownSearch.searchBar(from: controller),
                  let scroll = Self.firstList(in: controller.view) else { return }
            done = true
            SearchDrawerLedger.watch(scroll)
            let height = search.frame.height
            if height > 0 {
                PullDownSearchLists.fieldHeight = height
                PullDownSearchLists.openTop = scroll.adjustedContentInset.top
            }
            guard height > 0, scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 1 else {
                return SearchDrawerLedger.note("tuck.skip.offset:\(Int(scroll.contentOffset.y)):\(Int(scroll.adjustedContentInset.top))")
            }
            if !(scroll is UICollectionView), PullDownSearchLists.isEmpty(scroll) {
                PullDownSearchLists.waitForRows(scroll)
                return SearchDrawerLedger.note("tuck.wait.rows")
            }
            SearchDrawerLedger.note("tuck:\(Int(scroll.contentOffset.y)):\(Int(scroll.adjustedContentInset.top)):\(Int(height))")
            PullDownSearchLists.tuck(scroll, field: height)
        }

        private func owningController() -> UIViewController? {
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let controller = next as? UIViewController { return controller }
                responder = next
            }
            return nil
        }

        /// The screen's list: its first UICollectionView, or a registered list (`PullDownSearchLists`).
        private static func firstList(in view: UIView) -> UIScrollView? {
            for subview in view.subviews {
                if let match = subview as? UICollectionView { return match }
                if let scroll = subview as? UIScrollView, PullDownSearchLists.contains(scroll) { return scroll }
                if let match = firstList(in: subview) { return match }
            }
            return nil
        }
    }
}
#endif
