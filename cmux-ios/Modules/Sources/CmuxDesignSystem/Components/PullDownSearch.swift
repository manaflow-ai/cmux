import SwiftUI
import UIKit

// The app's list search (Chiefs and Workspaces alike): the native navigation-bar drawer, tucked
// under the bar when the list shows, so it appears on a pull-down (Mail). One implementation, so
// both tabs look and behave the same.
//
// It takes two modifiers because the two halves sit at different places of a screen:
//
//     list                                   // the screen's PagedList
//         .pullDownSearchList(hasRows ? .rows : isLoaded ? .empty : .waiting)
//     ...
//     screen
//         .pullDownSearch(text: $query)      // once, on the screen
//
// The list reaches under the bars (UIKit insets its rows by them), which is what lets the
// navigation bar follow the list's scrolling and fold the drawer away.

/// What a searched list draws now.
public enum PullDownSearchListForm: Sendable, Equatable {
    /// Its loading or failed state: nothing scrolls, so a field could not tuck, and the screen
    /// offers none. The state is laid out in the room between the bars.
    case waiting
    /// Its empty state, which scrolls on its own (SwiftUI's scroll view reaches under the bars by
    /// itself and the navigation bar follows it).
    case empty
    /// Its rows (or a header or footer without rows): the UIKit list.
    case rows
}

public extension View {
    /// The screen's search field: the navigation bar's drawer, hidden at rest and shown by a
    /// pull-down. The screen's list says what it draws with ``pullDownSearchList(_:)``.
    func pullDownSearch(text: Binding<String>) -> some View {
        modifier(PullDownSearchModifier(text: text))
    }

    /// Marks the list a ``pullDownSearch(text:)`` screen searches. With rows the list is laid out
    /// under the navigation bar and the tab bar (its scroll view insets the rows by them). The
    /// drawer tucks each time the list changes form.
    func pullDownSearchList(_ form: PullDownSearchListForm) -> some View {
        ignoresSafeArea(.container, edges: form == .rows ? .vertical : [])
            .background { PullDownSearchListAnchor(form: form) }
            .preference(key: PullDownSearchFormKey.self, value: form)
    }
}

/// The form of the list under a ``pullDownSearch(text:)`` screen (rows win over an empty state,
/// which wins over waiting, when two lists cross during a change).
private struct PullDownSearchFormKey: PreferenceKey {
    static let defaultValue = PullDownSearchListForm.waiting

    static func reduce(value: inout PullDownSearchListForm, nextValue: () -> PullDownSearchListForm) {
        let next = nextValue()
        if next == .rows || value == .waiting { value = next }
    }
}

private struct PullDownSearchModifier: ViewModifier {
    @Binding var text: String
    @State private var form = PullDownSearchListForm.waiting

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(PullDownSearchFormKey.self) { form = $0 }
            // The field belongs to the list: a screen whose list is not up (loading, failed, a page
            // shown instead of the list) has none, as nothing could tuck it. It hangs on a view
            // of its own, so offering or withdrawing it never rebuilds the screen. A search under
            // way keeps its field whatever the list does.
            .background {
                if form != .waiting || !text.isEmpty {
                    Color.clear
                        .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .background { PullDownSearchProbe(form: form, isSearching: !text.isEmpty) }
    }
}

/// Makes the list its screen's content scroll view, so the navigation bar's scroll edge and the
/// search drawer follow it. (UIKit finds a screen's scroll view by itself only when it is the
/// screen's first view; a UIKit list hosted in SwiftUI is not.)
private struct PullDownSearchListAnchor: UIViewRepresentable {
    let form: PullDownSearchListForm

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ view: Anchor, context: Context) {
        view.form = form
        view.claimSoon()
    }

    final class Anchor: UIView {
        var form = PullDownSearchListForm.waiting

        override func didMoveToWindow() {
            super.didMoveToWindow()
            claimSoon()
        }

