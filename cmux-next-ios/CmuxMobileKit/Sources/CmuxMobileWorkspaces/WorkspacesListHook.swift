#if os(iOS)
import SwiftUI
import UIKit

/// What the Workspaces list's own collection view did for its screen before it moved onto
/// ``PagedList``, done from beside the list (no PagedList change; lib request I7-3 would move the
/// first into the library):
/// - names the list its screen's content scroll view for the top and bottom edges
///   (`UIViewController.setContentScrollView(_:for:)`), so the navigation bar's scroll edge, the
///   pull-down search drawer and the tab bar's minimize on scroll follow it;
/// - a drag dismisses the keyboard at once (`.onDrag`, the old list's), not interactively;
/// - tells the screen when a finger begins to drag the list (`dragBegan`: a pressed row's attach
///   ahead lets go, #73099), from the list's own pan gesture, so no probe runs in the app.
///
/// Put it in the list's background. It finds the list by its accessibility identifier (the
/// ``PagedList``'s `pagedIdentifier`) under the nearest view controller, and hooks it again when the
/// list it found is replaced or moves to another window.
struct WorkspacesListHook: UIViewRepresentable {
    /// The list's scroll view, for its screen (insets and offset when it reads its place, a cell for
    /// VoiceOver).
    @MainActor
    final class Ref {
        weak var list: UIScrollView?
    }

    let identifier: String
    var ref: Ref?
    var dragBegan: () -> Void = {}

    func makeUIView(context: Context) -> HookView {
        let view = HookView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: HookView, context: Context) {
        view.identifier = identifier
        view.dragBegan = dragBegan
        view.ref = ref
        view.hook()
    }

    final class HookView: UIView {
        var identifier = ""
        var dragBegan: () -> Void = {}
        weak var ref: Ref?
        private(set) weak var hooked: UIScrollView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            hook()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            hook()
        }

        func hook() {
            guard let window else { return }
            if let hooked, hooked.window === window {
                if ref?.list !== hooked { ref?.list = hooked }
                return
            }
            let root = Self.controller(of: self)?.view ?? window
            guard let list = Self.find(identifier, in: root) ?? Self.find(identifier, in: window) else { return }
            if let controller = Self.controller(of: list) {
                controller.setContentScrollView(list, for: .top)
                controller.setContentScrollView(list, for: .bottom)
            }
            list.keyboardDismissMode = .onDrag
            list.panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
            hooked = list
            ref?.list = list
        }

        @objc private func panned(_ pan: UIPanGestureRecognizer) {
            panChanged(pan.state)
        }

        /// The list's pan gesture moved to `state`: a drag began at `.began`.
        func panChanged(_ state: UIGestureRecognizer.State) {
            if state == .began { dragBegan() }
        }

        static func controller(of view: UIView) -> UIViewController? {
            var responder: UIResponder? = view
            while let next = responder?.next {
                if let controller = next as? UIViewController { return controller }
                responder = next
            }
            return nil
        }

        /// The scroll view with `identifier` under `view` (depth first; the page's views only).
        static func find(_ identifier: String, in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.accessibilityIdentifier == identifier { return scroll }
            for sub in view.subviews {
                if let hit = find(identifier, in: sub) { return hit }
            }
            return nil
        }
    }
}

#if DEBUG
/// DEBUG: how the list rig's reader watch (`ListReaderWatchProbe`, CmuxMobileShell) reads a list whose
/// collection view's data source is PagedList's own (its item type is the library's): the rows the
/// list holds and each one's laid-out frame, by the list's accessibility identifier. The screen that
/// draws the list registers it; nothing reads it outside the rig.
@MainActor
public enum ListRowsLookup {
    public struct Rows {
        /// The rows the list holds (any order; the watch orders them by frame).
        public let ids: () -> [String]
        /// A held row's frame as laid out, from the list's top edge (``PagedListControl/frame(of:)``).
        public let frame: (String) -> CGRect?
        /// The model's and the source's paging state, for a test's failure message.
        public var state: () -> String = { "" }
        /// The model's own next-page read, as the list's read-ahead calls it (a test's diagnosis).
        public var loadMore: () async -> Void = {}
    }

    public private(set) static var byIdentifier: [String: Rows] = [:]

    static func register(_ identifier: String, _ rows: Rows) { byIdentifier[identifier] = rows }
}
#endif
#endif
