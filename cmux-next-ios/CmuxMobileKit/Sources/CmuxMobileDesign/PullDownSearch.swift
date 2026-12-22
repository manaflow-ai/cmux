#if os(iOS)
import SwiftUI
import UIKit

/// Lists that are not a UICollectionView (the Metal Workspaces list's scroll view): the search drawer tucks over
/// them as it does over a UICollectionView.
@MainActor
public enum PullDownSearchLists {
    private static let lists = NSHashTable<UIScrollView>.weakObjects()

    /// Makes `scroll` a list the search drawer tucks over.
    public static func register(_ scroll: UIScrollView) {
        lists.add(scroll)
    }

    static func contains(_ scroll: UIScrollView) -> Bool { lists.contains(scroll) }

    /// Whether the tuck can hide the field over `scroll`: its content fills the screen with the field hidden. A
    /// UICollectionView too short for that puts its offset back on its next layout and the drawer stays open (the
    /// empty Workspaces list shows Search); a registered list skips the tuck instead, to the same end.
    static func canHide(_ field: CGFloat, over scroll: UIScrollView) -> Bool {
        let inset = scroll.adjustedContentInset
        return scroll.contentSize.height + inset.top - field + inset.bottom >= scroll.bounds.height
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

    /// Whether a list whose drawer is tucked should open it: it rests at its top (no finger, no fling) and its content
    /// no longer fills the screen with the field hidden (its rows went). A UICollectionView that short opens the drawer
    /// again; the empty Workspaces list shows Search.
    static func needsReveal(_ field: CGFloat, over scroll: UIScrollView, fieldHidden: Bool) -> Bool {
        guard fieldHidden, field > 0, !scroll.isTracking, !scroll.isDecelerating,
              abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) < 0.5 else { return false }
        return !canHide(field, over: scroll)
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
            if !(scroll is UICollectionView), !PullDownSearchLists.canHide(height, over: scroll) {
                return SearchDrawerLedger.note("tuck.skip.short")
            }
            SearchDrawerLedger.note("tuck:\(Int(scroll.contentOffset.y)):\(Int(scroll.adjustedContentInset.top)):\(Int(height))")
            scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top + height), animated: false)
            // The collapsed drawer shrinks the top inset; settle on the new top
            // so the first row sits right under the bar.
            DispatchQueue.main.async {
                scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
            }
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