        /// One pass later: the list is in the hierarchy after this anchor.
        func claimSoon() {
            guard window != nil, form == .rows else { return }
            DispatchQueue.main.async { [weak self] in self?.claim() }
        }

        private func claim() {
            guard window != nil, form == .rows, let controller = PullDownSearchLookup.owningController(of: self),
                  let list = PullDownSearchLookup.collectionView(in: controller.view),
                  controller.contentScrollView(for: .top) !== list else { return }
            controller.setContentScrollView(list, for: .top)
            controller.setContentScrollView(list, for: .bottom)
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
    static func collectionView(in view: UIView) -> UICollectionView? {
        first(in: view) { $0 as? UICollectionView }
    }

    /// The screen's scroll view when it shows no list (an empty state that scrolls).
    static func scrollView(in view: UIView) -> UIScrollView? {
        first(in: view) { $0 as? UIScrollView }
    }

    private static func first<Match: UIView>(in view: UIView, _ match: (UIView) -> Match?) -> Match? {
        for subview in view.subviews {
            if let found = match(subview), found.window != nil { return found }
            if let found = first(in: subview, match) { return found }
        }
        return nil
    }
}

/// Starts the list with the search field tucked under the navigation bar. `.searchable`'s drawer
/// is otherwise open at the top when the screen first shows; UIKit hides it once the list's offset
/// passes the field, so the list starts that far down. Once for each form the list takes (its
/// empty state and its rows are different scroll views), never while a search is under way.
private struct PullDownSearchProbe: UIViewRepresentable {
    let form: PullDownSearchListForm
    let isSearching: Bool

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ view: Probe, context: Context) {
        view.form = form
        view.isSearching = isSearching
        view.tuckSoon()
    }

    final class Probe: UIView {
        var form = PullDownSearchListForm.waiting {
            // The field goes away with the list; the next list gets a new field, to tuck again.
            didSet { if form == .waiting { tucked = .waiting } }
        }
        var isSearching = false
        /// The form the field was last tucked for.
        private var tucked = PullDownSearchListForm.waiting
        /// Passes spent waiting for the list to be laid out under the bar.
        private var waits = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            tuckSoon()
        }

        /// One pass later: the list is in the hierarchy, and laid out, after this probe.
        func tuckSoon() {
            guard window != nil, form != .waiting, form != tucked else { return }
            waits = 0
            DispatchQueue.main.async { [weak self] in self?.tuck() }
        }

        /// Looks again shortly, for about a second and a half in all.
        private func wait() {
            waits += 1
            guard waits < 30 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.tuck() }
        }

        private func tuck() {
            let form = form
            guard window != nil, form != .waiting, form != tucked else { return }
            #if DEBUG
            // `-cmux-search-shown YES` leaves the field open at rest, so a UI test or a screenshot
            // can see it without a pull-down.
            guard !UserDefaults.standard.bool(forKey: "cmux-search-shown") else {
                tucked = form
                return
            }
            #endif
            // A search already under way keeps its field.
            guard !isSearching else {
                tucked = form
                return
            }
            guard let controller = PullDownSearchLookup.owningController(of: self),
                  let search = PullDownSearchLookup.navigationItemWithSearch(from: controller)?.searchController else { return wait() }
            guard !search.isActive else {
                tucked = form
                return
            }
            let list = form == .rows ? PullDownSearchLookup.collectionView(in: controller.view) : nil
            guard let scroll = list ?? (form == .empty ? PullDownSearchLookup.scrollView(in: controller.view) : nil) else { return wait() }
            let height = search.searchBar.frame.height
            // The list is not under the bar yet, or the bar does not follow it yet (its first layout
            // pass is still to come): look again.
            guard height > 0, scroll.bounds.height > 0, scroll.adjustedContentInset.top >= height,
                  list == nil || controller.contentScrollView(for: .top) === scroll else { return wait() }
            tucked = form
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
