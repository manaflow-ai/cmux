#if os(iOS)
import CmuxTabsKit
import ObjectiveC
import SwiftUI
import UIKit

/// A pushed workspace shows the system navigation bar for its Back and Tabs (`WorkspaceHostBar`), so
/// UIKit morphs the list's bar items into them on a push and back on a pop. The kit's own top row
/// sits in that bar's row: the paged strip between Back and Tabs, and in the grid its More (and
/// Select's Close | More). A navigation bar takes every touch in its frame, so on its own it would
/// swallow those. While the workspace is on top, its bar keeps only the touches that land on one of
/// its own controls (Back, Tabs) and lets every other one through to the page under it.
///
/// UIKit gives no way to change a bar's hit testing from outside (SwiftUI owns the navigation
/// controller and its bar class), so `UINavigationBar.hitTest(_:with:)` is wrapped once; a bar that
/// was never marked behaves exactly as before.
@MainActor
enum NavigationBarPassThrough {
    private static var installed = false
    #if DEBUG
    /// Touches a marked bar let through, and touches it kept (its controls): read by UI tests from
    /// the marker's element (`workspace.navPassThrough`).
    static var passed = 0
    static var kept = 0
    /// The class of the last view the bar kept a touch for.
    static var keptClass = "-"
    static var debugLine: String { "installed=\(installed) passed=\(passed) kept=\(kept) by=\(keptClass)" }
    #endif
    nonisolated(unsafe) private static var key: UInt8 = 0

    /// Marks `bar`: touches off its controls pass through to the page under it (true), or not.
    static func set(_ passes: Bool, on bar: UINavigationBar) {
        if passes { install() }
        objc_setAssociatedObject(bar, &key, passes ? true : nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    static func passes(_ bar: UINavigationBar) -> Bool {
        (objc_getAssociatedObject(bar, &key) as? Bool) == true
    }

    /// The hit `view` is one of the bar's own controls (or inside one): the bar keeps the touch.
    static func isControl(_ view: UIView, in bar: UINavigationBar) -> Bool {
        var current: UIView? = view
        while let candidate = current, candidate !== bar {
            if candidate is UIControl { return true }
            current = candidate.superview
        }
        return false
    }

    private static func install() {
        guard !installed else { return }
        installed = true
        let type: AnyClass = UINavigationBar.self
        let original = #selector(UIView.hitTest(_:with:))
        let wrapped = #selector(UINavigationBar.cmuxPassThroughHitTest(_:with:))
        guard let originalMethod = class_getInstanceMethod(type, original),
              let wrappedMethod = class_getInstanceMethod(type, wrapped) else { return }
        // UINavigationBar may only inherit UIView's hitTest: add the wrapper as its own override then,
        // so no other view class changes.
        if class_addMethod(type, original, method_getImplementation(wrappedMethod), method_getTypeEncoding(wrappedMethod)) {
            class_replaceMethod(type, wrapped, method_getImplementation(originalMethod), method_getTypeEncoding(originalMethod))
        } else {
            method_exchangeImplementations(originalMethod, wrappedMethod)
        }
    }
}

extension UINavigationBar {
    /// `hitTest(_:with:)` once `NavigationBarPassThrough` is installed (the names are exchanged:
    /// the call inside runs the bar's own hit test).
    @objc func cmuxPassThroughHitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = cmuxPassThroughHitTest(point, with: event)
        guard let hit, NavigationBarPassThrough.passes(self) else { return hit }
        let keeps = NavigationBarPassThrough.isControl(hit, in: self)
        #if DEBUG
        if event?.type == .touches {
            if keeps {
                NavigationBarPassThrough.kept += 1
                NavigationBarPassThrough.keptClass = NSStringFromClass(type(of: hit))
            } else {
                NavigationBarPassThrough.passed += 1
            }
        }
        #endif
        return keeps ? hit : nil
    }
}

/// Marks the navigation bar of the page it is in while that page is on top of its stack, and
/// unmarks it as the page leaves (a pop, a page pushed over it).
struct NavigationBarPassThroughMarker: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private weak var marked: UINavigationBar?

        override func loadView() {
            #if DEBUG
            let view = DebugView()
            // The debug counter covers the detail column. Exposing it to
            // accessibility there intercepts hits on cards and the terminal.
            if UIDevice.current.userInterfaceIdiom != .pad {
                view.isAccessibilityElement = true
                view.accessibilityIdentifier = "workspace.navPassThrough"
            }
            #else
            let view = UIView()
            view.isAccessibilityElement = false
            #endif
            view.isUserInteractionEnabled = false
            self.view = view
        }

        #if DEBUG
        /// The pass-through counts as the element's value, read fresh on each query.
        final class DebugView: UIView {
            override var accessibilityValue: String? {
                get { MainActor.assumeIsolated { NavigationBarPassThrough.debugLine + " " + HostBarAlphaReading.line } }
                set {}
            }
        }
        #endif

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            mark()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            mark()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            unmark()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            unmark()
        }

        private func mark() {
            guard let bar = navigationController?.navigationBar else { return }
            marked = bar
            NavigationBarPassThrough.set(true, on: bar)
        }

        private func unmark() {
            guard let bar = marked else { return }
            NavigationBarPassThrough.set(false, on: bar)
            // A page left with its bar faded (TabsKit's drawer or address field over it) gives the
            // next page, or the list, its bar back whole.
            bar.alpha = 1
            marked = nil
        }
    }
}
#endif
