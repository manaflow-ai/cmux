#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// Workspaces list ⇄ workspace as one zoom (I38, Aziz 2026-12-03: "smooth, graceful, and
/// non-shocking", as Reminders): the tapped row grows into the workspace, its top edge onto
/// the workspace's top bar, and Back, the edge swipe and the back swipe shrink the page into
/// the row it came from. The list stays put underneath, scroll position and all.
///
/// The push is SwiftUI's zoom (`.navigationTransition(.zoom)`, its source a clear view over the
/// pressed row: `WorkspacesList.zoomSourceAnchor`). The page then gives its own controller
/// UIKit's zoom (`preferredTransition`) from the row's cell, which says where the row lands and
/// which drags may close the page: rightward ones only. A zoom's default dismissal also starts on
/// a drag down or a pinch anywhere on the page, and a workspace's terminals and agent TUIs
/// scroll with vertical drags. Reduce Motion keeps the plain push.
public struct WorkspaceZoom {
    public let namespace: Namespace.ID
    public let sources: WorkspaceZoomSources

    public init(namespace: Namespace.ID, sources: WorkspaceZoomSources) {
        self.namespace = namespace
        self.sources = sources
    }
}

/// The rows a workspace page zooms from and back into: each row registers its UIKit probe
/// (`FrameProbe`), so the page finds its row's cell when it closes, wherever the list scrolled.
/// Only a page its row opened zooms (`arm`): one opened from code (a link, a notification, a
/// started task, Open in New Workspace) has no row under the finger and pushes as any page.
@MainActor
public final class WorkspaceZoomSources {
    private var rows: [String: Weak] = [:]
    private var armed: String?

    private struct Weak { weak var view: UIView? }

    public init() {}

    /// A row is opening `workspaceID`'s page.
    func arm(_ workspaceID: String) {
        armed = workspaceID
    }

    /// Whether `workspaceID`'s page was opened by its row (once: the page asks when it is made).
    func takeArmed(_ workspaceID: String) -> Bool {
        guard armed == workspaceID else { return false }
        armed = nil
        return true
    }

    func register(_ view: UIView, for workspaceID: String) {
        rows[workspaceID] = Weak(view: view)
    }

    /// The row's cell (UIKit hides it while the page is out of it), when it is on screen.
    func view(for workspaceID: String) -> UIView? {
        guard let probe = rows[workspaceID]?.view, probe.window != nil else { return nil }
        if let probe = probe as? FrameProbe.Probe, probe.id != workspaceID { return nil }
        var view: UIView? = probe
        while let current = view {
            if current is UICollectionViewCell { return current }
            view = current.superview
        }
        return probe
    }
}

/// Which drags may close a zoomed workspace (`UIViewControllerTransition.ZoomOptions`'s
/// `interactiveDismissShouldBegin`): a rightward, mostly horizontal one that UIKit would start
/// anyway, not from the terminal's key bar (R4-1). Never a drag down or a pinch: those scroll
/// terminals and TUIs and zoom text.
public enum WorkspaceZoomDismissal {
    public static func allows(velocity: CGVector, willBegin: Bool, excluded: Bool) -> Bool {
        guard willBegin, !excluded else { return false }
        return velocity.dx > 0 && velocity.dx >= abs(velocity.dy)
    }

    /// Where the row lands on the page: the top bar's band (under the status bar, a row tall),
    /// so the row's title becomes the page's title and the page grows down from it.
    public static func landing(in bounds: CGRect, safeTop: CGFloat, rowHeight: CGFloat) -> CGRect {
        CGRect(x: bounds.minX, y: bounds.minY + safeTop, width: bounds.width, height: max(rowHeight, 44))
    }
}

extension View {
    /// A workspace page pushed from the list: zooms out of its row (plain push under Reduce Motion).
    public func workspaceZoomTransition(_ zoom: WorkspaceZoom?, id: String) -> some View {
        modifier(WorkspaceZoomTransitionModifier(zoom: zoom, id: id))
    }
}

private struct WorkspaceZoomTransitionModifier: ViewModifier {
    let zoom: WorkspaceZoom?
    let id: String
    /// Its row opened this page: decided once, when the page is made, for its push and its pop.
    @State private var fromRow: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(zoom: WorkspaceZoom?, id: String) {
        self.zoom = zoom
        self.id = id
        _fromRow = State(initialValue: zoom?.sources.takeArmed(id) ?? false)
    }

    func body(content: Content) -> some View {
        if let zoom, fromRow, !reduceMotion {
            content
                .navigationTransition(.zoom(sourceID: id, in: zoom.namespace))
                .background(WorkspaceZoomGate(sources: zoom.sources, id: id))
        } else {
            content
        }
    }
}

/// Gives the page's hosting controller UIKit's zoom with the dismissal rule and the row's landing
/// (`WorkspaceZoomDismissal`), once, as soon as the page is in its navigation controller.
private struct WorkspaceZoomGate: UIViewControllerRepresentable {
    let sources: WorkspaceZoomSources
    let id: String

    func makeUIViewController(context: Context) -> Controller { Controller(sources: sources, id: id) }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.install() }

    final class Controller: UIViewController {
        private let sources: WorkspaceZoomSources
        private let id: String
        private weak var installedOn: UIViewController?
        private var transition: UIViewController.Transition?

        init(sources: WorkspaceZoomSources, id: String) {
            self.sources = sources
            self.id = id
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            install()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            install()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            install()
        }

        /// The page: the child of the navigation controller this view sits in, or, before the
        /// push, the page's controller on its own (so its zoom, and the dismissal rule the zoom
        /// installs its gestures with, is set when the push reads it). Never a window's root.
        private var page: UIViewController? {
            var current: UIViewController = self
            while let parent = current.parent {
                if parent is UINavigationController { return current }
                current = parent
            }
            guard current !== self, current.view.window?.rootViewController !== current else { return nil }
            return current
        }

        func install() {
            guard let page else { return }
            if installedOn !== page { transition = makeTransition(for: page) }
            installedOn = page
            guard let transition, page.preferredTransition !== transition else { return }
            page.preferredTransition = transition
        }

        private func makeTransition(for page: UIViewController) -> UIViewController.Transition {
            let options = UIViewController.Transition.ZoomOptions()
            options.interactiveDismissShouldBegin = { [weak page] context in
                guard let page, let window = page.view.window else { return false }
                let point = page.view.convert(context.location, to: window)
                let excluded = NavigationPopExclusion.shared.excludes(point, in: window)
                return WorkspaceZoomDismissal.allows(velocity: context.velocity, willBegin: context.willBegin, excluded: excluded)
            }
            options.alignmentRectProvider = { [weak page] context in
                guard let page else { return nil }
                return WorkspaceZoomDismissal.landing(in: page.view.bounds, safeTop: page.view.safeAreaInsets.top,
                                                      rowHeight: context.sourceView.bounds.height)
            }
            let sources = sources
            let id = id
            return .zoom(options: options) { _ in sources.view(for: id) }
        }
    }
}
#endif
