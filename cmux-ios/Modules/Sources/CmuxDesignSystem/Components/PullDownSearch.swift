import SwiftUI
import UIKit

// The app's list search (Chiefs and Workspaces alike): the native navigation-bar drawer, tucked
// under the bar when the list first shows, so it appears on a pull-down (Mail). One
// implementation, so both tabs look and behave the same.
//
// It takes two modifiers because the two halves sit at different places of a screen:
//
//     list                                   // the screen's PagedList
//         .pullDownSearchList(isReady: hasRows)
//     ...
//     screen
//         .pullDownSearch(text: $query)      // once, on the screen
//
// The list reaches under the bars (UIKit insets its rows by them), which is what lets the
// navigation bar follow the list's scrolling and fold the drawer away.

public extension View {
    /// The screen's search field: the navigation bar's drawer, hidden at rest and shown by a
    /// pull-down. The screen's list says when its rows are up with ``pullDownSearchList(isReady:reachesUnderBars:)``.
    func pullDownSearch(text: Binding<String>) -> some View {
        modifier(PullDownSearchModifier(text: text))
    }

    /// Marks the list a ``pullDownSearch(text:)`` screen searches.
    /// - Parameters:
    ///   - isReady: The list's rows are on screen. The drawer tucks once, the first time this is true.
    ///   - reachesUnderBars: The list is laid out under the navigation bar and the tab bar (its
    ///     scroll view insets the rows by them). Pass false while the list draws a state that is
    ///     placed in the room between the bars instead (loading, failed).
    func pullDownSearchList(isReady: Bool, reachesUnderBars: Bool = true) -> some View {
        ignoresSafeArea(.container, edges: reachesUnderBars ? .vertical : [])
            .background { PullDownSearchListAnchor(isUnderBars: reachesUnderBars) }
            .preference(key: PullDownSearchReadyKey.self, value: isReady)
    }
}

/// Whether any list under a ``pullDownSearch(text:)`` screen has its rows up.
private struct PullDownSearchReadyKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

private struct PullDownSearchModifier: ViewModifier {
    @Binding var text: String
    @State private var isReady = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(PullDownSearchReadyKey.self) { isReady = $0 }
            .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .background { PullDownSearchProbe(isReady: isReady, isSearching: !text.isEmpty) }
    }
}

/// Makes the list its screen's content scroll view, so the navigation bar's scroll edge and the
/// search drawer follow it. (UIKit finds a screen's scroll view by itself only when it is the
/// screen's first view; a list hosted in SwiftUI is not.)
private struct PullDownSearchListAnchor: UIViewRepresentable {
    let isUnderBars: Bool

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ view: Anchor, context: Context) {
        view.isUnderBars = isUnderBars
        view.claimSoon()
    }

    final class Anchor: UIView {
        var isUnderBars = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            claimSoon()
        }

        /// One pass later: the list is in the hierarchy after this anchor.
        func claimSoon() {
            guard window != nil, isUnderBars else { return }
            DispatchQueue.main.async { [weak self] in self?.claim() }
        }

        private func claim() {
            guard window != nil, isUnderBars, let controller = PullDownSearchLookup.owningController(of: self),
                  let scroll = PullDownSearchLookup.firstCollectionView(in: controller.view),
                  controller.contentScrollView(for: .top) !== scroll else { return }
            controller.setContentScrollView(scroll, for: .top)
            controller.setContentScrollView(scroll, for: .bottom)
        }
    }
}

/// How the search's two halves find their screen and its list.
@MainActor
private enum PullDownSearchLookup {
    static func owningController(of view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let next = responder?.next {
            if let controller = next as? UIViewController { return controller }
            responder = next
        }
        return nil
    }

    /// This controller's or an ancestor's navigation item that carries the search controller.
    static func navigationItemWithSearch(from start: UIViewController) -> UINavigationItem? {
        var controller: UIViewController? = start
        while let current = controller {
            if current.navigationItem.searchController != nil { return current.navigationItem }
            controller = current.parent
        }
        return nil
    }

    /// The screen's list: the first collection view on screen.
    static func firstCollectionView(in view: UIView) -> UICollectionView? {
        for subview in view.subviews {
            if let match = subview as? UICollectionView, match.window != nil { return match }
            if let match = firstCollectionView(in: subview) { return match }
        }
        return nil
    }
}

/// Starts the list with the search field tucked under the navigation bar. `.searchable`'s drawer
/// is otherwise open at the top when the screen first shows; UIKit hides it once the list's offset
/// passes the field, so the list starts that far down, once.
private struct PullDownSearchProbe: UIViewRepresentable {
    let isReady: Bool
    let isSearching: Bool

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ view: Probe, context: Context) {
        view.isReady = isReady
        view.isSearching = isSearching
        view.tuckSoon()
    }

    final class Probe: UIView {
        var isReady = false
        var isSearching = false
        private var done = false
        /// Passes spent waiting for the list to be laid out under the bar.
        private var waits = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            tuckSoon()
        }

        /// One pass later: the list is in the hierarchy, and laid out, after this probe.
        func tuckSoon() {
            guard window != nil, isReady, !done else { return }
            DispatchQueue.main.async { [weak self] in self?.tuck() }
        }

        /// Looks again shortly, for about a second and a half in all.
        private func wait() {
            waits += 1
            guard waits < 30 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.tuck() }
        }

        private func tuck() {
            guard !done, window != nil, isReady else { return }
            // A search already under way keeps its field.
            guard !isSearching else {
                done = true
                return
            }
            guard let controller = PullDownSearchLookup.owningController(of: self),
                  let search = PullDownSearchLookup.navigationItemWithSearch(from: controller)?.searchController,
                  let scroll = PullDownSearchLookup.firstCollectionView(in: controller.view) else { return wait() }
            guard !search.isActive else {
                done = true
                return
            }
            let height = search.searchBar.frame.height
            // The list is not under the bar yet, or the bar does not follow it yet (its first layout
            // pass is still to come): look again.
            guard height > 0, scroll.adjustedContentInset.top >= height, scroll.bounds.height > 0,
                  controller.contentScrollView(for: .top) === scroll else { return wait() }
            done = true
            // Only from the top: a list the person already scrolled stays where it is.
            guard scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 1 else { return }
            scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top + height), animated: false)
            // The collapsed drawer shrinks the top inset; settle on the new top so the first row
            // sits right under the bar.
            DispatchQueue.main.async { [weak scroll] in
                guard let scroll else { return }
                scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
            }
        }
    }
}
